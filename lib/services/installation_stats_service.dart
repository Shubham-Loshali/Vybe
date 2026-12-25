import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:vybe/services/settings_manager.dart' show offlineMode;

/// Opt-in, per-installation statistics. No account or device identifiers.
class InstallationStatsService extends ChangeNotifier {
  InstallationStatsService({
    required Box store,
    http.Client? client,
    DateTime Function()? now,
    bool Function()? isOffline,
    bool? allowed,
  }) : _store = store,
       _client = client ?? http.Client(),
       _now = now ?? DateTime.now,
       _isOffline = isOffline ?? (() => false),
       allowed =
           allowed ??
           (kReleaseMode &&
               !kIsWeb &&
               defaultTargetPlatform == TargetPlatform.android);

  static InstallationStatsService? _instance;
  static InstallationStatsService get instance =>
      _instance ??= InstallationStatsService(
        store: Hive.box('userNoBackup'),
        isOffline: () => offlineMode.value,
      );

  static const consentKey = 'installStatsConsentV1';
  static const tokenKey = 'installStatsTokenV1';
  static const lastSentKey = 'installStatsLastSentV1';
  static final endpoint = Uri.parse('https://vybe.top/api/installations');
  final Box _store;
  final http.Client _client;
  final DateTime Function() _now;
  final bool Function() _isOffline;
  final bool allowed;
  Future<void> _queue = Future<void>.value();
  DateTime? _lastAttempt;

  bool? get consent => _store.get(consentKey) as bool?;
  bool get enabled => consent == true;
  bool get deletionPending => !enabled && _store.get(tokenKey) is String;

  Future<void> setEnabled(bool value) async {
    // Persist opt-out immediately, even while a heartbeat is in flight.
    await _store.put(consentKey, value);
    if (!value) await _store.delete(lastSentKey);
    _lastAttempt = null;
    notifyListeners();
    await sync();
  }

  Future<void> sync() {
    _queue = _queue.then((_) => _sync()).catchError((Object _) {
      // Offline or server errors must never interrupt app startup/playback.
    });
    return _queue;
  }

  Future<void> _sync() async {
    if (!allowed || _isOffline()) return;
    var token = _store.get(tokenKey) as String?;
    if (!enabled) {
      if (token == null) return;
      try {
        final response = await _client
            .delete(endpoint, headers: {'Authorization': 'Bearer $token'})
            .timeout(const Duration(seconds: 8));
        if (response.statusCode == 200) {
          await _store.delete(tokenKey);
          await _store.delete(lastSentKey);
        }
      } catch (_) {
        // Keep the deletion token locally and retry on the next launch/resume.
      }
      notifyListeners();
      return;
    }
    final now = _now().toUtc();
    final lastSent = DateTime.tryParse(
      _store.get(lastSentKey)?.toString() ?? '',
    );
    if (lastSent != null &&
        !now.isBefore(lastSent) &&
        now.difference(lastSent) < const Duration(hours: 24))
      return;
    if (_lastAttempt != null &&
        !now.isBefore(_lastAttempt!) &&
        now.difference(_lastAttempt!) < const Duration(minutes: 15))
      return;
    _lastAttempt = now;
    if (token == null) {
      final random = Random.secure();
      token = List.generate(
        32,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      // userNoBackup is excluded from library exports, cloud sync, and Android backup.
      await _store.put(tokenKey, token);
    }
    if (!enabled || _isOffline()) return;
    try {
      final response = await _client
          .post(
            endpoint,
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({'consentVersion': 1}),
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode == 200 && enabled) {
        await _store.put(lastSentKey, now.toIso8601String());
      }
    } catch (_) {
      // Retry later; a failed heartbeat is never recorded as successful.
    }
  }
}

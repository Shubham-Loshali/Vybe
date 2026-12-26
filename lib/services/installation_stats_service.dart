import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:vybe/constants/version.dart';
import 'package:vybe/services/settings_manager.dart' show offlineMode;

/// Opt-in, per-installation statistics. No account or device identifiers.
class InstallationStatsService extends ChangeNotifier {
  InstallationStatsService({
    required Box store,
    this.version = appVersion,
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

  static const legacyConsentKey = 'installStatsConsentV1';
  static const consentKey = 'installStatsConsentV2';
  static const _arrivalKey = 'installStatsArrivalV2';
  static const _sentVersionKey = 'installStatsSentVersionV2';
  final String version;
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

  // Keep previous refusals. V1 permission did not cover version or install type.
  bool? get consent =>
      _store.get(consentKey) as bool? ??
      (_store.get(legacyConsentKey) == false ? false : null);

  // Save the first observation before offline restore overwrites the previous version.
  // No identifier is generated here, even if the first launch is offline.
  Future<void> noteVersion(
    String? previousVersion, {
    required bool firstLaunch,
  }) async {
    if (!allowed) return;
    final saved = _store.get(_arrivalKey);
    if (saved is Map && saved['version'] == version) return;
    final prior = saved is Map ? saved['version'] : previousVersion;
    var kind = 'unknown';
    if (prior is String && prior.isNotEmpty && prior != version) {
      kind = 'update';
    } else if (prior == null &&
        firstLaunch &&
        !_store.containsKey(legacyConsentKey) &&
        !_store.containsKey(tokenKey)) {
      kind = 'fresh';
    }
    await _store.put(_arrivalKey, {'version': version, 'kind': kind});
  }

  String get _installType {
    final saved = _store.get(_arrivalKey);
    return saved is Map && saved['version'] == version
        ? saved['kind'] as String
        : 'unknown';
  }

  bool _acknowledged(http.Response response, String field) {
    if (response.statusCode != 200) return false;
    final data = jsonDecode(response.body);
    return data is Map && data[field] == true;
  }

  bool get hasLegacyRecord => consent == null && _store.get(tokenKey) is String;
  bool get enabled => consent == true;
  bool get deletionPending =>
      consent == false && _store.get(tokenKey) is String;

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
    if (!allowed || _isOffline() || consent == null) return;
    var token = _store.get(tokenKey) as String?;
    if (!enabled) {
      if (token == null) return;
      try {
        final response = await _client
            .delete(endpoint, headers: {'Authorization': 'Bearer $token'})
            .timeout(const Duration(seconds: 8));
        if (_acknowledged(response, 'deleted')) {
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
    if (_store.get(_sentVersionKey) == version &&
        lastSent != null &&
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
            body: jsonEncode({
              'consentVersion': 2,
              'version': version,
              'installType': _installType,
            }),
          )
          .timeout(const Duration(seconds: 8));
      if (_acknowledged(response, 'recorded') && enabled) {
        await _store.putAll({
          _sentVersionKey: version,
          lastSentKey: now.toIso8601String(),
        });
      }
    } catch (_) {
      // Retry later; a failed heartbeat is never recorded as successful.
    }
  }
}

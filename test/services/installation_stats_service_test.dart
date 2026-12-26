import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vybe/constants/version.dart';
import 'package:vybe/services/installation_stats_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Box store;
  late DateTime now;
  late bool offline;
  late List<http.Request> requests;
  late int responseCode;
  late InstallationStatsService service;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vybe_install_stats_');
    Hive.init(dir.path);
    store = await Hive.openBox('userNoBackup');
    now = DateTime.utc(2026, 12, 25);
    offline = false;
    responseCode = 200;
    requests = [];
    service = InstallationStatsService(
      store: store,
      allowed: true,
      now: () => now,
      isOffline: () => offline,
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(
          request.method == 'POST' ? '{"recorded":true}' : '{"deleted":true}',
          responseCode,
        );
      }),
    );
  });
  tearDown(() async {
    await service.sync();
    service.dispose();
    await Hive.close();
    await dir.delete(recursive: true);
  });

  test('does not create an identifier or send data before consent or after refusal', () async {
    await service.sync();
    expect(requests, isEmpty);
    expect(store.get(InstallationStatsService.tokenKey), isNull);
    await service.setEnabled(false);
    expect(requests, isEmpty);
    expect(store.get(InstallationStatsService.tokenKey), isNull);
  });

  test('sends only explicit consent with a random token, deduplicates within a day, and keeps the token', () async {
    await service.setEnabled(true);
    expect(requests, hasLength(1));
    final token = store.get(InstallationStatsService.tokenKey) as String;
    expect(token, matches(RegExp(r'^[a-f0-9]{64}$')));
    expect(requests.single.headers['Authorization'], 'Bearer $token');
    expect(jsonDecode(requests.single.body), {
      'consentVersion': 2,
      'version': appVersion,
      'installType': 'unknown',
    });
    await Future.wait([service.sync(), service.sync()]);
    expect(requests, hasLength(1));
    now = now.add(const Duration(hours: 24));
    await service.sync();
    expect(requests, hasLength(2));
    expect(store.get(InstallationStatsService.tokenKey), token);
  });

  test('first install survives offline starts and repeat launches', () async {
    offline = true;
    await service.noteVersion(null, firstLaunch: true);
    await service.setEnabled(true);
    expect(requests, isEmpty);
    expect(store.get(InstallationStatsService.tokenKey), isNull);
    await service.noteVersion(appVersion, firstLaunch: false);
    offline = false;
    await service.sync();
    expect(jsonDecode(requests.single.body)['installType'], 'fresh');
  });

  test(
    'old permission pauses until reconsent and an upgrade is sent immediately',
    () async {
      final token = 'a' * 64;
      await store.putAll({
        InstallationStatsService.legacyConsentKey: true,
        InstallationStatsService.tokenKey: token,
        InstallationStatsService.lastSentKey: now.toIso8601String(),
      });
      await service.noteVersion('10.6.9', firstLaunch: false);
      await service.sync();
      expect(service.consent, isNull);
      expect(service.hasLegacyRecord, isTrue);
      expect(service.deletionPending, isFalse);
      expect(requests, isEmpty);
      await service.setEnabled(true);
      expect(requests.single.headers['Authorization'], 'Bearer $token');
      expect(jsonDecode(requests.single.body), {
        'consentVersion': 2,
        'version': appVersion,
        'installType': 'update',
      });
    },
  );

  test(
    'refusals stay off and declining expanded consent deletes v1 data',
    () async {
      await store.put(InstallationStatsService.legacyConsentKey, false);
      expect(service.consent, isFalse);
      await service.sync();
      expect(requests, isEmpty);
      await store.put(InstallationStatsService.legacyConsentKey, true);
      await store.put(InstallationStatsService.tokenKey, 'a' * 64);
      await service.setEnabled(false);
      expect(requests.single.method, 'DELETE');
      expect(store.get(InstallationStatsService.tokenKey), isNull);
    },
  );

  test('a future version bypasses daily throttle with same token', () async {
    await service.noteVersion(null, firstLaunch: true);
    await service.setEnabled(true);
    final newer = InstallationStatsService(
      store: store,
      allowed: true,
      now: () => now,
      version: '11.0.0',
      client: MockClient((request) async {
        requests.add(request);
        return http.Response('{"recorded":true}', 200);
      }),
    );
    await newer.noteVersion(null, firstLaunch: false);
    await newer.sync();
    await newer.sync();
    expect(requests, hasLength(2));
    expect(
      requests.first.headers['Authorization'],
      requests.last.headers['Authorization'],
    );
    expect(jsonDecode(requests.last.body)['installType'], 'update');
    newer.dispose();
  });

  test('offline opt-out stops collection immediately and retries server deletion after reconnecting', () async {
    await service.setEnabled(true);
    final token = store.get(InstallationStatsService.tokenKey);
    offline = true;
    await service.setEnabled(false);
    expect(service.enabled, isFalse);
    expect(service.deletionPending, isTrue);
    expect(requests, hasLength(1));
    offline = false;
    responseCode = 503;
    await service.sync();
    expect(service.deletionPending, isTrue);
    expect(store.get(InstallationStatsService.tokenKey), token);
    responseCode = 200;
    await service.sync();
    expect(requests.last.method, 'DELETE');
    expect(service.deletionPending, isFalse);
    expect(store.get(InstallationStatsService.tokenKey), isNull);
    expect(store.get(InstallationStatsService.lastSentKey), isNull);
  });

  test(
    'failed heartbeats are throttled but never saved as successful',
    () async {
      responseCode = 503;
      await service.setEnabled(true);
      expect(store.get(InstallationStatsService.lastSentKey), isNull);
      await service.sync();
      expect(requests, hasLength(1));
      now = now.add(const Duration(minutes: 15));
      responseCode = 200;
      await service.sync();
      expect(requests, hasLength(2));
      expect(store.get(InstallationStatsService.lastSentKey), isNotNull);
    },
  );

  test(
    'development builds never send collection or deletion requests',
    () async {
      final disabled = InstallationStatsService(
        store: store,
        allowed: false,
        client: MockClient((request) async {
          fail('Unexpected request in disabled build');
        }),
      );
      await disabled.setEnabled(true);
      await disabled.sync();
      expect(store.get(InstallationStatsService.tokenKey), isNull);
      disabled.dispose();
    },
  );

  test('opt-out racing a heartbeat queues deletion and cannot leave a live record behind', () async {
    final started = Completer<void>();
    final finish = Completer<void>();
    final methods = <String>[];
    final racing = InstallationStatsService(
      store: store,
      allowed: true,
      client: MockClient((request) async {
        methods.add(request.method);
        if (request.method == 'POST') {
          started.complete();
          await finish.future;
        }
        return http.Response(
          request.method == 'POST' ? '{"recorded":true}' : '{"deleted":true}',
          200,
        );
      }),
    );
    final enabling = racing.setEnabled(true);
    await started.future;
    final disabling = racing.setEnabled(false);
    await Future<void>.delayed(Duration.zero);
    finish.complete();
    await Future.wait([enabling, disabling]);
    expect(methods, ['POST', 'DELETE']);
    expect(racing.enabled, isFalse);
    expect(racing.deletionPending, isFalse);
    expect(store.get(InstallationStatsService.lastSentKey), isNull);
    racing.dispose();
  });
}

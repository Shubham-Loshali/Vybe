import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vybe/services/playback_recovery.dart';

void main() {
  late PlaybackRecovery recovery;
  late Object song;
  late bool active;
  late int reloads;
  late List<Object> errors;

  setUp(() {
    recovery = PlaybackRecovery(retryDelay: Duration.zero);
    song = Object();
    active = true;
    reloads = 0;
    errors = [];
  });

  Future<bool> run(Future<bool> Function() load) => recovery.retry(
    entry: song,
    stillCurrent: () => active,
    reload: () {
      reloads++;
      return load();
    },
    onError: (error, _) => errors.add(error),
  );

  test('decoder reset cannot rewind a song, a valid later position wins', () {
    const checkpoint = Duration(milliseconds: 9735);
    recovery.remember(song, checkpoint);
    expect(
      recovery.resumePosition(song, const Duration(milliseconds: 10)),
      checkpoint,
    );
    const latest = Duration(seconds: 10);
    expect(recovery.resumePosition(song, latest), latest);
  });

  test(
    'backward seeks, replays and duplicate queue entries do not leak progress',
    () {
      recovery
        ..remember(song, const Duration(minutes: 2))
        ..remember(song, const Duration(seconds: 8));
      expect(
        recovery.resumePosition(song, Duration.zero),
        const Duration(seconds: 8),
      );
      expect(recovery.resumePosition(Object(), Duration.zero), Duration.zero);
      recovery
        ..remember(song, const Duration(minutes: 3))
        ..reset();
      expect(recovery.resumePosition(song, Duration.zero), Duration.zero);
    },
  );

  test('a transient error gets a second attempt on the same entry', () async {
    expect(
      await run(() async {
        if (reloads == 1) throw TimeoutException('dropped stream');
        return true;
      }),
      isTrue,
    );
    expect(errors.single, isA<TimeoutException>());
    expect(reloads, 2);
  });

  test(
    'permanent failure stops and the next entry gets its own attempts',
    () async {
      expect(await run(() async => false), isFalse);
      expect(await run(() async => true), isFalse);
      expect(reloads, 2);
      song = Object();
      expect(await run(() async => true), isTrue);
      expect(reloads, 3);
    },
  );

  test('an apparently successful reload cannot retry forever', () async {
    for (var i = 0; i < 8; i++) {
      recovery.remember(song, Duration(seconds: i));
      await run(() async => true);
    }
    expect(reloads, 2);
    recovery.reset();
    expect(await run(() async => true), isTrue);
  });

  test('skip, pause or stop invalidates a pending reload', () async {
    final pending = Completer<bool>();
    final result = run(() => pending.future);
    active = false;
    pending.complete(true);
    expect(await result, isFalse);
    expect(reloads, 1);
    expect(await run(() async => true), isFalse);
    expect(reloads, 1);
  });

  test('a stale request cannot erase the new track checkpoint', () async {
    final next = Object();
    recovery.remember(next, const Duration(minutes: 1));
    active = false;
    expect(await run(() async => true), isFalse);
    expect(
      recovery.resumePosition(next, Duration.zero),
      const Duration(minutes: 1),
    );
  });
}

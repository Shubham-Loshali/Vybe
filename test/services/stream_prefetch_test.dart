import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vybe/utilities/stream_prefetch.dart';

void main() {
  test(
    'search starts at most two lookups and discards stale queued songs',
    () async {
      final started = <String>[];
      final slow = Completer<void>();
      final next = Completer<void>();
      final middleStarted = Completer<void>();
      var current = true;
      final done = prefetchStreamMetadata(
        ['a', 'b', 'c', 'd', 'e'],
        parallel: true,
        isCurrent: () => current,
        resolve: (id) async {
          started.add(id);
          if (id == 'a') await slow.future;
          if (id == 'c') {
            middleStarted.complete();
            await next.future;
          }
        },
      );
      expect(started, ['a', 'b']);
      await middleStarted.future;
      expect(started, ['a', 'b', 'c']);
      current = false;
      slow.complete();
      next.complete();
      await done;
      expect(started, ['a', 'b', 'c']);
    },
  );

  test('no work starts for an inactive query', () async {
    await prefetchStreamMetadata(
      ['a', 'b'],
      isCurrent: () => false,
      parallel: true,
      resolve: (_) async => fail('stale lookup'),
    );
  });

  test('playlist lookups stay serial by default', () async {
    var active = 0;
    final order = <String>[];
    await prefetchStreamMetadata(
      ['a', 'b', 'c'],
      isCurrent: () => true,
      resolve: (id) async {
        expect(++active, 1);
        await Future<void>.value();
        order.add(id);
        active--;
      },
    );
    expect(order, ['a', 'b', 'c']);
  });
}

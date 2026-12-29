import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vybe/utilities/staggered_lookup.dart';

void main() {
  testWidgets('fast first lookup never starts the fallback', (tester) async {
    final started = <int>[];
    final result = await staggeredLookup([1, 2], (i) async {
      started.add(i);
      return i;
    });
    await tester.pump(const Duration(seconds: 3));
    expect(result, (source: 1, value: 1));
    expect(started, [1]);
  });

  testWidgets('slow first lookup yields to the fallback after 1.5s', (
    tester,
  ) async {
    final first = Completer<String>();
    final started = <int>[];
    final result = staggeredLookup([1, 2], (i) {
      started.add(i);
      return i == 1 ? first.future : Future.value('second');
    });
    await tester.pump(const Duration(milliseconds: 1499));
    expect(started, [1]);
    await tester.pump(const Duration(milliseconds: 1));
    expect(await result, (source: 2, value: 'second'));
    first.complete('late response');
    await tester.pump();
    expect((await result).source, 2);
    expect(started, [1, 2]);
  });

  testWidgets('fallback can fail without cancelling a healthy primary', (
    tester,
  ) async {
    final first = Completer<String>();
    final result = staggeredLookup([
      1,
      2,
    ], (id) => id == 1 ? first.future : Future.error(StateError('secondary')));
    await tester.pump(const Duration(seconds: 2));
    first.complete('ok');
    expect(await result, (source: 1, value: 'ok'));
  });

  testWidgets('failure tries next immediately, reports the last failure once', (
    tester,
  ) async {
    final started = <int>[];
    final result = staggeredLookup([1, 2], (id) async {
      started.add(id);
      throw StateError('failed $id');
    });
    await expectLater(
      result,
      throwsA(isA<StateError>().having((e) => e.message, 'source', 'failed 2')),
    );
    expect(started, [1, 2]);
  });
}

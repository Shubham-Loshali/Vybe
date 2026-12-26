import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:vybe/constants/version.dart';
import 'package:vybe/services/feedback_prompts.dart';
import 'package:vybe/services/feedback_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Box store;
  late DateTime now;
  FeedbackPrompts prompts(String version) =>
      FeedbackPrompts(store, version: version, now: () => now);

  setUp(() async {
    store = await Hive.openBox('feedback-test', bytes: Uint8List(0));
    now = DateTime.utc(2026, 12, 26);
  });
  tearDown(() async => store.close());

  test(
    'fresh installs wait seven days and an ignored card stays quiet',
    () async {
      final service = prompts('1.0.0');
      await service.noteVersion(null);
      now = now.add(const Duration(days: 6));
      await service.visitHome();
      expect(service.visible, isFalse);
      now = now.add(const Duration(days: 1));
      await service.visitHome();
      expect(service.visible, isTrue);
      expect(service.updated, isFalse);
      final reopened = prompts('1.0.0');
      await reopened.noteVersion('1.0.0');
      await reopened.visitHome();
      expect(reopened.visible, isFalse);
      now = now.add(const Duration(days: 30));
      await reopened.visitHome();
      expect(reopened.visible, isTrue);
    },
  );

  test('upgrade waits a day, another update respects the cooldown', () async {
    final first = prompts('1.0.1');
    await first.noteVersion('1.0.0');
    now = now.add(const Duration(hours: 23));
    await first.visitHome();
    expect(first.visible, isFalse);
    now = now.add(const Duration(hours: 1));
    await first.visitHome();
    expect(first.updated, isTrue);
    expect(first.visible, isTrue);
    first.dismiss();
    final second = prompts('1.0.2');
    await second.noteVersion('1.0.1');
    now = now.add(const Duration(days: 29));
    await second.visitHome();
    expect(second.visible, isFalse);
    now = now.add(const Duration(days: 1));
    await second.visitHome();
    expect(second.visible, isTrue);
  });

  test('manual submission and reminder preference survive restarts', () async {
    final service = prompts('1.0.1');
    await service.noteVersion('1.0.0');
    await service.submitted();
    now = now.add(const Duration(days: 2));
    await service.visitHome();
    expect(service.visible, isFalse);
    await service.setEnabled(false);
    now = now.add(const Duration(days: 60));
    final next = prompts('1.0.2');
    await next.noteVersion('1.0.1');
    now = now.add(const Duration(days: 5));
    await next.visitHome();
    expect(next.enabled, isFalse);
    expect(next.visible, isFalse);
    await next.setEnabled(true);
    await next.visitHome();
    expect(next.visible, isTrue);
  });

  test('report contains only the fields disclosed in the form', () {
    const report = FeedbackReport(
      kind: FeedbackKind.problem,
      area: FeedbackArea.bluetooth,
      message: '  Playback stops after locking the screen.  ',
    );
    expect(report.valid, isTrue);
    final data = report.toDocument();
    expect(
      data.keys,
      unorderedEquals(['kind', 'area', 'message', 'version', 'createdAt']),
    );
    expect(data['version'], appVersion);
    expect(data['area'], 'bluetooth');
    expect(data['message'], report.message.trim());
  });

  test('problem needs an area, only praise permits empty text', () {
    bool valid(FeedbackKind kind, String text, [FeedbackArea? area]) =>
        FeedbackReport(kind: kind, message: text, area: area).valid;
    expect(valid(FeedbackKind.problem, 'Audio stops'), isFalse);
    expect(valid(FeedbackKind.problem, '  ', FeedbackArea.search), isFalse);
    expect(valid(FeedbackKind.idea, '  '), isFalse);
    expect(valid(FeedbackKind.praise, ''), isTrue);
    expect(valid(FeedbackKind.idea, 'a' * 1000), isTrue);
    expect(valid(FeedbackKind.idea, 'a' * 1001), isFalse);
  });
}

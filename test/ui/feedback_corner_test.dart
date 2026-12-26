import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vybe/services/feedback_service.dart';
import 'package:vybe/widgets/feedback_corner.dart';

import '../support/ui_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final audio = UiTestAudioHandler();
  late Directory directory;
  setUpAll(() async {
    directory = await openUiLibrary(audio);
  });
  tearDownAll(() async {
    await audio.close();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  testWidgets('problem needs details, sends once, waits for confirmation', (
    tester,
  ) async {
    final pending = Completer<FeedbackResult>();
    final reports = <FeedbackReport>[];
    await tester.pumpWidget(
      uiApp(
        FeedbackSheet(
          send: (report) {
            reports.add(report);
            return pending.future;
          },
        ),
      ),
    );
    final send = find.widgetWithText(FilledButton, 'Send feedback');
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    await tester.tap(find.text('Bluetooth or headphones'));
    await tester.enterText(find.byType(TextField), 'Stops when locked');
    await tester.pump();
    await tester.ensureVisible(send);
    await tester.tap(send);
    await tester.tap(send);
    await tester.pump();
    expect(reports.single.area, FeedbackArea.bluetooth);
    expect(reports.single.message, 'Stops when locked');
    expect(find.text('Sending…'), findsOneWidget);
    expect(find.textContaining('Thanks!'), findsNothing);
    pending.complete(FeedbackResult.sent);
    await tester.pumpAndSettle();
    expect(find.textContaining('Thanks!'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed send keeps text and allows retry on a small screen', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 568);
    addTearDown(tester.view.reset);
    var count = 0;
    await tester.pumpWidget(
      uiApp(
        FeedbackSheet(
          initialKind: FeedbackKind.idea,
          send: (_) async =>
              ++count == 1 ? FeedbackResult.offline : FeedbackResult.sent,
        ),
        scale: 1.35,
      ),
    );
    await tester.enterText(find.byType(TextField), 'A new playlist filter');
    await tester.pump();
    final send = find.widgetWithText(FilledButton, 'Send feedback');
    await tester.ensureVisible(send);
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(find.textContaining('Offline mode'), findsOneWidget);
    expect(find.text('A new playlist filter'), findsOneWidget);
    await tester.ensureVisible(send);
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(count, 2);
    expect(find.textContaining('Thanks!'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('All good needs explicit submission', (tester) async {
    var count = 0;
    await tester.pumpWidget(
      uiApp(
        FeedbackSheet(
          initialKind: FeedbackKind.praise,
          send: (report) async {
            count++;
            expect(report.area, isNull);
            return FeedbackResult.sent;
          },
        ),
      ),
    );
    expect(count, 0);
    final send = find.widgetWithText(FilledButton, 'Send feedback');
    await tester.ensureVisible(send);
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(count, 1);
  });
}

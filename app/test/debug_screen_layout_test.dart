import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/ble/button_events.dart';
import 'package:pendant_lifelog/recording/backlog_offloader.dart';
import 'package:pendant_lifelog/recording/button_marks.dart';
import 'package:pendant_lifelog/recording/capture_settings.dart';
import 'package:pendant_lifelog/recording/pendant_link.dart';
import 'package:pendant_lifelog/recording/recording_controller.dart';
import 'package:pendant_lifelog/ui/debug_screen.dart';

void main() {
  testWidgets('the Pendant tab shows the stuck-pages card, its confirmation, the button line and the guide', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    // flutter_blue_plus calls (stopScan on dispose) have no platform here.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('flutter_blue_plus/methods'), (call) async => null);

    late Directory tmp;
    late CaptureSettings settings;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('pendalt_debug_ui');
      settings = await CaptureSettings.load(tmp);
    });
    final controller = RecordingController();
    await tester.runAsync(() => controller.init(settings: settings, docs: tmp));
    controller.autoOffload.value = true;
    controller.resumeGap.value = ResumeGap(
        from: 20536, to: 20595, missing: 60, resumedAt: 20596, resumedAtMs: DateTime(2026, 12, 5, 9, 41).millisecondsSinceEpoch);
    controller.lastButton.value = ButtonMark(DateTime(2026, 12, 6, 14, 32).millisecondsSinceEpoch, PendantButtonEvent.shortPress);
    controller.buttonPressesToday.value = 3;
    final link = PendantLink(controller, settings);

    await tester.pumpWidget(MaterialApp(home: DebugScreen(controller: controller, pendant: link)));
    expect(find.textContaining('Pages 20536–20595 are stuck'), findsOneWidget);
    expect(find.text('short press at 14:32 · 3 today'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: 'no overflow');

    await tester.ensureVisible(find.text('Free these pages…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Free these pages…'));
    await tester.pumpAndSettle();
    expect(find.text('Free 60 pages the phone doesn\'t have?'), findsOneWidget);
    expect(find.textContaining(RegExp(r'recorded .*5 Dec.* 09:41')), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.help_outline));
    await tester.pumpAndSettle();
    expect(find.text('Návod k pendantu'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => tmp.delete(recursive: true));
  });
}

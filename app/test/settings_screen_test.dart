import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/capture_settings.dart';
import 'package:pendant_lifelog/sync/sync_service.dart';
import 'package:pendant_lifelog/ui/settings_screen.dart';

void main() {
  testWidgets('the connection-code dialog closes cleanly (Cancel and Save)', (tester) async {
    late Directory tmp;
    late SyncService sync;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('pendalt_settings_ui');
      sync = SyncService(baseDir: tmp, settings: await CaptureSettings.load(tmp), offloadRunning: () => false);
      await sync.load();
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return <String, dynamic>{'text': 'not a code'};
      return null;
    });

    await tester.pumpWidget(MaterialApp(home: SettingsScreen(sync: sync)));
    await tester.tap(find.text('Add connection code'));
    await tester.pumpAndSettle();
    expect(find.text('Connection code'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle(); // the field outlives showDialog's return while the route animates out
    expect(find.text('Connection code'), findsNothing);

    await tester.tap(find.text('Add connection code'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'nonsense');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.textContaining('That is not a connection code'), findsOneWidget);
    expect(tester.takeException(), isNull);

    sync.dispose();
    await tester.runAsync(() => tmp.delete(recursive: true));
  });
}

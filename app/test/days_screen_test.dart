import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/audio_frame.dart';
import 'package:pendant_lifelog/recording/capture_settings.dart';
import 'package:pendant_lifelog/recording/recording_store.dart';
import 'package:pendant_lifelog/sync/sync_service.dart';
import 'package:pendant_lifelog/ui/days_screen.dart';
import 'package:pendant_lifelog/ui/format.dart';

void main() {
  test('format helpers', () {
    final now = DateTime(2026, 12, 5, 12);
    expect(formatDay('2026-12-05', now: now), 'Today · Sat 5 Dec');
    expect(formatDay('2026-12-04', now: now), 'Yesterday · Fri 4 Dec');
    expect(formatDay('2025-06-07', now: now), 'Sat 7 Jun 2025');
    expect(formatDuration(45000), '45 s');
    expect(formatDuration(4520000), '1 h 15 min');
  });

  testWidgets('lists phone and server days; a day shows the server\'s summaries', (tester) async {
    late Directory tmp;
    late SyncService sync;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('pendalt_days_ui');
      // A day on the phone only…
      final store = RecordingStore(tmp);
      await store.startSession(id: '2026-12-04');
      final t0 = DateTime(2026, 12, 4, 9).millisecondsSinceEpoch;
      for (var t = t0; t < t0 + 60000; t += 20) {
        await store.append(AudioFrame(timestampMs: t, bytes: Uint8List.fromList([0xb8, 1]), source: FrameSource.live, id: 'l$t'));
      }
      await store.close();
      // …and one the server summarized (as cached by an earlier sync).
      final cloud = Directory('${tmp.path}/cloud/days')..createSync(recursive: true);
      final item = {'day': '2026-12-01', 'title': 'Planning day', 'status': 'done', 'audioMs': 3600000, 'chunkCount': 6,
          'conversationCount': 1, 'startMs': 1, 'endMs': 2, 'updatedAt': 'u#1'};
      File('${tmp.path}/cloud/days.json').writeAsStringSync(jsonEncode({'timezone': 'Europe/Prague', 'days': [item]}));
      File('${cloud.path}/2026-12-01.json').writeAsStringSync(jsonEncode({
        ...item,
        'timezone': 'Europe/Prague', 'summary': '- Agreed on the plan', 'stale': false, 'error': null,
        'chunks': {'total': 6, 'transcribed': 6, 'pending': 0, 'failed': 0},
        'conversations': [
          {'id': 'k', 'startMs': 1, 'endMs': 2, 'title': 'Standup', 'summary': 'Who does what.', 'status': 'done',
           'stale': false, 'transcript': [{'startMs': 1, 'endMs': 2, 'text': 'Dobré ráno', 'status': 'done'}]},
        ],
      }));
      sync = SyncService(baseDir: tmp, settings: await CaptureSettings.load(tmp), offloadRunning: () => false);
      await sync.load();
      await sync.syncNow(); // no server: reads the recordings only
      // File reads don't finish inside the widget test's fake clock: warm the cache here.
      await sync.cachedDay('2026-12-01');
    });

    await tester.pumpWidget(MaterialApp(home: DaysScreen(sync: sync)));
    await tester.pump();
    expect(find.textContaining('4 Dec'), findsOneWidget);
    expect(find.text('On phone'), findsOneWidget);
    expect(find.text('Planning day'), findsOneWidget);
    expect(find.text('Done'), findsOneWidget);

    await tester.tap(find.text('Planning day'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pumpAndSettle();
    expect(find.text('- Agreed on the plan'), findsOneWidget);
    expect(find.text('Standup'), findsOneWidget);
    expect(find.text('Who does what.'), findsOneWidget);
    expect(find.textContaining('Could not refresh'), findsOneWidget); // no server set

    sync.dispose();
    await tester.runAsync(() => tmp.delete(recursive: true));
  });
}

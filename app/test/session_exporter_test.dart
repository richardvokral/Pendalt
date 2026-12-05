import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/audio_frame.dart';
import 'package:pendant_lifelog/recording/frame_factory.dart';
import 'package:pendant_lifelog/recording/frame_stitcher.dart';
import 'package:pendant_lifelog/recording/recording_store.dart';
import 'package:pendant_lifelog/recording/session_exporter.dart';

import 'support/ogg_test_utils.dart';

const int t0 = 1764800000000;
final Uint8List pkt20ms = Uint8List.fromList([0xb8, 1, 2, 3]); // CELT WB 20 ms

AudioFrame f(int ts, {FrameSource src = FrameSource.live, List<int>? bytes, String? id}) =>
    AudioFrame(timestampMs: ts, bytes: Uint8List.fromList(bytes ?? pkt20ms), source: src, id: id ?? '${src.name}$ts');

/// [n] consecutive 20 ms frames starting at [start].
List<AudioFrame> run(int start, int n, {FrameSource src = FrameSource.live}) =>
    [for (var i = 0; i < n; i++) f(start + i * 20, src: src)];

ContinuityStats statsOf(List<AudioFrame> frames) => ContinuityStats.of(FrameStitcher.stitch(frames));

void main() {
  group('ContinuityStats', () {
    test('an unbroken stream: no gaps, nothing unaccounted', () {
      final s = statsOf(run(t0, 500));
      expect(s.frames, 500);
      expect(s.audioMs, 10000);
      expect(s.spanMs, 10000);
      expect(s.gapCount, 0);
      expect(s.unaccountedMs, 0);
      expect(s.invalidPackets, 0);
    });

    test('bursty BLE arrival times are not gaps', () {
      // Three 20 ms frames arrive together every 60 ms.
      final frames = [
        for (var b = 0; b < 100; b++)
          for (var k = 0; k < 3; k++) f(t0 + b * 60, id: 'L$b:$k'),
      ];
      final s = statsOf(frames);
      expect(s.gapCount, 0);
      expect(s.audioMs, 6000);
      expect(s.unaccountedMs.abs(), lessThanOrEqualTo(40)); // the last burst only
    });

    test('reconnect with backlog filling the hole: one continuous timeline', () {
      final s = statsOf([
        ...run(t0, 50), // live 0-1 s
        ...run(t0 + 3000, 50), // live again after reconnect
        ...run(t0 + 1000, 100, src: FrameSource.backlog), // offloaded 1-3 s, arrives last
      ]);
      expect(s.gapCount, 0);
      expect(s.backlogInsideLive, 0);
      expect(s.unaccountedMs, 0);
      expect((s.liveFrames, s.backlogFrames), (100, 100));
    });

    test('an outage with no backlog is one gap, with its position and sources', () {
      final s = statsOf([...run(t0, 50), ...run(t0 + 5000, 50, src: FrameSource.backlog)]);
      expect(s.gapCount, 1);
      expect(s.totalGapMs, 4000);
      expect(s.gaps.single.startMs, t0 + 1000);
      expect(s.gaps.single.before, FrameSource.live);
      expect(s.gaps.single.after, FrameSource.backlog);
      expect(s.unaccountedMs, 0);
    });

    test('holes shorter than the threshold show up as missing audio', () {
      final frames = run(t0, 100)..removeWhere((x) => (x.timestampMs - t0) ~/ 20 % 10 == 5);
      final s = statsOf(frames);
      expect(s.gapCount, 0);
      expect(s.unaccountedMs, -200); // 10 dropped 20 ms frames
    });

    test('small holes are split by cause; only holes inside a pendant session can be lost audio', () {
      AudioFrame b(int ts, int session) =>
          AudioFrame(timestampMs: ts, bytes: pkt20ms, source: FrameSource.backlog, id: 'b$session:$ts', sessionId: session);
      final frames = [
        // Session 1: two pages of 5 frames; the second page's clock is 4 ms
        // late, then a 40 ms hole (two frames) inside the session.
        for (var i = 0; i < 5; i++) b(t0 + i * 20, 1),
        for (var i = 0; i < 5; i++) b(t0 + 104 + i * 20, 1),
        for (var i = 0; i < 5; i++) b(t0 + 244 + i * 20, 1),
        // Session 2 starts 300 ms after session 1 ends.
        for (var i = 0; i < 5; i++) b(t0 + 644 + i * 20, 2),
      ];
      final s = statsOf(frames);
      expect(s.gapCount, 0);
      expect((s.subFrameHoles.count, s.subFrameHoles.ms), (1, 4));
      expect((s.frameHoles.count, s.frameHoles.ms), (1, 40));
      expect((s.sessionPauses.count, s.sessionPauses.ms), (1, 300));
      expect(s.liveHoles.count, 0);
      expect(s.possiblyLostMs, 40);
      expect(s.unaccountedMs, -344, reason: 'all holes together, no overlaps');
    });

    test('overlaps are measured, and with the holes they add up to the unaccounted time', () {
      final s = statsOf([...run(t0, 10), ...run(t0 + 190, 10, src: FrameSource.backlog)]);
      expect(s.overlapMs, 10);
      expect(s.unaccountedMs, s.overlapMs - s.sessionPauses.ms - s.subFrameHoles.ms - s.frameHoles.ms - s.liveHoles.ms);
    });

    test('backlog that repeats live audio is detected', () {
      final s = statsOf([...run(t0, 100), ...run(t0, 100, src: FrameSource.backlog)]);
      expect(s.backlogInsideLive, 100);
      expect(s.backlogInsideLiveMs, 2000);
      expect(s.unaccountedMs, 2000);
    });

    test('backlog in a short reconnect hole is not flagged as duplicate', () {
      final s = statsOf([
        ...run(t0, 40), // live to 0.8 s
        ...run(t0 + 1400, 30), // live again
        ...run(t0 + 800, 30, src: FrameSource.backlog), // fills 0.8-1.4 s exactly
      ]);
      expect(s.backlogInsideLive, 0);
      expect(s.unaccountedMs, 0);
    });

    test('backlog duplicating bursty live audio is still detected', () {
      final live = [
        for (var b = 0; b < 20; b++)
          for (var k = 0; k < 3; k++) f(t0 + b * 60, id: 'L$b:$k'),
      ];
      // Live arrival times cover t0..t0+1160 (the last burst arrives together).
      final s = statsOf([...live, ...run(t0, 55, src: FrameSource.backlog)]);
      expect(s.backlogInsideLive, 55);
    });

    test('bytes that are not an Opus packet are counted', () {
      final s = statsOf([f(t0), f(t0 + 20, bytes: const []), f(t0 + 40, bytes: [0xbb, 0x00])]);
      expect(s.invalidPackets, 2);
    });

    test('gap listing is capped but totals are complete', () {
      final frames = [for (var i = 0; i < 30; i++) f(t0 + i * 5000)];
      final s = ContinuityStats.of(frames, maxListedGaps: 5);
      expect(s.gaps.length, 5);
      expect(s.gapCount, 29);
      expect(s.totalGapMs, 29 * 4980);
    });

    test('report shows dates when old backlog and today\'s live share a session', () {
      // The first device report: backlog pages recorded in June, live in December.
      final june = DateTime(2026, 6, 7, 23, 11, 37).millisecondsSinceEpoch;
      final dec = DateTime(2026, 12, 5, 8, 49, 9).millisecondsSinceEpoch;
      final timeline = FrameStitcher.stitch([...run(june, 50, src: FrameSource.backlog), ...run(dec, 50)]);
      final r = ExportReport(
        sessionId: '2026-12-05',
        outputPath: '/x/2026-12-05-full.ogg',
        outputBytes: 1024,
        fromMs: null,
        storedFrames: 100,
        stats: ContinuityStats.of(timeline),
        conversations: 2,
        conversationGap: const Duration(seconds: 30),
        skippedIndexLines: 0,
        unindexedBytes: 0,
      );
      final text = r.summary();
      expect(text, contains('2026-06-07 23:11:37 → 2026-12-05 08:49:10'));
      expect(text, contains('180d '));
      expect(text, contains('  2026-06-07 23:11:38  180d '));
    });

    test('empty timeline', () {
      final s = statsOf(const []);
      expect((s.frames, s.spanMs, s.firstMs, s.gapCount), (0, 0, null, 0));
    });
  });

  group('SessionExporter (M1 playback test)', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('pendalt_export'));
    tearDown(() async => tmp.delete(recursive: true));

    /// A real ~2 s libopus stream (101 packets of 20 ms) captured the way the
    /// app would see a reconnect: live 0-0.8 s, link drops, live resumes at
    /// 1.4 s, then the pendant offloads the missed 0.8-1.4 s as two flash
    /// pages — one of them delivered twice.
    Future<(RecordingSession, List<Uint8List>)> recordWithReconnect() async {
      final packets = fixturePackets();
      expect(packets.length, greaterThan(90));
      final store = RecordingStore(tmp);
      final session = await store.startSession(id: '2026-12-04');
      // The fixture is only 2 s, so the simulated outage is 0.6 s; real
      // reconnects take longer than the default 1 s live-clock tolerance.
      final ff = FrameFactory(streamEpochMs: 1, maxLiveLagMs: 200);
      // Live arrives in bursts of 5 frames, each when its audio is complete.
      Future<void> live(int from, int to) async {
        for (var k = from; k < to; k += 5) {
          final end = k + 5 < to ? k + 5 : to;
          for (final f in ff.liveBurst(packets.sublist(k, end), receivedAtMs: t0 + end * 20)) {
            await store.append(f);
          }
        }
      }

      await live(0, 40);
      await live(70, packets.length);
      Map<String, dynamic> page(int seq, int from, int to) => {
            'opus_frames': [for (var i = from; i < to; i++) packets[i]],
            'timestamp_ms': t0 + from * 20,
            'session': 3,
            'seq': seq,
            'index': seq,
          };
      for (final pg in [page(1, 40, 55), page(2, 55, 70), page(2, 55, 70)]) {
        for (final fr in FrameFactory.fromFlashPage(pg, receivedAtMs: t0 + 5000)) {
          await store.append(fr);
        }
      }
      await store.close();
      return (session, packets);
    }

    test('live + reconnect backlog export as the original, unbroken stream', () async {
      final (session, packets) = await recordWithReconnect();
      final out = '${tmp.path}/exports/day.ogg';
      final r = await SessionExporter.export(session, outputPath: out);

      expect(fixturePackets(), packets);
      final exported = packetsOf(readOgg(File(out).readAsBytesSync())).skip(2).toList();
      expect(exported, packets, reason: 'every packet, once, in original order');

      final n = packets.length;
      expect(r.storedFrames, n + 15);
      expect(r.duplicatesDropped, 15);
      expect(r.stats.frames, n);
      expect((r.stats.liveFrames, r.stats.backlogFrames), (n - 30, 30));
      expect(r.stats.gapCount, 0);
      expect(r.stats.unaccountedMs, 0);
      expect(r.stats.backlogInsideLive, 0);
      expect(r.stats.audioMs, n * 20);
      expect(r.conversations, 1);
      expect(r.isIntact, isTrue);
      expect(r.outputBytes, File(out).lengthSync());
      expect(File('$out.part').existsSync(), isFalse);
      expect(r.summary(), contains('RESULT: intact'));
    });

    test('export window: only the last N of the session', () async {
      final (session, packets) = await recordWithReconnect();
      final out = '${tmp.path}/last.ogg';
      final r = await SessionExporter.export(session, outputPath: out, last: const Duration(milliseconds: 500));
      final lastTs = t0 + (packets.length - 1) * 20;
      expect(r.fromMs, lastTs - 500);
      expect(r.stats.frames, 26); // the last 500 ms, both ends inclusive
      expect(packetsOf(readOgg(File(out).readAsBytesSync())).skip(2).toList(),
          packets.sublist(packets.length - 26));
    });

    test('an empty session still exports a valid (silent) file', () async {
      final store = RecordingStore(tmp);
      final session = await store.startSession(id: 'empty');
      await store.close();
      final r = await SessionExporter.export(session, outputPath: '${tmp.path}/e.ogg');
      expect(r.stats.frames, 0);
      expect(readOgg(File('${tmp.path}/e.ogg').readAsBytesSync()).length, 3);
      expect(r.summary(), contains('No audio.'));
    });

    final ffmpeg = which('ffmpeg');
    test('ffmpeg decodes the export to the same audio as the original recording', () async {
      final (session, _) = await recordWithReconnect();
      final out = File('${tmp.path}/day.ogg');
      await SessionExporter.export(session, outputPath: out.path);
      final original = File('${tmp.path}/original.ogg')..writeAsBytesSync(fixture());

      final pa = await ffmpegPcm(ffmpeg!, original);
      final pb = await ffmpegPcm(ffmpeg, out);
      // The original skips libopus' 312-sample encoder delay (pre-skip); our
      // export keeps it (the pendant's delay is unknown), and may keep the
      // final frame's padding. Otherwise the audio must be sample-identical.
      const preSkipBytes = 312 * 2;
      expect(pb.length - preSkipBytes - pa.length, inInclusiveRange(0, 960 * 2));
      expect(pb.sublist(preSkipBytes, preSkipBytes + pa.length), pa);
    }, skip: ffmpeg == null ? 'ffmpeg not installed' : false);
  });
}

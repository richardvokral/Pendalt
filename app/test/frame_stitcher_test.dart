import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/audio_frame.dart';
import 'package:pendant_lifelog/recording/frame_stitcher.dart';

AudioFrame frame(
  int ts, {
  FrameSource source = FrameSource.live,
  String? id,
  int? session,
  int? seq,
  List<int>? bytes,
}) =>
    AudioFrame(
      timestampMs: ts,
      bytes: Uint8List.fromList(bytes ?? [ts & 0xff, (ts >> 8) & 0xff]),
      source: source,
      id: id,
      sessionId: session,
      sequence: seq,
    );

List<int> timestamps(List<AudioFrame> f) => [for (final x in f) x.timestampMs];

void main() {
  group('FrameStitcher ordering', () {
    test('orders out-of-order frames by timestamp', () {
      final s = FrameStitcher()
        ..add(frame(300))
        ..add(frame(100))
        ..add(frame(200));
      expect(timestamps(s.timeline), [100, 200, 300]);
    });

    test('out-of-order backlog is placed in time, not appended blindly', () {
      final s = FrameStitcher()
        ..addLive(frame(100))
        ..addLive(frame(500))
        // backlog arrives later but belongs in the middle, out of order:
        ..addBacklog([
          frame(300, source: FrameSource.backlog),
          frame(200, source: FrameSource.backlog),
          frame(400, source: FrameSource.backlog),
        ]);
      expect(timestamps(s.timeline), [100, 200, 300, 400, 500]);
    });

    test('timeline is monotonically non-decreasing', () {
      final s = FrameStitcher();
      for (final ts in [50, 10, 90, 30, 70, 20]) {
        s.add(frame(ts));
      }
      final tl = timestamps(s.timeline);
      for (var i = 1; i < tl.length; i++) {
        expect(tl[i] >= tl[i - 1], isTrue);
      }
    });

    test('equal timestamps keep deterministic insertion order', () {
      final s = FrameStitcher()
        ..add(frame(100, seq: 1, session: 9, bytes: [1]))
        ..add(frame(100, seq: 2, session: 9, bytes: [2]))
        ..add(frame(100, seq: 3, session: 9, bytes: [3]));
      expect([for (final x in s.timeline) x.sequence], [1, 2, 3]);
    });
  });

  group('FrameStitcher de-duplication', () {
    test('drops exact duplicates (same timestamp + bytes)', () {
      final s = FrameStitcher()
        ..add(frame(100, bytes: [1, 2, 3]))
        ..add(frame(100, bytes: [1, 2, 3]));
      expect(s.frameCount, 1);
    });

    test('drops duplicates by producer id even across sources and timestamps', () {
      final s = FrameStitcher()
        ..addLive(frame(100, id: 'X:42'))
        ..addBacklog([frame(105, source: FrameSource.backlog, id: 'X:42')]);
      expect(s.frameCount, 1);
    });

    test('first frame added wins on duplicate (live over later backlog)', () {
      final s = FrameStitcher()
        ..addLive(frame(100, id: 'X:42'))
        ..addBacklog([frame(100, source: FrameSource.backlog, id: 'X:42')]);
      expect(s.timeline.single.source, FrameSource.live);
    });

    test('session+sequence alone is NOT an identity (sequence restarts per page)', () {
      // Regression: backlog frames used to be keyed by (session, in-page index),
      // so every flash page after the first was dropped as a "duplicate".
      final s = FrameStitcher()
        ..addBacklog([frame(1000, source: FrameSource.backlog, session: 5, seq: 0)])
        ..addBacklog([frame(1060, source: FrameSource.backlog, session: 5, seq: 0)]);
      expect(s.frameCount, 2);
    });

    test('distinct ids are kept even when bytes and timestamp are identical', () {
      final s = FrameStitcher()
        ..add(frame(100, id: 'L1:0', bytes: [0xf8, 0xff, 0xfe]))
        ..add(frame(100, id: 'L1:1', bytes: [0xf8, 0xff, 0xfe]));
      expect(s.frameCount, 2);
    });

    test('distinct frames are all kept', () {
      final s = FrameStitcher()
        ..add(frame(100, session: 1, seq: 1))
        ..add(frame(120, session: 1, seq: 2))
        ..add(frame(140, session: 1, seq: 3));
      expect(s.frameCount, 3);
    });
  });

  group('FrameStitcher reconnect scenario (the whole point)', () {
    test('live + backlog after reconnect form ONE continuous timeline', () {
      final s = FrameStitcher();
      // Live before the disconnect: 0..40ms @20ms
      for (final ts in [0, 20, 40]) {
        s.addLive(frame(ts, source: FrameSource.live, session: 1, seq: ts ~/ 20));
      }
      // Live after the reconnect: 300..340ms
      for (final ts in [300, 320, 340]) {
        s.addLive(frame(ts, source: FrameSource.live, session: 1, seq: ts ~/ 20));
      }
      // Backlog the pendant offloads to fill the 60..280ms gap, OUT OF ORDER:
      final gap = [60, 80, 100, 120, 140, 160, 180, 200, 220, 240, 260, 280]..shuffle();
      s.addBacklog([
        for (final ts in gap)
          frame(ts, source: FrameSource.backlog, session: 1, seq: ts ~/ 20),
      ]);

      final tl = s.timeline;
      // One unbroken 0..340 @20ms timeline, no duplicates, fully ordered.
      expect(tl.length, 18);
      expect(timestamps(tl), [
        for (var ts = 0; ts <= 340; ts += 20) ts,
      ]);
    });

    test('overlapping backlog re-delivery does not duplicate live audio', () {
      final s = FrameStitcher();
      for (final ts in [0, 20, 40, 60]) {
        s.addLive(frame(ts, session: 1, seq: ts ~/ 20));
      }
      // Backlog re-delivers 40,60 (overlap) plus new 80,100.
      s.addBacklog([
        for (final ts in [40, 60, 80, 100])
          frame(ts, source: FrameSource.backlog, session: 1, seq: ts ~/ 20),
      ]);
      expect(timestamps(s.timeline), [0, 20, 40, 60, 80, 100]);
    });
  });

  test('static stitch() helper orders and dedupes', () {
    final out = FrameStitcher.stitch([
      frame(30),
      frame(10),
      frame(10),
      frame(20),
    ]);
    expect(timestamps(out), [10, 20, 30]);
  });
}

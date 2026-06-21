import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/audio_frame.dart';
import 'package:pendant_lifelog/recording/conversation_segmenter.dart';
import 'package:pendant_lifelog/recording/frame_stitcher.dart';

AudioFrame frame(int ts, {FrameSource source = FrameSource.live, int? session, int? seq}) =>
    AudioFrame(
      timestampMs: ts,
      bytes: Uint8List.fromList([ts & 0xff]),
      source: source,
      sessionId: session,
      sequence: seq,
    );

void main() {
  group('ConversationSegmenter', () {
    test('empty timeline yields no segments', () {
      expect(const ConversationSegmenter().segment([]), isEmpty);
    });

    test('continuous audio (small gaps) is one segment', () {
      final tl = [for (var ts = 0; ts <= 1000; ts += 20) frame(ts)];
      final segs = const ConversationSegmenter(silenceGap: Duration(seconds: 30)).segment(tl);
      expect(segs.length, 1);
      expect(segs.single.startMs, 0);
      expect(segs.single.endMs, 1000);
      expect(segs.single.frames.length, tl.length);
    });

    test('a real silence gap splits into two conversations', () {
      final seg = const ConversationSegmenter(silenceGap: Duration(seconds: 30));
      final tl = [
        frame(0), frame(20), frame(40),
        // 60s gap of silence:
        frame(60000), frame(60020), frame(60040),
      ];
      final segs = seg.segment(tl);
      expect(segs.length, 2);
      expect(segs[0].startMs, 0);
      expect(segs[0].endMs, 40);
      expect(segs[1].startMs, 60000);
      expect(segs[1].endMs, 60040);
    });

    test('gap exactly equal to threshold does NOT split (strictly greater)', () {
      final tl = [frame(0), frame(30000)]; // gap == 30s
      final segs = const ConversationSegmenter(silenceGap: Duration(seconds: 30)).segment(tl);
      expect(segs.length, 1);
    });

    test('gap one ms over threshold splits', () {
      final tl = [frame(0), frame(30001)];
      final segs = const ConversationSegmenter(silenceGap: Duration(seconds: 30)).segment(tl);
      expect(segs.length, 2);
    });

    test('threshold is configurable', () {
      final tl = [frame(0), frame(5000)]; // 5s gap
      expect(const ConversationSegmenter(silenceGap: Duration(seconds: 30)).segment(tl).length, 1);
      expect(const ConversationSegmenter(silenceGap: Duration(seconds: 2)).segment(tl).length, 2);
    });

    test('minDuration merges a tiny trailing fragment into the previous segment', () {
      final tl = [
        frame(0), frame(20), frame(40),
        frame(60000), // a lone frame far away -> 0ms duration fragment
      ];
      final segs = const ConversationSegmenter(
        silenceGap: Duration(seconds: 30),
        minDuration: Duration(milliseconds: 1),
      ).segment(tl);
      expect(segs.length, 1);
      expect(segs.single.frames.length, 4);
    });
  });

  group('Segmentation over a stitched reconnect timeline', () {
    test('backlog filling a reconnect gap yields ONE conversation, not two', () {
      final s = FrameStitcher();
      // live before disconnect
      for (final ts in [0, 20, 40]) {
        s.addLive(frame(ts, session: 1, seq: ts ~/ 20));
      }
      // live after reconnect (1s later)
      for (final ts in [1000, 1020, 1040]) {
        s.addLive(frame(ts, session: 1, seq: ts ~/ 20));
      }
      // backlog fills 60..980ms so there is no real silence gap
      s.addBacklog([
        for (var ts = 60; ts <= 980; ts += 20)
          frame(ts, source: FrameSource.backlog, session: 1, seq: ts ~/ 20),
      ]);

      final segs =
          const ConversationSegmenter(silenceGap: Duration(seconds: 30)).segment(s.timeline);
      expect(segs.length, 1, reason: 'a reconnect must not fragment the conversation');
      expect(segs.single.startMs, 0);
      expect(segs.single.endMs, 1040);
    });
  });
}

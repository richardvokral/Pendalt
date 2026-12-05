import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/audio_frame.dart';
import 'package:pendant_lifelog/recording/frame_factory.dart';
import 'package:pendant_lifelog/recording/frame_stitcher.dart';
import 'package:pendant_lifelog/recording/recording_store.dart';
import 'package:pendant_lifelog/recording/session_exporter.dart';

const int t0 = 1764800000000; // 2025-12-03, a valid pendant timestamp.

/// A flash page shaped exactly like LimitlessDeviceConnection emits it.
Map<String, dynamic> page({
  int? session = 5,
  int? seq,
  int? index,
  int? ts = t0,
  required List<List<int>> frames,
}) =>
    {
      'opus_frames': frames,
      'timestamp_ms': ts,
      'session': session,
      'seq': seq,
      'index': index,
      'did_start_session': false,
      'did_stop_session': false,
    };

List<int> timestamps(Iterable<AudioFrame> f) => [for (final x in f) x.timestampMs];

void main() {
  group('FrameFactory.fromFlashPage (backlog)', () {
    test('consecutive pages from the same pendant session are ALL kept', () {
      // The bug: frames were keyed (session, in-page index), so page 2 vanished.
      final p1 = page(seq: 1, index: 10, ts: t0, frames: [[0xb8, 1], [0xb8, 2], [0xb8, 3]]);
      final p2 = page(seq: 2, index: 11, ts: t0 + 60, frames: [[0xb8, 4], [0xb8, 5], [0xb8, 6]]);
      final s = FrameStitcher()
        ..addBacklog(FrameFactory.fromFlashPage(p1, receivedAtMs: 0))
        ..addBacklog(FrameFactory.fromFlashPage(p2, receivedAtMs: 0));
      expect(s.frameCount, 6);
      expect(timestamps(s.timeline), [t0, t0 + 20, t0 + 40, t0 + 60, t0 + 80, t0 + 100]);
    });

    test('pages are kept apart even if seq/index are absent', () {
      final p1 = page(ts: t0, frames: [[0xf8, 0xff, 0xfe]]);
      final p2 = page(ts: t0 + 1000, frames: [[0xf8, 0xff, 0xfe]]);
      final s = FrameStitcher()
        ..addBacklog(FrameFactory.fromFlashPage(p1, receivedAtMs: 0))
        ..addBacklog(FrameFactory.fromFlashPage(p2, receivedAtMs: 0));
      expect(s.frameCount, 2);
    });

    test('a re-delivered page is de-duplicated', () {
      final p = page(seq: 1, index: 10, frames: [[0xb8, 1], [0xb8, 2]]);
      final s = FrameStitcher()
        ..addBacklog(FrameFactory.fromFlashPage(p, receivedAtMs: 111))
        ..addBacklog(FrameFactory.fromFlashPage(p, receivedAtMs: 999));
      expect(s.frameCount, 2);
    });

    test('silence frames identical across pages with overlapping times are kept', () {
      // Page timestamps can overlap the previous page's tail; identical silence
      // bytes at the same computed time must still be two frames.
      final silence = [0xf8, 0xff, 0xfe];
      final p1 = page(seq: 1, index: 1, ts: t0, frames: [silence, silence, silence]);
      final p2 = page(seq: 2, index: 2, ts: t0 + 40, frames: [silence, silence]);
      final s = FrameStitcher()
        ..addBacklog(FrameFactory.fromFlashPage(p1, receivedAtMs: 0))
        ..addBacklog(FrameFactory.fromFlashPage(p2, receivedAtMs: 0));
      expect(s.frameCount, 5);
    });

    test('missing/zero page timestamp is placed at arrival time, not 1970', () {
      const arrival = t0 + 5000;
      final f0 = FrameFactory.fromFlashPage(
          page(ts: 0, frames: [[0xb8, 1], [0xb8, 2]]), receivedAtMs: arrival);
      expect(timestamps(f0), [arrival, arrival + 20]);
      final fNull = FrameFactory.fromFlashPage(
          page(ts: null, frames: [[0xb8, 1]]), receivedAtMs: arrival);
      expect(timestamps(fNull), [arrival]);
    });

    test('diagnostic page (no opus frames) yields no frames', () {
      expect(FrameFactory.fromFlashPage(page(frames: []), receivedAtMs: 0), isEmpty);
    });

    test('backlog frames carry source, session and in-page position', () {
      final f = FrameFactory.fromFlashPage(
          page(session: 9, seq: 3, index: 7, frames: [[1], [2]]), receivedAtMs: 0);
      expect(f.map((x) => x.source).toSet(), {FrameSource.backlog});
      expect(f.map((x) => x.sessionId).toSet(), {9});
      expect([for (final x in f) x.sequence], [0, 1]);
    });
  });

  group('FrameFactory.live', () {
    test('identical silence frames arriving in the same millisecond are all kept', () {
      final ff = FrameFactory(streamEpochMs: 1);
      final s = FrameStitcher();
      for (var i = 0; i < 3; i++) {
        s.addLive(ff.live([0xf8, 0xff, 0xfe], receivedAtMs: t0));
      }
      expect(s.frameCount, 3);
      expect(ff.liveCount, 3);
    });

    test('live ids do not collide across app runs / connects', () {
      final a = FrameFactory(streamEpochMs: 1).live([1], receivedAtMs: t0);
      final b = FrameFactory(streamEpochMs: 2).live([1], receivedAtMs: t0);
      expect(a.id, isNot(b.id));
    });
  });

  group('FrameFactory.liveBurst (live clock)', () {
    const pkt = [0xb8, 1, 2]; // CELT WB 20 ms
    List<List<int>> burst(int n) => List.filled(n, pkt);

    /// What the pendant did on 2026-12-05: ~1.5 s of audio (75 frames) per
    /// payload, delivered at once when the payload is complete.
    List<AudioFrame> stream(FrameFactory ff, List<int> arrivals, {int frames = 75}) => [
          for (final t in arrivals) ...ff.liveBurst(burst(frames), receivedAtMs: t),
        ];

    test('bursty delivery becomes one continuous timeline (device pattern)', () {
      final ff = FrameFactory(streamEpochMs: 1);
      final frames = stream(ff, [for (var k = 1; k <= 20; k++) t0 + k * 1500]);
      // The first burst ENDS at its arrival; every frame follows the previous.
      expect(timestamps(frames), [for (var i = 0; i < 1500; i++) t0 + i * 20]);
      final s = ContinuityStats.of(FrameStitcher.stitch(frames));
      expect((s.gapCount, s.unaccountedMs), (0, 0));
    });

    test('BLE jitter below the threshold is absorbed: contiguous and in order', () {
      final ff = FrameFactory(streamEpochMs: 1);
      const jitter = [0, 400, 120, 0, 900, 30, 250, 0, 610, 80];
      final frames = stream(ff, [for (var k = 0; k < jitter.length; k++) t0 + (k + 1) * 1500 + jitter[k]]);
      final ts = timestamps(frames);
      for (var i = 1; i < ts.length; i++) {
        expect(ts[i] - ts[i - 1], 20, reason: 'frame $i');
      }
      final stats = ff.takeLiveStats();
      expect(stats.reanchors, 1); // the first burst only
      expect(stats.maxLagMs, 900);
    });

    test('a real hole (backlog download, reconnect) re-anchors: gap kept, burst ends at arrival', () {
      final ff = FrameFactory(streamEpochMs: 1);
      final before = stream(ff, [t0 + 1500, t0 + 3000]);
      // Live paused for ~31 s, as during "Pull backlog" on the device.
      final after = stream(ff, [t0 + 34500, t0 + 36000]);
      expect(after.first.timestampMs, t0 + 33000);
      expect(after.last.timestampMs + 20, t0 + 36000);
      final s = ContinuityStats.of(FrameStitcher.stitch([...before, ...after]));
      expect(s.gapCount, 1);
      expect(s.totalGapMs, 30000);
      expect(ff.takeLiveStats().maxReanchorMs, 30000);
    });

    test('a lost burst shows up as a gap instead of shifting later audio', () {
      final ff = FrameFactory(streamEpochMs: 1);
      final frames = stream(ff, [t0 + 1500, t0 + 3000, /* t0+4500 lost */ t0 + 6000]);
      expect(frames.last.timestampMs + 20, t0 + 6000);
      final s = ContinuityStats.of(FrameStitcher.stitch(frames));
      expect((s.gapCount, s.totalGapMs), (1, 1500));
    });

    test('a burst that seems early never moves the clock back (no reordering)', () {
      final ff = FrameFactory(streamEpochMs: 1);
      // The second burst arrives 300 ms before its audio could have ended.
      final frames = stream(ff, [t0 + 1500, t0 + 2700, t0 + 4500]);
      final ts = timestamps(frames);
      for (var i = 1; i < ts.length; i++) {
        expect(ts[i] - ts[i - 1], 20, reason: 'frame $i');
      }
      final st = ff.takeLiveStats();
      expect((st.maxLeadMs, st.reanchors), (300, 1));
    });

    test('packet durations come from the Opus TOC (10 ms frames)', () {
      final ff = FrameFactory(streamEpochMs: 1);
      final f = ff.liveBurst(List.filled(4, [0xb0, 9]), receivedAtMs: t0 + 40);
      expect(timestamps(f), [t0, t0 + 10, t0 + 20, t0 + 30]);
    });

    test('delivery statistics describe the bursts and reset when taken', () {
      final ff = FrameFactory(streamEpochMs: 1);
      ff.liveBurst(burst(70), receivedAtMs: t0 + 1400);
      ff.liveBurst(burst(75), receivedAtMs: t0 + 2900);
      final st = ff.takeLiveStats();
      expect((st.bursts, st.frames, st.minBurstFrames, st.maxBurstFrames), (2, 145, 70, 75));
      expect(st.toString(), contains('70-75 per burst'));
      expect(ff.takeLiveStats().bursts, 0);
      expect(ff.liveCount, 145);
    });
  });

  group('RecordingStore round-trip', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('pendalt_store_test'));
    tearDown(() async => tmp.delete(recursive: true));

    test('ids survive disk, so re-stitching a stored session keeps every page', () async {
      final store = RecordingStore(tmp);
      final session = await store.startSession(id: 'test');
      final ff = FrameFactory(streamEpochMs: 42);

      final written = <AudioFrame>[
        ff.live([0xf8, 0xff, 0xfe], receivedAtMs: t0 + 500),
        ff.live([0xf8, 0xff, 0xfe], receivedAtMs: t0 + 500),
        ...FrameFactory.fromFlashPage(
            page(seq: 1, index: 1, ts: t0, frames: [[0xb8, 1], [0xb8, 2]]), receivedAtMs: 0),
        ...FrameFactory.fromFlashPage(
            page(seq: 2, index: 2, ts: t0 + 40, frames: [[0xb8, 3], [0xb8, 4]]), receivedAtMs: 0),
      ];
      for (final f in written) {
        await store.append(f);
      }
      await store.close();

      final loaded = await RecordingStore.loadFrames(session);
      expect(loaded.length, written.length);
      expect([for (final f in loaded) f.id], [for (final f in written) f.id]);
      expect([for (final f in loaded) f.bytes], [for (final f in written) f.bytes]);

      final timeline = FrameStitcher.stitch(loaded);
      expect(timeline.length, 6);
      // Live frames continue the live clock: the first one ends at arrival.
      expect(timestamps(timeline), [t0, t0 + 20, t0 + 40, t0 + 60, t0 + 480, t0 + 500]);
    });
  });
}

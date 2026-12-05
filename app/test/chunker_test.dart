import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/audio_frame.dart';
import 'package:pendant_lifelog/sync/chunker.dart';
import 'package:pendant_lifelog/sync/day_catalog.dart';

import 'support/ogg_test_utils.dart';

/// A 20 ms CELT WB packet (TOC 0xb8), like the pendant's.
AudioFrame f(int ts, {FrameSource src = FrameSource.live, String? id}) => AudioFrame(
      timestampMs: ts,
      bytes: Uint8List.fromList([0xb8, ts & 0xff, (ts >> 8) & 0xff]),
      source: src,
      id: id ?? '${src.name}$ts',
    );

/// Continuous speech from [from] for [ms] (20 ms frames).
List<AudioFrame> speech(int from, int ms, {FrameSource src = FrameSource.live}) =>
    [for (var t = from; t < from + ms; t += 20) f(t, src: src)];

/// A made-up day of talk: bursts of speech with short pauses, now and then a
/// long silence.
List<AudioFrame> randomDay(int start, int hours, {int seed = 7}) {
  final r = Random(seed);
  final out = <AudioFrame>[];
  var t = start + 5 * 60 * 1000;
  final end = start + hours * hourMs;
  while (t < end) {
    final len = 2000 + r.nextInt(40000);
    out.addAll(speech(t, len).where((x) => x.timestampMs < end));
    t += len;
    final roll = r.nextInt(100);
    t += roll < 5 ? 3 * 60 * 1000 + r.nextInt(20 * 60 * 1000) : 100 + r.nextInt(8000);
  }
  return out;
}

/// Cuts [timeline] the way the uploader does: one window per hour of the
/// day, each loaded with only its lookback and lookahead.
List<AudioChunk> cutByHours(List<AudioFrame> timeline, String day, ChunkerConfig config) {
  final start = dayStartMs(day), end = dayEndMs(day);
  final out = <AudioChunk>[];
  for (var h = start ~/ hourMs; h * hourMs < end; h++) {
    final from = max(h * hourMs, start), to = min((h + 1) * hourMs, end);
    final loadFrom = from - config.lookbackMs, loadTo = to + config.lookaheadMs;
    final loaded = [for (final x in timeline) if (x.timestampMs >= loadFrom && x.timestampMs < loadTo) x];
    out.addAll(cutWindow(dropLiveDuplicates(loaded, config: config),
        fromMs: from, toMs: to, hardStart: from == start, hardEnd: to == end, config: config));
  }
  return out;
}

void main() {
  const config = ChunkerConfig();
  const day = '2026-12-05';
  final dayStart = dayStartMs(day), dayEnd = dayEndMs(day);
  // A grid line in the middle of the day.
  final g = (dayStart ~/ config.cellMs + 30) * config.cellMs;

  group('cutWindow', () {
    test('a pause of gapMs or more ends a piece', () {
      final t = [...speech(g + 60000, 30000), ...speech(g + 60000 + 30000 + config.gapMs, 10000)];
      final pieces = cutWindow(t, fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true);
      expect(pieces.map((p) => p.frames.length), [1500, 500]);
      expect(pieces[0].endMs, g + 90000);
      expect(pieces[0].audioMs, 30000);
    });

    test('continuous talk is cut at the largest pause in the minute before a grid line', () {
      // Talk from 5 min before g to 5 min after; a 3 s pause 40 s before g, a 1 s pause 10 s before g.
      final t = [
        ...speech(g - 300000, 300000 - 43000),
        ...speech(g - 40000, 29000),
        ...speech(g - 10000, 310000),
      ];
      final pieces = cutWindow(t, fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true);
      expect(pieces.length, 2);
      expect(pieces[1].startMs, g - 40000);
      expect(pieces[0].endMs, g - 43000);
    });

    test('with no pause at all the cut is at the grid line', () {
      final pieces = cutWindow(speech(g - 120000, 240000), fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true);
      expect(pieces.map((p) => p.startMs), [g - 120000, g]);
    });

    test('cutting hour by hour gives exactly the pieces of cutting the whole day', () {
      final t = randomDay(dayStart, 24);
      final whole = cutWindow(t, fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true);
      final byHour = cutByHours(t, day, config);
      expect(byHour.map((p) => p.key).toList(), whole.map((p) => p.key).toList());
      expect(whole.length, greaterThan(100));
    });

    test('hour by hour equals the whole day also with backlog repeating live audio across hour lines', () {
      final live = randomDay(dayStart, 24, seed: 5);
      // The pendant's copy of a few stretches around hour lines, its clock 700 ms off.
      final backlog = <AudioFrame>[
        for (final h in [3, 9, 15])
          for (final x in live)
            if ((x.timestampMs - (dayStart + h * hourMs)).abs() < 5 * 60 * 1000)
              f(x.timestampMs + 700, src: FrameSource.backlog),
      ];
      final t = [...live, ...backlog]..sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
      final whole = cutWindow(dropLiveDuplicates(t),
          fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true);
      expect(cutByHours(t, day, config).map((p) => p.key).toList(), whole.map((p) => p.key).toList());
      // No moment is sent twice.
      final sent = [for (final p in whole) ...p.frames];
      final bts = [for (final b in backlog) b.timestampMs]..sort();
      bool nearBacklog(int ts) {
        var lo = 0, hi = bts.length;
        while (lo < hi) {
          final mid = (lo + hi) >> 1;
          if (bts[mid] < ts - 2000) {
            lo = mid + 1;
          } else {
            hi = mid;
          }
        }
        return lo < bts.length && bts[lo] <= ts + 2000;
      }

      expect(sent.length, t.length - live.where((x) => nearBacklog(x.timestampMs)).length);
      expect(sent.length, lessThan(t.length));
    });

    test('every frame is in exactly one piece; pieces never overlap; pieces stay small', () {
      final t = randomDay(dayStart, 24, seed: 3);
      final pieces = cutByHours(t, day, config);
      expect(pieces.fold<int>(0, (n, p) => n + p.frames.length), t.length);
      for (var i = 1; i < pieces.length; i++) {
        expect(pieces[i].startMs, greaterThanOrEqualTo(pieces[i - 1].endMs));
      }
      for (final p in pieces) {
        expect(p.endMs - p.startMs, lessThanOrEqualTo(config.cellMs + config.searchMs + 20));
        expect(p.audioMs, lessThanOrEqualTo(p.endMs - p.startMs));
      }
    });

    test('late audio changes only the pieces around it', () {
      final t = randomDay(dayStart, 24, seed: 11);
      final before = cutByHours(t, day, config).map((p) => p.key).toSet();
      // Fill a stretch of 3 minutes at noon with backlog.
      final noon = dayStart + 12 * hourMs + 123456;
      final late = speech(noon, 180000, src: FrameSource.backlog);
      final merged = [...t, ...late]..sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
      final after = cutByHours(merged, day, config);
      final changed = after.where((p) => !before.contains(p.key)).toList();
      expect(changed, isNotEmpty);
      for (final p in changed) {
        expect(p.endMs, greaterThan(noon - config.cellMs - config.searchMs));
        expect(p.startMs, lessThan(noon + 180000 + config.cellMs + config.searchMs));
      }
      expect(after.length - changed.length, greaterThan(100));
    });

    test('overlapping frames: a piece ends where the next starts; audio time counts once', () {
      // Live bursts can overlap a little: two frames 10 ms apart, then a gap cut.
      final t = [f(g - 100000), f(g - 99990), f(g - 99970), ...speech(g - 99970 + config.gapMs, 1000)];
      final pieces = cutWindow(t, fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true);
      expect(pieces[0].audioMs, 50);
      expect(pieces[0].endMs, g - 99950);
      // At a grid line with continuous, overlapping talk (that started well
      // before the minute searched for a pause).
      final o = [for (var x = g - 120000; x < g + 30000; x += 15) f(x)];
      final cut = cutWindow(o, fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true);
      expect(cut.length, 2);
      expect(cut[0].endMs, cut[1].startMs);
      expect(cut[0].audioMs, cut[0].endMs - cut[0].startMs);
    });

    test('the last piece of a day ends at midnight at the latest', () {
      final t = [...speech(dayEnd - 500, 500), f(dayEnd - 10)];
      final pieces = cutWindow(t, fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true);
      expect(pieces.single.endMs, dayEnd);
    });

    test('invalid packets are left out and counted', () {
      final bad = AudioFrame(timestampMs: g, bytes: Uint8List(0), source: FrameSource.live, id: 'bad');
      var invalid = 0;
      final pieces = cutWindow([...speech(g - 1000, 1000), bad, ...speech(g + 20, 1000)],
          fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true, invalid: (n) => invalid = n);
      expect(invalid, 1);
      expect(pieces.fold<int>(0, (n, p) => n + p.frames.length), 100);
    });
  });

  group('dropLiveDuplicates', () {
    test('drops live audio the backlog repeats (allowing clock drift), keeps the rest', () {
      final live = speech(g, 60000);
      final backlog = speech(g + 10000 + 700, 20000, src: FrameSource.backlog);
      final t = [...live, ...backlog]..sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
      final kept = dropLiveDuplicates(t);
      expect(kept.where((x) => x.source == FrameSource.backlog).length, backlog.length);
      final keptLive = kept.where((x) => x.source == FrameSource.live).map((x) => x.timestampMs);
      // Backlog frames start at g+10700..g+30680: live within 2 s of them goes.
      expect(keptLive.where((ts) => ts >= g + 8700 && ts <= g + 32680), isEmpty);
      expect(keptLive, containsAll([g, g + 8680, g + 32700, g + 59980]));
    });

    test('no backlog: nothing changes', () {
      final t = speech(g, 1000);
      expect(identical(dropLiveDuplicates(t), t), isTrue);
    });
  });

  group('AudioChunk', () {
    test('toOgg holds the packets byte for byte and is the same every time', () {
      final piece = cutWindow(speech(g, 5000), fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true).single;
      final a = piece.toOgg(), b = piece.toOgg();
      expect(a, b);
      final packets = packetsOf(readOgg(a));
      expect(packets.length, 2 + piece.frames.length); // OpusHead, OpusTags, audio
      expect(packets[2], piece.frames.first.bytes);
      expect(packets.last, piece.frames.last.bytes);
    });

    test('settled once it ended settleMs ago', () {
      final piece = cutWindow(speech(g, 1000), fromMs: dayStart, toMs: dayEnd, hardStart: true, hardEnd: true).single;
      expect(piece.settled(g + 1000 + config.settleMs - 1, config), isFalse);
      expect(piece.settled(g + 1000 + config.settleMs, config), isTrue);
    });
  });

  test('ChunkKey round-trips and detects overlap', () {
    const k = ChunkKey(10, 20, 3);
    expect(ChunkKey.fromJson(k.toJson()), k);
    expect(k.overlaps(const ChunkKey(19, 30, 1)), isTrue);
    expect(k.overlaps(const ChunkKey(20, 30, 1)), isFalse);
  });
}

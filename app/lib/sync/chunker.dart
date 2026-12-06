import 'dart:typed_data';

import '../recording/audio_frame.dart';
import '../recording/ogg_opus_writer.dart';
import '../recording/opus_packet.dart';

/// How a day's timeline is cut into pieces for upload. The server orders the
/// pieces by their times, so these only trade upload size and transcription
/// context against how soon audio goes up.
///
/// Cuts are **local**: every cut depends only on the audio within a couple of
/// minutes of it. A stretch of time is cut the same way whichever part of the
/// day is loaded, so the phone can work through a long day an hour at a time,
/// and backlog that arrives months later changes only the pieces around it
/// (the server replaces those; the rest stay).
class ChunkerConfig {
  /// A silence at least this long always ends a piece (the pendant stores
  /// speech only, so gaps in the timeline are the pauses).
  final int gapMs;

  /// Pieces never cross the grid lines every [cellMs] of wall time (epoch
  /// based; must divide an hour). Near each line the piece is cut at the
  /// largest pause within the [searchMs] before it, so a piece holds at most
  /// about cellMs + searchMs of audio.
  final int cellMs;
  final int searchMs;

  /// A piece is uploaded once it ended this long ago: live audio can't change
  /// it any more (backlog that changes it later replaces it).
  final int settleMs;

  /// Live audio within this of backlog audio is the same sound twice: the
  /// pendant stores everything it streams, and the backlog copy (pendant
  /// clock, complete) is kept. Allows for the two clocks drifting a little.
  final int overlapMs;

  const ChunkerConfig({
    this.gapMs = 2 * 60 * 1000,
    this.cellMs = 10 * 60 * 1000,
    this.searchMs = 60 * 1000,
    this.settleMs = 3 * 60 * 1000,
    this.overlapMs = 2000,
  }) : assert(3600000 % cellMs == 0, 'cellMs must divide an hour');

  /// The same cutting with another settle time ("Sync now" sends audio that
  /// is seconds old; a piece that grows afterwards replaces it on the server).
  ChunkerConfig withSettle(int ms) =>
      ChunkerConfig(gapMs: gapMs, cellMs: cellMs, searchMs: searchMs, settleMs: ms, overlapMs: overlapMs);

  /// How much audio before a window must be loaded for its first cut to come
  /// out the same as when the window before it was cut.
  int get lookbackMs => searchMs + gapMs + overlapMs + 1000;

  /// … and after it (for the live/backlog overlap check).
  int get lookaheadMs => overlapMs + 1000;
}

/// One piece of a day's timeline, uploaded as one Ogg Opus file.
class AudioChunk {
  final List<AudioFrame> frames;

  /// First frame's start and last frame's end, epoch ms.
  final int startMs;
  final int endMs;

  /// Time covered by audio (pauses inside the piece don't count, overlapping
  /// frames count once), so never more than [endMs] − [startMs].
  final int audioMs;

  AudioChunk._(this.frames, this.startMs, this.endMs, this.audioMs);

  /// The identity the upload ledger and the server use.
  ChunkKey get key => ChunkKey(startMs, endMs, frames.length);

  bool settled(int nowMs, ChunkerConfig config) => endMs <= nowMs - config.settleMs;

  /// Byte-for-byte Opus packets in a standard Ogg file (deterministic: the
  /// same frames always give the same bytes, so a retried upload is
  /// recognised by the server).
  Uint8List toOgg() {
    final out = BytesBuilder(copy: false);
    final writer = OggOpusWriter(
      onPage: out.add,
      tags: {'PENDALT_START_MS': '$startMs', 'PENDALT_END_MS': '$endMs'},
    );
    for (final f in frames) {
      writer.addPacket(f.bytes, opusPacketSamples(f.bytes)!);
    }
    writer.close();
    return out.takeBytes();
  }
}

/// (start, end, frame count): equal keys mean the same piece of audio.
class ChunkKey {
  final int startMs;
  final int endMs;
  final int frames;
  const ChunkKey(this.startMs, this.endMs, this.frames);

  bool overlaps(ChunkKey o) => startMs < o.endMs && endMs > o.startMs;

  List<int> toJson() => [startMs, endMs, frames];
  static ChunkKey fromJson(List<dynamic> j) => ChunkKey(j[0] as int, j[1] as int, j[2] as int);

  @override
  bool operator ==(Object other) =>
      other is ChunkKey && other.startMs == startMs && other.endMs == endMs && other.frames == frames;
  @override
  int get hashCode => Object.hash(startMs, endMs, frames);
  @override
  String toString() => 'ChunkKey($startMs–$endMs, $frames frames)';
}

/// Drops live frames within [ChunkerConfig.overlapMs] of a backlog frame:
/// the pendant also stores what it streams live, so once its backlog for a
/// stretch is on the phone, the live copy of that stretch is a duplicate.
/// [timeline] must be ordered by time; the result keeps that order.
List<AudioFrame> dropLiveDuplicates(List<AudioFrame> timeline, {ChunkerConfig config = const ChunkerConfig()}) {
  final backlog = [for (final f in timeline) if (f.source == FrameSource.backlog) f.timestampMs];
  if (backlog.isEmpty) return timeline;
  final out = <AudioFrame>[];
  var j = 0;
  for (final f in timeline) {
    if (f.source == FrameSource.backlog) {
      out.add(f);
      continue;
    }
    while (j < backlog.length && backlog[j] < f.timestampMs - config.overlapMs) {
      j++;
    }
    final near = j < backlog.length && backlog[j] <= f.timestampMs + config.overlapMs;
    if (!near) out.add(f);
  }
  return out;
}

/// Cuts the pieces of the window [fromMs, toMs) out of [timeline] (ordered by
/// time, live duplicates already dropped, holding at least
/// [ChunkerConfig.lookbackMs] before the window and nothing needed after it).
///
/// A window edge is either a grid line (cut there the same way the
/// neighbouring window cuts it) or, with [hardStart]/[hardEnd], a day edge:
/// all frames before/after it belong to another day and are not in
/// [timeline]. Each piece belongs to exactly one window, so windows can be
/// cut separately and in any order. Frames that are not valid Opus packets
/// are left out (the exporter does the same) and counted in [invalid].
List<AudioChunk> cutWindow(
  List<AudioFrame> timeline, {
  required int fromMs,
  required int toMs,
  bool hardStart = false,
  bool hardEnd = false,
  ChunkerConfig config = const ChunkerConfig(),
  void Function(int count)? invalid,
}) {
  final frames = <AudioFrame>[];
  final durations = <int>[];
  var bad = 0;
  // Start of the first valid frame at or after toMs: where the next window's
  // first piece starts, if it is already known.
  int? nextStart = hardEnd ? toMs : null;
  for (final f in timeline) {
    final samples = opusPacketSamples(f.bytes);
    if (f.timestampMs >= toMs) {
      if (samples == null) continue;
      nextStart ??= f.timestampMs;
      break;
    }
    if (samples == null) {
      bad++;
      continue;
    }
    frames.add(f);
    durations.add(opusSamplesToMs(samples));
  }
  if (bad > 0) invalid?.call(bad);

  int end(int i) => frames[i].timestampMs + durations[i];
  int firstAtOrAfter(int ms) {
    var lo = 0, hi = frames.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (frames[mid].timestampMs < ms) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  // Pause before frame i, capped at gapMs (anything that long is a cut anyway,
  // and the cap keeps the choice independent of audio outside the lookback).
  int pauseBefore(int i) {
    if (i == 0) return config.gapMs;
    final p = frames[i].timestampMs - end(i - 1);
    return p > config.gapMs ? config.gapMs : p;
  }

  // The cut for grid line g: before the frame after the largest pause in
  // [g - searchMs, g), or at g itself (a pause up to g counts); the latest wins a tie.
  int gridCut(int g) {
    final atG = firstAtOrAfter(g);
    var best = atG;
    var bestPause = config.gapMs;
    if (atG > 0) {
      final p = g - end(atG - 1);
      if (p < bestPause) bestPause = p;
    }
    for (var i = atG - 1; i >= 0 && frames[i].timestampMs >= g - config.searchMs; i--) {
      final p = pauseBefore(i);
      if (p > bestPause) {
        bestPause = p;
        best = i;
      }
    }
    return best;
  }

  final first = hardStart ? firstAtOrAfter(fromMs) : gridCut(fromMs);
  final last = hardEnd ? frames.length : gridCut(toMs);
  final cuts = <int>{first, last};
  for (var g = (fromMs ~/ config.cellMs + 1) * config.cellMs; g < toMs; g += config.cellMs) {
    final c = gridCut(g);
    if (c > first && c < last) cuts.add(c);
  }
  for (var i = first + 1; i < last; i++) {
    if (frames[i].timestampMs - end(i - 1) >= config.gapMs) cuts.add(i);
  }
  final sorted = cuts.toList()..sort();

  // Frames can overlap a little (live bursts), so a piece's end is capped at
  // the next piece's start: the server replaces chunks whose times overlap a
  // new one, and neighbours must never do that to each other.
  final chunks = <AudioChunk>[];
  for (var k = 0; k + 1 < sorted.length; k++) {
    final a = sorted[k], b = sorted[k + 1];
    if (a >= b) continue;
    final startMs = frames[a].timestampMs;
    final cap = b < frames.length ? frames[b].timestampMs : nextStart;
    var endMs = startMs;
    var covered = 0;
    var coveredTo = startMs;
    for (var i = a; i < b; i++) {
      var e = end(i);
      if (cap != null && e > cap) e = cap;
      if (e > endMs) endMs = e;
      final s = frames[i].timestampMs > coveredTo ? frames[i].timestampMs : coveredTo;
      if (e > s) {
        covered += e - s;
        coveredTo = e;
      }
    }
    // A piece is at least 1 ms long (frames that all start at its next
    // neighbour's start would otherwise make it empty).
    if (endMs <= startMs) endMs = startMs + 1;
    chunks.add(AudioChunk._(List.unmodifiable(frames.sublist(a, b)), startMs, endMs, covered < 1 ? 1 : covered));
  }
  return chunks;
}

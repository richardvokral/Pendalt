import 'dart:typed_data';

import '../recording/audio_frame.dart';
import '../recording/frame_stitcher.dart';
import '../recording/recording_store.dart';
import 'chunker.dart';
import 'day_catalog.dart';

/// One hour of one local day: the unit the uploader cuts and sends.
class SyncWindow {
  final String day;

  /// Epoch hour (ms ~/ [hourMs]).
  final int hour;
  final int fromMs;
  final int toMs;

  /// The window starts/ends at the day's edge rather than at an hour line.
  final bool hardStart;
  final bool hardEnd;

  const SyncWindow(this.day, this.hour, this.fromMs, this.toMs, this.hardStart, this.hardEnd);

  String get key => bucketKey(day, hour);

  /// A window's pieces depend on audio up to a couple of minutes before it
  /// and seconds after it, so on its neighbours' audio too.
  String versions(DayCatalog catalog) =>
      '${catalog.version(day, hour - 1)},${catalog.version(day, hour)},${catalog.version(day, hour + 1)}';

  @override
  String toString() => 'window $day ${DateTime.fromMillisecondsSinceEpoch(fromMs).toIso8601String()}';
}

/// The windows of [day], newest first: every hour with audio, and the hour
/// after one (its first piece may start in the hour before).
List<SyncWindow> windowsOf(DayAudio day) {
  final start = dayStartMs(day.day);
  final end = dayEndMs(day.day);
  final hours = <int>{for (final h in day.hours) ...[h, h + 1]};
  final out = <SyncWindow>[];
  for (final h in hours) {
    final from = h * hourMs < start ? start : h * hourMs;
    final to = (h + 1) * hourMs > end ? end : (h + 1) * hourMs;
    if (from >= to) continue;
    out.add(SyncWindow(day.day, h, from, to, from == start, to == end));
  }
  out.sort((a, b) => b.fromMs.compareTo(a.fromMs));
  return out;
}

/// Everything the background isolate needs to cut one window (plain data).
class WindowJob {
  final SyncWindow window;
  final int dayStart;
  final int dayEnd;
  final List<IndexSlice> slices;
  final List<ChunkKey> done;
  final int nowMs;
  final ChunkerConfig config;

  WindowJob(this.window, this.dayStart, this.dayEnd, this.slices, this.done, this.nowMs, this.config);

  int get loadFrom {
    final f = window.fromMs - config.lookbackMs;
    return f < dayStart ? dayStart : f;
  }

  int get loadTo {
    final t = window.toMs + config.lookaheadMs;
    return t > dayEnd ? dayEnd : t;
  }
}

class PreparedChunk {
  final ChunkKey key;
  final int audioMs;
  final Uint8List ogg;
  PreparedChunk(this.key, this.audioMs, this.ogg);
}

class PreparedWindow {
  /// Settled pieces the server doesn't have yet, oldest first.
  final List<PreparedChunk> toUpload;
  final int pieces;

  /// Pieces that may still grow (live audio within [ChunkerConfig.settleMs]).
  final int unsettled;
  final int invalidPackets;
  final int skippedIndexLines;
  PreparedWindow(this.toUpload, this.pieces, this.unsettled, this.invalidPackets, this.skippedIndexLines);
}

/// Reads, stitches and cuts one window; encodes the pieces to upload. Runs
/// in a background isolate (`Isolate.run`), reading only the window's part
/// of each storage folder.
Future<PreparedWindow> prepareWindow(WindowJob job) async {
  final frames = <AudioFrame>[];
  var skipped = 0;
  for (final s in job.slices) {
    final c = await RecordingStore.readSession(
      RecordingSession.forDir(s.sessionDir),
      fromMs: job.loadFrom,
      toMs: job.loadTo - 1,
      indexStart: s.start,
      indexEnd: s.end,
    );
    frames.addAll(c.frames);
    skipped += c.skippedIndexLines;
  }
  final timeline = dropLiveDuplicates(FrameStitcher.stitch(frames), config: job.config);
  var invalid = 0;
  final pieces = cutWindow(
    timeline,
    fromMs: job.window.fromMs,
    toMs: job.window.toMs,
    hardStart: job.window.hardStart,
    hardEnd: job.window.hardEnd,
    config: job.config,
    invalid: (n) => invalid = n,
  );
  final done = job.done.toSet();
  final toUpload = <PreparedChunk>[];
  var unsettled = 0;
  for (final piece in pieces) {
    if (!piece.settled(job.nowMs, job.config)) {
      unsettled++;
      continue;
    }
    if (done.contains(piece.key)) continue;
    toUpload.add(PreparedChunk(piece.key, piece.audioMs, piece.toOgg()));
  }
  return PreparedWindow(toUpload, pieces.length, unsettled, invalid, skipped);
}

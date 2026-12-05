import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../ble/ble_logging.dart';
import 'audio_frame.dart';
import 'serial_queue.dart';

/// Files that make up one capture session.
class RecordingSession {
  final String id;
  final String dir;
  final String audioPath;
  final String indexPath;

  RecordingSession({required this.id, required this.dir, required this.audioPath, required this.indexPath});

  /// The session stored in [dir] (`.../sessions/<id>`).
  factory RecordingSession.forDir(String dir) => RecordingSession(
        id: p.basename(dir),
        dir: dir,
        audioPath: p.join(dir, 'audio.bin'),
        indexPath: p.join(dir, 'index.jsonl'),
      );
}

/// A stored session read back from disk.
class SessionContents {
  final List<AudioFrame> frames;

  /// Index lines that could not be used (unparseable, e.g. cut off by a crash,
  /// or pointing past the end of `audio.bin`). Logged; never silently dropped.
  final int skippedIndexLines;

  /// Bytes at the end of `audio.bin` with no index line (a crash between the
  /// audio write and the index write). Kept on disk; reported here.
  final int unindexedBytes;

  SessionContents({required this.frames, required this.skippedIndexLines, required this.unindexedBytes});
}

/// Append-only, lossless capture store (CLAUDE.md "audio is sacred").
///
/// Frames are written EXACTLY as received, in arrival order, to `audio.bin`.
/// A parallel `index.jsonl` records, per frame: byte offset, length, capture
/// timestamp, source (live|backlog), the frame's dedupe identity and any
/// device metadata. Physical order = arrival order; the *logical* timeline is
/// reconstructed by [FrameStitcher] over the index, so live + backlog merge by
/// timestamp without ever rewriting (or fragmenting) the file.
///
/// Durability:
///  * One session per local day by default, so reconnects, app restarts and
///    repeated Connect taps keep appending to the same recording.
///  * Each frame goes to the OS immediately (unbuffered `RandomAccessFile`),
///    audio before its index line, so an app crash never loses written frames
///    and never leaves an index line pointing at missing audio. `fsync` runs
///    every [syncInterval] and on close.
///  * A failed write is reported to that frame's caller and does NOT block
///    later frames.
class RecordingStore {
  final Directory baseDir;
  final Duration syncInterval;

  RecordingSession? _session;
  RandomAccessFile? _audio;
  RandomAccessFile? _index;
  Timer? _syncTimer;
  int _byteOffset = 0;
  int _frameCount = 0;

  // Serializes all file operations — frames arrive from two streams (live +
  // backlog) and a RandomAccessFile allows one pending operation at a time.
  final SerialQueue _queue = SerialQueue();

  RecordingStore(this.baseDir, {this.syncInterval = const Duration(seconds: 10)});

  RecordingSession? get session => _session;

  /// Current size of `audio.bin`, including earlier runs of the same session.
  int get bytesWritten => _byteOffset;

  /// Frames written by this store instance (this run).
  int get frameCount => _frameCount;

  /// Default session id: the local calendar day, e.g. `2026-12-04`.
  static String dayId(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

  /// Open (or resume) a session. Defaults to today's session.
  ///
  /// Like every file operation here it runs in the store's serial queue, and
  /// the session counts as open as soon as this is called: frames appended
  /// right after it go to this session, in order.
  Future<RecordingSession> startSession({String? id}) async {
    if (_session != null) throw StateError('A session is already open: ${_session!.id}');
    final session = _sessionFor(id ?? dayId(DateTime.now()));
    _session = session;
    _syncTimer = Timer.periodic(syncInterval, (_) => _syncQuietly());
    try {
      await _queue.run(() => _openFiles(session));
    } catch (_) {
      if (identical(_session, session)) {
        _session = null;
        _syncTimer?.cancel();
        _syncTimer = null;
      }
      rethrow;
    }
    return session;
  }

  /// Switch to session [id] (the next day, at midnight) without losing or
  /// misplacing a frame: frames appended before this call are written to the
  /// old session, frames appended after it to the new one. The old session's
  /// files are fsynced and closed first.
  Future<RecordingSession> rollTo(String id) async {
    final old = _session;
    if (old == null) throw StateError('RecordingStore.rollTo($id): no open session');
    if (old.id == id) return old;
    final next = _sessionFor(id);
    _session = next;
    await _queue.run(() async {
      try {
        await _closeFiles();
      } catch (e, st) {
        // The old day's last frames were already handed to the OS; only the
        // final fsync/close failed. Log it and keep recording into the new day.
        Logger.error('RecordingStore: closing session ${old.id} at rollover failed: $e\n$st');
      }
      try {
        await _openFiles(next);
      } catch (e) {
        // Keep recording somewhere: back to the old day's files (append mode,
        // nothing is overwritten). The caller retries the rollover later.
        if (!identical(_session, next)) rethrow; // closed meanwhile
        Logger.error('RecordingStore: cannot open $id at rollover ($e); continuing in ${old.id}');
        _session = old;
        await _openFiles(old);
        rethrow;
      }
    });
    Logger.info('RecordingStore: rolled over from ${old.id} to $id');
    return next;
  }

  RecordingSession _sessionFor(String id) => RecordingSession.forDir(p.join(baseDir.path, 'sessions', id));

  /// Opens [session]'s files. Runs inside the queue.
  Future<void> _openFiles(RecordingSession session) async {
    final sid = session.id;
    await Directory(session.dir).create(recursive: true);
    final indexFile = File(session.indexPath);

    // A crash can cut the last index line short; make sure the next line starts
    // on its own so only that one line is unusable.
    final needsNewline = await _endsWithoutNewline(indexFile);

    RandomAccessFile? audio;
    RandomAccessFile? index;
    try {
      audio = await File(session.audioPath).open(mode: FileMode.append);
      index = await indexFile.open(mode: FileMode.append);
      _byteOffset = await audio.length();
      if (needsNewline) {
        Logger.warning('RecordingStore: index of $sid ended mid-line (earlier crash); starting a new line');
        await index.writeString('\n');
      }
    } catch (e) {
      Logger.error('RecordingStore: cannot open session $sid: $e');
      await audio?.close();
      await index?.close();
      rethrow;
    }
    _audio = audio;
    _index = index;
    _frameCount = 0;
    Logger.info('RecordingStore: session $sid open, audio.bin at $_byteOffset bytes'
        '${_byteOffset > 0 ? ' (resumed)' : ''}');
  }

  /// Fsyncs and closes the open files, if any. Runs inside the queue.
  Future<void> _closeFiles() async {
    final audio = _audio;
    final index = _index;
    _audio = null;
    _index = null;
    try {
      await audio?.flush();
      await index?.flush();
    } finally {
      await audio?.close();
      await index?.close();
    }
  }

  static Future<bool> _endsWithoutNewline(File f) async {
    if (!await f.exists()) return false;
    final len = await f.length();
    if (len == 0) return false;
    final raf = await f.open();
    try {
      await raf.setPosition(len - 1);
      return await raf.readByte() != 0x0A;
    } finally {
      await raf.close();
    }
  }

  /// Append one frame losslessly. The returned future fails if THIS frame could
  /// not be written; later frames are still written.
  Future<void> append(AudioFrame frame) {
    if (_session == null) {
      return Future.error(StateError('RecordingStore.append: no open session (dropped $frame)'));
    }
    // The files are looked up when the write runs, not now: a rollover or
    // close queued earlier must take effect first (queue order = call order).
    return _queue.run(() {
      final audio = _audio;
      final index = _index;
      if (audio == null || index == null) {
        throw StateError('RecordingStore.append: session files are not open (dropped $frame)');
      }
      return _write(audio, index, frame);
    });
  }

  Future<void> _write(RandomAccessFile audio, RandomAccessFile index, AudioFrame frame) async {
    final offset = _byteOffset;
    try {
      await audio.writeFrom(frame.bytes);
    } catch (e) {
      // A partial write may have moved the end of the file: resync so every
      // later index line still points at the right bytes.
      try {
        _byteOffset = await audio.length();
      } catch (e2) {
        Logger.error('RecordingStore: cannot read audio.bin length after a failed write: $e2');
      }
      rethrow;
    }
    _byteOffset = offset + frame.bytes.length;
    await index.writeString('${jsonEncode({
          'o': offset,
          'l': frame.bytes.length,
          'ts': frame.timestampMs,
          'src': frame.source.name,
          if (frame.id != null) 'id': frame.id,
          if (frame.sessionId != null) 'sid': frame.sessionId,
          if (frame.sequence != null) 'seq': frame.sequence,
        })}\n');
    _frameCount++;
  }

  /// Force written data to storage (fsync).
  Future<void> flush() => _queue.run(() async {
        await _audio?.flush();
        await _index?.flush();
      });

  void _syncQuietly() {
    flush().catchError((Object e, StackTrace st) {
      Logger.error('RecordingStore: periodic fsync failed: $e\n$st');
    });
  }

  /// Close the session. Frames appended before this call are still written;
  /// appends after it fail.
  Future<void> close() async {
    _syncTimer?.cancel();
    _syncTimer = null;
    if (_session == null) return;
    _session = null;
    await _queue.run(_closeFiles);
  }

  /// Every stored session under [baseDir] (one folder per phone day), by id.
  static Future<List<RecordingSession>> listSessions(Directory baseDir) async {
    final root = Directory(p.join(baseDir.path, 'sessions'));
    if (!await root.exists()) return [];
    final sessions = <RecordingSession>[];
    await for (final e in root.list()) {
      if (e is Directory) sessions.add(RecordingSession.forDir(e.path));
    }
    sessions.sort((a, b) => a.id.compareTo(b.id));
    return sessions;
  }

  /// The capture time of one `index.jsonl` line, without a full JSON parse;
  /// null for a damaged line.
  static int? indexLineTimestamp(String line) => _IndexEntry.quickTimestamp(line);

  /// The most recently written session under [baseDir], or null.
  static Future<RecordingSession?> latestSession(Directory baseDir) async {
    final root = Directory(p.join(baseDir.path, 'sessions'));
    if (!await root.exists()) return null;
    RecordingSession? best;
    DateTime? bestTime;
    await for (final e in root.list()) {
      if (e is! Directory) continue;
      final s = RecordingSession.forDir(e.path);
      final audio = File(s.audioPath);
      if (!await audio.exists()) continue;
      final t = await audio.lastModified();
      if (bestTime == null || t.isAfter(bestTime)) {
        best = s;
        bestTime = t;
      }
    }
    return best;
  }

  /// Read a session back (bytes + metadata), in arrival (index) order.
  ///
  /// [fromMs]/[toMs] (inclusive, capture time) limit which frames are loaded,
  /// so exporting part of a long day never holds the whole day in memory;
  /// frame bytes are read from `audio.bin` in coalesced ranges.
  ///
  /// [indexStart]/[indexEnd] (byte positions in `index.jsonl`, on line
  /// boundaries) read only part of the index; the sync catalog knows where a
  /// stretch of time sits. Line numbers in warnings then count from there, and
  /// [SessionContents.unindexedBytes] is not computed (0).
  ///
  /// Tolerates a crash-damaged tail: unusable lines are counted in
  /// [SessionContents.skippedIndexLines] and logged. Safe to call while the
  /// session is being recorded (audio is always written before its index line).
  static Future<SessionContents> readSession(RecordingSession session,
      {int? fromMs, int? toMs, int? indexStart, int? indexEnd}) async {
    final indexFile = File(session.indexPath);
    final audioFile = File(session.audioPath);
    if (!await indexFile.exists() || !await audioFile.exists()) {
      return SessionContents(frames: const [], skippedIndexLines: 0, unindexedBytes: 0);
    }
    final partial = indexStart != null || indexEnd != null;
    final audioLengthBefore = await audioFile.length();

    final entries = <_IndexEntry>[];
    final lineNumbers = <int>[];
    var skipped = 0;
    var lineNo = 0;
    final lines = indexFile.openRead(indexStart, indexEnd).transform(utf8.decoder).transform(const LineSplitter());
    await for (final line in lines) {
      lineNo++;
      if (line.trim().isEmpty) continue;
      if (partial) {
        // Cheap pre-filter: most lines of a stretch are outside a short range.
        // (A whole-index read parses every line, to find unindexed audio.)
        final quick = _IndexEntry.quickTimestamp(line);
        if (quick != null && ((fromMs != null && quick < fromMs) || (toMs != null && quick > toMs))) continue;
      }
      try {
        entries.add(_IndexEntry.parse(line));
        lineNumbers.add(lineNo);
      } catch (e) {
        skipped++;
        Logger.warning('RecordingStore: ${session.id} index line $lineNo unusable ($e)');
      }
    }

    // Every index line read so far refers to audio written before it.
    final audioLength = await audioFile.length();
    var indexedEnd = 0;
    final wanted = <_IndexEntry>[];
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (e.offset < 0 || e.length <= 0 || e.offset + e.length > audioLength) {
        skipped++;
        Logger.warning('RecordingStore: ${session.id} index line ${lineNumbers[i]} unusable '
            '(frame [${e.offset}, ${e.offset + e.length}) outside audio.bin, $audioLength bytes)');
        continue;
      }
      if (e.offset + e.length > indexedEnd) indexedEnd = e.offset + e.length;
      if (fromMs != null && e.timestampMs < fromMs) continue;
      if (toMs != null && e.timestampMs > toMs) continue;
      wanted.add(e);
    }

    final bytes = await _readFrameBytes(audioFile, wanted);
    return SessionContents(
      frames: [for (var i = 0; i < wanted.length; i++) wanted[i].toFrame(bytes[i])],
      skippedIndexLines: skipped,
      unindexedBytes: !partial && audioLengthBefore > indexedEnd ? audioLengthBefore - indexedEnd : 0,
    );
  }

  /// Bytes of each entry (same order), reading nearby frames in one go.
  static Future<List<Uint8List>> _readFrameBytes(File audioFile, List<_IndexEntry> entries) async {
    final result = List<Uint8List>.filled(entries.length, Uint8List(0));
    if (entries.isEmpty) return result;
    final byOffset = List<int>.generate(entries.length, (i) => i)
      ..sort((a, b) => entries[a].offset.compareTo(entries[b].offset));
    const maxHole = 64 * 1024;
    final raf = await audioFile.open();
    try {
      var i = 0;
      while (i < byOffset.length) {
        final runStart = entries[byOffset[i]].offset;
        var runEnd = runStart + entries[byOffset[i]].length;
        var j = i + 1;
        while (j < byOffset.length && entries[byOffset[j]].offset <= runEnd + maxHole) {
          final end = entries[byOffset[j]].offset + entries[byOffset[j]].length;
          if (end > runEnd) runEnd = end;
          j++;
        }
        await raf.setPosition(runStart);
        final run = await raf.read(runEnd - runStart);
        if (run.length != runEnd - runStart) {
          throw FileSystemException(
              'Short read: wanted ${runEnd - runStart} bytes at $runStart, got ${run.length}', audioFile.path);
        }
        for (var k = i; k < j; k++) {
          final e = entries[byOffset[k]];
          result[byOffset[k]] = Uint8List.sublistView(run, e.offset - runStart, e.offset - runStart + e.length);
        }
        i = j;
      }
    } finally {
      await raf.close();
    }
    return result;
  }

  /// Latest capture timestamp in the session's index (null if none). A quick
  /// scan that does not load audio.
  static Future<int?> lastTimestamp(RecordingSession session) async {
    final indexFile = File(session.indexPath);
    if (!await indexFile.exists()) return null;
    int? last;
    final lines = indexFile.openRead().transform(utf8.decoder).transform(const LineSplitter());
    await for (final line in lines) {
      final ts = _IndexEntry.quickTimestamp(line);
      if (ts != null && (last == null || ts > last)) last = ts;
    }
    return last;
  }

  /// Frames of a stored session (see [readSession]).
  static Future<List<AudioFrame>> loadFrames(RecordingSession session) async =>
      (await readSession(session)).frames;
}

/// One parsed `index.jsonl` line.
class _IndexEntry {
  final int offset;
  final int length;
  final int timestampMs;
  final FrameSource source;
  final String? id;
  final int? sessionId;
  final int? sequence;

  _IndexEntry(this.offset, this.length, this.timestampMs, this.source, this.id, this.sessionId, this.sequence);

  factory _IndexEntry.parse(String line) {
    final m = jsonDecode(line) as Map<String, dynamic>;
    return _IndexEntry(
      m['o'] as int,
      m['l'] as int,
      m['ts'] as int,
      (m['src'] as String) == 'backlog' ? FrameSource.backlog : FrameSource.live,
      m['id'] as String?,
      m['sid'] as int?,
      m['seq'] as int?,
    );
  }

  /// The `ts` field without a full JSON parse (index lines are written by us).
  static int? quickTimestamp(String line) {
    final i = line.indexOf('"ts":');
    if (i < 0) return null;
    var j = i + 5;
    var v = 0;
    var digits = 0;
    while (j < line.length) {
      final c = line.codeUnitAt(j);
      if (c < 0x30 || c > 0x39) break;
      v = v * 10 + (c - 0x30);
      digits++;
      j++;
    }
    return digits == 0 ? null : v;
  }

  AudioFrame toFrame(Uint8List bytes) => AudioFrame(
        timestampMs: timestampMs,
        bytes: bytes,
        source: source,
        id: id,
        sessionId: sessionId,
        sequence: sequence,
      );
}

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'audio_frame.dart';

/// Files that make up one capture session.
class RecordingSession {
  final String id;
  final String dir;
  final String audioPath;
  final String indexPath;

  RecordingSession({required this.id, required this.dir, required this.audioPath, required this.indexPath});
}

/// Append-only, lossless capture store (CLAUDE.md "audio is sacred").
///
/// Frames are written EXACTLY as received, in arrival order, to `audio.bin`.
/// A parallel `index.jsonl` records, per frame: byte offset, length, capture
/// timestamp, source (live|backlog), the frame's dedupe identity and any
/// device metadata. Physical order = arrival order; the *logical* timeline is
/// reconstructed by [FrameStitcher] over the index, so live + backlog merge by
/// timestamp without ever rewriting (or fragmenting) the file.
class RecordingStore {
  final Directory baseDir;

  RecordingSession? _session;
  IOSink? _audioSink;
  IOSink? _indexSink;
  int _byteOffset = 0;
  int _frameCount = 0;

  // Serializes writes — frames arrive from multiple streams (live + backlog).
  Future<void> _writeLock = Future<void>.value();

  RecordingStore(this.baseDir);

  RecordingSession? get session => _session;
  int get bytesWritten => _byteOffset;
  int get frameCount => _frameCount;

  Future<RecordingSession> startSession({String? id}) async {
    final sid = id ?? DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final dir = Directory(p.join(baseDir.path, 'sessions', sid));
    await dir.create(recursive: true);

    final audioFile = File(p.join(dir.path, 'audio.bin'));
    final indexFile = File(p.join(dir.path, 'index.jsonl'));

    // Resume-safe: continue appending if the session already has data.
    _byteOffset = await audioFile.exists() ? await audioFile.length() : 0;
    _frameCount = 0;

    _audioSink = audioFile.openWrite(mode: FileMode.writeOnlyAppend);
    _indexSink = indexFile.openWrite(mode: FileMode.writeOnlyAppend);

    _session = RecordingSession(
      id: sid,
      dir: dir.path,
      audioPath: audioFile.path,
      indexPath: indexFile.path,
    );
    return _session!;
  }

  /// Append one frame losslessly. Never drops bytes; errors propagate.
  Future<void> append(AudioFrame frame) {
    final audio = _audioSink;
    final index = _indexSink;
    if (audio == null || index == null) {
      throw StateError('RecordingStore.append called before startSession()');
    }
    _writeLock = _writeLock.then((_) async {
      final offset = _byteOffset;
      audio.add(frame.bytes);
      _byteOffset += frame.bytes.length;
      _frameCount++;
      index.writeln(jsonEncode({
        'o': offset,
        'l': frame.bytes.length,
        'ts': frame.timestampMs,
        'src': frame.source.name,
        if (frame.id != null) 'id': frame.id,
        if (frame.sessionId != null) 'sid': frame.sessionId,
        if (frame.sequence != null) 'seq': frame.sequence,
      }));
    });
    return _writeLock;
  }

  Future<void> flush() async {
    await _writeLock;
    await _audioSink?.flush();
    await _indexSink?.flush();
  }

  Future<void> close() async {
    await _writeLock;
    await _audioSink?.flush();
    await _audioSink?.close();
    await _indexSink?.flush();
    await _indexSink?.close();
    _audioSink = null;
    _indexSink = null;
  }

  /// Read a session back into [AudioFrame]s (bytes + metadata). Used by the M1
  /// playback verification to prove the stored audio is intact and stitchable.
  static Future<List<AudioFrame>> loadFrames(RecordingSession session) async {
    final indexFile = File(session.indexPath);
    final audioBytes = await File(session.audioPath).readAsBytes();
    if (!await indexFile.exists()) return const [];

    final frames = <AudioFrame>[];
    final lines = await indexFile.readAsLines();
    for (final line in lines) {
      if (line.trim().isEmpty) continue;
      final m = jsonDecode(line) as Map<String, dynamic>;
      final o = m['o'] as int;
      final l = m['l'] as int;
      frames.add(AudioFrame(
        timestampMs: m['ts'] as int,
        bytes: Uint8List.sublistView(audioBytes, o, o + l),
        source: (m['src'] as String) == 'backlog' ? FrameSource.backlog : FrameSource.live,
        id: m['id'] as String?,
        sessionId: m['sid'] as int?,
        sequence: m['seq'] as int?,
      ));
    }
    return frames;
  }
}

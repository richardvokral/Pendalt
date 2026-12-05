import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../ble/ble_logging.dart';
import 'chunker.dart';

/// What has gone up to the server, kept in `sync/state.json`.
///
/// Mirrors the server's rule: an upload replaces every chunk whose times
/// overlap it, so recording an upload drops the overlapping keys here too
/// (their neighbours then go up again if they still exist).
///
/// Losing this file costs only re-sending: the server recognises audio it
/// already has (same times and bytes) and answers `exists`.
class SyncLedger {
  final File file;

  /// Uploaded (or refused for good) pieces, ordered by start.
  final List<ChunkKey> _done;

  /// Server refusals by key (`start,end,frames` → reason), kept for the log.
  final Map<String, String> _rejected;

  /// Per (day, hour) window: the catalog versions it was last finished with.
  final Map<String, String> _windows;

  /// The server this ledger is about (its base URL); null before the first upload.
  String? server;

  SyncLedger._(this.file, this._done, this._rejected, this._windows, this.server);

  static Future<SyncLedger> load(Directory baseDir) async {
    final file = File(p.join(baseDir.path, 'sync', 'state.json'));
    final done = <ChunkKey>[];
    final rejected = <String, String>{};
    final windows = <String, String>{};
    String? server;
    try {
      if (await file.exists()) {
        final j = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        for (final k in j['done'] as List) {
          done.add(ChunkKey.fromJson(k as List));
        }
        (j['rejected'] as Map<String, dynamic>).forEach((k, v) => rejected[k] = v as String);
        (j['windows'] as Map<String, dynamic>).forEach((k, v) => windows[k] = v as String);
        server = j['server'] as String?;
        done.sort((a, b) => a.startMs.compareTo(b.startMs));
      }
    } catch (e) {
      Logger.warning('SyncLedger: ${file.path} unreadable ($e); starting over (the server skips audio it has)');
      done.clear();
      rejected.clear();
      windows.clear();
      server = null;
    }
    return SyncLedger._(file, done, rejected, windows, server);
  }

  int get doneCount => _done.length;
  int get rejectedCount => _rejected.length;

  /// Done keys overlapping [fromMs, toMs).
  List<ChunkKey> doneBetween(int fromMs, int toMs) {
    final out = <ChunkKey>[];
    // Pieces are at most a few hours long, so start the scan a little early.
    var i = _lowerBound(fromMs - 6 * 3600 * 1000);
    for (; i < _done.length && _done[i].startMs < toMs; i++) {
      if (_done[i].endMs > fromMs) out.add(_done[i]);
    }
    return out;
  }

  bool isDone(ChunkKey key) {
    for (var i = _lowerBound(key.startMs); i < _done.length && _done[i].startMs == key.startMs; i++) {
      if (_done[i] == key) return true;
    }
    return false;
  }

  /// The server stored [key] and dropped every chunk overlapping it.
  void recordUpload(ChunkKey key) {
    _done.removeWhere((k) => k.overlaps(key));
    _insert(key);
  }

  /// The server refused [key] for good; don't send it again.
  void recordRejected(ChunkKey key, String reason) {
    _rejected['${key.startMs},${key.endMs},${key.frames}'] = reason;
    if (!isDone(key)) _insert(key);
  }

  String? windowVersions(String window) => _windows[window];
  void setWindowVersions(String window, String versions) => _windows[window] = versions;

  void _insert(ChunkKey key) => _done.insert(_lowerBound(key.startMs), key);

  int _lowerBound(int startMs) {
    var lo = 0, hi = _done.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_done[mid].startMs < startMs) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  Future<void> save() async {
    final tmp = File('${file.path}.tmp');
    await tmp.parent.create(recursive: true);
    await tmp.writeAsString(
      jsonEncode({
        'done': [for (final k in _done) k.toJson()],
        'rejected': _rejected,
        'windows': _windows,
        'server': server,
      }),
      flush: true,
    );
    await tmp.rename(file.path);
  }
}

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../ble/ble_logging.dart';
import '../recording/recording_store.dart';

const int hourMs = 3600 * 1000;

/// Local midnight starting [day] (`yyyy-MM-dd`), epoch ms.
int dayStartMs(String day) {
  final d = DateTime.parse(day);
  return DateTime(d.year, d.month, d.day).millisecondsSinceEpoch;
}

/// Local midnight ending [day] (23, 24 or 25 hours later).
int dayEndMs(String day) {
  final d = DateTime.parse(day);
  return DateTime(d.year, d.month, d.day + 1).millisecondsSinceEpoch;
}

/// One hour of one local day (by the audio's own time) in one storage folder.
class _Bucket {
  int frames;
  int firstMs;
  int lastMs;

  /// Where its lines sit in the folder's index.jsonl: [posStart, posEnd).
  int posStart;
  int posEnd;
  _Bucket(this.frames, this.firstMs, this.lastMs, this.posStart, this.posEnd);

  List<int> toJson() => [frames, firstMs, lastMs, posStart, posEnd];
  static _Bucket fromJson(List<dynamic> j) =>
      _Bucket(j[0] as int, j[1] as int, j[2] as int, j[3] as int, j[4] as int);
}

class _Folder {
  /// How far into index.jsonl has been read (whole lines only).
  int indexBytes;

  /// Key: [bucketKey].
  final Map<String, _Bucket> buckets;
  _Folder(this.indexBytes, this.buckets);
}

/// `2026-12-05 494567`: a local day and an epoch hour (ms ~/ [hourMs]).
String bucketKey(String day, int hour) => '$day $hour';

/// What the phone holds for one local day.
class DayAudio {
  final String day;
  int frames = 0;
  int firstMs = 0;
  int lastMs = 0;

  /// Epoch hours (ms ~/ [hourMs]) with audio of this day.
  final Set<int> hours = {};

  DayAudio(this.day);

  /// About right: every pendant frame is 20 ms. Live audio that the backlog
  /// repeats and frames stored twice count twice.
  int get approxAudioMs => frames * 20;
}

/// The part of one storage folder's index to read for a stretch of time.
class IndexSlice {
  final String sessionDir;
  final int start;
  final int end;
  const IndexSlice(this.sessionDir, this.start, this.end);
}

/// Incremental catalog of recorded audio by local day and hour, from the
/// stores' append-only `index.jsonl` files: each refresh reads only the
/// lines added since the last one. Each (day, hour) has a version that goes
/// up when audio for it arrives, which is how the uploader knows what to
/// look at again. Kept in `sync/catalog.json`; losing it costs one re-read.
///
/// Days are by the time the audio was recorded, not received: June backlog
/// downloaded in December belongs to its June day.
class DayCatalog {
  final File file;
  final Directory baseDir;
  final Map<String, _Folder> _folders;
  final Map<String, int> _versions;

  DayCatalog._(this.baseDir, this.file, this._folders, this._versions);

  static Future<DayCatalog> load(Directory baseDir) async {
    final file = File(p.join(baseDir.path, 'sync', 'catalog.json'));
    final folders = <String, _Folder>{};
    final versions = <String, int>{};
    try {
      if (await file.exists()) {
        final j = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        if (j['format'] == 2) {
          (j['folders'] as Map<String, dynamic>).forEach((id, v) {
            final m = v as Map<String, dynamic>;
            folders[id] = _Folder(m['indexBytes'] as int, {
              for (final e in (m['buckets'] as Map<String, dynamic>).entries) e.key: _Bucket.fromJson(e.value as List),
            });
          });
          (j['versions'] as Map<String, dynamic>).forEach((k, v) => versions[k] = v as int);
        }
      }
    } catch (e) {
      Logger.warning('DayCatalog: ${file.path} unreadable ($e); rebuilding it from the recordings');
      folders.clear();
      versions.clear();
    }
    return DayCatalog._(baseDir, file, folders, versions);
  }

  /// Reads new index lines of every storage folder. Returns the bucket keys
  /// that got audio (and saves the catalog if there are any).
  Future<Set<String>> refresh() async {
    final changed = <String>{};
    for (final session in await RecordingStore.listSessions(baseDir)) {
      final index = File(session.indexPath);
      if (!await index.exists()) continue;
      final length = await index.length();
      var folder = _folders[session.id];
      if (folder == null || length < folder.indexBytes) {
        // A new folder, or an index that shrank (shouldn't happen): read it all.
        if (folder != null) Logger.warning('DayCatalog: ${session.id} index shrank; reading it again');
        folder = _folders[session.id] = _Folder(0, {});
      }
      if (length == folder.indexBytes) continue;
      final raf = await index.open();
      Uint8List bytes;
      try {
        await raf.setPosition(folder.indexBytes);
        bytes = await raf.read(length - folder.indexBytes);
      } finally {
        await raf.close();
      }
      final lastNewline = bytes.lastIndexOf(0x0A);
      if (lastNewline < 0) continue; // a line still being written
      var lineStart = 0;
      while (lineStart <= lastNewline) {
        final nl = bytes.indexOf(0x0A, lineStart);
        final line = utf8.decode(Uint8List.sublistView(bytes, lineStart, nl), allowMalformed: true);
        final pos = folder.indexBytes + lineStart;
        final posEnd = folder.indexBytes + nl + 1;
        lineStart = nl + 1;
        final ts = RecordingStore.indexLineTimestamp(line);
        if (ts == null) continue;
        final key = bucketKey(RecordingStore.dayId(DateTime.fromMillisecondsSinceEpoch(ts)), ts ~/ hourMs);
        final b = folder.buckets[key];
        if (b == null) {
          folder.buckets[key] = _Bucket(1, ts, ts, pos, posEnd);
        } else {
          b.frames++;
          if (ts < b.firstMs) b.firstMs = ts;
          if (ts > b.lastMs) b.lastMs = ts;
          b.posEnd = posEnd; // lines are read in file order
        }
        changed.add(key);
      }
      folder.indexBytes += lastNewline + 1;
    }
    for (final k in changed) {
      _versions[k] = (_versions[k] ?? 0) + 1;
    }
    if (changed.isNotEmpty) await save();
    return changed;
  }

  /// All days with audio, newest first.
  List<DayAudio> get days {
    final byDay = <String, DayAudio>{};
    for (final folder in _folders.values) {
      folder.buckets.forEach((key, b) {
        final (day, hour) = _split(key);
        final d = byDay.putIfAbsent(day, () => DayAudio(day)..firstMs = b.firstMs..lastMs = b.lastMs);
        d.frames += b.frames;
        if (b.firstMs < d.firstMs) d.firstMs = b.firstMs;
        if (b.lastMs > d.lastMs) d.lastMs = b.lastMs;
        d.hours.add(hour);
      });
    }
    return byDay.values.toList()..sort((a, b) => b.day.compareTo(a.day));
  }

  /// Version of one (day, hour); 0 if it has no audio.
  int version(String day, int hour) => _versions[bucketKey(day, hour)] ?? 0;

  /// The index lines (per folder) with audio of [day] between [fromMs] and
  /// [toMs]. A slice may hold other lines too; the reader filters by time.
  List<IndexSlice> slices(String day, int fromMs, int toMs) {
    final out = <IndexSlice>[];
    for (final e in _folders.entries) {
      int? start;
      int? end;
      for (var h = fromMs ~/ hourMs; h <= (toMs - 1) ~/ hourMs; h++) {
        final b = e.value.buckets[bucketKey(day, h)];
        if (b == null || b.lastMs < fromMs || b.firstMs >= toMs) continue;
        if (start == null || b.posStart < start) start = b.posStart;
        if (end == null || b.posEnd > end) end = b.posEnd;
      }
      if (start != null) out.add(IndexSlice(p.join(baseDir.path, 'sessions', e.key), start, end!));
    }
    return out;
  }

  static (String, int) _split(String key) {
    final i = key.indexOf(' ');
    return (key.substring(0, i), int.parse(key.substring(i + 1)));
  }

  Future<void> save() async {
    final tmp = File('${file.path}.tmp');
    await tmp.parent.create(recursive: true);
    await tmp.writeAsString(
      jsonEncode({
        'format': 2,
        'folders': {
          for (final e in _folders.entries)
            e.key: {
              'indexBytes': e.value.indexBytes,
              'buckets': {for (final b in e.value.buckets.entries) b.key: b.value.toJson()},
            },
        },
        'versions': _versions,
      }),
      flush: true,
    );
    await tmp.rename(file.path);
  }
}

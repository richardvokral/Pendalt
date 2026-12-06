import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;

import '../api/pendalt_api.dart';
import '../ble/ble_logging.dart';

/// The phone's info, warning and error log lines on their way to the server's
/// logs table (web admin → Logs), so problems on the phone can be read there.
///
/// Lines wait here (and in `sync/log-outbox.json`, so a restart keeps them)
/// until a sync pass sends them; an error line asks for a send soon. Holds at
/// most [capacity] lines: past that the oldest go, and the next send says how
/// many. Debug lines, and Omi's info-level `event:` lines, stay in the
/// phone's own log file.
///
/// Never logs through [Logger] itself (its lines would come straight back
/// here); its own problems go to the console.
class LogOutbox {
  static const int capacity = 2000;

  /// A send is cut into requests of at most this many lines…
  static const int batchLines = 500;

  /// …and about this many bytes of JSON (the server takes up to 1 MB).
  static const int batchBytes = 400 * 1024;

  /// Longest message sent (the server keeps 4000 characters).
  static const int maxMessage = 4000;

  final File file;
  final ListQueue<_Queued> _lines = ListQueue();
  int _seq = 0;
  int _dropped = 0;
  Timer? _saveTimer;
  Future<int>? _sending;

  /// Called when an error line arrives (the sync service sends soon).
  void Function()? onError;

  LogOutbox._(this.file);

  static Future<LogOutbox> load(Directory baseDir) async {
    final box = LogOutbox._(File(p.join(baseDir.path, 'sync', 'log-outbox.json')));
    try {
      if (await box.file.exists()) {
        final j = jsonDecode(await box.file.readAsString()) as Map<String, dynamic>;
        box._dropped = (j['dropped'] as num?)?.toInt() ?? 0;
        for (final l in j['lines'] as List) {
          final m = l as Map<String, dynamic>;
          box._lines.add(_Queued(++box._seq, (m['at'] as num).toInt(), m['level'] as String, m['message'] as String));
        }
      }
    } catch (e) {
      debugPrint('LogOutbox: ${box.file.path} unreadable ($e); starting empty');
      box._lines.clear();
    }
    return box;
  }

  /// Start collecting the app's log lines.
  void attach() => CaptureLog.instance.addListener(add);
  void detach() => CaptureLog.instance.removeListener(add);

  /// Lines waiting to be sent.
  int get pending => _lines.length;

  /// Lines the cap dropped since the last send (the next send reports them).
  int get dropped => _dropped;

  void add(LogRecord r) {
    if (r.level == 'debug') return;
    // Omi's structured events (`event:limitless_…`) at info level come by the
    // hundred during a backlog download (one per diagnostic page); they stay
    // in the phone's log file. Their warnings and errors are sent.
    if (r.level == 'info' && r.message.startsWith('event:')) return;
    final message = r.message.length > maxMessage ? '${r.message.substring(0, maxMessage - 1)}…' : r.message;
    _lines.addLast(_Queued(++_seq, r.time.millisecondsSinceEpoch, r.level, message));
    while (_lines.length > capacity) {
      _lines.removeFirst();
      _dropped++;
    }
    _saveTimer ??= Timer(const Duration(seconds: 5), () {
      _saveTimer = null;
      unawaited(save());
    });
    if (r.level == 'error') onError?.call();
  }

  /// Sends the lines waiting now, in batches (lines logged meanwhile wait for
  /// the next send). Returns how many went up. Throws [ApiException] if the
  /// server can't be reached or refuses; what was not sent stays. One send
  /// at a time: a second call joins the first.
  Future<int> send(PendaltApi api, {Map<String, Object?> app = const {}}) {
    return _sending ??= _send(api, app).whenComplete(() => _sending = null);
  }

  Future<int> _send(PendaltApi api, Map<String, Object?> app) async {
    var sent = 0;
    final upTo = _seq;
    try {
      while ((_lines.isNotEmpty && _lines.first.seq <= upTo) || _dropped > 0) {
        final dropped = _dropped;
        final entries = <Map<String, Object?>>[
          if (dropped > 0)
            {
              'at': DateTime.now().millisecondsSinceEpoch,
              'level': 'warning',
              'message': 'LogOutbox: $dropped older log lines were dropped (the phone keeps $capacity unsent)',
            },
        ];
        var bytes = 0, lastSeq = 0;
        for (final q in _lines) {
          if (q.seq > upTo) break;
          final entry = q.toJson();
          final size = utf8.encode(jsonEncode(entry)).length;
          if (entries.length >= batchLines || (bytes + size > batchBytes && entries.isNotEmpty)) break;
          entries.add(entry);
          bytes += size;
          lastSeq = q.seq;
        }
        await api.sendLogs(entries, app: app);
        _dropped -= dropped;
        // Lines added meanwhile are behind these; lines the cap dropped meanwhile were sent.
        while (_lines.isNotEmpty && _lines.first.seq <= lastSeq) {
          _lines.removeFirst();
          sent++;
        }
      }
    } finally {
      if (sent > 0) await save();
    }
    return sent;
  }

  /// Writes the waiting lines to [file] (one write at a time).
  Future<void> save() => _saving = _saving.then((_) => _write());
  Future<void> _saving = Future.value();

  Future<void> _write() async {
    try {
      final tmp = File('${file.path}.tmp');
      await tmp.parent.create(recursive: true);
      await tmp.writeAsString(
        jsonEncode({'dropped': _dropped, 'lines': [for (final q in _lines) q.toJson()]}),
        flush: true,
      );
      await tmp.rename(file.path);
    } catch (e) {
      debugPrint('LogOutbox: saving ${file.path} failed: $e');
    }
  }

  void dispose() {
    detach();
    _saveTimer?.cancel();
    _saveTimer = null;
  }
}

class _Queued {
  final int seq;
  final int atMs;
  final String level;
  final String message;
  _Queued(this.seq, this.atMs, this.level, this.message);

  Map<String, Object?> toJson() => {'at': atMs, 'level': level, 'message': message};
}

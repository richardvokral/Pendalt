// Logging shims for the reused Omi BLE layer.
//
// The lifted LimitlessDeviceConnection (from BasedHardware/omi, MIT) calls
// `Logger.debug(...)` and `DebugLogManager.log*(...)`. Rather than edit the
// proven protocol code, we provide drop-in shims here backed by the `logger`
// package, satisfying CLAUDE.md's "log everything on the BLE/recording path;
// no empty catches" rule.

import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:logger/logger.dart' as pkg;
import 'package:path/path.dart' as p;

/// Filter for the capture-path logger.
///
/// Must be a [pkg.ProductionFilter]: the `logger` package's default
/// `DevelopmentFilter` only logs while asserts are enabled, i.e. it silently
/// drops EVERY message in release and profile builds — exactly the builds we
/// run on the phone for M0/M1. Output goes to logcat (tag `flutter`).
@visibleForTesting
final pkg.LogFilter bleLogFilter = pkg.ProductionFilter();

final pkg.Logger _log = pkg.Logger(
  filter: bleLogFilter,
  level: pkg.Level.debug,
  printer: pkg.SimplePrinter(printTime: true, colors: false),
  output: pkg.MultiOutput([pkg.ConsoleOutput(), CaptureLog.instance]),
);

/// One log entry as listeners get it (the server log outbox).
class LogRecord {
  final DateTime time;

  /// 'debug' | 'info' | 'warning' | 'error'.
  final String level;

  /// The message, plus the error and the start of the stack trace if any.
  final String message;

  const LogRecord(this.time, this.level, this.message);

  static String levelName(pkg.Level level) {
    if (level.index >= pkg.Level.error.index) return 'error';
    if (level.index >= pkg.Level.warning.index) return 'warning';
    if (level.index >= pkg.Level.info.index) return 'info';
    return 'debug';
  }

  factory LogRecord.of(pkg.LogEvent e) {
    final text = StringBuffer('${e.message}');
    if (e.error != null) text.write('  ERROR: ${e.error}');
    if (e.stackTrace != null) {
      text.write('\n${e.stackTrace.toString().split('\n').take(20).join('\n')}');
    }
    return LogRecord(e.time, levelName(e.level), text.toString());
  }
}

/// Keeps the capture-path log readable on the phone without adb: the most
/// recent lines in memory (debug screen → Recent log) and, once
/// [attachFile] is called, one file per day (debug screen → Share log).
///
/// File writes are synchronous so the last lines before a crash are on disk.
/// Each isolate has its own instance; only the main isolate attaches a file.
class CaptureLog extends pkg.LogOutput {
  CaptureLog._();
  static final CaptureLog instance = CaptureLog._();

  /// Lines kept in memory.
  static const int recentCapacity = 1000;

  /// Past this size, a day's file only takes warnings and errors.
  static const int maxFileBytes = 50 * 1024 * 1024;

  /// Log files older than this are deleted when a file is attached.
  static const Duration keepFor = Duration(days: 7);

  final ListQueue<String> _recent = ListQueue<String>();
  final List<void Function(LogRecord)> _listeners = [];
  Directory? _dir;
  RandomAccessFile? _file;
  String? _fileDay;
  int _fileBytes = 0;
  bool _capNoted = false;

  /// [listener] gets every entry from now on (all levels). It must not log
  /// through [Logger] itself.
  void addListener(void Function(LogRecord) listener) => _listeners.add(listener);
  void removeListener(void Function(LogRecord) listener) => _listeners.remove(listener);

  /// The newest [recentCapacity] lines, oldest first.
  List<String> recentLines() => List<String>.of(_recent);

  /// Today's log file, if a directory is attached.
  String? get currentFilePath => _file == null ? null : _pathFor(_fileDay!);

  /// Log files in the attached directory, newest first.
  List<File> logFiles() {
    final dir = _dir;
    if (dir == null || !dir.existsSync()) return const [];
    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.log')).toList()
      ..sort((a, b) => b.path.compareTo(a.path));
    return files;
  }

  /// Start writing to `<dir>/capture-<yyyy-MM-dd>.log` (appending), including
  /// the lines logged before this call.
  void attachFile(Directory dir) {
    dir.createSync(recursive: true);
    _dir = dir;
    _deleteOld(dir);
    _openFor(DateTime.now());
    for (final line in _recent) {
      _writeLine(line, important: true);
    }
  }

  @override
  void output(pkg.OutputEvent event) {
    final important = event.level.index >= pkg.Level.warning.index;
    for (final line in event.lines) {
      _recent.addLast(line);
      if (_recent.length > recentCapacity) _recent.removeFirst();
      if (_dir != null) _writeLine(line, important: important);
    }
    if (_listeners.isNotEmpty) {
      final record = LogRecord.of(event.origin);
      for (final listener in List.of(_listeners)) {
        try {
          listener(record);
        } catch (e) {
          // Not through the logger: that would call the listener again.
          debugPrint('CaptureLog: a log listener failed: $e');
        }
      }
    }
  }

  void _writeLine(String line, {required bool important}) {
    try {
      final now = DateTime.now();
      if (_fileDay != _day(now)) _openFor(now);
      final file = _file;
      if (file == null) return;
      if (_fileBytes > maxFileBytes && !important) {
        if (!_capNoted) {
          _capNoted = true;
          _append(file, '--- log file over ${maxFileBytes ~/ (1024 * 1024)} MB: '
              'only warnings and errors from here on ---');
        }
        return;
      }
      _append(file, line);
    } catch (e) {
      // Cannot log a logging failure through the logger; report on the console
      // and stop writing the file rather than fail every log call.
      debugPrint('CaptureLog: writing the log file failed, file logging off: $e');
      _closeFile();
      _dir = null;
    }
  }

  void _append(RandomAccessFile file, String line) {
    final text = '$line\n';
    file.writeStringSync(text);
    _fileBytes += text.length; // UTF-16 units; close enough for a size cap
  }

  void _openFor(DateTime now) {
    _closeFile();
    final day = _day(now);
    final file = File(_pathFor(day));
    _file = file.openSync(mode: FileMode.append);
    _fileDay = day;
    _fileBytes = _file!.lengthSync();
    _capNoted = false;
  }

  void _closeFile() {
    try {
      _file?.closeSync();
    } catch (e) {
      debugPrint('CaptureLog: closing the log file failed: $e');
    }
    _file = null;
    _fileDay = null;
  }

  void _deleteOld(Directory dir) {
    final cutoff = DateTime.now().subtract(keepFor);
    for (final f in dir.listSync().whereType<File>()) {
      if (!f.path.endsWith('.log')) continue;
      try {
        if (f.lastModifiedSync().isBefore(cutoff)) f.deleteSync();
      } catch (e) {
        debugPrint('CaptureLog: could not remove old log ${f.path}: $e');
      }
    }
  }

  String _pathFor(String day) => p.join(_dir!.path, 'capture-$day.log');

  static String _day(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

  /// Detach and close the file (tests).
  @visibleForTesting
  void detach() {
    _closeFile();
    _dir = null;
    _recent.clear();
    _listeners.clear();
  }
}

/// Drop-in replacement for Omi's `Logger`.
class Logger {
  static void debug(Object? message) => _log.d(message);
  static void info(Object? message) => _log.i(message);
  static void warning(Object? message) => _log.w(message);
  static void error(Object? message) => _log.e(message);
}

/// Drop-in replacement for Omi's `DebugLogManager` (structured events).
class DebugLogManager {
  static void logInfo(String message, [Map<String, dynamic>? data]) {
    _log.i(_fmt(message, data));
  }

  static void logWarning(String message, [Map<String, dynamic>? data]) {
    _log.w(_fmt(message, data));
  }

  static void logError(Object error, StackTrace? stackTrace, String message,
      [Map<String, dynamic>? data]) {
    _log.e(_fmt(message, data), error: error, stackTrace: stackTrace);
  }

  static void logEvent(String name, Map<String, dynamic> data) {
    _log.i(_fmt('event:$name', data));
  }

  static String _fmt(String message, Map<String, dynamic>? data) {
    if (data == null || data.isEmpty) return message;
    return '$message $data';
  }
}

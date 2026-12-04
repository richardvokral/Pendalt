// Logging shims for the reused Omi BLE layer.
//
// The lifted LimitlessDeviceConnection (from BasedHardware/omi, MIT) calls
// `Logger.debug(...)` and `DebugLogManager.log*(...)`. Rather than edit the
// proven protocol code, we provide drop-in shims here backed by the `logger`
// package, satisfying CLAUDE.md's "log everything on the BLE/recording path;
// no empty catches" rule.

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:logger/logger.dart' as pkg;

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
);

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

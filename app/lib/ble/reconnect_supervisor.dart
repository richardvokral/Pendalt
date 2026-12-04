import 'dart:async';

/// Drives reconnect attempts with exponential backoff until one succeeds or
/// [stop] is called (CLAUDE.md: "reconnect with backoff").
///
/// Pure Dart — no BLE — so the retry policy is unit-tested. The transport
/// supplies [establish] (one full link bring-up) and reacts to the result.
///
/// Retries are unlimited: a lifelog pendant can be out of range for hours, and
/// its backlog covers the gap, so we never give up while the user wants to be
/// connected. The delay doubles from [initialDelay] up to [maxDelay].
class ReconnectSupervisor {
  /// One reconnect attempt (1-based [attempt]). Completes on success; throws on
  /// failure (the error is reported via [onAttemptFailed], never dropped).
  final Future<void> Function(int attempt) establish;
  final Duration initialDelay;
  final Duration maxDelay;

  /// Called for every failed attempt with the error, so it can be logged.
  final void Function(int attempt, Object error, StackTrace stackTrace)? onAttemptFailed;

  final Future<void> Function(Duration delay) _wait;

  ReconnectSupervisor({
    required this.establish,
    this.initialDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(seconds: 30),
    this.onAttemptFailed,
    Future<void> Function(Duration delay)? wait,
  }) : _wait = wait ?? ((d) => Future<void>.delayed(d));

  Completer<void> _stopSignal = Completer<void>()..complete();
  Future<void> _loop = Future<void>.value();

  /// True while a reconnect loop is waiting or attempting.
  bool get isRunning => !_stopSignal.isCompleted;

  /// Start reconnecting. No-op (returns the running loop) if already running.
  /// The returned future completes when connected or stopped; it never throws.
  Future<void> start() {
    if (isRunning) return _loop;
    final stop = _stopSignal = Completer<void>();
    return _loop = _run(stop);
  }

  /// Stop reconnecting. Takes effect immediately during a backoff wait; an
  /// attempt already in flight is left to finish (the caller cancels the link).
  void stop() {
    if (!_stopSignal.isCompleted) _stopSignal.complete();
  }

  /// Backoff after [previous]: doubled, capped at [maxDelay].
  Duration nextDelay(Duration previous) {
    final doubled = previous * 2;
    return doubled > maxDelay ? maxDelay : doubled;
  }

  Future<void> _run(Completer<void> stop) async {
    var delay = initialDelay;
    var attempt = 0;
    try {
      while (!stop.isCompleted) {
        await Future.any<void>([_wait(delay), stop.future]);
        if (stop.isCompleted) return;
        attempt++;
        try {
          await establish(attempt);
          return; // connected
        } catch (e, st) {
          onAttemptFailed?.call(attempt, e, st);
          delay = nextDelay(delay);
        }
      }
    } finally {
      // Mark this loop finished (success or stop) so start() can run again.
      if (!stop.isCompleted) stop.complete();
    }
  }
}

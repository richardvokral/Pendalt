/// Runs async operations one at a time, in submission order.
///
/// A failing operation reports its error to ITS caller (the future returned by
/// [run]) and does not stop the operations queued after it. That is what the
/// recording path needs: one failed frame write must not silently block every
/// later frame (CLAUDE.md "audio is sacred").
class SerialQueue {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() op) {
    final result = _tail.then((_) => op());
    // Not a swallowed error: `result` delivers it to the caller. The tail only
    // needs to know that the operation finished, successfully or not.
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Completes when everything queued so far has finished.
  Future<void> drain() => _tail;
}

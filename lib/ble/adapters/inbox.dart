import 'dart:async';

/// Notifications buffered so a reply landing before anyone is waiting is not
/// dropped. One inbox per notify characteristic.
class Inbox<T> {
  final List<T> _buf = [];
  Completer<T?>? _waiter;
  bool _closed = false;

  void add(T f) {
    final w = _waiter;
    if (w != null && !w.isCompleted) {
      _waiter = null;
      w.complete(f);
      return;
    }
    _buf.add(f);
  }

  void close() {
    _closed = true;
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) w.complete(null);
  }

  /// Discards anything currently buffered, so a frame that arrived late for
  /// the previous round is not read as the start of the next one.
  void drain() => _buf.clear();

  /// The next frame, or null on timeout or a closed link.
  Future<T?> next(Duration timeout) {
    if (_buf.isNotEmpty) return Future.value(_buf.removeAt(0));
    if (_closed) return Future.value(null);
    final w = Completer<T?>();
    _waiter = w;
    return w.future.timeout(timeout, onTimeout: () {
      if (identical(_waiter, w)) _waiter = null;
      return null;
    });
  }

  /// The next frame satisfying [test], discarding what comes before it.
  /// [timeout] bounds the whole search, not each frame.
  Future<T?> firstWhere(bool Function(T) test, Duration timeout) async {
    final deadline = Stopwatch()..start();
    while (deadline.elapsed < timeout) {
      final rec = await next(timeout - deadline.elapsed);
      if (rec == null) return null;
      if (test(rec)) return rec;
    }
    return null;
  }
}

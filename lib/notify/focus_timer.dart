// focus_timer.dart — a countdown that buzzes the band and posts a phone
// notification when it ends.
//
// Three signals, none of them the only one: the OS notification is armed for the
// absolute end time up front (fires with no Dart running), the on-screen state
// flips to finished, and the band buzzes. The buzz is best-effort: it needs a
// live Dart isolate AND a connected band at the moment the timer ends, and is
// skipped silently otherwise. The notification is only claimed when the OS
// confirmed it: [alert] says so, and [cancelFailed] stays set until a cancel
// has actually gone through, so a stopped timer never leaves one pending
// unnoticed. Platform calls run one after another (see [_enqueue]) so a slow
// schedule can never land after the stop that should have cancelled it. In memory only: no history, nothing survives a
// restart except the OS notification.

import 'dart:async';

import 'package:flutter/foundation.dart';

/// Time left until [endAt], never negative.
Duration focusRemaining(DateTime endAt, DateTime now) {
  final d = endAt.difference(now);
  return d.isNegative ? Duration.zero : d;
}

/// What is known about the OS notification for the current timer.
enum FocusAlert {
  /// Not asked yet, or still waiting for the platform.
  pending,

  /// The platform confirmed it is registered.
  armed,

  /// Registration was refused or threw (permission, platform error).
  failed,
}

class FocusTimer extends ChangeNotifier {
  FocusTimer({
    required this.buzz,
    required this.isConnected,
    required this.schedule,
    required this.cancelScheduled,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Future<void> Function() buzz;
  final bool Function() isConnected;

  /// Arms the OS notification for [at]. True only when it was registered.
  final Future<bool> Function(DateTime at) schedule;

  /// Clears the OS notification. True only when the cancel went through.
  final Future<bool> Function() cancelScheduled;
  final DateTime Function() _now;

  /// A Dart timer stops while the phone sleeps, so it can fire long after the
  /// end. A buzz this late would be confusing, so past it only the screen and
  /// the (OS-scheduled) notification report the end.
  static const lateTolerance = Duration(minutes: 2);

  Timer? _timer;
  DateTime? _endAt;
  bool _finished = false;
  FocusAlert _alert = FocusAlert.pending;
  bool _cancelFailed = false;
  int _gen = 0;
  Future<void> _queue = Future<void>.value();

  DateTime? get endAt => _endAt;
  bool get running => _endAt != null && !_finished;
  bool get finished => _finished;
  FocusAlert get alert => _alert;

  /// A notification may still be pending after the user stopped: stop() again
  /// to retry.
  bool get cancelFailed => _cancelFailed;

  Duration get remaining =>
      _endAt == null ? Duration.zero : focusRemaining(_endAt!, _now());

  /// Runs [op] after every earlier platform call has finished.
  Future<void> _enqueue(Future<void> Function() op) {
    final next = _queue.then((_) => op());
    _queue = next.catchError((Object _) {});
    return next;
  }

  Future<bool> _try(Future<bool> Function() f) async {
    try {
      return await f();
    } catch (_) {
      return false;
    }
  }

  Future<void> start(Duration length) async {
    _timer?.cancel();
    final end = _now().add(length);
    final gen = ++_gen;
    _endAt = end;
    _finished = false;
    _alert = FocusAlert.pending;
    _timer = Timer(length, _finish);
    notifyListeners();
    await _enqueue(() async {
      // Stopped or restarted while waiting in the queue: not ours any more.
      if (gen != _gen) return;
      var armed = false;
      try {
        armed = await _try(() => schedule(end));
        if (!armed) {
          // A failed replace must not leave a previous end time pending.
          _cancelFailed = !await _try(cancelScheduled);
        } else {
          _cancelFailed = false;
        }
      } finally {
        if (gen == _gen) _alert = armed ? FocusAlert.armed : FocusAlert.failed;
        notifyListeners();
      }
    });
  }

  /// Ends the timer if its time has come. The screen calls this on every tick,
  /// which covers a Dart timer that was suspended while backgrounded.
  void sync() {
    if (running && !_now().isBefore(_endAt!)) unawaited(_finish());
  }

  Future<void> _finish() async {
    final end = _endAt;
    if (end == null || _finished) return;
    final now = _now();
    if (now.isBefore(end)) {
      // The wall clock moved back while the Dart timer ran: not the end yet.
      _timer?.cancel();
      _timer = Timer(end.difference(now), _finish);
      return;
    }
    _finished = true;
    _timer?.cancel();
    _timer = null;
    final onTime = now.difference(end) <= lateTolerance;
    notifyListeners();
    if (onTime && isConnected()) {
      try {
        await buzz();
      } catch (_) {/* link dropped mid-write: best effort */}
    }
  }

  /// Stops a running timer, or dismisses a finished one, and cancels the
  /// pending notification. Returns whether that cancel went through; when it
  /// did not, [cancelFailed] stays set and calling this again retries.
  Future<bool> stop() async {
    _timer?.cancel();
    _timer = null;
    _endAt = null;
    _finished = false;
    _alert = FocusAlert.pending;
    _gen++;
    notifyListeners();
    var ok = false;
    try {
      await _enqueue(() async {
        // A start() issued after this stop owns the notification now.
        final gen = _gen;
        ok = await _try(cancelScheduled);
        if (gen == _gen) _cancelFailed = !ok;
      });
    } finally {
      notifyListeners();
    }
    return ok;
  }

  /// The reset's cancelAll went through, so a cancel that failed earlier no
  /// longer leaves anything pending.
  void confirmClearedByReset() {
    if (!_cancelFailed) return;
    _cancelFailed = false;
    notifyListeners();
  }

  bool _disposed = false;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}

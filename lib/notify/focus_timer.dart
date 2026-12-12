// focus_timer.dart — a countdown that buzzes the band and posts a phone
// notification when it ends.
//
// Three signals, none of them the only one: the OS notification is armed for the
// absolute end time up front (fires with no Dart running), the on-screen state
// flips to finished, and the band buzzes. The buzz is best-effort: it needs a
// live Dart isolate AND a connected band at the moment the timer ends, and is
// skipped silently otherwise. In memory only: no history, nothing survives a
// restart except the OS notification.

import 'dart:async';

import 'package:flutter/foundation.dart';

/// Time left until [endAt], never negative.
Duration focusRemaining(DateTime endAt, DateTime now) {
  final d = endAt.difference(now);
  return d.isNegative ? Duration.zero : d;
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

  /// Arms the OS notification for [at].
  final Future<void> Function(DateTime at) schedule;
  final Future<void> Function() cancelScheduled;
  final DateTime Function() _now;

  /// A Dart timer stops while the phone sleeps, so it can fire long after the
  /// end. A buzz this late would be confusing, so past it only the screen and
  /// the (OS-scheduled) notification report the end.
  static const lateTolerance = Duration(minutes: 2);

  Timer? _timer;
  DateTime? _endAt;
  bool _finished = false;

  DateTime? get endAt => _endAt;
  bool get running => _endAt != null && !_finished;
  bool get finished => _finished;

  Duration get remaining =>
      _endAt == null ? Duration.zero : focusRemaining(_endAt!, _now());

  Future<void> start(Duration length) async {
    _timer?.cancel();
    final end = _now().add(length);
    _endAt = end;
    _finished = false;
    _timer = Timer(length, _finish);
    notifyListeners();
    try {
      await schedule(end);
    } catch (_) {/* the on-screen end and the buzz still work */}
  }

  /// Ends the timer if its time has come. The screen calls this on every tick,
  /// which covers a Dart timer that was suspended while backgrounded.
  void sync() {
    if (running && !_now().isBefore(_endAt!)) unawaited(_finish());
  }

  Future<void> _finish() async {
    final end = _endAt;
    if (end == null || _finished) return;
    _finished = true;
    _timer?.cancel();
    _timer = null;
    final onTime = _now().difference(end) <= lateTolerance;
    notifyListeners();
    if (onTime && isConnected()) {
      try {
        await buzz();
      } catch (_) {/* link dropped mid-write: best effort */}
    }
  }

  /// Stops a running timer, or dismisses a finished one. Cancels everything
  /// pending.
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    _endAt = null;
    _finished = false;
    notifyListeners();
    try {
      await cancelScheduled();
    } catch (_) {/* nothing armed, or the plugin is gone */}
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

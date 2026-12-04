// hr_threshold_alert.dart — PURE policy: tell the user when their live heart
// rate is at or above a target they set, while no workout is running.
//
// It only ever watches readings the app already receives (AppState.liveHr's
// feed). It never asks for a stream, and with the link down or the app
// suspended there are no samples and so no alert: best-effort, and the
// settings copy says so.
//
// Three things keep it from crying wolf on a wrist sensor:
//  - HOLD: the reading must stay at or above the target for [hold], so a
//    one-sample PPG spike does nothing. A missing reading resets the timer.
//  - STILLNESS: a rise of [rampBpm] or more inside [rampWindow] looks like
//    exertion starting (stairs, a jog), not a resting-state event, so the
//    alert waits for it to settle. A proxy, not a motion measurement: the
//    band's motion stream is not running outside a workout.
//  - ONE PER EXCURSION: after a presented alert it stays quiet until the
//    reading has dropped to [rearmMargin] below the target, and then for at
//    least [cooldown] after the last alert.
//
// Like WorkoutIdleWatch it ASKS and the caller reports back: [onSample]
// returns true when the caller should try to notify, [confirmFired] says it
// really was presented. A drop (quiet hours, muted category) is retried every
// [retryEvery] rather than lost.

class HrThresholdAlert {
  HrThresholdAlert({
    this.hold = const Duration(seconds: 60),
    this.rearmMargin = 5,
    this.cooldown = const Duration(minutes: 30),
    this.retryEvery = const Duration(minutes: 5),
    this.rampBpm = 30,
    this.rampWindow = const Duration(minutes: 2),
    this.maxGap = const Duration(seconds: 15),
  });

  final Duration hold;
  final int rearmMargin;
  final Duration cooldown;
  final Duration retryEvery;
  final int rampBpm;
  final Duration rampWindow;

  /// A silence longer than this breaks the hold: the stream is pushed, so a
  /// gap is the only way absence shows up.
  final Duration maxGap;

  /// The user's target in bpm, or null when none is set (never fires).
  int? target;

  /// Gate on the exertion-ramp proxy (on by default).
  bool stillOnly = true;

  final List<({DateTime at, int hr})> _recent = [];
  DateTime? _aboveSince;
  DateTime? _lastAsk;
  DateTime? _lastFired;
  bool _armed = true;

  /// Feed one reading. [hr] null means the link has nothing fresh; [workoutLive]
  /// is true while a workout session is open (its own zone alert owns that).
  /// Returns true when the caller should try to notify NOW.
  bool onSample(DateTime now, int? hr, {bool workoutLive = false}) {
    final t = target;
    if (t == null || t <= 0 || hr == null || hr <= 0 || workoutLive) {
      _aboveSince = null;
      _recent.clear();
      return false;
    }
    if (_recent.isNotEmpty && now.difference(_recent.last.at) > maxGap) {
      _aboveSince = null;
    }
    _recent.add((at: now, hr: hr));
    _recent.removeWhere((s) => now.difference(s.at) > rampWindow);

    if (hr <= t - rearmMargin) _armed = true;
    if (hr < t) {
      _aboveSince = null;
      return false;
    }
    _aboveSince ??= now;
    if (!_armed) return false;
    if (now.difference(_aboveSince!) < hold) return false;
    final last = _lastFired;
    if (last != null && now.difference(last) < cooldown) return false;
    if (stillOnly) {
      var low = hr;
      for (final s in _recent) {
        if (s.hr < low) low = s.hr;
      }
      if (hr - low >= rampBpm) return false;
    }
    final ask = _lastAsk;
    if (ask != null && now.difference(ask) < retryEvery) return false;
    _lastAsk = now;
    return true;
  }

  /// The alert was really presented: stay quiet until the excursion ends.
  void confirmFired(DateTime now) {
    _lastFired = now;
    _armed = false;
  }
}

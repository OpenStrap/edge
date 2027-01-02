// auto_pause_policy.dart — PURE policy: should a speed-driven session pause
// itself at a standstill, and resume once it moves again?
//
// Fed once per 1 Hz workout tick with the tracker's smoothed speed. Two
// thresholds with a gap between them (hysteresis) and a hold on each side, so
// a traffic light pauses once and GPS jitter around the line never flaps. It
// only ever resumes a pause it started itself; a manual pause is the user's.
// Heart rate is deliberately not an input: it lags a stop by 20-60 s and a
// rest between sets looks identical to "stopped".

enum AutoPauseAction { none, pause, resume }

/// Stop/resume speeds (m/s) for one kind of activity. Defaults chosen, owner
/// to confirm.
class AutoPauseSpeeds {
  const AutoPauseSpeeds(this.stop, this.resume);
  final double stop;
  final double resume;

  /// Running, walking, hiking: on foot. A slow uphill hike is 0.8-0.9 m/s and
  /// must still resume.
  static const foot = AutoPauseSpeeds(0.5, 0.7);

  /// Road and mountain biking: a bike coasting at a light is below this.
  static const ride = AutoPauseSpeeds(1.0, 2.0);
}

class AutoPausePolicy {
  AutoPausePolicy(
    this.speeds, {
    this.stopFor = const Duration(seconds: 8),
    this.resumeFor = const Duration(seconds: 3),
    this.maxGap = const Duration(seconds: 10),
  });

  final AutoPauseSpeeds speeds;
  final Duration stopFor;
  final Duration resumeFor;

  /// A longer silence between ticks (suspended timer) or a null speed restarts
  /// the holds: a stale reading is not evidence of standing still.
  final Duration maxGap;

  DateTime? _lastTick;
  DateTime? _slowSince;
  DateTime? _fastSince;

  void _reset() {
    _slowSince = null;
    _fastSince = null;
  }

  AutoPauseAction onTick(
    DateTime now, {
    required double? speedMps,
    required bool pausedByUs,
    required bool pausedByUser,
  }) {
    final last = _lastTick;
    _lastTick = now;
    if (last != null && now.difference(last) > maxGap) _reset();
    if (speedMps == null || pausedByUser) {
      _reset();
      return AutoPauseAction.none;
    }
    if (pausedByUs) {
      _slowSince = null;
      if (speedMps < speeds.resume) {
        _fastSince = null;
        return AutoPauseAction.none;
      }
      _fastSince ??= now;
      if (now.difference(_fastSince!) < resumeFor) return AutoPauseAction.none;
      _reset();
      return AutoPauseAction.resume;
    }
    _fastSince = null;
    if (speedMps >= speeds.stop) {
      _slowSince = null;
      return AutoPauseAction.none;
    }
    _slowSince ??= now;
    if (now.difference(_slowSince!) < stopFor) return AutoPauseAction.none;
    _reset();
    return AutoPauseAction.pause;
  }
}

// recovery_stall.dart: PURE policy. After a hard session ends, did the heart
// rate fail to come down?
//
// Fed once per second from the stop. Judged at two points: a minute after the
// stop (fell by less than [minDrop] bpm) and three minutes after (still at or
// above [peakShare] of the session peak). Both must hold, and a missing reading
// at either point judges nothing. It fires at most once per stop.

class RecoveryStallWatch {
  RecoveryStallWatch({
    required this.stoppedAt,
    required this.peak,
    this.minPeak = 120,
    this.minDrop = 12,
    this.peakShare = 0.85,
  });

  final DateTime stoppedAt;

  /// The session's spike-suppressed peak HR.
  final int peak;

  /// A session that never got this high was not a hard effort.
  final int minPeak;

  /// bpm the heart rate must fall in the first minute to count as recovering.
  final int minDrop;

  /// Share of [peak] that HR must still sit at after three minutes.
  final double peakShare;

  int? _atStop;
  int? _atMinute;
  bool _fired = false;
  bool _done = false;

  /// True once the three minutes are judged; the caller can stop feeding.
  bool get done => _done;

  /// True exactly once: on the first reading at or after three minutes, when
  /// both checks fail to show a recovery.
  bool onTick(DateTime now, int? hr) {
    if (_done || peak < minPeak) return false;
    final s = now.difference(stoppedAt).inSeconds;
    if (hr == null || hr <= 0) return false;
    if (s < 0) return false;
    if (s < 60) {
      _atStop ??= hr;
      return false;
    }
    if (s < 180) {
      _atMinute ??= hr;
      return false;
    }
    _done = true;
    final a = _atStop, b = _atMinute;
    if (a == null || b == null || _fired) return false;
    if (a - b >= minDrop) return false;
    return _fired = hr >= peak * peakShare;
  }
}

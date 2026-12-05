// recovery_stall.dart: PURE policy. After a hard session ends, did the heart
// rate fail to come down?
//
// [atStop] is the last reading before the stop, captured by the caller before
// any teardown await. Then two bounded checkpoints, each judged on a reading
// taken inside its own window only: about a minute after the stop (fell by
// less than [minDrop] bpm) and about three minutes after (still at or above
// [peakShare] of the session peak). A window with no reading judges nothing,
// and a late reading never stands in for an early one. Fires at most once.

class RecoveryStallWatch {
  RecoveryStallWatch({
    required this.stoppedAt,
    required this.peak,
    required this.atStop,
    this.minPeak = 120,
    this.minDrop = 12,
    this.peakShare = 0.85,
  });

  final DateTime stoppedAt;

  /// The session's spike-suppressed peak HR.
  final int peak;

  /// HR just before the stop, or null when the stream was already silent.
  final int? atStop;

  /// A session that never got this high was not a hard effort.
  final int minPeak;

  /// bpm the heart rate must fall in the first minute to count as recovering.
  final int minDrop;

  /// Share of [peak] that HR must still sit at after three minutes.
  final double peakShare;

  /// First checkpoint accepts readings from 55 s to 90 s after the stop.
  static const _minuteFrom = 55, _minuteTo = 90;

  /// Final checkpoint accepts readings from 175 s to 210 s after the stop.
  static const _finalFrom = 175, _finalTo = 210;

  int? _atMinute;
  bool _done = false;

  /// True once the final window has closed or been judged; stop feeding.
  bool get done => _done;

  /// True exactly once: on the first reading inside the final window, when
  /// both checks fail to show a recovery.
  bool onTick(DateTime now, int? hr) {
    if (_done) return false;
    if (peak < minPeak || atStop == null) {
      _done = true;
      return false;
    }
    final s = now.difference(stoppedAt).inSeconds;
    if (s > _finalTo) {
      _done = true;
      return false;
    }
    if (hr == null || hr <= 0 || s < 0) return false;
    if (s >= _minuteFrom && s <= _minuteTo) {
      _atMinute ??= hr;
      return false;
    }
    if (s < _finalFrom || s > _finalTo) return false;
    _done = true;
    final b = _atMinute;
    if (b == null || atStop! - b >= minDrop) return false;
    return hr >= peak * peakShare;
  }
}

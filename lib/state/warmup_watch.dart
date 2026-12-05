// warmup_watch.dart: PURE policy. Did this session go from near-rest to zone 4
// within its first minutes, i.e. skip the warm-up?
//
// Fed once per 1 Hz workout tick, like [ZoneCrossingAlert]. It fires at most
// once per session, and only inside [window] of the start: a session resumed
// after a relaunch is anchored on its original start, so it is already past
// the window and stays silent rather than judging a warm body.

/// How long the live screen's warm-up note stays open before it folds itself
/// away. Lives here, not in the widget, so no animation-duration rule applies
/// to a plain timer.
const kWarmupNoteFold = Duration(seconds: 10);

class WarmupSpikeWatch {
  WarmupSpikeWatch({
    required this.startedAt,
    this.window = const Duration(minutes: 3),
    this.hold = const Duration(seconds: 5),
    this.restMargin = 20,
    bool disabled = false,
  }) : _fired = disabled;

  final DateTime startedAt;

  /// How long after the start a jump still counts as skipping the warm-up.
  final Duration window;

  /// How long HR must stay in zone 4 or above, so one noisy PPG second is not
  /// a jump.
  final Duration hold;

  /// bpm over resting HR that the first reading may sit at and still count as
  /// "started from rest".
  final int restMargin;

  /// A gap longer than this between readings (a pause, a dropped link) breaks
  /// the hold: seconds with no reading do not count as seconds in zone 4.
  static const _maxGap = Duration(seconds: 3);

  int? _first;
  DateTime? _aboveSince;
  DateTime? _lastAt;
  bool _fired;

  bool get fired => _fired;

  /// True exactly once: the tick on which the jump is confirmed. [zone4Lower]
  /// is the lower edge of zone 4 in bpm; with it unknown nothing can be judged.
  /// [restingHr] is optional; without it "from rest" means the first reading
  /// was at least 40 bpm under zone 4.
  bool onTick(DateTime now, {required int? hr, num? zone4Lower, num? restingHr}) {
    if (_fired) return false;
    if (hr == null || hr <= 0) {
      _aboveSince = null;
      return false;
    }
    if (zone4Lower == null) return false;
    if (now.difference(startedAt) > window) return false;
    final last = _lastAt;
    _lastAt = now;
    if (last != null && now.difference(last) > _maxGap) _aboveSince = null;
    _first ??= hr;
    // A start already in zone 4 is not a start from rest, whatever the
    // resting heart rate says (a manual zone set can sit close to it).
    if (_first! >= zone4Lower) return false;
    final restLine = restingHr != null ? restingHr + restMargin : zone4Lower - 40;
    if (_first! > restLine) return false;
    if (hr < zone4Lower) {
      _aboveSince = null;
      return false;
    }
    _aboveSince ??= now;
    if (now.difference(_aboveSince!) < hold) return false;
    return _fired = true;
  }
}

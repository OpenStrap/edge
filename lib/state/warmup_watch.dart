// warmup_watch.dart: PURE policy. Did this session go from near-rest to zone 4
// within its first minutes, i.e. skip the warm-up?
//
// Fed once per 1 Hz workout tick, like [ZoneCrossingAlert]. It fires at most
// once per session, and only inside [window] of the start: a session resumed
// after a relaunch is anchored on its original start, so it is already past
// the window and stays silent rather than judging a warm body.

class WarmupSpikeWatch {
  WarmupSpikeWatch({
    required this.startedAt,
    this.window = const Duration(minutes: 3),
    this.hold = const Duration(seconds: 5),
    this.restMargin = 20,
  });

  final DateTime startedAt;

  /// How long after the start a jump still counts as skipping the warm-up.
  final Duration window;

  /// How long HR must stay in zone 4 or above, so one noisy PPG second is not
  /// a jump.
  final Duration hold;

  /// bpm over resting HR that the first reading may sit at and still count as
  /// "started from rest".
  final int restMargin;

  int? _first;
  DateTime? _aboveSince;
  bool _fired = false;

  bool get fired => _fired;

  /// True exactly once: the tick on which the jump is confirmed. [zone4Lower]
  /// is the lower edge of zone 4 in bpm; with it unknown nothing can be judged.
  /// [restingHr] is optional; without it "from rest" means the first reading
  /// was at least 40 bpm under zone 4.
  bool onTick(DateTime now, {required int? hr, num? zone4Lower, num? restingHr}) {
    if (_fired || hr == null || hr <= 0 || zone4Lower == null) return false;
    if (now.difference(startedAt) > window) return false;
    _first ??= hr;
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

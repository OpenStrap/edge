// bedtime_guard.dart: PURE policy for Bedtime Guard. Is the wearer still wired
// well after their usual bedtime?
//
// The guard is live from the usual bedtime for [window]. Inside it, a heart
// rate [margin] bpm or more over resting (but under [ceiling] over, which is
// exercise, not a restless night) held for [hold] is level 1; the same stretch
// still going another [hold] later is level 2. It fires at most twice a night,
// whatever the heart rate does in between. Readings further apart than
// [maxGap] break the hold, because time with no reading is not time raised.
//
// ponytail: heart rate and the clock only. The live stream has no motion and
// no phone state, so "lying still with the phone unlocked" is not checked.

class BedtimeGuardWatch {
  BedtimeGuardWatch({
    this.window = const Duration(hours: 3),
    this.hold = const Duration(minutes: 10),
    this.maxGap = const Duration(minutes: 2),
    this.margin = 15,
    this.ceiling = 45,
  });

  final Duration window;
  final Duration hold;
  final Duration maxGap;
  final int margin;
  final int ceiling;

  DateTime? _night; // the bedtime instant the current night is keyed on
  DateTime? _since;
  DateTime? _lastAt;
  int _level = 0;
  int _stretch = 0; // alerts already sent in the current unbroken stretch

  /// The bedtime instant the alert budget is keyed on, and the level reached.
  DateTime? get night => _night;
  int get level => _level;

  /// Puts back a budget saved before a restart, so a relaunch inside the same
  /// night cannot hand out the two alerts again.
  void restore(DateTime night, int level) {
    _night = night;
    _level = level;
    _stretch = 0;
  }

  /// 0 when nothing should happen, else the level (1 or 2) to fire now.
  /// [bedtimeMin] is minutes after local midnight. [busy] is true during a
  /// workout, which is never a restless night.
  int onTick(
    DateTime now, {
    required int? hr,
    required int? restingHr,
    required num? bedtimeMin,
    bool busy = false,
  }) {
    if (bedtimeMin == null || restingHr == null) return 0;
    final start = _latestBedtime(now, bedtimeMin.round() % 1440);
    if (now.difference(start) > window) return 0;
    // Keyed on the calendar day of the bedtime, so a usual bedtime that drifts
    // a few minutes mid-window does not hand out a fresh alert budget.
    final n = _night;
    if (n == null || n.year != start.year || n.month != start.month || n.day != start.day) {
      _night = start;
      _since = null;
      _level = 0;
      _stretch = 0;
    }
    // No reading on this tick (a sensor that reports less often than the
    // timer ticks) judges nothing; only a real silence longer than [maxGap]
    // between readings breaks the hold.
    if (hr == null || hr <= 0) return 0;
    final last = _lastAt;
    _lastAt = now;
    if (last != null && now.difference(last) > maxGap) {
      _since = null;
      _stretch = 0;
    }
    final raised = !busy &&
        hr >= restingHr + margin &&
        hr < restingHr + ceiling;
    if (!raised) {
      _since = null;
      _stretch = 0;
      return 0;
    }
    if (_since == null) _stretch = 0;
    _since ??= now;
    if (_level < 2 && now.difference(_since!) >= hold * (_stretch + 1)) {
      _stretch++;
      return ++_level;
    }
    return 0;
  }

  /// Whether [now] is inside the guarded stretch after the usual bedtime. The
  /// app holds the heart-rate stream only while this is true.
  bool inWindow(DateTime now, num? bedtimeMin) =>
      bedtimeMin != null &&
      now.difference(_latestBedtime(now, bedtimeMin.round() % 1440)) <= window;

  /// The most recent bedtime instant at or before [now].
  static DateTime _latestBedtime(DateTime now, int min) {
    var d = DateTime(now.year, now.month, now.day, min ~/ 60, min % 60);
    if (d.isAfter(now)) {
      d = DateTime(now.year, now.month, now.day - 1, min ~/ 60, min % 60);
    }
    return d;
  }
}

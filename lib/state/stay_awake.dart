// stay_awake.dart: PURE policy for "Stay awake" mode. Is the wearer drifting
// toward sleep, and how hard should the band push?
//
// The user arms it while awake, so the first [calibrateFor] of heart rate
// sets the awake level (its median). After that a heart rate that stays at
// least [drop] bpm under that level for [holdFor], and (when a resting heart
// rate is known) within [restMargin] bpm of resting, is drowsy. A drowsy
// stretch climbs a ladder: level 1 at once, level 2 after [stepEvery] more,
// level 3 after another [stepEvery]. A heart rate back above the awake level
// minus [recover] for [holdFor] starts the ladder over.
//
// ponytail: heart rate only. The live stream has no motion for a still wrist,
// so this reads "heart rate sank" and not "heart rate sank while still".

class StayAwakeWatch {
  StayAwakeWatch({
    required this.armedAt,
    this.restingHr,
    this.calibrateFor = const Duration(minutes: 10),
    this.holdFor = const Duration(seconds: 90),
    this.stepEvery = const Duration(minutes: 2),
    this.drop = 8,
    this.recover = 4,
    this.restMargin = 15,
  });

  final DateTime armedAt;
  final int? restingHr;
  final Duration calibrateFor;
  final Duration holdFor;
  final Duration stepEvery;
  final int drop;
  final int recover;
  final int restMargin;

  final List<int> _calib = [];
  int? _awake;
  DateTime? _lowSince;
  DateTime? _highSince;
  DateTime? _nextStep;
  DateTime? _lastAt;
  DateTime? _calStart;
  int _level = 0;

  /// Fewest readings that make a baseline; fewer restarts the calibration.
  static const _minCalib = 60;

  /// A silence longer than this between readings breaks any hold.
  static const _maxGap = Duration(seconds: 3);

  /// The ladder level reached so far (0 once a recovery reset it).
  int get level => _level;

  /// The awake heart rate once calibrated, else null.
  int? get awakeHr => _awake;

  /// 0 when nothing should happen on this tick, else the ladder level (1..3)
  /// to fire now.
  int onTick(DateTime now, int? hr) {
    if (hr == null || hr <= 0) {
      // Seconds with no reading do not count toward either hold.
      _lowSince = null;
      _highSince = null;
      _lastAt = null;
      return 0;
    }
    final last = _lastAt;
    _lastAt = now;
    if (last != null && now.difference(last) > _maxGap) {
      _lowSince = null;
      _highSince = null;
    }
    if (_awake == null) {
      _calStart ??= armedAt;
      if (now.difference(_calStart!) >= calibrateFor) {
        // A window with almost no readings is no baseline: start it over.
        if (_calib.length < _minCalib) {
          _calib.clear();
          _calStart = now;
        } else {
          final s = [..._calib]..sort();
          _awake = s[s.length ~/ 2];
        }
        return 0;
      }
      _calib.add(hr);
      return 0;
    }
    final base = _awake!;
    final rest = restingHr;
    final low = hr <= base - drop && (rest == null || hr <= rest + restMargin);
    if (!low) {
      _lowSince = null;
      // Between "low" and "recovered" the recovery hold does not run.
      if (hr <= base - recover) _highSince = null;
      if (hr > base - recover) {
        _highSince ??= now;
        if (_level > 0 && now.difference(_highSince!) >= holdFor) {
          _level = 0;
          _nextStep = null;
        }
      }
      return 0;
    }
    _highSince = null;
    _lowSince ??= now;
    if (now.difference(_lowSince!) < holdFor) return 0;
    if (_level == 0) {
      _level = 1;
      _nextStep = now.add(stepEvery);
      return 1;
    }
    if (_level < 3 && !now.isBefore(_nextStep!)) {
      _level++;
      _nextStep = now.add(stepEvery);
      return _level;
    }
    return 0;
  }
}

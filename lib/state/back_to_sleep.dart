// back_to_sleep.dart: PURE policy. After the band alarm fired, did the wearer
// drift back to sleep?
//
// Fed once per second from the fire. The baseline is the lowest heart rate in
// the first [baselineFor] after the fire: the band was asleep until it buzzed,
// so that is as close to a sleeping heart rate as the live stream gets. From
// [startAfter] on, a heart rate that stays within [margin] bpm of the baseline
// for [calmFor] counts as back asleep and asks for another buzz. It asks at
// most [maxBuzzes] times, and gives up [window] after the fire.
//
// ponytail: heart rate only. The live stream carries no motion once the alarm
// is over, so someone lying awake and calm looks the same as someone asleep.
// The cap on buzzes is what bounds the annoyance.

class BackToSleepWatch {
  BackToSleepWatch({
    required this.firedAt,
    this.baselineFor = const Duration(seconds: 20),
    this.startAfter = const Duration(minutes: 2),
    this.calmFor = const Duration(minutes: 3),
    this.window = const Duration(minutes: 30),
    this.margin = 5,
    this.maxBuzzes = 3,
  });

  final DateTime firedAt;
  final Duration baselineFor;
  final Duration startAfter;
  final Duration calmFor;
  final Duration window;
  final int margin;
  final int maxBuzzes;

  int? _baseline;
  DateTime? _calmSince;
  DateTime? _lastAt;
  int _buzzes = 0;

  /// A silence longer than this between readings breaks the calm run.
  static const _maxGap = Duration(seconds: 3);

  /// True once the watch has nothing left to do.
  bool done(DateTime now) =>
      _buzzes >= maxBuzzes || now.difference(firedAt) > window;

  /// True on the tick that should buzz the band again.
  bool onTick(DateTime now, int? hr) {
    if (done(now)) return false;
    if (hr == null || hr <= 0) {
      // Seconds with no reading are not calm seconds.
      _calmSince = null;
      _lastAt = null;
      return false;
    }
    final last = _lastAt;
    _lastAt = now;
    if (last != null && now.difference(last) > _maxGap) _calmSince = null;
    final since = now.difference(firedAt);
    if (since < baselineFor) {
      final b = _baseline;
      if (b == null || hr < b) _baseline = hr;
      return false;
    }
    final base = _baseline;
    if (base == null || since < startAfter) return false;
    if (hr > base + margin) {
      _calmSince = null;
      return false;
    }
    _calmSince ??= now;
    if (now.difference(_calmSince!) < calmFor) return false;
    _calmSince = null;
    _buzzes++;
    return true;
  }
}

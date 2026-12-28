// The waking side of the overnight HR dip: the waking day BEFORE the sleep, so
// the figure is complete when the user wakes and does not move afterwards.
// Exercise is left out (edge: an active day must not read as a deeper dip).

import 'dart:math' as math;

import 'substrate.dart';

/// A minute whose mean acceleration is this far from 1 g is moving, and its HR
/// is not a resting baseline. ~100 mg is the wrist moderate-activity cut
/// (Hildebrand et al. 2014, Med Sci Sports Exerc 46:1816).
const double kDipMovingEnmoG = 0.1;

/// `[from, to)` of the waking day before the sleep that began at [onsetSec]:
/// from the previous morning's wake. Without a usable one, from noon of the
/// previous day.
// ponytail: the noon fallback is wrong for a shift worker whose previous sleep
// was never scored; use their typical wake time if that shows up.
(int, int) dipBaselineWindow({
  required int? previousWakeSec,
  required int dayStartSec,
  required int onsetSec,
}) {
  final usable = previousWakeSec != null &&
      previousWakeSec < onsetSec &&
      previousWakeSec > onsetSec - 86400;
  return (usable ? previousWakeSec : dayStartSec - 43200, onsetSec);
}

/// On-skin HR samples of [s] inside `[from, to)`, minus saved workouts
/// ([workouts], `(start, end)`) and moving minutes. A second with no usable
/// accelerometer reading does not count as movement.
List<int> dipBaselineHr(
  Substrate s,
  (int, int) window,
  List<(int, int)> workouts,
) {
  final (from, to) = window;
  final sum = <int, double>{};
  final n = <int, int>{};
  for (var i = 0; i < s.tsSec.length; i++) {
    if (!s.accelPresentAt(i)) continue;
    final m = s.tsSec[i] ~/ 60;
    final g = math.sqrt(
        s.ax[i] * s.ax[i] + s.ay[i] * s.ay[i] + s.az[i] * s.az[i]);
    sum[m] = (sum[m] ?? 0) + math.max(0.0, g - 1);
    n[m] = (n[m] ?? 0) + 1;
  }
  return [
    for (var i = 0; i < s.tsSec.length; i++)
      if (s.hr[i] > 0 &&
          s.tsSec[i] >= from &&
          s.tsSec[i] < to &&
          !workouts.any((w) => s.tsSec[i] >= w.$1 && s.tsSec[i] <= w.$2) &&
          (sum[s.tsSec[i] ~/ 60] ?? 0) <=
              kDipMovingEnmoG * (n[s.tsSec[i] ~/ 60] ?? 1))
        s.hr[i],
  ];
}

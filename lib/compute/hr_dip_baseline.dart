// The waking side of the overnight HR dip: the waking day BEFORE the sleep, so
// the figure is complete when the user wakes and does not move afterwards.
// Exercise is left out (edge: an active day must not read as a deeper dip).

import 'substrate.dart';

/// Fewer still waking minutes than this are not a waking day. Without it a
/// band put on in the evening is judged on the last minutes lying in bed.
/// Minutes with any kept HR, not seconds of it: a device that reports HR every
/// few seconds has a waking day too.
// ponytail: an hour is a judgement, not a published cut; revisit if real days
// lose their dip to it.
const int kDipMinStillMinutes = 60;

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
/// ([workouts], `(start, end)`) and moving minutes ([Substrate.movingMinutes]).
/// A second with no usable accelerometer reading does not count as movement.
/// Empty when they fall in under [kDipMinStillMinutes] different minutes.
List<int> dipBaselineHr(
  Substrate s,
  (int, int) window,
  List<(int, int)> workouts,
) {
  final (from, to) = window;
  final moving =
      s.movingMinutes(
              skip: (t) => t < from || t >= to, adjacentOnly: true) ??
          const <int>{};
  final kept = [
    for (var i = 0; i < s.tsSec.length; i++)
      if (s.hr[i] > 0 &&
          s.tsSec[i] >= from &&
          s.tsSec[i] < to &&
          !workouts.any((w) => s.tsSec[i] >= w.$1 && s.tsSec[i] <= w.$2) &&
          !moving.contains(s.tsSec[i] ~/ 60))
        i,
  ];
  final minutes = {for (final i in kept) s.tsSec[i] ~/ 60}.length;
  return minutes < kDipMinStillMinutes
      ? const []
      : [for (final i in kept) s.hr[i]];
}

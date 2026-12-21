// sleep_ring_model.dart — what the Home sleep ring says and draws, as data.
//
// PURE. No clock, no I/O, no widgets, no l10n: the ring turns this into shapes
// and strings. Kept apart so every rule below is a fixed-input unit test.
//

/// The owner's explicit default target: 5 cycles + 30 min. Used ONLY when no
/// learned need exists, and always labelled as a default where it is shown.
const int kDefaultSleepTargetMin = 480;

enum SleepArcKind { deep, rem, light, awake, solid }

/// One night's stage totals, minutes. Null means the pipeline had no figure.
class SleepStageMin {
  final int? deep, rem, light, awake;
  const SleepStageMin({this.deep, this.rem, this.light, this.awake});
}

/// One contiguous arc of the ring: [fraction] of the FULL circle.
class SleepArc {
  final SleepArcKind kind;
  final double fraction;
  const SleepArc(this.kind, this.fraction);
}

class SleepRingModel {
  final List<SleepArc> arcs;
  final int targetMin;
  final bool targetIsDefault;

  /// Minutes asleep.
  final int asleepMin;

  /// Whole percent of [targetMin].
  final int pct;

  const SleepRingModel({
    required this.arcs,
    required this.targetMin,
    required this.targetIsDefault,
    required this.asleepMin,
    required this.pct,
  });

  /// Total sweep of the ring in laps, at most 1.0 (a full circle).
  double get sweep => arcs.fold(0.0, (a, e) => a + e.fraction);
}

/// The scored night as a ring: the target (learned need, else the flagged 8 h
/// default), the percent of it, and the stage arcs.
SleepRingModel sleepRingModel({
  required num durationMin,
  SleepStageMin? stages,
  num? needMin,
}) {
  final learnedNeed = needMin != null && needMin.isFinite && needMin.round() > 0;
  final target = learnedNeed ? needMin.round() : kDefaultSleepTargetMin;
  return _slept(durationMin, stages, target, !learnedNeed);
}

SleepRingModel _slept(
    num durationMin, SleepStageMin? stages, int target, bool isDefault) {
  final asleep = durationMin.round();
  final asleepFrac = asleep / target;
  final pct = (asleepFrac * 100).round();
  // The ring stops at one lap: a second lap drawn on the first hid Deep and
  // REM. [SleepRingModel.pct] keeps the real percent, so "138% of 6h 56m"
  // still says the excess.
  final sweep = asleepFrac < 1 ? asleepFrac : 1.0;

  final d = stages?.deep, r = stages?.rem, l = stages?.light;
  final split = d != null && r != null && l != null && d >= 0 && r >= 0 && l >= 0
      ? d + r + l
      : 0;

  final arcs = <SleepArc>[];
  if (split > 0 && asleep > 0) {
    // Stage proportions, including awake, divide the earned sleep sweep.
    // Awake describes the night without adding progress toward the target.
    final awake = stages?.awake;
    final awakeMin = awake != null && awake > 0 ? awake : 0;
    final k = sweep / (split + awakeMin);
    arcs.addAll([
      SleepArc(SleepArcKind.deep, d! * k),
      SleepArc(SleepArcKind.rem, r! * k),
      SleepArc(SleepArcKind.light, l! * k),
    ]);
    if (awakeMin > 0) {
      arcs.add(SleepArc(SleepArcKind.awake, awakeMin * k));
    }
    // Summed in floating point, the stage arcs can land a hair past [sweep]
    // (1.0000000000000002 for 512/108/119 and 182 awake), which `lapsFor`
    // rounds up to a second lap. Take any excess off the last arc.
    for (var i = 0; i < 4; i++) {
      final total = arcs.fold(0.0, (a, e) => a + e.fraction);
      if (total <= sweep) break;
      // The last arc that has any length: a zero one would absorb nothing.
      final at = arcs.lastIndexWhere((a) => a.fraction > 0);
      if (at < 0) break;
      final arc = arcs[at];
      final trimmed = arc.fraction - (total - sweep);
      arcs[at] = SleepArc(arc.kind, trimmed > 0 ? trimmed : 0.0);
    }
  } else {
    arcs.add(SleepArc(SleepArcKind.solid, sweep));
  }
  return SleepRingModel(
    arcs: arcs,
    targetMin: target,
    targetIsDefault: isDefault,
    asleepMin: asleep,
    pct: pct,
  );
}

// ── Vitals only: the night against your average, not a need ──────────────────

/// How many nights back the average time asleep reaches.
const int kSleepAverageWindow = 28;

/// The mean of [nights] (minutes asleep, each night before the one shown), or
/// null under [minNights] of them: no average yet is said as such, never
/// stood in for by a default.
double? sleepAverageMin(List<double> nights, {required int minNights}) {
  if (nights.isEmpty || nights.length < minNights) return null;
  return nights.reduce((a, b) => a + b) / nights.length;
}

/// The night as a ring against your [averageMin]: a full lap is an average
/// night, with the same stage split and the same one-lap stop as against a
/// need. [SleepRingModel.pct] keeps the real percent, so "112% of your 7h 40m
/// average" still says the excess.
SleepRingModel sleepRingVsAverage({
  required num durationMin,
  SleepStageMin? stages,
  required num averageMin,
}) => _slept(durationMin, stages, averageMin.round(), false);

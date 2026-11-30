// The no-scores gauge: where today's reading sits against YOUR usual range.
//
// An arc with a gap at the bottom. The top centre is your baseline; the arc
// runs out to three of your own spreads either side. Green is usual (|z| <= 1,
// the pipeline's own "in normal range"), blending evenly to red by |z| = 2,
// red beyond. A dot marks today. One-sided gauges (resting HR) stay green on
// the low side: a low resting HR is not a warning.
//
// It is not a score: nothing here weighs one reading against another. It only
// places one number against that number's own history.

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'trend.dart' show kUsualMinDays;

/// Half the arc's sweep: 300 degrees in all, leaving a 60 degree gap at the
/// bottom.
const double kGaugeHalfSweep = 150 * math.pi / 180;

/// The |z| at each end of the arc.
const double kGaugeMaxZ = 3;

/// How far [value] is from the baseline in [baselineBlock], in units of the
/// usual range's half-width (centre ± 1.253 × spread, the same band
/// `UsualRange.fromBaseline` draws). Null when there is no value or no full
/// baseline yet (under [kUsualMinDays] nights): no gauge, never a guess.
double? usualZ(num? value, Object? baselineBlock) {
  if (value == null || baselineBlock is! Map) return null;
  final c = (baselineBlock['baseline'] as num?)?.toDouble();
  final s = (baselineBlock['spread'] as num?)?.toDouble();
  if (c == null || s == null || !c.isFinite || !(s > 0) || !s.isFinite) {
    return null;
  }
  if (baselineNights(baselineBlock) < kUsualMinDays) return null;
  return (value - c) / (1.253 * s);
}

/// Nights folded into the baseline so far, for "N of 14 nights".
int baselineNights(Object? baselineBlock) => baselineBlock is Map
    ? (baselineBlock['n_valid'] as num?)?.toInt() ?? 0
    : 0;

/// The arc's colour at [z]: [good] within usual, an even blend to [bad] by
/// |z| = 2, [bad] beyond. One-sided: below usual is always [good].
Color gaugeColor(double z,
    {required bool twoSided, required Color good, required Color bad}) {
  if (!twoSided && z < 0) return good;
  final a = z.abs();
  if (a <= 1) return good;
  if (a >= 2) return bad;
  return Color.lerp(good, bad, a - 1)!;
}

class BaselineGauge extends CustomPainter {
  final double z;
  final bool twoSided;
  final Color good, bad, track, dot;
  final double stroke;

  BaselineGauge(this.z,
      {required this.twoSided,
      required this.good,
      required this.bad,
      required this.track,
      required this.dot,
      required this.stroke});

  /// Canvas angle for [z], 0 at the top centre.
  static double angleOf(double z) =>
      -math.pi / 2 + z.clamp(-kGaugeMaxZ, kGaugeMaxZ) / kGaugeMaxZ * kGaugeHalfSweep;

  @override
  void paint(Canvas cv, Size s) {
    final r = math.min(s.width, s.height) / 2 - stroke / 2;
    final rect = Rect.fromCircle(center: s.center(Offset.zero), radius: r);
    final start = angleOf(-kGaugeMaxZ);

    cv.drawArc(
        rect,
        start,
        2 * kGaugeHalfSweep,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round
          ..color = track);

    // ponytail: ~2 degree flat-colour segments, not a SweepGradient — a
    // gradient cannot hold the one-sided rule, and 150 short strokes is cheap.
    const n = 150;
    final step = 2 * kGaugeHalfSweep / n;
    final band = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke;
    for (var i = 0; i < n; i++) {
      final mid = -kGaugeMaxZ + (i + .5) / n * 2 * kGaugeMaxZ;
      band
        ..color = gaugeColor(mid, twoSided: twoSided, good: good, bad: bad)
        ..strokeCap = i == 0 || i == n - 1 ? StrokeCap.round : StrokeCap.butt;
      // A hair of overlap so no seam shows between segments.
      cv.drawArc(rect, start + i * step, step * 1.02, false, band);
    }

    final a = angleOf(z);
    final at = rect.center + Offset(math.cos(a), math.sin(a)) * r;
    cv.drawCircle(at, stroke * .9, Paint()..color = track);
    cv.drawCircle(at, stroke * .65, Paint()..color = dot);
  }

  @override
  bool shouldRepaint(covariant BaselineGauge o) =>
      o.z != z ||
      o.twoSided != twoSided ||
      o.good != good ||
      o.bad != bad ||
      o.track != track ||
      o.dot != dot ||
      o.stroke != stroke;
}

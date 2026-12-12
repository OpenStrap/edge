// The no-scores gauge: where today's reading sits against YOUR usual range.
//
// An arc with a gap at the bottom. The top centre is your baseline; the arc
// runs out to three of your own spreads either side. It is one continuous
// band, like the Sleep ring: green for usual (|z| <= 1, the pipeline's own
// "in normal range"), orange just outside it (to |z| = 2), red well outside.
// At every join the inner piece's round end lies over the outer piece, so
// each rounded end points away from the top, towards the gap. A dot marks
// today. One-sided gauges (resting HR) are green all the way down the low
// side: a low resting HR is not a warning.
//
// It is not a score: nothing here weighs one reading against another. It only
// places one number against that number's own history.

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'skeleton/guide_plot.dart';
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

enum GaugeZone { good, mid, bad }

/// The bars, as (from z, to z, zone), left to right.
List<(double, double, GaugeZone)> gaugeZones({required bool twoSided}) => [
      if (twoSided) ...[
        (-3.0, -2.0, GaugeZone.bad),
        (-2.0, -1.0, GaugeZone.mid),
        (-1.0, 1.0, GaugeZone.good),
      ] else
        (-3.0, 1.0, GaugeZone.good),
      (1.0, 2.0, GaugeZone.mid),
      (2.0, 3.0, GaugeZone.bad),
    ];

/// The colour of the bar under [z]: [good] within usual, [mid] to |z| = 2,
/// [bad] beyond. One-sided: below usual is always [good].
Color gaugeColor(double z,
    {required bool twoSided,
    required Color good,
    required Color mid,
    required Color bad}) {
  if (!twoSided && z < 0) return good;
  final a = z.abs();
  return a <= 1 ? good : (a <= 2 ? mid : bad);
}

class BaselineGauge extends CustomPainter implements GuideRing {
  // A dial: inside a placeholder it is an empty ring track, like [Ring].
  @override
  Color get guideLineColor => good;

  final double z;
  final bool twoSided;
  final Color good, mid, bad;

  /// The card colour: the dot's centre and the halo that lifts it off the bar.
  final Color dot;
  final double stroke;

  /// The usual range's low and high, written just inside the arc at the ends
  /// of the usual zone (z = ±1), so the colours have numbers. Null draws none.
  final (String, String)? range;
  final TextStyle? labelStyle;

  BaselineGauge(this.z,
      {required this.twoSided,
      required this.good,
      required this.mid,
      required this.bad,
      required this.dot,
      required this.stroke,
      this.range,
      this.labelStyle});

  /// Canvas angle for [z], 0 at the top centre.
  static double angleOf(double z) =>
      -math.pi / 2 + z.clamp(-kGaugeMaxZ, kGaugeMaxZ) / kGaugeMaxZ * kGaugeHalfSweep;

  @override
  void paint(Canvas cv, Size s) {
    final r = math.min(s.width, s.height) / 2 - stroke / 2;
    if (r <= 0) return;
    final rect = Rect.fromCircle(center: s.center(Offset.zero), radius: r);
    final bar = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    // Outermost zone first, usual last: each piece's round end overlaps the
    // next piece out, so the rounds point to the gap and the band never
    // breaks.
    final zones = gaugeZones(twoSided: twoSided)
      ..sort((a, b) => b.$3.index.compareTo(a.$3.index));
    for (final (from, to, zone) in zones) {
      final a0 = angleOf(from);
      bar.color = switch (zone) {
        GaugeZone.good => good,
        GaugeZone.mid => mid,
        GaugeZone.bad => bad,
      };
      cv.drawArc(rect, a0, angleOf(to) - a0, false, bar);
    }

    // Only where there is room: the 56 pt big-text ring has none, and its
    // caption beside it has the width to say the same thing.
    final range = this.range;
    if (range != null && r >= 30) {
      for (final (lz, text) in [(-1.0, range.$1), (1.0, range.$2)]) {
        final tp = TextPainter(
            text: TextSpan(text: text, style: labelStyle),
            textDirection: TextDirection.ltr)
          ..layout();
        final la = angleOf(lz);
        final lr = r - stroke / 2 - 3 - tp.height / 2 - tp.width / 3;
        final c = rect.center + Offset(math.cos(la), math.sin(la)) * lr;
        tp.paint(cv, c - Offset(tp.width / 2, tp.height / 2));
        tp.dispose();
      }
    }

    final a = angleOf(z);
    final at = rect.center + Offset(math.cos(a), math.sin(a)) * r;
    cv.drawCircle(at, stroke * 1.05, Paint()..color = dot);
    cv.drawCircle(
        at,
        stroke * .8,
        Paint()
          ..color =
              gaugeColor(z, twoSided: twoSided, good: good, mid: mid, bad: bad));
    cv.drawCircle(at, stroke * .4, Paint()..color = dot);
  }

  @override
  bool shouldRepaint(covariant BaselineGauge o) =>
      o.z != z ||
      o.twoSided != twoSided ||
      o.good != good ||
      o.mid != mid ||
      o.bad != bad ||
      o.dot != dot ||
      o.stroke != stroke ||
      o.range != range ||
      o.labelStyle != labelStyle;
}

// The chart painters.
//
// Two rules run through this file and neither is negotiable.
//
// 1. NOTHING IN HERE INVENTS DATA. The prototype these are ported from seeded
//    a `Random` inside several painters so the design could be seen without a
//    band attached. That is exactly the failure mode the honesty contract
//    exists to prevent, so every painter now takes the series it draws. A
//    painter given an empty series draws nothing and the screen shows a
//    `StatusCard` — it never draws a plausible-looking line.
//
// 2. A CHART WITHOUT AN AXIS IS A SHAPE. Every painter that maps a value to a
//    height takes an optional [AxisSpec]. Given one it uses exactly that
//    mapping — no padding, no auto-extent — so the gridlines and tick labels
//    `ChartFrame` prints are the same scale the curve was drawn against, and
//    two charts side by side are comparable. Without one it falls back to
//    auto-scaling its own min/max, which is fine for a sparkline and a lie
//    anywhere a number is being read off the picture.
//
// 3. A GAP IS A GAP. A sample that is `null` — or non-finite — means no
//    measurement exists at that position, and every painter here breaks its
//    path there rather than drawing a segment across it. A line joining 4 Aug
//    to 11 Aug asserts a week that was never measured, which is a fabrication
//    and not a rendering choice.
//
//    The x position of a sample is its INDEX, so the caller owns the time
//    base. Hand these painters a DENSE series — one entry per day, per minute,
//    per epoch, with `null` in the holes — and x is linear in time for free,
//    which is also what lets `ChartFrame.xLabels` describe a real date range.
//    A ragged "only the days we have a row for" list is what produces the
//    fabrication, and no parameter here can rescue one.
//
// 4. EVERY PAINTER THAT CAN RECEIVE A LONG SERIES DOWNSAMPLES. A night of
//    1 Hz data is ~30 000 points on a ~350 pt wide chart. The old UI handed
//    all 30 000 to `Path`, which is ~85 segments per physical pixel: invisible
//    work, visible jank. [minMaxColumns] reduces to at most two points per
//    horizontal pixel — the column's minimum and maximum, in time order — so
//    the drawn envelope is pixel-identical to the full series and every spike
//    survives. Naive stride decimation would drop them.

import 'skeleton/guide_plot.dart';
import '../l10n/app_localizations.dart';
import '../l10n/decimal_text.dart';
import '../state/locale_controller.dart';
import 'ring_bar.dart';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show PointMode;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'theme.dart';

/// Reduce [d] to at most two points per horizontal pixel: the minimum and the
/// maximum inside each column, emitted in the order they occur so the polyline
/// never travels backwards in time.
///
/// [width] is the paint width in logical pixels. [y] maps a sample value to a
/// canvas y. Series short enough to be drawn honestly (≤ 2 samples per column)
/// come back untouched.
///
/// This is the shared implementation — anything in lib/ui2 that turns a
/// `List<double>` into a path goes through it.
List<Offset> minMaxColumns(
  List<double> d,
  double width,
  double Function(double value) y,
) {
  final n = d.length;
  if (n == 0 || width <= 0) return const [];
  if (n == 1) return [Offset(0, y(d[0]))];

  double x(int i) => i / (n - 1) * width;

  final cols = width.floor().clamp(1, n);
  if (n <= cols * 2) {
    return [for (var i = 0; i < n; i++) Offset(x(i), y(d[i]))];
  }

  final out = <Offset>[];
  for (var c = 0; c < cols; c++) {
    final lo = (c * n / cols).floor();
    final hi = ((c + 1) * n / cols).ceil().clamp(lo + 1, n);
    var loI = lo, hiI = lo;
    for (var i = lo + 1; i < hi; i++) {
      if (d[i] < d[loI]) loI = i;
      if (d[i] > d[hiI]) hiI = i;
    }
    final first = loI < hiI ? loI : hiI;
    final second = loI < hiI ? hiI : loI;
    out.add(Offset(x(first), y(d[first])));
    if (second != first) out.add(Offset(x(second), y(d[second])));
  }
  return out;
}

/// [minMaxColumns] for a series that can have holes.
///
/// Returns one run of points per unbroken stretch of real samples, in order,
/// with x measured across the WHOLE series — so the runs keep their true
/// spacing and the space between them is the gap. `null` and non-finite are
/// both holes.
///
/// A run of one is a sample with no neighbours: a polyline cannot show it, so
/// the painter draws a dot. Anything in lib/ui2 that draws a series which may
/// be missing days goes through this rather than through [minMaxColumns].
List<List<Offset>> minMaxRuns(
  List<double?> d,
  double width,
  double Function(double value) y,
) {
  final n = d.length;
  if (n == 0 || width <= 0) return const [];
  bool real(int i) {
    final v = d[i];
    return v != null && v.isFinite;
  }

  final runs = <List<Offset>>[];
  var i = 0;
  while (i < n) {
    if (!real(i)) {
      i++;
      continue;
    }
    var j = i;
    while (j < n && real(j)) {
      j++;
    }
    final x0 = n == 1 ? 0.0 : i / (n - 1) * width;
    if (j - i == 1) {
      runs.add([Offset(x0, y(d[i]!))]);
    } else {
      // The run's own width is its share of the whole, so column x inside the
      // run and index x across the series are the same number.
      final w = (j - i - 1) / (n - 1) * width;
      final seg = [for (var k = i; k < j; k++) d[k]!];
      runs.add([
        for (final o in minMaxColumns(seg, w, y)) Offset(x0 + o.dx, o.dy),
      ]);
    }
    i = j;
  }
  return runs;
}

/// ── THE Y AXIS ────────────────────────────────────────────────────────────
///
/// One object, shared by the painter that draws the curve and the [ChartFrame]
/// that prints the numbers beside it. Passing it to only one of the two is the
/// bug it exists to prevent.
///
/// [format] is what makes a duration axis print `7h 30m` and a heart-rate axis
/// print `56` without either of them needing a special painter — see [axisInt],
/// [axisHm] and [axisFixed] for the three that cover almost everything.
class AxisSpec {
  final double min, max;

  /// Gridline count, INCLUDING both ends. 3 → min, midpoint, max.
  final int ticks;

  final String Function(double) format;

  const AxisSpec({
    required this.min,
    required this.max,
    this.ticks = 3,
    required this.format,
  });

  /// Where [v] sits on the axis: 0 at [min], 1 at [max]. Clamped, so a sample
  /// outside the axis lands on the edge instead of off the canvas — the axis
  /// the user is reading stays the axis that was drawn.
  double t(double v) =>
      max - min <= 0 ? 0 : ((v - min) / (max - min)).clamp(0.0, 1.0);

  /// Tick values top-first, so the list is in the order the labels are stacked.
  List<double> get tickValues {
    final n = ticks < 2 ? 2 : ticks;
    return [for (var i = 0; i < n; i++) max - (max - min) * i / (n - 1)];
  }

  /// An axis over real data, rounded out to a step a human would choose —
  /// 0/25/50, not 3.7/28.4/53.1. Returns null for an empty series, which is the
  /// signal to render [ChartFrame]'s empty state rather than an empty axis.
  ///
  /// This is here so that three screens plotting the same metric cannot each
  /// invent a slightly different scale.
  static AxisSpec? of(
    Iterable<double> d, {
    int ticks = 3,
    String Function(double) format = axisInt,
    double? floor,
    double? ceil,
    double? step,
  }) {
    // Non-finite in, no axis out. A NaN silently loses every comparison below,
    // so it would leave the axis looking reasonable while the sample it came
    // from punches an invisible hole in the line; an infinity used to spin the
    // step loop forever, which is a frozen UI on the main isolate.
    final v = [for (final x in d) if (x.isFinite) x];
    if (v.isEmpty) return null;
    final n = ticks < 2 ? 2 : ticks;
    // NB: `min`/`max` are fields on this class, so dart:math's are shadowed
    // here — reduce explicitly rather than silently passing a double.
    var lo = v.reduce((a, b) => a < b ? a : b),
        hi = v.reduce((a, b) => a > b ? a : b);
    // [floor] / [ceil] EXTEND the axis to include a meaningful anchor — pass
    // `floor: 0` for anything where zero is the real baseline. They never crop
    // the data.
    if (floor != null && floor.isFinite && floor < lo) lo = floor;
    if (ceil != null && ceil.isFinite && ceil > hi) hi = ceil;
    if (hi - lo < 1e-9) {
      if (hi.abs() < 1e-9) {
        // All zero. A symmetric pad would put negative steps and negative
        // TRIMP on the gridlines; zero belongs on the floor.
        lo = 0;
        hi = 1;
      } else {
        // A flat series still needs a readable band around it, or the line
        // sits on the floor of the chart and reads as "lowest it has ever
        // been". [autoExtent] pads by the same tenth.
        final pad = hi.abs() * .1;
        lo -= pad;
        hi += pad;
      }
    }
    // [step] overrides the rounding for axes whose "nice" numbers are not
    // powers of ten: minutes want 60/120/240, not 250. The rest of the maths
    // is identical, so an override cannot produce uneven ticks.
    var s = step != null && step > 0 && step.isFinite
        ? step
        : _niceStep((hi - lo) / (n - 1));
    // A gridline has to sit on a number its own label can say. `axisInt`
    // cannot print 55.5, so a .5 step over 55…56 drew two gridlines both
    // labelled 56 with the upper one half a step off the value it claimed.
    // Climb the ladder until the step is a whole number of what the format
    // resolves; an unknown format asks for nothing and gets the raw step.
    final q = _labelStep(format);
    for (var i = 0; i < 8 && q > 0 && !_multiple(s, q); i++) {
      s = _niceStep(s * 1.0001);
    }
    final base = (lo / s).floorToDouble() * s;
    // Grow to cover the data in whole steps. Solved, not looped: with an
    // infinity upstream the loop this replaces never returned.
    var grow = ((hi - base) / s - 1e-9).ceil();
    // …and in whole TICKS, not just whole steps: 3 steps across 3 gridlines
    // puts the middle one at 1.5 steps, which is the same off-grid label
    // again (52…57 stepped by 2.5 labelled its middle line 54 at 53.75).
    final gap = n - 1;
    if (grow < gap) grow = gap;
    grow = ((grow + gap - 1) ~/ gap) * gap;
    return AxisSpec(
        min: base, max: base + grow * s, ticks: n, format: format);
  }

  static bool _multiple(double a, double b) =>
      ((a / b) - (a / b).roundToDouble()).abs() < 1e-9;

  /// The finest gap a label format can state, or 0 if we do not know. Anything
  /// finer prints a gridline the label does not name.
  static double _labelStep(String Function(double) f) =>
      f == axisInt || f == axisHm
          ? 1
          : (f == axisFixed || f == axisFixedOrInt
              ? .1
              : (f == axisFixed2 ? .01 : 0));

  /// 1 · 2 · 2.5 · 5 · 10 × a power of ten — the steps that produce labels
  /// people read without thinking.
  static double _niceStep(double raw) {
    if (raw <= 0 || !raw.isFinite) return 1;
    final mag = pow(10, (log(raw) / ln10).floor()).toDouble();
    for (final m in const [1.0, 2.0, 2.5, 5.0]) {
      if (raw <= m * mag) return m * mag;
    }
    return 10 * mag;
  }

  @override
  bool operator ==(Object other) =>
      other is AxisSpec &&
      other.min == min &&
      other.max == max &&
      other.ticks == ticks &&
      other.format == format;

  @override
  int get hashCode => Object.hash(min, max, ticks, format);
}

/// `56`, `-3`. The default.
String axisInt(double v) => v.round().toString();

/// `7h 30m`, `45m`, `8h` — for an axis measured in MINUTES.
String axisHm(double minutes) {
  final t = minutes.round(), h = t ~/ 60, m = t % 60;
  final l = lookupAppLocalizations(
    Locale(LocaleController.displayLanguageCode),
  );
  if (h == 0) return l.supplementMinutesValue('$m');
  return m == 0
      ? l.supplementHoursValue('$h')
      : l.supplementHoursMinutesValue('$h', '$m');
}

/// One decimal — skin temperature, kilograms, pace.
String axisFixed(double v) => displayFixed(v, 1);

/// Two decimals, for a 0-1 ratio.
String axisFixed2(double v) => displayFixed(v, 2);

/// [axisInt] when the number is whole enough to be read that way, [axisFixed]
/// otherwise. For prose rather than for a gridline: a spoken summary has no
/// caller-chosen format to borrow when the chart was drawn without an axis,
/// and "zero point three degrees" must not become "zero".
String axisFixedOrInt(double v) =>
    (v - v.roundToDouble()).abs() < .05 ? axisInt(v) : axisFixed(v);

/// Smoothing is only honest below this many points. Above it the polyline is
/// already sub-pixel and a cubic through min/max pairs invents overshoot that
/// is not in the data.
const _kSmoothMax = 120;

/// The axis-less fallback, shared by every painter that has one so there is
/// exactly one of it. Null when nothing finite is in the series.
///
/// It agrees with [AxisSpec.of] on the two cases that used to differ: a flat
/// series gets a band AROUND it — a stable week is stable, not "lowest ever
/// recorded" pinned to the floor of the card — and a flat ZERO series keeps
/// zero on the floor, where it belongs.
({double min, double range})? autoExtent(List<double?> d) {
  double? mn, mx;
  for (final v in d) {
    if (v == null || !v.isFinite) continue;
    if (mn == null || v < mn) mn = v;
    if (mx == null || v > mx) mx = v;
  }
  if (mn == null) return null;
  if ((mx! - mn).abs() >= 1e-6) return (min: mn, range: mx - mn);
  if (mn.abs() < 1e-9) return (min: 0.0, range: 1.0);
  final pad = mn.abs() * .1;
  return (min: mn - pad, range: pad * 2);
}

/// One polyline through [pts]. Smoothing is only honest below [_kSmoothMax] —
/// above it a cubic through min/max pairs invents overshoot.
Path _polyline(List<Offset> pts, {required bool smooth}) {
  final p = Path()..moveTo(pts.first.dx, pts.first.dy);
  for (var i = 1; i < pts.length; i++) {
    final a = pts[i - 1], b = pts[i];
    if (smooth) {
      final m = (a.dx + b.dx) / 2;
      p.cubicTo(m, a.dy, m, b.dy, b.dx, b.dy);
    } else {
      p.lineTo(b.dx, b.dy);
    }
  }
  return p;
}

/// The trend line. Sparkline in a row, hero curve in a card.
///
/// [d] is DENSE and index-ordered: one entry per position on the time base,
/// `null` where nothing was measured. Gaps break the line — see rule 3 at the
/// top of the file.
///
/// [t] is a 0…1 draw-in progress — pass `animate(context, t)` so reduced
/// motion lands on a fully drawn chart instead of a partial one.
class LineChart extends CustomPainter implements GuidePlot {
  @override
  Color get guideLineColor => color;
  final List<double?> d;
  final Color color;
  final bool dots;
  final double t;

  /// A filled area reads as a quantity measured from a baseline, so it is only
  /// drawn when there is an [axis] to say what that baseline is. Asked for
  /// without one it is dropped: the fallback anchors to the series minimum,
  /// which turns a 58→60 bpm week into a full-card mountain — the banned
  /// truncated-axis form with the truncation hidden.
  final bool fill;

  /// [dotInk] is the knockout at the centre of the head dot; pass the surface
  /// the chart sits on. Defaults to nothing, which draws a solid dot.
  final Color? dotInk;

  /// The shared scale. Given one, the curve is drawn edge to edge against
  /// exactly the axis the frame labels — no 14% breathing room, because a
  /// gridline that says 60 has to be where 60 is. Without one the chart
  /// auto-scales, which is correct for a sparkline and nothing else.
  final AxisSpec? axis;

  /// The selected slot as a 0…1 position across the chart. Null means the
  /// chart is not selected and no cursor is drawn.
  final double? selectedX;

  LineChart(this.d, this.color,
      {bool fill = true,
      this.dots = false,
      this.t = 1,
      this.dotInk,
      this.axis,
      this.selectedX})
      : fill = fill && axis != null;

  @override
  void paint(Canvas cv, Size s) {
    if (d.length < 2 || s.width <= 0) return;
    final a = axis;
    final e = a == null ? autoExtent(d) : null;
    if (a == null && e == null) return; // nothing finite to draw
    final pad = s.height * .14;
    double y(double v) => a != null
        ? s.height - a.t(v) * s.height
        : s.height - pad - (v - e!.min) / e.range * (s.height - pad * 2);

    final runs = minMaxRuns(d, s.width, y);
    var left = runs.fold<int>(0, (n, r) => n + r.length);
    left = (left * t.clamp(0, 1)).round();
    final smooth = d.length <= _kSmoothMax;
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = color;

    Offset? head;
    for (final run in runs) {
      if (left <= 0) break;
      final pts = run.length <= left ? run : run.sublist(0, left);
      left -= pts.length;
      head = pts.last;
      if (pts.length == 1) {
        // A measurement with gaps on both sides. A polyline cannot show it and
        // dropping it would make an every-other-day series draw nothing.
        cv.drawCircle(pts.first, 1.8, Paint()..color = color);
        continue;
      }
      final path = _polyline(pts, smooth: smooth);
      if (fill) {
        final f = Path.from(path)
          ..lineTo(pts.last.dx, s.height)
          ..lineTo(pts.first.dx, s.height)
          ..close();
        cv.drawPath(
          f,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                color.withValues(alpha: .24),
                color.withValues(alpha: 0)
              ],
            ).createShader(Offset.zero & s),
        );
      }
      cv.drawPath(path, stroke);
    }

    final x = selectedX?.clamp(0.0, 1.0);
    if (x != null) {
      cv.drawLine(
        Offset(s.width * x, 0),
        Offset(s.width * x, s.height),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = color.withValues(alpha: .72),
      );
    }

    if (dots && head != null) {
      cv.drawCircle(head, 4.5, Paint()..color = color);
      // The prototype knocked this out in hard white, which is a hole in a
      // dark card. It knocks out the surface it is drawn on.
      if (dotInk != null) cv.drawCircle(head, 2, Paint()..color = dotInk!);
    }
  }

  @override
  bool shouldRepaint(covariant LineChart o) =>
      o.d != d || o.t != t || o.color != color || o.axis != axis ||
      o.fill != fill || o.selectedX != selectedX;
}

/// Discrete buckets — days of a week, minutes in a zone.
///
/// [d] is dense like [LineChart.d]: a `null` bucket was never measured and no
/// bar is drawn for it, which is a hole in the row rather than a zero.
class Bars extends CustomPainter implements GuidePlot {
  @override
  Color get guideLineColor => color;
  final List<double?> d;
  final Color color;
  final int highlight;
  final double t;

  /// The shared scale. Bars start at zero, or at [AxisSpec.min] when that is
  /// above zero, and a negative value hangs below the baseline. Without
  /// it every bar chart normalises to its OWN tallest bar, so a 40-minute week
  /// and a 400-minute week draw the identical picture.
  final AxisSpec? axis;

  // No track colour: nothing is drawn behind a bar. A missing bucket is a gap
  // in the row and a real zero gets the 2 pt floor below, which is the whole
  // absence channel.
  /// Per-bar ink from the bar's own value, for bars coloured by what the value
  /// MEANS (a recovery bar in its band's colour). Null paints every bar
  /// [color]. Applied after aggregation, so a merged column takes the colour
  /// of the value it draws: its MAX. Where bars would be under 3 pt and days
  /// merge, a low day sharing a column with a high one takes the high one's
  /// colour. Not reached at phone width for 90 days.
  final Color Function(double v)? colorOf;

  Bars(this.d, this.color,
      {this.highlight = -1, this.t = 1, this.axis, this.colorOf});

  /// Column maxima over a series with holes: a column of nothing stays nothing.
  /// A PEAK is right for a rate and wrong for anything additive.
  static List<double?> _columns(List<double?> d, int cols) {
    final n = d.length;
    if (cols <= 0 || n <= cols) return d;
    return [
      for (var c = 0; c < cols; c++)
        () {
          final lo = (c * n / cols).floor();
          final hi = ((c + 1) * n / cols).ceil().clamp(lo + 1, n);
          double? m;
          for (var i = lo; i < hi; i++) {
            final v = d[i];
            if (v == null || !v.isFinite) continue;
            if (m == null || v > m) m = v;
          }
          return m;
        }(),
    ];
  }

  @override
  void paint(Canvas cv, Size s) {
    if (d.isEmpty || s.width <= 0) return;
    // A bar narrower than ~2pt is not a bar. Aggregate to what fits.
    final v = _columns(d, (s.width / 3).floor().clamp(1, d.length));
    final a = axis;
    // A bar is drawn from the canvas floor, so its baseline is already zero —
    // the auto-scale only needs the tallest bar, and [autoExtent]'s centred
    // band would be the wrong shape here.
    var mx = 0.0;
    if (a == null) {
      for (final x in v) {
        if (x != null && x.isFinite && x > mx) mx = x;
      }
      if (mx <= 0) return;
    }
    // Zero clamps to the canvas floor on an axis that does not go below it.
    final zero = a?.t(0) ?? 0.0;
    final base = s.height * (1 - zero);
    final bw = s.width / v.length;
    // An aggregated axis can no longer address the caller's index, so the
    // highlight is dropped rather than pointed at the wrong bar.
    final hl = v.length == d.length ? highlight : -1;
    for (var i = 0; i < v.length; i++) {
      final value = v[i];
      if (value == null || !value.isFinite) continue;
      final h = (a == null ? value / mx : a.t(value) - zero) *
          s.height *
          t.clamp(0, 1);
      if (!h.isFinite) continue;
      // A 2pt floor so a near-zero bar is still visible — grown DOWN from its
      // own top, or the bar hangs below the canvas floor and a zero and a
      // tiny value draw identically.
      final below = a != null && h < 0;
      final bh = max(below ? -h : h, 2.0);
      final top = below ? base : max(0.0, base - bh);
      cv.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(i * bw + bw * .2, top, bw * .6, bh),
          const Radius.circular(3),
        ),
        Paint()
          ..color = (hl < 0 || i == hl)
              ? (colorOf?.call(value) ?? color)
              : (colorOf?.call(value) ?? color).withValues(alpha: .35),
      );
    }
  }

  @override
  bool shouldRepaint(covariant Bars o) =>
      o.d != d ||
      o.t != t ||
      o.highlight != highlight ||
      o.axis != axis ||
      o.color != color;
}

/// [Bars] with each bar split by heart-rate zone: one slot per day, zone 1 at
/// the bottom and zone 5 on top, each section as tall as its minutes. A null
/// day is a gap; a day of all zeros gets the same 2 pt floor a zero [Bars]
/// gets. Sized for a week, so there is no column merging.
class ZoneStackBars extends CustomPainter implements GuidePlot {
  @override
  Color get guideLineColor => colors.first;

  /// Five minutes per day (zone 1 first), or null for a day with none.
  final List<List<double>?> days;

  /// One colour per zone, already solved for the surface.
  final List<Color> colors;
  final int highlight;
  final double t;
  final AxisSpec? axis;

  ZoneStackBars(this.days, this.colors,
      {this.highlight = -1, this.t = 1, this.axis});

  @override
  void paint(Canvas cv, Size s) {
    if (days.isEmpty || s.width <= 0) return;
    final totals = [
      for (final d in days) d?.fold<double>(0, (a, v) => a + v),
    ];
    var mx = 0.0;
    if (axis == null) {
      for (final x in totals) {
        if (x != null && x.isFinite && x > mx) mx = x;
      }
    }
    final bw = s.width / days.length;
    for (var i = 0; i < days.length; i++) {
      final mins = days[i], total = totals[i];
      if (mins == null || total == null || !total.isFinite) continue;
      final scale = axis == null ? (mx <= 0 ? 0.0 : 1 / mx) : null;
      double hOf(double v) =>
          (scale != null ? v * scale : axis!.t(v)) * s.height * t.clamp(0, 1);
      final h = hOf(total);
      if (!h.isFinite) continue;
      final bh = max(h, 2.0);
      final bar = RRect.fromRectAndRadius(
          Rect.fromLTWH(i * bw + bw * .2, s.height - bh, bw * .6, bh),
          const Radius.circular(3));
      final alpha = (highlight < 0 || i == highlight) ? 1.0 : .35;
      cv.save();
      cv.clipRRect(bar);
      if (total <= 0) {
        cv.drawRect(bar.outerRect,
            Paint()..color = colors.first.withValues(alpha: alpha));
      } else {
        // Bottom up. Each section's height is its share of the bar actually
        // drawn, so the floor and the rounding never push a zone off the top.
        var y = s.height;
        for (var z = 0; z < mins.length && z < colors.length; z++) {
          final v = mins[z];
          if (!v.isFinite || v <= 0) continue;
          final zh = bh * v / total;
          cv.drawRect(Rect.fromLTWH(i * bw + bw * .2, y - zh, bw * .6, zh),
              Paint()..color = colors[z].withValues(alpha: alpha));
          y -= zh;
        }
      }
      cv.restore();
    }
  }

  @override
  bool shouldRepaint(covariant ZoneStackBars o) =>
      o.days != days ||
      o.t != t ||
      o.highlight != highlight ||
      o.axis != axis ||
      o.colors != colors;
}

/// The score dial. One value, one arc.
class Ring extends CustomPainter
    implements GuideRing, GuideRingStroke, PlaceholderMark {
  @override
  Color get guideLineColor => color;
  final double v;
  final Color color, track;
  @override
  final double stroke;
  final double t;

  /// SOLID draws the arc in one flat colour. The fade is deliberately kept for
  /// the states that are not a finished measurement: a ring that is still
  /// filling reads as filling partly BECAUSE its arc is softer than a measured
  /// one. Brightening everything would collapse "this is real", "this is still
  /// calibrating" and "this is missing" into one look.
  final bool solid;

  /// The surface the ring sits on: the border that keeps 99% apart from 100%.
  final Color? background;

  /// The arc in sections, end to end from 12 o'clock and [v] long in all, when it
  /// is not one colour ([strainSections]). Null draws all of it in [color].
  final List<RingArc>? sections;

  /// The day's target, drawn on top of the arc. Null draws none.
  final RingTarget? target;

  /// The part that just changed. Null when nothing did.
  final RingTrace? trace;

  /// Of the track and the arc together, as one picture. The target is not part
  /// of the reading and stays at full strength.
  final double opacity;

  /// Past 100%: the colour of the plus, and how far that look has opened.
  final Color? ink;
  final double plus;

  Ring(this.v, this.color, this.track,
      {this.stroke = 10,
      this.t = 1,
      this.solid = false,
      this.background,
      this.sections,
      this.target,
      this.trace,
      this.opacity = 1,
      this.ink,
      this.plus = 1});

  @override
  void paint(Canvas cv, Size s) {
    final progress = t.clamp(0.0, 1.0);
    final arcs = shortTail(sections ?? [RingArc(color, v)], progress);
    _fadedAsOne(cv, s, stroke, opacity, () {
      paintRingBar(cv, s, stroke: stroke, track: track,
          colors: [for (final a in arcs) a.color],
          fractions: [for (final a in arcs) a.fraction], t: t, solid: solid, background: background,
          ink: ink, plus: plus);
      trace?._paint(cv, s, stroke,
          [for (final a in arcs) RingArc(a.color, a.fraction * progress)],
          pull: v * progress > kFullLap ? _pull(s, stroke, plus) : 0);
    });
    paintMark(cv, s);
  }

  /// The target is a plan, not part of the reading: a layer of its own, over the
  /// arc and over the placeholder that stands in for it.
  @override
  void paintMark(Canvas cv, Size s) {
    final g = target;
    if (g == null) return;
    _fadedAsOne(cv, s, stroke, g.opacity, () => _paintTarget(cv, s, g));
  }

  void _paintTarget(Canvas cv, Size s, RingTarget g) {
    final c = Offset(s.width / 2, s.height / 2);
    final r = min(s.width, s.height) / 2 - stroke / 2;
    if (r <= 0 || !g.at.isFinite) return;
    double angle(double f) => -pi / 2 + 2 * pi * f.clamp(0.0, 1.0);
    // The zone: only the part the arc has not reached yet. It keeps a short
    // gap from the arc's round caps, past its end and before its start at 12
    // o'clock, so it never reads as the arc itself.
    final low = g.low, high = g.high;
    if (low != null && high != null && low.isFinite && high.isFinite) {
      final fill = v.isFinite && v > 0 ? v * t.clamp(0.0, 1.0) : 0.0;
      final gap = fill <= 0 ? 0.0 : 1.1 * stroke / (2 * pi * r);
      final from = max(low, fill + gap);
      final to = min(low + (high - low) * g.zoneDrawn, 1.0 - gap);
      if (to > from) {
        cv.drawArc(
          Rect.fromCircle(center: c, radius: r),
          angle(from),
          2 * pi * (to - from),
          false,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = .4 * stroke
            ..strokeCap = StrokeCap.round
            ..color = g.zone,
        );
      }
    }
    // The tick, across the stroke, with the card on both sides of it: body ink
    // alone does not stand out from every section of the arc, the card does.
    if (g.tickGrown <= 0) return;
    final d = Offset(cos(angle(g.at)), sin(angle(g.at)));
    final half = stroke / 2 * g.tickGrown;
    final a = c + d * (r - half), b = c + d * (r + half);
    cv.drawLine(
      a,
      b,
      Paint()
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..color = background ?? track,
    );
    cv.drawLine(
      a,
      b,
      Paint()
        ..strokeWidth = .3 * stroke
        ..strokeCap = StrokeCap.round
        ..color = g.tick,
    );
  }

  @override
  bool shouldRepaint(covariant Ring o) =>
      o.v != v ||
      o.t != t ||
      o.solid != solid ||
      o.color != color ||
      o.track != track ||
      o.stroke != stroke ||
      o.background != background ||
      o.target != target ||
      !listEquals(o.sections, sections) ||
      o.trace != trace ||
      o.opacity != opacity ||
      o.ink != ink ||
      o.plus != plus;
}

/// Paints [ring] and fades the result once, so caps over bands and the arc over
/// the track never show through each other.
void _fadedAsOne(
    Canvas cv, Size s, double stroke, double opacity, VoidCallback ring) {
  if (opacity >= 1) return ring();
  // Round ends reach a little past the ring, so the layer does too.
  cv.saveLayer((Offset.zero & s).inflate(stroke), Paint()..color = C.white.withValues(alpha: opacity));
  ring();
  cv.restore();
}

double _pull(Size s, double stroke, double plus) =>
    ringPull(stroke, s.shortestSide / 2 - stroke / 2) * plus;

/// The part of a ring between where its arc was, [from], and where it is drawn
/// now. A part the arc gained is a lighter shade of the hue under it; a part it
/// lost stays behind as a ghost in its own hue. [strength] fades either away.
class RingTrace {
  final double from, strength;

  /// What the ring drew before, when the arc is getting shorter: its colours are
  /// the ones under the part that is going.
  final List<RingArc>? was;

  const RingTrace(this.from, this.strength, {this.was});

  /// [pull] is how far the ends of a bar past 100% stand back from the plus: the
  /// trace lies on that bar, so it keeps the gap clear.
  void _paint(Canvas cv, Size s, double stroke, List<RingArc> now,
      {double pull = 0}) {
    final tip = now.fold<double>(0, (a, e) => a + e.fraction);
    final grew = tip > from;
    final lo = min(tip, from).clamp(0.0, 1.0), hi = max(tip, from).clamp(0.0, 1.0);
    if (hi <= lo || strength <= 0) return;
    // The ghost lies over the bare track: at full strength it would read as part
    // of the reading.
    final alpha = grew ? strength : strength * .5;
    final under = grew ? now : was ?? now;
    final colors = <Color>[], fractions = <double>[];
    var at = 0.0;
    for (final (i, arc) in under.indexed) {
      final end = i == under.length - 1 ? max(hi, at) : at + arc.fraction;
      final a = max(at, lo), b = min(end, hi);
      if (b > a) {
        colors.add((grew ? Color.lerp(arc.color, C.white, .45)! : arc.color)
            .withValues(alpha: alpha));
        fractions.add(b - a);
      }
      at = end;
    }
    final c = s.center(Offset.zero);
    cv.save();
    cv.translate(c.dx, c.dy);
    cv.rotate(2 * pi * (pull + lo * (1 - 2 * pull)));
    cv.translate(-c.dx, -c.dy);
    paintRingBar(cv, s, stroke: stroke, track: null, colors: colors,
        fractions: fractions, t: 1 - 2 * pull);
    cv.restore();
  }

  @override
  bool operator ==(Object other) =>
      other is RingTrace &&
      other.from == from &&
      other.strength == strength &&
      listEquals(other.was, was);

  @override
  int get hashCode => Object.hash(from, strength, was?.length);
}

/// A target on a [Ring], as fractions of one lap: a tick at [at], and a zone
/// from [low] to [high] when both are set.
///
/// The zone is a thin line along the track, not a second arc. A grey arc on
/// these rings already means a reading that is not finished ([Ring.solid]),
/// and a target is not a reading. The arc covers the zone as it passes, so
/// what stays visible is the distance still to go. The tick stays on top.
class RingTarget {
  final double at;
  final double? low, high;
  final Color tick, zone;

  /// How much of the zone is drawn, from its low end, and how far the tick has
  /// grown from the middle of the stroke. Both 1 once the target has appeared.
  final double zoneDrawn, tickGrown;

  /// Of the whole target, the card behind the tick included.
  final double opacity;

  /// The tick in body ink, the zone in muted ink: both clear AA on every card
  /// (test/ui2_contrast_test.dart).
  RingTarget.of(P p, this.at,
      {this.low,
      this.high,
      Color? zone,
      this.zoneDrawn = 1,
      this.tickGrown = 1,
      this.opacity = 1})
    : tick = p.ink,
      zone = zone ?? p.ink3;

  @override
  bool operator ==(Object other) =>
      other is RingTarget &&
      other.at == at &&
      other.low == low &&
      other.high == high &&
      other.tick == tick &&
      other.zone == zone &&
      other.zoneDrawn == zoneDrawn &&
      other.tickGrown == tickGrown &&
      other.opacity == opacity;

  @override
  int get hashCode =>
      Object.hash(at, low, high, tick, zone, zoneDrawn, tickGrown, opacity);
}

/// Strain purple under, inside and past the day's target range: lightest to
/// deepest in both themes, on the sleep lanes' solver. Each clears 4.5:1 on every
/// surface, and neighbours are at least 1.4:1 apart so the joins can be seen; on
/// a light card the first step is wider, or the blend between them would vanish.
({Color under, Color zone, Color over}) strainShades(P p) =>
    _strainShades[p.dark] ??= (
      under: Hypnogram._shade(p, C.purple, p.dark ? 9.4 : 4.6),
      zone: Hypnogram._shade(p, C.purple, p.dark ? 6.6 : 7.1),
      over: Hypnogram._shade(p, C.purple, p.dark ? 4.6 : 10.1),
    );
final _strainShades = <bool, ({Color under, Color zone, Color over})>{};

/// The strain arc, [fraction] of a lap long, split at a target from [low] to
/// [high]. Inside the range the part under it moves 60% of the way to the zone's
/// shade, easing over 1.2 strain across each edge, so the two sit close together
/// until the arc leaves the range and the deeper part should stand out.
///
/// [tint] fades the split in from [plain], the arc's colour on a day with no
/// target, when the target arrives after the reading.
List<RingArc> strainSections(P p, double fraction, double low, double high,
    {required Color plain, double tint = 1}) {
  double past(double edge) {
    final x = ((fraction - edge) * 21 / 1.2 + .5).clamp(0.0, 1.0);
    return x * x * (3 - 2 * x);
  }

  final shades = strainShades(p);
  Color shade(Color c) => tint >= 1 ? c : Color.lerp(plain, c, tint)!;
  final under = Color.lerp(
      shades.under, shades.zone, .6 * past(low) * (1 - past(high)))!;
  return [
    RingArc(shade(under), min(fraction, low)),
    RingArc(shade(shades.zone), max(0, min(fraction, high) - low)),
    RingArc(shade(shades.over), max(0, fraction - high)),
  ];
}

/// One coloured arc of a [StageRing]: [fraction] of the FULL circle.
class RingArc {
  final Color color;
  final double fraction;
  const RingArc(this.color, this.fraction);

  @override
  bool operator ==(Object other) =>
      other is RingArc && other.color == color && other.fraction == fraction;

  @override
  int get hashCode => Object.hash(color, fraction);
}

/// The shortest last arc drawn in its own colour, in laps: half a point of
/// strain, about 8.6 degrees. A shorter one is a sliver on the cap before it.
const double kShortTail = .5 / 21;

/// [arcs] with a last arc too short to stand alone in the colour before it. Its
/// own colour comes in between one and one and a half times [kShortTail], so an
/// arc that grows past the limit never steps. Only the last arc: one between two
/// others is a real, bounded stretch however short. [t] is the draw-in progress.
List<RingArc> shortTail(List<RingArc> arcs, [double t = 1]) {
  final last = arcs.lastIndexWhere((a) => a.fraction > 0);
  final before = last <= 0
      ? -1
      : arcs.lastIndexWhere((a) => a.fraction > 0, last - 1);
  if (before < 0) return arcs;
  final own = ((arcs[last].fraction * t.clamp(0.0, 1.0) - kShortTail) /
          (kShortTail * .5))
      .clamp(0.0, 1.0);
  if (own == 1) return arcs;
  final k = own * own * (3 - 2 * own);
  return [
    for (final (i, a) in arcs.indexed)
      i == last
          ? RingArc(Color.lerp(arcs[before].color, a.color, k)!, a.fraction)
          : a,
  ];
}

/// The sleep dial once a night is scored: [Ring]'s bar, split into stages.
class StageRing extends CustomPainter implements GuideRing {
  @override
  Color get guideLineColor => arcs.isEmpty ? track : arcs.first.color;
  final List<RingArc> arcs;
  final Color track;
  final double stroke, t;

  final Color? background;

  /// As on [Ring].
  final RingTrace? trace;
  final double opacity;
  final Color? ink;
  final double plus;

  StageRing(this.arcs, this.track,
      {this.stroke = 10,
      this.t = 1,
      this.background,
      this.trace,
      this.opacity = 1,
      this.ink,
      this.plus = 1});

  @override
  void paint(Canvas cv, Size s) => _fadedAsOne(cv, s, stroke, opacity, () {
        final progress = t.clamp(0.0, 1.0);
        final total =
            arcs.fold<double>(0, (s, a) => s + a.fraction) * progress;
        // The last stage is short by the length it is drawn at.
        final drawn = shortTail(arcs, progress / max(1.0, total));
        _paintStages(cv, s, drawn);
        // Past 100% every stage is at its share of the night, and so is the part
        // the night gained. A change that starts past it has nothing to show: the
        // lap was full and still is.
        final over = total > kFullLap, share = progress / (over ? total : 1);
        final g = trace;
        if (g == null || over && g.from > 1) return;
        RingTrace(over ? g.from / total : g.from, g.strength, was: g.was)
            ._paint(cv, s, stroke,
                [for (final a in drawn) RingArc(a.color, a.fraction * share)],
                pull: over ? _pull(s, stroke, plus) : 0);
      });

  void _paintStages(Canvas cv, Size s, List<RingArc> arcs) {
    paintRingBar(cv, s,
        stroke: stroke,
        track: track,
        colors: arcs.map((a) => a.color).toList(),
        fractions: arcs.map((a) => a.fraction).toList(),
        t: t,
        background: background,
        ink: ink,
        plus: plus);
  }

  @override
  bool shouldRepaint(covariant StageRing o) =>
      o.track != track ||
      o.background != background ||
      o.stroke != stroke ||
      o.t != t ||
      o.trace != trace ||
      o.opacity != opacity ||
      o.ink != ink ||
      o.plus != plus ||
      o.arcs.length != arcs.length ||
      !_sameArcs(o.arcs);

  bool _sameArcs(List<RingArc> other) {
    for (var i = 0; i < arcs.length; i++) {
      if (other[i] != arcs[i]) return false;
    }
    return true;
  }
}

/// A ring made of discrete dashes rather than a continuous arc — for a value
/// that is still filling (a baseline calibrating night by night), so "not
/// solid yet" is literally true of the shape, not just a softer tint of the
/// same arc [Ring] draws for a finished measurement.
class DashedRing extends CustomPainter implements GuideRing {
  @override
  Color get guideLineColor => color;
  final double v;
  final Color color, track;
  final double stroke;
  final int segments;

  DashedRing(this.v, this.color, this.track,
      {this.stroke = 10, this.segments = 24});

  @override
  void paint(Canvas cv, Size s) {
    final c = Offset(s.width / 2, s.height / 2);
    final r = min(s.width, s.height) / 2 - stroke / 2;
    if (r <= 0) return;
    final filled = (segments * v.clamp(0, 1)).round();
    final gap = 2 * pi / segments;
    // Wide gaps between dashes so this reads as discrete beads, not a
    // dashed-but-still-continuous arc.
    final dashSweep = gap * 0.3;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < segments; i++) {
      cv.drawArc(
        Rect.fromCircle(center: c, radius: r),
        -pi / 2 + gap * i,
        dashSweep,
        false,
        paint..color = i < filled ? color : track,
      );
    }
  }

  @override
  bool shouldRepaint(covariant DashedRing o) =>
      o.v != v ||
      o.color != color ||
      o.track != track ||
      o.segments != segments ||
      o.stroke != stroke;
}

/// The small flat ring used in macro/nutrient clusters.
class MacroRing extends CustomPainter implements GuideRing {
  @override
  Color get guideLineColor => color;
  final double v;
  final Color color, track;

  MacroRing(this.v, this.color, this.track);

  @override
  void paint(Canvas cv, Size s) {
    final c = Offset(s.width / 2, s.height / 2);
    final r = min(s.width, s.height) / 2 - 4;
    if (r <= 0) return;
    cv.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6
        ..color = track,
    );
    final sweep = 2 * pi * v.clamp(0, 1);
    if (sweep <= 0) return;
    cv.drawArc(
      Rect.fromCircle(center: c, radius: r),
      -pi / 2,
      sweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6
        ..strokeCap = StrokeCap.round
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(covariant MacroRing o) => o.v != v;
}

/// The four sleep lanes, top to bottom: awake, REM, light, deep.
enum SleepStage { awake, rem, light, deep }

extension SleepStageX on SleepStage {
  /// The name printed beside the lane and in any key, in the reader's
  /// language. English only as the fallback for a tree with no localizations.
  String label([AppLocalizations? l]) => switch (this) {
        SleepStage.awake => l?.sleepDetailStageAwake ?? 'Awake',
        SleepStage.rem => l?.sleepDetailStageRem ?? 'REM',
        SleepStage.light => l?.sleepDetailLight ?? 'Light',
        SleepStage.deep => l?.sleepDetailDeep ?? 'Deep',
      };
}

/// Hypnogram — conventional lanes, minimum 2pt wide so a 30 s arousal in an
/// eight-hour night is still a visible mark rather than a rounding error.
///
/// [stages] is one entry per epoch, in order. It comes from the stager; this
/// painter has no opinion about what a night looks like.
class Hypnogram extends CustomPainter implements GuidePlot {
  @override
  Color get guideLineColor => cols(p)[SleepStage.light]!;
  final List<SleepStage> stages;
  final double t;

  /// The surface's palette. A painter is the one place in this library that
  /// used to spend RAW pigment: `C.sky` measures **1.67:1** on a white card, so
  /// the Light lane — the lane most of a night is spent in — was very nearly
  /// invisible in the light theme. A lane's colour IS the information, so it
  /// goes through the same solver every label does.
  final P p;

  Hypnogram(this.stages, this.p, {this.t = 1});

  /// The night split into stretches we watched and holes we did not:
  /// `(stages, columns)`, where a null stage list is time the band was not
  /// recording and is drawn as NOTHING.
  ///
  /// A gap is the only honest mark for "not a measurement". There is no fifth
  /// lane and there should not be one — a lane is a stage, and this is the
  /// absence of one.
  static List<(List<SleepStage>?, int)> runs(List<SleepStage?> st) {
    final out = <(List<SleepStage>?, int)>[];
    var i = 0;
    while (i < st.length) {
      var j = i;
      while (j + 1 < st.length && (st[j + 1] == null) == (st[i] == null)) {
        j++;
      }
      out.add(st[i] == null
          ? (null, j - i + 1)
          : (st.sublist(i, j + 1).cast<SleepStage>(), j - i + 1),
      );
      i = j + 1;
    }
    return out;
  }

  static const pigment = <SleepStage, Color>{
    SleepStage.awake: C.orange,
    SleepStage.rem: C.teal,
    SleepStage.light: C.sky,
    SleepStage.deep: C.blue,
  };

  /// Contrast each lane is drawn at against the worst DARK surface, lightest
  /// lane first: awake is the palest mark and deep the darkest.
  ///
  /// The light theme draws the same colours, so a stage keeps its identity when
  /// the phone switches. On a white card only deep clears 3:1 and awake is
  /// 1.4:1: a deliberate exception (#1436), because the chart names every lane
  /// and prints its total beside it.
  static const _ramp = [11.0, 8.2, 6.2, 4.6];

  /// The lane colours as drawn. Each keeps its hue and is pushed lighter or
  /// darker until it hits its step on the ramp, so the four lanes differ by
  /// lightness as well as hue and by lane position on top of that.
  /// These are marks: a word in a lane's hue goes through [P.on] ([pigment]).
  static final _cols = Map<SleepStage, Color>.unmodifiable({
    for (final s in SleepStage.values)
      s: _shade(const P(true), pigment[s]!, _ramp[s.index]),
  });
  static Map<SleepStage, Color> cols(P p) => _cols;

  /// Any [hue] shaded to [lane]'s step on the ramp, so another ring drawn
  /// beside the sleep ring (the no-scores gauges) sits at the same lightness.
  static Color shadeAs(P p, Color hue, SleepStage lane) =>
      _shade(const P(true), hue, _ramp[lane.index]);

  static double _worst(P p, Color c) => [p.bg, p.card, p.card2]
      .map((b) => P.contrast(c, b))
      .reduce(min);

  /// [hue] moved toward the page ink, or back toward the surface, until it
  /// measures [target] against the worst surface. Bisection, like the solver
  /// in theme.dart; the result always clears [target].
  static Color _shade(P p, Color hue, double target) {
    final toward = p.dark ? C.white : C.n900;
    if (_worst(p, hue) >= target) {
      // Already past the step: walk back toward the surface, keeping the
      // last colour that still clears it.
      var lo = 0.0, hi = 1.0;
      for (var i = 0; i < 24; i++) {
        final mid = (lo + hi) / 2;
        if (_worst(p, Color.lerp(hue, p.card2, mid)!) >= target) {
          lo = mid;
        } else {
          hi = mid;
        }
      }
      return Color.lerp(hue, p.card2, lo)!;
    }
    var lo = 0.0, hi = 1.0;
    for (var i = 0; i < 24; i++) {
      final mid = (lo + hi) / 2;
      if (_worst(p, Color.lerp(hue, toward, mid)!) >= target) {
        hi = mid;
      } else {
        lo = mid;
      }
    }
    return Color.lerp(hue, toward, hi)!;
  }

  /// Hand straight to `ChartFrame.legend`. Derived from [cols] rather than
  /// retyped, so a lane can never be recoloured without its key following, and
  /// the swatch is the mark's real colour rather than the pigment behind it.
  static List<(String, Color)> legend(P p, [AppLocalizations? l]) {
    final ink = cols(p);
    return [for (final s in SleepStage.values) (s.label(l), ink[s]!)];
  }

  /// One column per drawable slot, with a STATED precedence: awake wins.
  ///
  /// An 8 h night at 1 Hz is 28 800 epochs on a ~350 pt chart. Drawn one rect
  /// per epoch they overlap and the last one drawn wins, so which stage a
  /// pixel shows is an accident of draw order — a 30 s arousal can erase the
  /// deep block beside it, or the deep block can erase the arousal. Awake is
  /// the shortest thing in the record and the one worth keeping, so it takes
  /// the column; otherwise the column shows the stage that occupied most of
  /// it.
  static List<SleepStage> columns(List<SleepStage> st, int cols) {
    final n = st.length;
    if (cols <= 0 || n <= cols) return st;
    return [
      for (var c = 0; c < cols; c++)
        _dominant(st, (c * n / cols).floor(),
            ((c + 1) * n / cols).ceil().clamp((c * n / cols).floor() + 1, n)),
    ];
  }

  static SleepStage _dominant(List<SleepStage> st, int lo, int hi) {
    final seen = List<int>.filled(SleepStage.values.length, 0);
    for (var i = lo; i < hi; i++) {
      if (st[i] == SleepStage.awake) return SleepStage.awake;
      seen[st[i].index]++;
    }
    var best = 0;
    for (var i = 1; i < seen.length; i++) {
      if (seen[i] > seen[best]) best = i;
    }
    return SleepStage.values[best];
  }

  @override
  void paint(Canvas cv, Size s) {
    if (stages.isEmpty || s.width <= 0) return;
    // Two per column would overlap at the 2pt visibility floor below.
    final v = columns(stages, (s.width / 2).floor());
    final lane = s.height / 4, w = s.width / v.length;
    final n = (v.length * t.clamp(0, 1)).round().clamp(1, v.length);
    final ink = cols(p);

    // Drawn as RUNS, not columns. One rect per column left a 0.8 pt gap between
    // every pair of neighbours, so a solid two-hour stretch of light sleep came
    // out as a picket fence and a continuous night read as fragmented data.
    // A run is one rect however long it is, and a step joins it to the next —
    // which is what a hypnogram is: a line that moves between four levels, not
    // a scatter of blocks.
    final step = Paint()
      ..color = p.line
      ..strokeWidth = 1;
    var i = 0;
    while (i < n) {
      final st = v[i];
      var j = i;
      while (j + 1 < n && v[j + 1] == st) {
        j++;
      }
      final x0 = i * w, x1 = (j + 1) * w;
      final y = st.index * lane + 2, h = lane - 5;
      cv.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x0, y, max(x1 - x0 - .8, 2), h),
          const Radius.circular(2),
        ),
        Paint()..color = ink[st]!,
      );
      // The riser to the next level. Faint on purpose: it carries continuity,
      // and the lanes already carry the stage.
      if (j + 1 < n) {
        final next = v[j + 1];
        final a = y + h / 2, b = next.index * lane + 2 + h / 2;
        cv.drawLine(Offset(x1, min(a, b)), Offset(x1, max(a, b)), step);
      }
      i = j + 1;
    }
  }

  @override
  bool shouldRepaint(covariant Hypnogram o) =>
      o.t != t || o.stages != stages || o.p.dark != p.dark;
}

/// Time in heart-rate zones as five labelled rows: the zone, its bpm range,
/// a bar as long as its minutes, and the minutes. One component for every
/// screen that shows a zone split, so the wording cannot drift between them.
///
/// The row label carries the zone, so colour is a second channel and never
/// the only one. [lowerBpm] is the five lower edges of the set the minutes
/// were binned with; without it a row shows no range rather than a guessed
/// one.
class ZoneRows extends StatelessWidget {
  final List<double> minutes;
  final List<num>? lowerBpm;

  /// Printed above the rows and below them, styled as a chart frame's title
  /// and footnote so the card reads like the charts around it.
  final String? title, footnote;

  /// One line per zone (name, bar, minutes) for a list card, where five
  /// two-line rows would make every session in the list twice as tall.
  final bool compact;

  const ZoneRows(this.minutes,
      {super.key, this.lowerBpm, this.title, this.footnote, this.compact = false});

  static const pigment = [C.blueSoft, C.blue, C.green, C.orange, C.red];

  /// The bar colours as drawn, solved against the surface like every mark.
  static List<Color> cols(P p) => [for (final c in pigment) p.on(c)];

  /// "95–114 bpm" when zone 2 starts at 115, "171+ bpm", or null when the
  /// edges are unknown. Each row stops one beat below the next one's lower
  /// edge, so no bpm belongs to two rows.
  static String? range(List<num>? lower, int i, [AppLocalizations? l]) {
    if (lower == null || lower.length != 5) return null;
    final lo = lower[i].round();
    if (i == 4) return l?.zoneRowsRangeTop(lo) ?? '$lo+ bpm';
    final hi = max(lo, lower[i + 1].round() - 1);
    return l?.zoneRowsRange(lo, hi) ?? '$lo–$hi bpm';
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final ink = cols(p);
    final top = minutes.fold<double>(0, (a, v) => v.isFinite && v > a ? v : a);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title != null) ...[
          Semantics(
            header: true,
            child: Text(title!,
                style: F.cap.copyWith(color: p.ink, fontWeight: FontWeight.w600)),
          ),
          const SizedBox(height: S.x3),
        ],
        for (var i = 0; i < 5 && i < minutes.length; i++)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : (compact ? S.x1 : S.x3)),
            child: MergeSemantics(
              child: compact ? Row(children: [
                Text(l?.activityLiveZoneLabel(i + 1) ?? 'Zone ${i + 1}',
                    style: F.cap.copyWith(color: p.ink2)),
                const SizedBox(width: S.x2),
                Expanded(child: _bar(p, ink[i], top, minutes[i])),
                const SizedBox(width: S.x2),
                Text(
                  _minutes(l, minutes[i]),
                  style: F.cap.copyWith(color: p.ink),
                ),
              ]) : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: Text.rich(
                          TextSpan(children: [
                            TextSpan(
                                text: l?.activityLiveZoneLabel(i + 1) ??
                                    'Zone ${i + 1}',
                                style: F.cap.copyWith(
                                    color: p.ink, fontWeight: FontWeight.w600)),
                            if (range(lowerBpm, i, l) case final r?)
                              TextSpan(
                                  text: '  $r',
                                  style: F.cap.copyWith(color: p.ink3)),
                          ]),
                        ),
                      ),
                      const SizedBox(width: S.x2),
                      Text(
                        _minutes(l, minutes[i]),
                        style: F.cap.copyWith(
                            color: p.ink, fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                  const SizedBox(height: S.x1),
                  _bar(p, ink[i], top, minutes[i]),
                ],
              ),
            ),
          ),
        if (footnote != null) ...[
          const SizedBox(height: S.x3),
          Text(footnote!, style: F.cap.copyWith(color: p.ink3)),
        ],
      ],
    );
  }

  /// NaN is a zone with no reading, not a zone with no time in it.
  static String _minutes(AppLocalizations? l, double v) => !v.isFinite
      ? '—'
      : l?.zoneRowsMinutes(v.round()) ?? '${v.round()} min';

  /// A bar as long as this zone's share of the longest one.
  static Widget _bar(P p, Color ink, double top, double v) => ExcludeSemantics(
        child: Container(
          height: 8,
          decoration: BoxDecoration(color: p.track, borderRadius: R.rSm),
          alignment: AlignmentDirectional.centerStart,
          child: FractionallySizedBox(
            widthFactor: top <= 0 || !v.isFinite ? 0 : (v / top).clamp(0.0, 1.0),
            child: Container(
              decoration: BoxDecoration(color: ink, borderRadius: R.rSm),
            ),
          ),
        ),
      );
}

/// Actogram — hour of day (rows) × date (columns). The circadian view.
///
/// [days] is one entry per day, each a 24-slot list of 0…1 intensity, or null
/// where nothing was recorded. A null day paints nothing — a gap in the record
/// reads as a gap, not as a night of no sleep.
///
/// Slot 0 is the BOTTOM row: `ChartFrame` stacks its tick labels top-first
/// from `AxisSpec.max`, so hour has to increase upwards or the labels are the
/// mirror image of the rows. It used to read correctly only because the
/// noon-anchored formatter the one caller passes is symmetric at three ticks —
/// at five it printed 6 AM against the 6 PM row.
class Actogram extends CustomPainter implements GuidePlot {
  @override
  Color get guideLineColor => color;
  final List<List<double>?> days;
  final Color color;

  Actogram(this.days, this.color);

  @override
  void paint(Canvas cv, Size s) {
    if (days.isEmpty) return;
    final cw = s.width / days.length, ch = s.height / 24;
    for (var d = 0; d < days.length; d++) {
      final day = days[d];
      if (day == null) continue;
      for (var h = 0; h < 24 && h < day.length; h++) {
        final v = day[h].clamp(0.0, 1.0);
        if (!(v > 0)) continue; // NaN fails this too, which is the point
        cv.drawRect(
          Rect.fromLTWH(d * cw, s.height - (h + 1) * ch, cw + .4, ch),
          Paint()..color = color.withValues(alpha: .22 + v * .68),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant Actogram o) => o.days != days;
}

/// Column-major grid. [weeks] is one list per COLUMN — seven days of a
/// calendar week for the rhythm strip, one value per domain for the month
/// grid; null = no data, which paints the empty track rather than a low value.
///
/// The row count is the longest column rather than a fixed seven. It was
/// seven, which is the only thing that stopped this painter from being the
/// three-row month grid as well: same cells, same absence rule, same file. A
/// column of seven lays out exactly as it always did.
class HeatMap extends CustomPainter implements GuidePlot {
  @override
  Color get guideLineColor => color;
  final List<List<double?>> weeks;
  final Color color, track;

  HeatMap(this.weeks, this.color, this.track);

  @override
  void paint(Canvas cv, Size s) {
    if (weeks.isEmpty) return;
    var rows = 0;
    for (final w in weeks) {
      if (w.length > rows) rows = w.length;
    }
    if (rows == 0) return;
    final cw = s.width / weeks.length, ch = s.height / rows;
    for (var w = 0; w < weeks.length; w++) {
      for (var d = 0; d < weeks[w].length; d++) {
        final v = weeks[w][d];
        // Absence is an OUTLINE, not a fainter fill. Drawn as a filled track
        // the two measured 1.00:1 against the faintest real value — a day that
        // was measured and a day that was not were literally the same colour,
        // which is an honesty bug wearing a contrast bug's clothes. A shape
        // difference survives any palette and any colour vision.
        final empty = v == null;
        cv.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * cw + 1, d * ch + 1, cw - 2.5, ch - 2.5),
            const Radius.circular(2),
          ),
          empty
              ? (Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1
                ..color = track)
              : (Paint()
                ..color =
                    color.withValues(alpha: .3 + v.clamp(0.0, 1.0) * .62)),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant HeatMap o) => o.weeks != weeks;
}

/// Poincaré — every beat interval plotted against the one before it.
///
/// THE ONLY SCATTER IN THIS LIBRARY, and the only reason a new painter was
/// added: nothing here maps two values of the SAME unit onto two axes, and
/// every existing painter puts index on x. SD1 and SD2 are the two axes of
/// this cloud, and the app computed both and printed them as two integers.
///
/// [nn] is the cleaned NN series in ms, in beat order — point i is
/// `(nn[i], nn[i+1])`. A gap in the beats is NOT representable here (a scatter
/// has no path to break), so the caller must hand over a series that was
/// artifact-corrected as one window and say how much of it survived.
///
/// SQUARE, ALWAYS. The whole grammar of this plot is the 45° identity line —
/// distance across it is beat-to-beat change, distance along it is drift — so
/// x and y take the SAME [axis] and the plot is the largest square that fits,
/// centred. Stretching it to a wide box would tilt the identity line and every
/// visual reading off it would be wrong. It draws its own gridlines at the
/// axis ticks for the same reason: `ChartFrame` rules the full width, and the
/// square is narrower than that.
class Poincare extends CustomPainter implements GuidePlot {
  @override
  Color get guideLineColor => color;
  final List<double> nn;
  final Color color;

  /// Shared by both axes. `ChartFrame`'s tick labels down the left therefore
  /// read across the bottom too, which is what the caller's footnote says.
  final AxisSpec axis;

  /// The gridline / identity-line ink — pass `p.line`.
  final Color grid;

  Poincare(this.nn, this.color, {required this.axis, required this.grid});

  @override
  void paint(Canvas cv, Size s) {
    if (nn.length < 2) return;
    final side = min(s.width, s.height);
    if (side <= 0) return;
    final ox = (s.width - side) / 2, oy = (s.height - side) / 2;

    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = grid;
    for (final v in axis.tickValues) {
      final t = axis.t(v);
      final y = oy + side - t * side, x = ox + t * side;
      cv.drawLine(Offset(ox, y), Offset(ox + side, y), line);
      cv.drawLine(Offset(x, oy), Offset(x, oy + side), line);
    }
    // The identity line. Every reading of this plot is taken relative to it.
    cv.drawLine(Offset(ox, oy + side), Offset(ox + side, oy), line);

    // One draw call for the whole cloud. Thirty thousand `drawCircle`s is a
    // dropped frame; `drawRawPoints` is a single vertex buffer.
    final pts = Float32List((nn.length - 1) * 2);
    var n = 0;
    for (var i = 0; i + 1 < nn.length; i++) {
      final a = nn[i], b = nn[i + 1];
      if (!a.isFinite || !b.isFinite) continue;
      pts[n++] = ox + axis.t(a) * side;
      pts[n++] = oy + side - axis.t(b) * side;
    }
    if (n == 0) return;
    cv.drawRawPoints(
      PointMode.points,
      n == pts.length ? pts : Float32List.sublistView(pts, 0, n),
      Paint()
        // Semi-transparent so DENSITY is visible: the core of a night's cloud
        // is thousands of overlapping points, and drawn opaque it is a flat
        // blob with no interior. The caller passes an already-solved ink.
        //
        // ponytail: fixed alpha and point size, tuned for a night (17k–30k
        // intervals on the owner's real records). A whole-DAY window would
        // saturate the core further; bin to a density grid before drawing one,
        // rather than tapering the alpha and calling it a fix.
        ..color = color.withValues(alpha: .28)
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant Poincare o) =>
      o.nn != nn || o.color != color || o.axis != axis || o.grid != grid;
}

/// Several signals stacked over one shared night timeline — HR, movement,
/// SpO₂ relative, whatever the screen has. Each lane is independently scaled,
/// because they are different units and a shared axis would be a lie.
///
/// ONE TIME BASE, and the painter enforces it: every lane must be the same
/// length, index i being the same instant in all of them, `null` where a lane
/// has nothing there. A lane of a different length is not drawn.
///
/// That is the whole premise of stacking — a vertical slice is one moment.
/// Spreading each lane across the full width by its own sample count instead
/// put a 3 a.m. HRV dip under a 2:20 a.m. HR spike, silently, whenever the
/// lanes had different rates or different coverage. Resample every lane onto
/// the night's grid before handing it over; nothing here can recover the
/// mapping afterwards.
class NightStack extends CustomPainter implements GuidePlot {
  @override
  Color get guideLineColor => colors.isEmpty ? C.domSleep : colors.first;
  final List<List<double?>> series;
  final List<Color> colors;

  /// One axis per lane, in the same order as [series]; a null entry (or a
  /// short list) leaves that lane auto-scaled. Different units genuinely need
  /// different axes — what they must not do is each invent a new one every
  /// time the data shifts, which is what makes a lane look dramatic on a quiet
  /// night. Pin the ones the screen labels.
  final List<AxisSpec?>? axes;

  /// The shared night cursor, 0…1 across the plot, or null for none. The
  /// hypnogram above draws the same instant, so the two read together.
  final double? selectedX;
  final Color? cursor;

  NightStack(this.series, this.colors,
      {this.axes, this.selectedX, this.cursor});

  @override
  void paint(Canvas cv, Size s) {
    if (series.isEmpty || s.width <= 0) return;
    // The grid is the longest lane. Anything else is on a different clock.
    final span = series.fold<int>(0, (n, l) => l.length > n ? l.length : n);
    final h = s.height / series.length;
    for (var k = 0; k < series.length; k++) {
      final d = series[k];
      if (d.length != span || d.length < 2) continue;
      final a = (axes != null && k < axes!.length) ? axes![k] : null;
      final e = a == null ? autoExtent(d) : null;
      if (a == null && e == null) continue;
      double y(double v) => a != null
          ? k * h + h - 6 - a.t(v) * (h - 14)
          : k * h + h - 6 - (v - e!.min) / e.range * (h - 14);
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeCap = StrokeCap.round
        ..color = colors[k % colors.length];
      for (final run in minMaxRuns(d, s.width, y)) {
        if (run.length == 1) {
          cv.drawCircle(run.first, 1.2, Paint()..color = paint.color);
          continue;
        }
        cv.drawPath(_polyline(run, smooth: false), paint);
      }
    }
    final x = selectedX?.clamp(0.0, 1.0);
    if (x != null) {
      cv.drawLine(
        Offset(s.width * x, 0),
        Offset(s.width * x, s.height),
        Paint()
          ..strokeWidth = 2
          ..color = cursor ?? colors.first,
      );
    }
  }

  @override
  bool shouldRepaint(covariant NightStack o) =>
      o.series != series ||
      o.axes != axes ||
      o.selectedX != selectedX ||
      o.cursor != cursor;
}

/// The context behind a day's curve: when you were asleep, when you worked
/// out, when you were moving, and when nothing was recorded at all.
///
/// Every position here is a FRACTION of the plot's x range, so this shares
/// whatever time base the curve drawn over it uses and cannot drift from it —
/// which is the whole point of a day view. Nothing it draws is measured
/// against the y axis: the rest bands are full height, the workout blocks sit
/// on the top edge and the movement strip has its own fixed floor at the
/// bottom. The axis the frame labels stays the curve's alone.
///
/// A GAP AND A ZERO ARE NOT THE SAME MARK. A stretch with no measurement in it
/// changes the GROUND — it is a different surface, not a low value — and a
/// minute that was watched and was still keeps the hairline at the foot of the
/// movement strip. Without that line an hour sitting at a desk and an hour
/// with the band on the charger drew identically.
class DayLanes extends CustomPainter implements GuidePlot {
  @override
  Color get guideLineColor => work.isNotEmpty ? work.first.$3 : rest.isNotEmpty ? rest.first.$3 : C.domMove;
  /// Stretches with nothing recorded in them, as (from, to) fractions.
  final List<(double, double)> gaps;

  /// Asleep, and naps. A full-height tint, behind everything.
  final List<(double, double, Color)> rest;

  /// Workouts, as a block on the top edge — parallel to the clock and out of
  /// the curve's way.
  final List<(double, double, Color)> work;

  /// One entry per slot of the same time base the caller drew the curve on:
  /// 0…1 for the share of that slot spent moving, `null` where nothing was
  /// recorded. A FIXED scale, so a full-height bar always means the same
  /// thing and a quiet day cannot rescale itself into a dramatic one.
  final List<double?> movement;

  /// The surface's palette — the ground colour and the solved inks.
  final P p;

  DayLanes({
    required this.p,
    this.gaps = const [],
    this.rest = const [],
    this.work = const [],
    this.movement = const [],
  });

  /// Height of the movement strip, and of the workout blocks.
  static const _strip = 16.0, _block = 5.0;

  @override
  void paint(Canvas cv, Size s) {
    if (s.width <= 0 || s.height <= 0) return;
    double x(double f) => f.clamp(0.0, 1.0) * s.width;

    for (final (a, b) in gaps) {
      final l = x(a), r = x(b);
      if (r - l < .5) continue;
      cv.drawRect(Rect.fromLTRB(l, 0, r, s.height), Paint()..color = p.card2);
    }
    for (final (a, b, col) in rest) {
      final l = x(a), r = x(b);
      if (r - l < .5) continue;
      cv.drawRect(
        Rect.fromLTRB(l, 0, r, s.height),
        Paint()..color = col.withValues(alpha: p.dark ? .20 : .13),
      );
    }

    if (movement.isNotEmpty) {
      // Same aggregation the bar chart uses: a column of nothing stays
      // nothing, and a column of zeroes stays a zero.
      final v = Bars._columns(
          movement, (s.width / 2.5).floor().clamp(1, movement.length));
      final cw = s.width / v.length;
      final ink = p.on(C.domMove);
      final watched = Paint()..color = ink.withValues(alpha: .40);
      for (var i = 0; i < v.length; i++) {
        final m = v[i];
        if (m == null || !m.isFinite) continue;
        cv.drawRect(
            Rect.fromLTWH(i * cw, s.height - 1, cw + .5, 1), watched);
        final h = m.clamp(0.0, 1.0) * _strip;
        if (h <= 0) continue;
        cv.drawRect(
          Rect.fromLTWH(i * cw, s.height - h, max(cw - .5, 1), h),
          Paint()..color = ink,
        );
      }
    }

    for (final (a, b, col) in work) {
      final l = x(a), r = x(b);
      cv.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(l, 0, max(r - l, 2), _block),
          const Radius.circular(2),
        ),
        Paint()..color = col,
      );
    }
  }

  @override
  bool shouldRepaint(covariant DayLanes o) =>
      o.gaps != gaps ||
      o.rest != rest ||
      o.work != work ||
      o.movement != movement ||
      o.p.dark != p.dark;
}

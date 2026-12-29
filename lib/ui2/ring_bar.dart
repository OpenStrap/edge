import 'dart:math';

import 'package:flutter/material.dart';

import 'theme.dart';

/// A bar is past the full circle above this, in laps. The hair over 1 absorbs
/// floating-point sums: a night that is exactly the need is complete, not over.
const double kFullLap = 1 + 1e-6;

/// How far, in laps, each end of a bar past 100% stands back from 12 o'clock:
/// its round cap, a clear pad, half the plus and half the plus's pen.
double ringPull(double stroke, double radius) =>
    (.5 + .55 + .5 + .15) * stroke / (2 * pi * radius);

/// The one painter of a ring's bar, for score and stage rings.
///
/// The bar is one lap and nothing ever covers it. Each fraction is a filled band
/// with a round cap at its end, laid over its clockwise neighbour, and a round
/// cap at the bar's start.
///
/// Past 100% the whole reading is drawn to that same lap at its share, both ends
/// pull back from 12 o'clock and a plus in [ink] sits in the gap: the ring says
/// that it goes beyond, and the number beside it says how far. [plus] (0 to 1)
/// eases that look in from a closed ring.
///
/// Just under 100% the tip's cap would touch the start and read as complete, so
/// a border in the surface colour keeps them apart.
///
/// [background] is the surface under the ring; a ring that names none, or no
/// [ink], takes the card and the ink of the theme its track belongs to. A null
/// [track] draws the bar alone, over a ring that is already there, with neither
/// the plus nor the border.
void paintRingBar(Canvas canvas, Size size,
    {required double stroke,
    required Color? track,
    required List<Color> colors,
    required List<double> fractions,
    required double t,
    bool solid = true,
    Color? background,
    Color? ink,
    double plus = 1}) {
  final center = Offset(size.width / 2, size.height / 2);
  final r0 = min(size.width, size.height) / 2 - stroke / 2;
  if (r0 <= 0) return;
  final half = stroke / 2;
  if (track != null) {
    canvas.drawCircle(
        center,
        r0,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..color = track);
  }
  final progress = t.clamp(0.0, 1.0);
  final lengths = [
    for (final f in fractions) f.isFinite && f > 0 ? f * progress : 0.0,
  ];
  final total = lengths.fold<double>(0, (a, b) => a + b);
  if (!total.isFinite || total <= 0) return;

  final over = track != null && total > kFullLap;
  // Stages that make up a whole night can add up to a hair under it.
  final short = total < 2 - kFullLap;
  final pull = over ? ringPull(stroke, r0) * plus : 0.0;
  final scale = (1 - 2 * pull) / max(1.0, total);
  final segs = <({Color color, double from, double to})>[];
  var at = pull;
  for (final (i, length) in lengths.indexed) {
    if (length <= 0) continue;
    segs.add((color: colors[i], from: at, to: at += length * scale));
  }
  final start = segs.first.from, tip = segs.last.to;

  Offset pt(double s, [double radius = 0]) =>
      center + Offset.fromDirection(2 * pi * s - pi / 2, r0 + radius);

  // A closed band from lap position [a] to [b].
  Path band(double a, double b) {
    final n = max(2, ((b - a) * 360).ceil());
    final path = Path();
    for (var i = 0; i <= n; i++) {
      final o = pt(a + (b - a) * i / n, half);
      i == 0 ? path.moveTo(o.dx, o.dy) : path.lineTo(o.dx, o.dy);
    }
    for (var i = n; i >= 0; i--) {
      final o = pt(a + (b - a) * i / n, -half);
      path.lineTo(o.dx, o.dy);
    }
    return path..close();
  }

  // A gradient bar fades from 55% to full colour along its visible length. That
  // fade is PRE-BLENDED against [background] and everything is drawn fully
  // opaque, so bands and cap discs overlap without compositing twice (a
  // double-alpha patch) and without any subtraction (which cracked the join and
  // removed the 100% end cap). With no [background] the translucent colour is
  // used as is; everything is drawn into one layer with BlendMode.src, so an
  // overlap replaces what is under it instead of compositing a second time.
  // A flat bar of one colour takes the fade as its plus eases in.
  final floor = !solid ? .55 : over && segs.length == 1 ? 1 - .45 * plus : 1.0;
  Color colourAt(Color c, double s) {
    if (floor == 1) return c;
    final a = floor +
        (1 - floor) * ((s - start) / (tip - start)).clamp(0.0, 1.0);
    final faded = c.withValues(alpha: c.a * a);
    return background == null ? faded : Color.alphaBlend(faded, background);
  }

  // Colours that are already translucent need the same single composite.
  final once = background == null || colors.any((c) => c.a < 1);
  final outer = Rect.fromCircle(center: center, radius: r0 + half);
  canvas.save();
  // The outer edge never leaves the circle.
  canvas.clipPath(Path()..addOval(outer));
  if (once) canvas.saveLayer(outer.inflate(1), Paint());

  void disc(Color color, double s, [double grow = 0]) => canvas.drawCircle(
      pt(s),
      half + grow,
      Paint()
        ..color = color
        ..blendMode = once ? BlendMode.src : BlendMode.srcOver);

  // Last segment first, and caps after bands, so each round end sits over its
  // clockwise neighbour. [from] draws only the bar's end again.
  void bar([double from = 0]) {
    final shown = segs.reversed.where((p) => p.to > from).toList();
    for (final p in shown) {
      final a = max(p.from, from);
      final paint = Paint()
        ..style = PaintingStyle.fill
        ..blendMode = once ? BlendMode.src : BlendMode.srcOver;
      if (floor == 1 || p.to - a < 1e-6) {
        paint.color = colourAt(p.color, (a + p.to) / 2);
      } else {
        paint.shader = SweepGradient(
          startAngle: 0,
          endAngle: 2 * pi,
          colors: [colourAt(p.color, a), colourAt(p.color, p.to)],
          stops: [a, p.to.clamp(a, 1.0)],
          transform: const GradientRotation(-pi / 2),
        ).createShader(Rect.fromCircle(center: center, radius: r0));
      }
      canvas.drawPath(band(a, p.to), paint);
    }
    // The start cap goes under the end caps: at 100% the last one closes the ring.
    if (from <= start && (short || over)) {
      disc(colourAt(segs.first.color, start), start);
    }
    for (final p in shown) {
      disc(colourAt(p.color, p.to), p.to);
    }
  }

  bar();
  if (track == null) {
    if (once) canvas.restore();
    canvas.restore();
    return;
  }
  final theme = P((background ?? track).computeLuminance() < .5);
  // Less than a stroke and a half from the start, the two caps are half a stroke
  // apart or touching.
  if (short && 1 - tip < 1.5 * stroke / (2 * pi * r0)) {
    final border = max(1.2, .24 * stroke);
    disc(background ?? theme.card, tip, border);
    bar(max(0, tip - 1.1 * (half + border) / (2 * pi * r0)));
  }
  if (once) canvas.restore();
  canvas.restore();

  if (over && plus > 0) {
    final arm = half * plus, c = pt(0);
    final mark = ink ?? theme.ink;
    canvas.drawPath(
        Path()
          ..moveTo(c.dx - arm, c.dy)
          ..lineTo(c.dx + arm, c.dy)
          ..moveTo(c.dx, c.dy - arm)
          ..lineTo(c.dx, c.dy + arm),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = max(1.2, .28 * stroke)
          ..strokeCap = StrokeCap.round
          ..color = mark.withValues(alpha: mark.a * min(1.0, plus * 1.4)));
  }
}

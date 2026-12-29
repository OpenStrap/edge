// wrap_pen.dart: what every picture in the year wrap is drawn with. A year is
// twelve lines, one per month, and most pictures are a bundle of them.
//
// Pictures work on a page 390 wide. The caller scales the canvas.

import 'dart:math' as math;

import 'package:flutter/material.dart';

/// The wrap's own colours: the same flat grounds in light and dark.
abstract final class W {
  static const ink = Color(0xFF0F172A);
  static const white = Color(0xFFFFFFFF);
  static const paper = Color(0xFFF8FAFC);
  static const orange = Color(0xFFFF5A1F);
  static const yellow = Color(0xFFFFD12E);
  static const sky = Color(0xFF8FD8FF);
  static const green = Color(0xFF1FC977);
  static const pink = Color(0xFFFF9CC0);
  static const blue = Color(0xFF1733C4);
  static const red = Color(0xFFE0391B);
  static const navy = Color(0xFF12249A);
  static const wine = Color(0xFF8E1230);
  static const sea = Color(0xFF1478D4);
  static const berry = Color(0xFFB3123F);
  static const grey = Color(0xFF94A3B8);

  /// Text on a ground.
  static Color on(Color ground) =>
      _contrast(ground, ink) > _contrast(ground, white) ? ink : white;

  static double _contrast(Color a, Color b) {
    final x = a.computeLuminance(), y = b.computeLuminance();
    return (math.max(x, y) + .05) / (math.min(x, y) + .05);
  }

  static const headline = TextStyle(
      fontFamily: 'Barlow Condensed',
      fontFamilyFallback: ['Manrope'],
      fontWeight: FontWeight.w800,
      height: .92,
      letterSpacing: 0);
  /// The headline face for [s]. Barlow Condensed is Latin only; the rest takes
  /// Manrope, or the phone's own bold where that has no letters either, with
  /// room for the marks above and below them.
  static TextStyle headlineFor(String s) => _latin.hasMatch(s)
      ? headline
      : headline.copyWith(
          fontFamily: 'Manrope', height: _cyrillic.hasMatch(s) ? 1.05 : 1.3, letterSpacing: 0);
  static final _latin = RegExp(r'^[ -\u024F\u1E00-\u1EFF\u2010-\u2019\n]*$');
  static final _cyrillic = RegExp(r'^[ -\u04FF\u2010-\u2019\n]*$');
  static const body = TextStyle(
      fontFamily: 'Manrope', fontWeight: FontWeight.w700, letterSpacing: 0);
}

double clamp(double x, [double a = 0, double b = 1]) => x < a ? a : (x > b ? b : x);
double lerp(double a, double b, double t) => a + (b - a) * t;

/// Where [t] stands between two times, 0 to 1.
double seg(double t, double a, double b) => clamp((t - a) / (b - a));
double easeOut(double t) => 1 - math.pow(1 - clamp(t), 4).toDouble();
double easeInOut(double t) {
  t = clamp(t);
  return t < .5 ? 4 * t * t * t : 1 - math.pow(-2 * t + 2, 3) / 2;
}

double easeBack(double t) {
  t = clamp(t);
  const c = 1.55;
  return 1 + (c + 1) * math.pow(t - 1, 3) + c * math.pow(t - 1, 2);
}

double rad(double degrees) => degrees * math.pi / 180;

/// Mixed in OKLab, so the middle of a ramp never goes muddy.
Color mix(Color a, Color b, double t) {
  double lin(double c) =>
      c <= .04045 ? c / 12.92 : math.pow((c + .055) / 1.055, 2.4).toDouble();
  double gam(double c) => c <= .0031308
      ? 12.92 * c
      : 1.055 * math.pow(c, 1 / 2.4).toDouble() - .055;
  double cbrt(double v) => math.pow(v, 1 / 3).toDouble();
  double cube(double v) => v * v * v;
  List<double> lab(Color c) {
    final r = lin(c.r), g = lin(c.g), b = lin(c.b);
    final l = cbrt(.4122214708 * r + .5363325363 * g + .0514459929 * b);
    final m = cbrt(.2119034982 * r + .6806995451 * g + .1073969566 * b);
    final s = cbrt(.0883024619 * r + .2817188376 * g + .6299787005 * b);
    return [
      .2104542553 * l + .793617785 * m - .0040720468 * s,
      1.9779984951 * l - 2.428592205 * m + .4505937099 * s,
      .0259040371 * l + .7827717662 * m - .808675766 * s,
    ];
  }

  final x = lab(a), y = lab(b);
  final L = lerp(x[0], y[0], t), p = lerp(x[1], y[1], t), q = lerp(x[2], y[2], t);
  final l = cube(L + .3963377774 * p + .2158037573 * q);
  final m = cube(L - .1055613458 * p - .0638541728 * q);
  final s = cube(L - .0894841775 * p - 1.291485548 * q);
  double out(double c) => clamp(gam(clamp(c)));
  return Color.from(
      alpha: 1,
      red: out(4.0767416621 * l - 3.3077115913 * m + .2309699292 * s),
      green: out(-1.2684380046 * l + 2.6097574011 * m - .3413193965 * s),
      blue: out(-.0041960863 * l - .7034186147 * m + 1.707614701 * s));
}

List<Color> ramp(List<Color> stops, [int n = 12]) => [
      for (var i = 0; i < n; i++)
        () {
          final x = n == 1 ? 0.0 : i / (n - 1) * (stops.length - 1);
          final k = math.min(stops.length - 2, x.floor());
          return mix(stops[k], stops[k + 1], x - k);
        }(),
    ];

/// Twelve colours, first month to last.
abstract final class Ramps {
  static final warm = ramp(const [W.white, W.yellow]);
  static final fire = ramp(const [W.orange, W.red, W.wine, W.ink]);
  static final sea =
      ramp(const [W.navy, Color(0xFF0A66D0), Color(0xFF3FA0F0), W.white]);
  static final ice = ramp(const [W.white, W.sky, W.yellow]);
  static final berry = ramp(const [W.berry, W.ink]);
  static final mint = ramp(const [W.white, W.yellow, W.ink]);
  static final all =
      ramp(const [W.red, W.orange, W.yellow, W.green, W.sea, W.navy]);
  static final hotSky = ramp(const [W.white, W.orange, W.red]);
  static final dance = ramp(const [W.red, W.wine, W.ink]);
  static final food = ramp(const [
    W.red,
    Color(0xFFB4380A),
    Color(0xFF8A5A00),
    Color(0xFF0B7A45),
    Color(0xFF0A5FC0),
    W.navy,
  ]);
}

/// Line thickness for each month, from how busy it was. An empty month keeps a
/// hairline.
List<double> monthWeights(List<num> v, [double lo = .2, double hi = .86]) {
  final m = v.fold<num>(0, math.max);
  return [for (final x in v) m > 0 && x > 0 ? lerp(lo, hi, x / m) : .05];
}

/// One sample of a centre line: the point, its normal, its distance along.
class Sample {
  final double x, y;
  double nx, ny, l;
  Sample(this.x, this.y, [this.nx = 0, this.ny = 0, this.l = 0]);
}

class Track {
  final List<Sample> p;
  late final double length;
  Track(this.p) {
    var len = 0.0;
    for (var i = 1; i < p.length; i++) {
      len += _dist(p[i].x - p[i - 1].x, p[i].y - p[i - 1].y);
      p[i].l = len;
    }
    length = len;
  }

  /// The place and normal [distance] along.
  Sample at(double distance) {
    var j = p.indexWhere((s) => s.l >= distance);
    if (j < 0) j = p.length - 1;
    j = math.max(1, j);
    final a = p[j - 1], b = p[j];
    final r = b.l == a.l ? 0.0 : (distance - a.l) / (b.l - a.l);
    return Sample(lerp(a.x, b.x, r), lerp(a.y, b.y, r), lerp(a.nx, b.nx, r),
        lerp(a.ny, b.ny, r), distance);
  }
}

double _dist(double dx, double dy) => math.sqrt(dx * dx + dy * dy);

/// A centre line through [points] with its corners rounded to [radius].
Track roundedTrack(List<Offset> points, double radius) {
  final pts = <Offset>[];
  for (final q in points) {
    if (pts.isEmpty || (q - pts.last).distance > .5) pts.add(q);
  }
  final out = <Sample>[];
  for (var i = 0; i < pts.length; i++) {
    if (i == 0 || i == pts.length - 1) {
      if (pts.length < 2) {
        out.add(Sample(pts[i].dx, pts[i].dy));
        break;
      }
      final a = i == 0 ? pts[0] : pts[i - 1], b = i == 0 ? pts[1] : pts[i];
      final d = b - a;
      out.add(Sample(
          pts[i].dx, pts[i].dy, -d.dy / d.distance, d.dx / d.distance));
      continue;
    }
    final a = pts[i - 1], b = pts[i], c = pts[i + 1];
    final l1 = (b - a).distance, l2 = (c - b).distance;
    final u = (b - a) / l1, v = (c - b) / l2;
    final cross = u.dx * v.dy - u.dy * v.dx;
    final th = math.acos(clamp(u.dx * v.dx + u.dy * v.dy, -1, 1));
    if (th < .02) {
      out.add(Sample(b.dx, b.dy, -u.dy, u.dx));
      continue;
    }
    final tn = math.tan(th / 2);
    final d = [
      radius * tn,
      l1 * (i == 1 ? .95 : .5),
      l2 * (i == pts.length - 2 ? .95 : .5),
    ].reduce(math.min);
    final r = d / tn, s = cross < 0 ? -1.0 : 1.0;
    final sx = b.dx - u.dx * d, sy = b.dy - u.dy * d;
    final ox = sx - u.dy * s * r, oy = sy + u.dx * s * r;
    final a0 = math.atan2(sy - oy, sx - ox);
    final k = math.max(2, (th / .03).ceil());
    for (var j = 0; j <= k; j++) {
      final an = a0 + s * th * j / k, x = math.cos(an), y = math.sin(an);
      out.add(Sample(ox + x * r, oy + y * r, -x * s, -y * s));
    }
  }
  return Track(out);
}

/// A centre line along any curve, [f] taking 0 to 1.
Track curveTrack(Offset Function(double s) f, [int n = 90]) {
  final p = [
    for (var i = 0; i <= n; i++)
      () {
        final o = f(i / n);
        return Sample(o.dx, o.dy);
      }(),
  ];
  for (var i = 0; i <= n; i++) {
    final a = p[math.max(0, i - 1)], b = p[math.min(n, i + 1)];
    var l = _dist(b.x - a.x, b.y - a.y);
    if (l == 0) l = 1;
    p[i]
      ..nx = -(b.y - a.y) / l
      ..ny = (b.x - a.x) / l;
  }
  return Track(p);
}

/// The strokes of one digit: the centre lines its twelve lines follow, in
/// points a caller may move to run a stroke off the page.
typedef Strokes = List<List<Offset>>;

/// Where a digit's strokes run: left, right, top, middle, bottom, centre; [h]
/// is half a stroke, [s] a whole one.
class DigitGrid {
  final double l, r, t, m, b, c, h, s;
  const DigitGrid(
      {required this.l,
      required this.r,
      required this.t,
      required this.m,
      required this.b,
      required this.c,
      required this.s})
      : h = s / 2;

  Strokes strokes(String digit) => switch (digit) {
        '0' => [
            [Offset(c, t), Offset(r, t), Offset(r, b), Offset(l, b), Offset(l, t), Offset(c, t)],
          ],
        '1' => [
            [Offset(r - s * 1.02, t), Offset(r, t), Offset(r, b + h)],
          ],
        '2' => [
            [Offset(l - h, t), Offset(r, t), Offset(r, m), Offset(l, m), Offset(l, b), Offset(r + h, b)],
          ],
        '3' => [
            [Offset(l - h, t), Offset(r, t), Offset(r, m), Offset(c, m)],
            [Offset(l - h, m), Offset(r, m), Offset(r, b), Offset(l - h, b)],
          ],
        '4' => [
            [Offset(l, t - h), Offset(l, m), Offset(r - h, m)],
            [Offset(r, t - h), Offset(r, b + h)],
          ],
        '5' => [
            [Offset(r + h, t), Offset(l, t), Offset(l, m), Offset(r, m), Offset(r, b), Offset(l - h, b)],
          ],
        '6' => [
            [Offset(r + h, t), Offset(l, t), Offset(l, b), Offset(r, b), Offset(r, m), Offset(l + h, m)],
          ],
        '7' => [
            [Offset(l - h, t), Offset(r, t), Offset(r, b + h)],
          ],
        '8' => [
            [Offset(c, t), Offset(r, t), Offset(r, m), Offset(l, m), Offset(l, t), Offset(c, t)],
            [Offset(c, m), Offset(r, m), Offset(r, b), Offset(l, b), Offset(l, m), Offset(c, m)],
          ],
        _ => [
            [Offset(r - h, m), Offset(l, m), Offset(l, t), Offset(r, t), Offset(r, b), Offset(l - h, b)],
          ],
      };
}

/// Where each digit of a number goes inside a box.
List<DigitGrid> digitGrids(String digits, double x, double y, double w, double h,
    {double gap = .12, double stroke = .42}) {
  double wd(String d) => d == '1' ? .62 : 1;
  final d = digits.split('');
  final tot = d.fold(0.0, (a, q) => a + wd(q)) + gap * (d.length - 1);
  final dw = math.min(w / tot, h * .86), s = math.min(dw * stroke, h * .24);
  var left = x + (w - dw * tot) / 2;
  return [
    for (final q in d)
      () {
        final width = dw * wd(q);
        final g = DigitGrid(
            l: left + s / 2,
            r: left + width - s / 2,
            t: y + s / 2,
            m: y + h / 2,
            b: y + h - s / 2,
            c: left + width / 2,
            s: s);
        left += width + dw * gap;
        return g;
      }(),
  ];
}

/// The canvas with the few shapes the wrap is made of.
class Pen {
  final Canvas c;

  /// The language of the page, for text shaped by it.
  final Locale? locale;
  const Pen(this.c, {this.locale});

  /// [draw] with the page moved to [x], [y], turned [deg] degrees and scaled.
  void at(double x, double y, void Function() draw,
      {double deg = 0, double sx = 1, double? sy}) {
    c.save();
    c.translate(x, y);
    if (deg != 0) c.rotate(rad(deg));
    if (sx != 1 || sy != null) c.scale(sx, sy ?? sx);
    draw();
    c.restore();
  }

  Paint _fill(Color color) => Paint()
    ..color = color
    ..isAntiAlias = true;
  Paint _stroke(Color color, double width, [StrokeCap cap = StrokeCap.butt]) =>
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = cap
        ..strokeJoin = StrokeJoin.round;

  void disc(double x, double y, double r, Color color) {
    if (r > 0) c.drawCircle(Offset(x, y), r, _fill(color));
  }

  /// A circle drawn as a line [width] wide.
  void ring(double x, double y, double r, Color color, double width) {
    if (r > 0) c.drawCircle(Offset(x, y), r, _stroke(color, width));
  }

  /// Part of a circle, from [from] to [to] in radians, clockwise from three
  /// o'clock.
  void arc(double x, double y, double r, double from, double to, Color color,
      double width, {StrokeCap cap = StrokeCap.butt}) {
    if (r <= 0 || to == from) return;
    c.drawArc(Rect.fromCircle(center: Offset(x, y), radius: r), from, to - from,
        false, _stroke(color, width, cap));
  }

  void line(double x1, double y1, double x2, double y2, Color color,
      double width, {StrokeCap cap = StrokeCap.butt}) {
    if (width > 0) {
      c.drawLine(Offset(x1, y1), Offset(x2, y2), _stroke(color, width, cap));
    }
  }

  /// A filled rectangle with corners of [r].
  void box(double x, double y, double w, double h, double r, Color color) {
    if (w <= 0 || h <= 0) return;
    c.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(x, y, w, h), Radius.circular(r)),
        _fill(color));
  }

  /// The outline of a rectangle with corners of [r].
  void frame(double x, double y, double w, double h, double r, Color color,
      double width) {
    c.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(x, y, w, h), Radius.circular(r)),
        _stroke(color, width));
  }

  void poly(Color color, List<Offset> points) =>
      c.drawPath(Path()..addPolygon(points, true), _fill(color));
  void fillPath(Path path, Color color) => c.drawPath(path, _fill(color));
  void strokePath(Path path, Color color, double width,
          {StrokeCap cap = StrokeCap.butt}) =>
      c.drawPath(path, _stroke(color, width, cap));
  void ellipse(double x, double y, double rx, double ry, Color color,
          {double deg = 0}) =>
      at(
          x,
          y,
          () => c.drawOval(
              Rect.fromCenter(
                  center: Offset.zero, width: rx * 2, height: ry * 2),
              _fill(color)),
          deg: deg);

  TextPainter _text(String s, double size, Color color, bool body) =>
      TextPainter(
        text: TextSpan(
            text: s,
            style: (body ? W.body : W.headlineFor(s))
                .copyWith(fontSize: size, color: color, height: 1)),
        textDirection: TextDirection.ltr,
        locale: locale,
        maxLines: 1,
      )..layout();

  /// Text on its baseline at [y]. [align] -1 starts at [x], 0 is centred on
  /// it, 1 ends there. [body] is the small face.
  void word(String s, double x, double y, double size, Color color,
      {int align = -1, bool body = false, double alpha = 1}) {
    if (s.isEmpty || alpha <= 0 || size <= 0) return;
    final p = _text(s, size, color.withValues(alpha: color.a * alpha), body);
    p.paint(
        c,
        Offset(x - p.width * (align + 1) / 2,
            y - p.computeDistanceToActualBaseline(TextBaseline.alphabetic)));
    p.dispose();
  }

  /// How wide [s] is at size 1.
  double wide(String s, {bool body = false}) {
    final p = _text(s, 100, W.ink, body);
    final w = p.width / 100;
    p.dispose();
    return w;
  }

  /// One line of a bundle: [off] to the side of [t], drawn up to [b] (0 to 1)
  /// of its length.
  Path _trace(Track t, double off, double b) {
    final path = Path(), end = b * t.length;
    if (end <= 0 || t.p.isEmpty) return path;
    path.moveTo(t.p[0].x + t.p[0].nx * off, t.p[0].y + t.p[0].ny * off);
    for (var i = 1; i < t.p.length; i++) {
      final p = t.p[i], q = t.p[i - 1];
      if (p.l > end) {
        final k = p.l == q.l ? 0.0 : (end - q.l) / (p.l - q.l);
        path.lineTo(lerp(q.x, p.x, k) + lerp(q.nx, p.nx, k) * off,
            lerp(q.y, p.y, k) + lerp(q.ny, p.ny, k) * off);
        break;
      }
      path.lineTo(p.x + p.nx * off, p.y + p.ny * off);
    }
    return path;
  }

  /// A bundle of lines along [t], one for each of [cols], [pitch] apart. A line
  /// is [w] of the pitch wide, or its own [ws]. [b] is how far along each has
  /// come, 0 to 1. [halo] cuts the bundle out of what it crosses.
  void ribbon(Track t,
      {required List<Color> cols,
      double pitch = 8,
      double w = .72,
      List<double>? ws,
      double Function(int i)? b,
      Color? halo,
      StrokeCap cap = StrokeCap.butt}) {
    final n = cols.length;
    double far(int i) => b == null ? 1 : b(i);
    if (halo != null) {
      final end = [for (var i = 0; i < n; i++) far(i)].reduce(math.max);
      if (end > 0) {
        c.drawPath(_trace(t, 0, end),
            _stroke(halo, n * pitch + pitch * 1.1, cap));
      }
    }
    for (var i = 0; i < n; i++) {
      final wi = ws == null ? w : ws[i % ws.length];
      final e = far(i);
      if (wi <= 0 || e <= 0) continue;
      c.drawPath(_trace(t, (i - (n - 1) / 2) * pitch, e),
          _stroke(cols[i], math.max(1.4, wi * pitch), cap));
    }
  }

  /// A number written by the twelve lines, inside a box. [ext] may move the
  /// ends of a digit's strokes, [place] may move the page before a digit is
  /// drawn. Returns how wide a stroke is.
  double numeral(String digits, double x, double y, double w, double h,
      {required List<Color> cols,
      List<double>? ws,
      double k = 1,
      double gap = .12,
      double stroke = .42,
      double lag = .12,
      Color? halo,
      void Function(int i, Strokes s, DigitGrid g)? ext,
      void Function(int i, double centre)? place}) {
    final d = digits.split('');
    final grids = digitGrids(digits, x, y, w, h, gap: gap, stroke: stroke);
    final s = grids.first.s, p = s / 12;
    for (var i = 0; i < d.length; i++) {
      final g = grids[i];
      final strokes = g.strokes(d[i]);
      ext?.call(i, strokes, g);
      c.save();
      place?.call(i, g.c);
      final kk = clamp(k * (1 + lag * (d.length - 1)) - lag * i);
      for (var n = 0; n < strokes.length; n++) {
        var r = math.min((g.r - g.l) / 2, (g.m - g.t) / 2);
        if (r == 0) r = s;
        ribbon(roundedTrack(strokes[n], math.max(r, s * .62)),
            cols: cols,
            pitch: p,
            ws: ws,
            halo: n > 0 && (d[i] == '3' || d[i] == '8') ? halo : null,
            b: (j) => clamp(kk * 1.12 - j * .01));
      }
      c.restore();
    }
    return s;
  }
}

/// The room a picture has, and where its story is in time.
class Stage {
  /// Height of the room; it is always 390 wide.
  final double h;

  /// Seconds since the screen came up. Every picture comes to rest.
  final double t;
  final Color ground, ink;

  /// How much larger than usual the text is.
  final double text;
  const Stage(this.h, this.t, this.ground, this.ink, [this.text = 1]);
}

/// Draws itself on a page 390 wide and [Stage.h] high.
typedef Picture = void Function(Pen p, Stage o);

// year_cards.dart: what each card of the year wrap paints at a moment in time.
//
// Every card is drawn in a space 390 wide. Things enter, land and then stand
// still; [YearCard.rest] is the settled frame, which is also all that reduced
// motion shows.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'year_data.dart';
import 'year_digits.dart';

const _w = 390.0, _edge = 24.0, _measure = 342.0;

const _ink = Color(0xFF0E0B14);
const _acid = Color(0xFFE2FF3B);
const _orange = Color(0xFFFF4A1C);
const _blue = Color(0xFF1B35FF);
const _coral = Color(0xFFFF6A3D);
const _night = Color(0xFF0A1038);

/// 0 to 1 over [length] seconds from [start].
double _phase(double t, double start, double length) =>
    ((t - start) / length).clamp(0.0, 1.0);

double _out(double p) => 1 - math.pow(1 - p, 4).toDouble();
double _in(double p) => p * p * p;
double _inOut(double p) =>
    p < .5 ? 8 * p * p * p * p : 1 - math.pow(-2 * p + 2, 4) / 2;

void _photo(Canvas canvas, ui.Image? image, Rect to,
    {double zoom = 1, double dx = 0, Color empty = _ink}) {
  if (image == null) {
    canvas.drawRect(to, Paint()..color = empty);
    return;
  }
  final iw = image.width.toDouble(), ih = image.height.toDouble();
  final s = math.max(to.width / iw, to.height / ih) * zoom;
  final src = Rect.fromCenter(
      center: Offset(iw / 2 - dx * (iw - to.width / s) / 2, ih / 2),
      width: to.width / s,
      height: to.height / s);
  canvas.drawImageRect(
      image, src, to, Paint()..filterQuality = FilterQuality.medium);
}

/// A figure arriving from [from] away, dragging copies of itself until it lands.
void _dash(Canvas canvas, YearDigit d, Color color, double from, double p) {
  final off = from * (1 - _out(p));
  if (p <= 0 && from != 0) return;
  final trail = off.abs() > 4 ? off * .16 : 0.0;
  if (trail != 0) {
    for (var i = 4; i > 0; i--) {
      canvas.drawPath(d.at(by: Offset(off + trail * i, 0)),
          Paint()..color = color.withValues(alpha: .08 + .05 * (4 - i)));
    }
  }
  canvas.drawPath(d.at(by: Offset(off, 0)), Paint()..color = color);
}

/// Leaving to one side.
void _leave(Canvas canvas, YearDigit d, Color color, double to, double p) =>
    canvas.drawPath(
        d.at(by: Offset(to * _in(p), 0)), Paint()..color = color);

abstract class YearCard {
  YearCard({required this.length, required this.rest});

  /// Seconds on screen, and the moment everything has landed.
  final double length, rest;

  /// Text under the picture, and when it comes in.
  String get label;
  String get fact => '';
  Color get text;
  double get textAt;

  /// The controls over the picture at [t].
  Color barColor(double t) => text;

  /// Seconds before the end that the text goes.
  double get textOut => .3;

  /// What a screen reader says for the whole card.
  String get spoken;

  /// Sets the figures for a screen [height] tall (in 390 wide units), the
  /// first [top] of it taken by the controls and the last [foot] by the text.
  void layout(double height, double top, double foot);

  void paint(Canvas canvas, Size size, double t);

  void dispose() {}
}

/// Four lives cut fast, one figure over each; then they become the year.
class YearOpening extends YearCard {
  YearOpening(this.year, this.photos, this.cutouts,
      {required this.label, required this.spoken})
      : super(length: 5, rest: 4.2);

  final int year;
  final List<ui.Image?> photos, cutouts;
  @override
  final String label, spoken;
  @override
  Color get text => _ink;
  @override
  double get textAt => 2.35;
  @override
  Color barColor(double t) => t < _cut * 4 ? Colors.white : text;

  static const _cut = .45;
  /// Where each photo is looked at once it sits inside its figure.
  static const _look = [.84, .91, .14, -.76];
  static const _colors = [Colors.white, _acid, Colors.white, _orange];
  late List<List<YearDigit>> _big;
  late List<YearDigit> _set;

  @override
  void layout(double height, double top, double foot) {
    final cs = '$year'.split('');
    _big = [
      for (final (i, c) in cs.indexed)
        yearBlock([
          [c]
        ],
            origin: Offset(i.isEven ? 24 : 60,
                i.isEven ? height * .2 - 40 : 40),
            width: 306,
            maxHeight: height * .8),
    ];
    _set = yearBlock([cs.sublist(0, 2), cs.sublist(2)],
        origin: Offset(_edge, top),
        width: _measure,
        maxHeight: math.min(600, height - top - foot),
        gap: 18);
  }

  @override
  void paint(Canvas canvas, Size size, double t) {
    final full = Offset.zero & size;
    if (t < _cut * 4) {
      final i = t ~/ _cut, l = t - i * _cut;
      final zoom = 1.10 - .10 * _out(_phase(l, 0, .3));
      _photo(canvas, photos[i], full, zoom: zoom);
      for (final d in _big[i]) {
        _dash(canvas, d, _colors[i], i.isOdd ? -430 : 430,
            _phase(l, -.05, .26));
      }
      if (cutouts[i] != null) _photo(canvas, cutouts[i], full, zoom: zoom);
      return;
    }
    canvas.drawRect(full, Paint()..color = const Color(0xFFF3F4F6));
    final l = t - _cut * 4;
    for (final (i, d) in _set.indexed) {
      final p = _phase(l, i * .09, .34);
      if (p <= 0) continue;
      final scale = 1.5 - .5 * _out(p);
      final by =
          Offset((i.isOdd ? 1 : -1) * 520 * _in(_phase(t, 4.64 + i * .03, .3)), 0);
      canvas.save();
      canvas.clipPath(d.at(by: by, scale: scale));
      _photo(
          canvas,
          photos[i],
          Rect.fromCenter(
              center: d.box.center + by,
              width: (d.box.width + 64) * scale,
              height: (d.box.height + 20) * scale),
          zoom: 1.25,
          dx: _look[i]);
      canvas.restore();
    }
  }
}

/// The number slides in over the crossing; the best day is written under it.
class YearSteps extends YearCard {
  YearSteps(this.number, this.photo,
      {required this.label, required this.best, required this.spoken})
      : super(length: 6, rest: 3);

  final String number, best;
  final ui.Image? photo;
  @override
  final String label, spoken;
  @override
  String get fact => best;
  @override
  Color get text => Colors.white;
  @override
  double get textAt => .9;

  late List<YearDigit> _digits;

  @override
  void layout(double height, double top, double foot) => _digits = yearBlock(yearLines(number),
      origin: Offset(_edge, top),
      width: _measure,
      maxHeight: math.min(430, height - top - foot));

  @override
  void paint(Canvas canvas, Size size, double t) {
    _photo(canvas, photo, Offset.zero & size,
        zoom: 1.12, dx: .2);
    final n = _digits.length;
    for (final (i, d) in _digits.indexed) {
      final gone = _phase(t, 5.5 + (n - i) * .02, .36);
      gone > 0
          ? _leave(canvas, d, _acid, 760, gone)
          : _dash(canvas, d, _acid, -560,
              _phase(t, -.10 + d.line * .09 + (n - i) * .028, .42));
    }
  }
}

/// Every figure stamped into steel, one after the other.
class YearLifted extends YearCard {
  YearLifted(this.number, this.steel,
      {required this.label, required this.fact, required this.spoken})
      : super(length: 7, rest: 4);

  final String number;
  final ui.Image? steel;
  @override
  final String label, fact, spoken;
  @override
  Color get text => Colors.white;
  @override
  double get textAt => _hitAt(_digits.length - 1) + .25;

  late List<YearDigit> _digits;
  final _stamped = <ui.Image>[];
  static const _px = 3.0, _pad = 26.0;

  /// A separator lands with the digit before it.
  double _hitAt(int i) {
    var j = -1;
    for (var k = 0; k <= i; k++) {
      if (_digits[k].isDigit) j++;
    }
    return .10 + j * .27 - j * j * .012;
  }

  @override
  void layout(double height, double top, double foot) {
    dispose();
    _digits = yearBlock(yearLines(number),
        origin: Offset(_edge + 2, top + 30),
        width: _measure - 6,
        maxHeight: yearNumberHeight(
            number, math.min(560, height - top - 30 - foot)),
        gap: 44);
    for (final d in _digits) {
      _stamped.add(_stamp(d, Size(_w, height)));
    }
  }

  /// The figure in the metal, drawn once: blurs are too dear for every frame.
  ui.Image _stamp(YearDigit d, Size sheet) {
    final area = d.path.getBounds().inflate(_pad);
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec)
      ..scale(_px)
      ..translate(-area.left, -area.top);
    Paint soft(Color c, double sigma) => Paint()
      ..color = c
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, sigma);
    canvas.drawPath(
        d.path.shift(const Offset(3, 7)), soft(const Color(0x9E000000), 7));
    canvas.drawPath(d.path.shift(const Offset(.6, 2.4)),
        Paint()..color = const Color(0xFFD94A1A));
    canvas.drawPath(d.path.shift(const Offset(-.6, -1.6)),
        Paint()..color = const Color(0xFFEEF1F4));
    canvas.save();
    canvas.clipPath(d.path);
    // The face: the sheet itself, lit.
    canvas.saveLayer(area, Paint());
    _photo(canvas, steel, Offset.zero & sheet,
        zoom: 1.6, empty: const Color(0xFF8A8D93));
    canvas.drawRect(
        area,
        Paint()
          ..color = const Color(0xFF707276)
          ..blendMode = BlendMode.colorDodge);
    canvas.restore();
    canvas.drawRect(area, Paint()..color = const Color(0x29E8ECF0));
    canvas.drawRect(
        area,
        Paint()
          ..shader = ui.Gradient.linear(d.box.topLeft, d.box.bottomLeft, const [
            Color(0x57FFFFFF),
            Color(0x0AFFFFFF),
            Color(0x42141820),
          ], const [
            0,
            .5,
            1
          ]));
    // Inside edges: one in shade, the other catching the light.
    final around = Path.combine(PathOperation.difference,
        Path()..addRect(area.inflate(20)), d.path);
    canvas.drawPath(
        around.shift(const Offset(-2, -3.5)), soft(const Color(0xCC12161C), 2.5));
    canvas.drawPath(
        around.shift(const Offset(1.6, 2.6)), soft(const Color(0xBFFFFFFF), 2.5));
    canvas.restore();
    final picture = rec.endRecording();
    final image = picture.toImageSync(
        (area.width * _px).ceil(), (area.height * _px).ceil());
    picture.dispose();
    return image;
  }

  @override
  void paint(Canvas canvas, Size size, double t) {
    final full = Offset.zero & size;
    _photo(canvas, steel, full, empty: const Color(0xFF55585F));
    final gone = _in(_phase(t, 6.72, .28));
    for (final (i, d) in _digits.indexed) {
      final since = t - _hitAt(i);
      if (since < 0) continue;
      final p = _out(_phase(since, 0, .16));
      final area = d.path.getBounds().inflate(_pad);
      canvas.drawImageRect(
          _stamped[i],
          Offset.zero &
              Size(_stamped[i].width.toDouble(), _stamped[i].height.toDouble()),
          area,
          Paint()
            ..filterQuality = FilterQuality.medium
            ..color = Colors.white.withValues(alpha: p * (1 - gone)));
      final hot = math.exp(-since * 5.5);
      if (d.isDigit && hot > .01) {
        final c = d.box.center;
        canvas.drawCircle(
            c,
            110,
            Paint()
              ..blendMode = BlendMode.plus
              ..shader = ui.Gradient.radial(c, 110, [
                const Color(0xFFFF6014).withValues(alpha: .95 * hot),
                const Color(0x00FF6014),
              ]));
      }
    }
  }

  @override
  void dispose() {
    for (final i in _stamped) {
      i.dispose();
    }
    _stamped.clear();
  }
}

/// One peg for each day of the run; together they are the number.
class YearRun extends YearCard {
  YearRun(this.days,
      {required this.label, required this.fact, required this.spoken})
      : super(length: 7, rest: 4);

  final int days;
  @override
  final String label, fact, spoken;
  @override
  Color get text => _ink;
  @override
  double get textAt => 2.9;

  late List<Offset> pegs;
  late double _r;

  @override
  void layout(double height, double top, double foot) {
    final (found, gap) = pegsFor(
        days,
        Rect.fromLTWH(_edge, top + 30, _measure,
            math.min(350, height - top - 30 - foot)));
    pegs = found;
    _r = math.min(15, gap * .42);
  }

  @override
  void paint(Canvas canvas, Size size, double t) {
    final turn = _inOut(_phase(t, 0, 3.2));
    final a = -2.45 + 1.1 * turn;
    final light = Offset(math.cos(a), math.sin(a));
    canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..shader = ui.Gradient.radial(
              Offset(195 + light.dx * 170, 330 + light.dy * 150), 760, const [
            Color(0xFFF4F3F0),
            Color(0xFFD9D9DB),
            Color(0xFF77797F),
          ], const [
            0,
            .42,
            1
          ]));
    final n = pegs.length;
    double up(int i) =>
        _out(_phase(t, .3 + 2.3 * math.pow(i / n, .72), .26)) *
        (1 - _in(_phase(t, 6.66 + .2 * (1 - i / n), .12)));
    final reach = _r * (3.4 - 1.2 * turn);
    final shade = Path();
    for (final (i, o) in pegs.indexed) {
      final u = up(i);
      if (u <= 0) continue;
      final e = o - light * reach * u;
      shade
        ..moveTo(o.dx, o.dy)
        ..lineTo(e.dx, e.dy);
    }
    // One stroke, so shadows that cross do not add up.
    canvas.drawPath(
        shade,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = _r * 1.75
          ..color = const Color(0x3D0B1030));
    for (final (i, o) in pegs.indexed) {
      final u = up(i);
      if (u <= 0) continue;
      final r = _r * (.4 + .6 * u);
      canvas.drawCircle(o, r, Paint()..color = const Color(0xFF1022B4));
      canvas.drawCircle(
          o - Offset(0, 3 * u), r, Paint()..color = _blue);
      canvas.drawCircle(o - Offset(0, 3 * u) + light * r * .45, r * .24,
          Paint()..color = const Color(0x8CFFFFFF));
    }
  }
}

/// The centre line of each figure in a unit box, y down.
const _strokes = [
  'M.5 0C.85 0 1 .2 1 .5C1 .8 .85 1 .5 1C.15 1 0 .8 0 .5C0 .2 .15 0 .5 0Z',
  'M.12 .16L.55 0L.55 1',
  'M0 .24C0 .08 .2 0 .5 0C.82 0 1 .1 1 .27C1 .5 .3 .68 0 1L1 1',
  'M0 .14C.12 .04 .3 0 .5 0C.8 0 .96 .1 .96 .25C.96 .4 .78 .48 .42 .48'
      'C.8 .48 1 .58 1 .74C1 .9 .8 1 .5 1C.28 1 .1 .96 0 .86',
  'M.78 1L.78 0L0 .7L1 .7',
  'M.94 0L.12 0L.06 .44C.2 .38 .34 .36 .5 .36C.82 .36 1 .48 1 .68'
      'C1 .88 .8 1 .48 1C.26 1 .1 .96 0 .86',
  'M.9 .06C.4 .06 0 .3 0 .68C0 .9 .2 1 .5 1C.8 1 1 .9 1 .7'
      'C1 .5 .8 .42 .5 .42C.24 .42 .06 .52 0 .68',
  'M0 0L1 0C.7 .3 .45 .64 .36 1',
  'M.5 .47C.2 .47 .06 .38 .06 .24C.06 .08 .24 0 .5 0C.76 0 .94 .08 .94 .24'
      'C.94 .38 .8 .47 .5 .47C.16 .47 0 .58 0 .74C0 .92 .2 1 .5 1'
      'C.8 1 1 .92 1 .74C1 .58 .84 .47 .5 .47Z',
  'M.1 .94C.6 .94 1 .7 1 .32C1 .1 .8 0 .5 0C.2 0 0 .1 0 .3'
      'C0 .5 .2 .58 .5 .58C.76 .58 .94 .48 1 .32',
];

ui.PathMetric _stroke(int digit, Offset Function(double x, double y) to) {
  final path = Path();
  for (final m in RegExp('([MLCZ])([^MLCZ]*)').allMatches(_strokes[digit])) {
    final v = [
      for (final n in m[2]!.trim().split(' '))
        if (n.isNotEmpty) double.parse(n),
    ];
    final p = [for (var i = 0; i < v.length; i += 2) to(v[i], v[i + 1])];
    switch (m[1]) {
      case 'M':
        path.moveTo(p[0].dx, p[0].dy);
      case 'L':
        path.lineTo(p[0].dx, p[0].dy);
      case 'C':
        path.cubicTo(
            p[0].dx, p[0].dy, p[1].dx, p[1].dy, p[2].dx, p[2].dy);
      default:
        path.close();
    }
  }
  return path.computeMetrics().first;
}

/// Exactly [n] pegs spaced evenly along the figures of [n], in one to three
/// rows depending on how many there are to spend, and the spacing.
(List<Offset>, double) pegsFor(int n, Rect area) {
  final ds = '$n'.split('').map(int.parse).toList(), m = ds.length;
  final rows = n / m <= 45
      ? 1
      : n / m <= 95
          ? 2
          : 3;
  final pad = rows > 1 ? 32.0 : 22.0, gap = m > 1 ? pad + 10 : 0.0;
  const slant = .06;
  final h = area.height;
  final dw =
      math.min(170.0, (area.width - pad - h * slant - gap * (m - 1)) / m);
  final x0 = area.left + (area.width - dw * m - gap * (m - 1)) / 2;
  final lines = [
    for (final (i, d) in ds.indexed)
      _stroke(
          d,
          (x, y) => Offset(
              x0 + i * (dw + gap) + x * dw + (.5 - y) * h * slant,
              area.top + y * h)),
  ];
  final total = lines.fold(0.0, (a, l) => a + l.length);
  // Offset across the stroke, and how far along the first peg starts.
  final tracks = const [
    [(0, 0.0)],
    [(1, 0.0), (-1, .5)],
    [(2, 0.0), (0, .5), (-2, 0.0)],
  ][rows - 1];

  List<Offset> put(double s) {
    final out = <Offset>[];
    for (final l in lines) {
      final k = math.max(1, (l.length / s).round());
      for (final (side, start) in tracks) {
        final count = k + (l.isClosed || start != 0 ? 0 : 1);
        for (var i = 0; i < count; i++) {
          final t = l.getTangentForOffset(
              math.min(l.length, l.length * (i + start) / k))!;
          final o = t.position +
              Offset(-t.vector.dy, t.vector.dx) * (side * s * .42);
          if (!out.any((p) => (p - o).distance < s * .8)) out.add(o);
        }
      }
    }
    return out;
  }

  final even = total * rows / n;
  var best = <Offset>[];
  var spacing = even;
  for (var s = even * 1.5; s > even * .3; s *= .99) {
    final o = put(s);
    if (o.length >= n && (best.isEmpty || o.length < best.length)) {
      best = o;
      spacing = s;
    }
    if (best.isNotEmpty && (best.length == n || s < spacing * .94)) break;
  }
  // One or two too many: drop the ones that sit tightest.
  while (best.length > n) {
    var tight = 0;
    var least = double.infinity;
    for (final (i, a) in best.indexed) {
      final near = [
        for (final (j, b) in best.indexed)
          if (j != i) (a - b).distance,
      ]..sort();
      final d = near[0] + near[1];
      if (d < least) {
        least = d;
        tight = i;
      }
    }
    best.removeAt(tight);
  }
  best.sort((a, b) => (a.dx + a.dy * .1).compareTo(b.dx + b.dy * .1));
  return (best, spacing);
}

/// The bed behind ribbed glass, which slides away.
class YearSleep extends YearCard {
  YearSleep(this.number, this.photo, this.glass,
      {required this.label, required this.fact, required this.spoken})
      : super(length: 7, rest: 4);

  final String number;
  final ui.Image? photo;

  /// Null when the shader cannot be loaded: the picture is then clear all along.
  final ui.FragmentShader? glass;
  @override
  final String label, fact, spoken;
  @override
  Color get text => _night;
  @override
  double get textAt => 1.7;

  late List<YearDigit> _digits;
  ui.Image? _scene;
  static const _px = 2.0;

  void _paintScene(Canvas canvas, Size size) {
    _photo(canvas, photo, Offset.zero & size, empty: const Color(0xFFC6D5E6));
    for (final d in _digits) {
      canvas.drawPath(d.path, Paint()..color = const Color(0xFF0E1A52));
    }
  }

  @override
  void layout(double height, double top, double foot) {
    dispose();
    _digits = yearBlock(yearLines(number),
        origin: Offset(_edge, top),
        width: _measure,
        maxHeight:
            yearNumberHeight(number, math.min(330, height - top - foot)));
    final rec = ui.PictureRecorder();
    _paintScene(Canvas(rec)..scale(_px), Size(_w, height));
    final picture = rec.endRecording();
    _scene =
        picture.toImageSync((_w * _px).round(), (height * _px).round());
    picture.dispose();
  }

  @override
  void paint(Canvas canvas, Size size, double t) {
    final h = size.height;
    // Clear above this line on the way in, and glass again on the way out.
    final edge = t < 5
        ? h * _inOut(_phase(t, .9, 2))
        : h * (1 - _inOut(_phase(t, 6.35, .65)));
    final full = Offset.zero & size;
    final glass = this.glass;
    if (glass == null || edge >= h) {
      canvas.drawImageRect(_scene!, Rect.fromLTWH(0, 0, _w * _px, h * _px),
          full, Paint()..filterQuality = FilterQuality.medium);
      return;
    }
    glass
      ..setFloat(0, _w)
      ..setFloat(1, h)
      ..setFloat(2, edge)
      ..setFloat(3, 34)
      ..setImageSampler(0, _scene!);
    canvas.drawRect(full, Paint()..shader = glass);
  }

  @override
  void dispose() {
    _scene?.dispose();
    _scene = null;
  }
}

/// The year on top and, under it, the person's days as one line.
class YearFinal extends YearCard {
  YearFinal(this.wrap, this.photo, {required this.label, required this.spoken})
      : super(length: double.infinity, rest: 4.4);

  final YearWrap wrap;
  final ui.Image? photo;
  @override
  final String label, spoken;
  @override
  Color get text => Colors.white;
  @override
  double get textAt => 3.9;

  late List<YearDigit> _digits;
  ui.PathMetric? _line;

  @override
  void layout(double height, double top, double foot) {
    _digits = yearBlock(['${wrap.window.year}'.split('')],
        origin: Offset(_edge, top),
        width: _measure,
        maxHeight: math.min(190, (height - top - foot) * .4));
    final from = yearBounds(_digits).bottom + 24;
    final room = height - foot - from;
    // Under a month there is not one full lap to draw.
    _line = wrap.line.length < 30
        ? null
        : yearLine(wrap.line,
                Rect.fromLTWH(37, from + math.max(0, room - 356) / 2, 316,
                    math.min(356, room)))
            .computeMetrics()
            .first;
  }

  @override
  void paint(Canvas canvas, Size size, double t) {
    final full = Offset.zero & size;
    _photo(canvas, photo, full, zoom: 1.1);
    canvas.drawRect(
        full,
        Paint()
          ..shader = ui.Gradient.linear(Offset.zero, full.bottomLeft, const [
            Color(0x38160826),
            Color(0x9E160826),
            Color(0xBD160826),
          ], const [
            0,
            .3,
            1
          ]));
    final p = 1 - math.pow(1 - _phase(t, 0, 3.5), 2.2).toDouble();
    if (_line case final line? when p > 0) {
      canvas.drawPath(
          line.extractPath(0, line.length * p),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..strokeWidth = wrap.partial ? 7 : 4.5
            ..color = _coral);
      final tip = line.getTangentForOffset(line.length * p);
      if (p < 1 && tip != null) {
        canvas.drawCircle(tip.position, 9, Paint()..color = Colors.white);
      }
    }
    for (final (i, d) in _digits.indexed) {
      final a = _out(_phase(t, 3.25 + i * .12, .36));
      if (a <= 0) continue;
      canvas.drawPath(d.at(scale: 1.7 - .7 * a),
          Paint()..color = Colors.white.withValues(alpha: math.min(1, a * 2)));
    }
  }
}

/// A lap for each month, filling [area]: steps push the lap out, sleep shifts
/// it down.
Path yearLine(List<({double steps, double sleep})> days, Rect area) {
  final raw = <Offset>[
    for (final (i, d) in days.indexed)
      () {
        final a = i / 30.4 * 2 * math.pi - math.pi / 2;
        final r = .4 + .6 * d.steps, tilt = -.42 + .84 * i / 365;
        final x = r * math.cos(a) * .8, y = r * math.sin(a);
        return Offset(x * math.cos(tilt) - y * math.sin(tilt),
            x * math.sin(tilt) + y * math.cos(tilt) + (d.sleep - .5) * .22);
      }(),
  ];
  var box = Rect.fromPoints(raw.first, raw.first);
  for (final o in raw) {
    box = box.expandToInclude(Rect.fromPoints(o, o));
  }
  final k = math.min(area.width / math.max(box.width, .01),
      area.height / math.max(box.height, .01));
  final points = [for (final o in raw) area.center + (o - box.center) * k];
  // Through the midpoints, each day a control point: no corners.
  final path = Path()..moveTo(points.first.dx, points.first.dy);
  for (var i = 1; i < points.length - 1; i++) {
    final mid = (points[i] + points[i + 1]) / 2;
    path.quadraticBezierTo(points[i].dx, points[i].dy, mid.dx, mid.dy);
  }
  return path..lineTo(points.last.dx, points.last.dy);
}

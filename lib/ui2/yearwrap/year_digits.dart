// year_digits.dart: sets a number as a justified block of heavy figures, each
// one a path the cards can clip to, stamp or drop in on its own.

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'year_glyphs.dart';

const _cap = 1390.0, _gap = 22.0, _bearing = 45.0;

/// One figure, placed. [path] is in the block's own space.
class YearDigit {
  final String char;
  final Path path;
  final Rect box;

  /// 0 for the first line, 1 for the second.
  final int line;
  const YearDigit(this.char, this.path, this.box, this.line);

  bool get isDigit => _isDigit(char);

  /// Drawn [scale] times its size about its own middle, then moved by [by].
  Path at({Offset by = Offset.zero, double scale = 1}) {
    if (scale == 1) return by == Offset.zero ? path : path.shift(by);
    final c = box.center;
    return path.transform((Matrix4.identity()
          ..translateByDouble(c.dx + by.dx, c.dy + by.dy, 0, 1)
          ..scaleByDouble(scale, scale, 1, 1)
          ..translateByDouble(-c.dx, -c.dy, 0, 1))
        .storage);
  }
}

bool _isDigit(String c) => c.length == 1 && '0123456789'.contains(c);

double _lerp(double a, double b, double t) => a + (b - a) * t;

/// The two drawn widths around [w] (50 to 150) and how far between them it is.
(int, int, double) _between(double w) {
  final u = ((w - 50) / 50).clamp(0.0, 2.0);
  final a = u >= 1 ? 1 : 0;
  return (a, a + 1, u - a);
}

double _advance(String c, double w) {
  final (a, b, t) = _between(w);
  final adv = kYearGlyphs[c]!.$2;
  return _lerp(adv[a], adv[b], t) + _gap;
}

double _width(List<String> cs, double w) =>
    cs.fold(0.0, (s, c) => s + _advance(c, w)) - _gap;

Path _glyph(String c, double w, double x, double y, double sx, double sy) {
  final (ops, _, lists) = kYearGlyphs[c]!;
  final (a, b, t) = _between(w);
  final path = Path();
  var i = 0;
  Offset next() {
    final px = _lerp(lists[a][i], lists[b][i], t);
    final py = _lerp(lists[a][i + 1], lists[b][i + 1], t);
    i += 2;
    // A comma's tail is drawn at half length: lines sit close.
    return Offset(x + px * sx, y - py * (py < 0 ? sy * .5 : sy));
  }

  for (final op in ops.split('')) {
    switch (op) {
      case 'M':
        final p = next();
        path.moveTo(p.dx, p.dy);
      case 'L':
        final p = next();
        path.lineTo(p.dx, p.dy);
      case 'Q':
        final p = next(), q = next();
        path.quadraticBezierTo(p.dx, p.dy, q.dx, q.dy);
      default:
        path.close();
    }
  }
  return path;
}

/// Six digits or more go on two lines, broken at the group separator that
/// leaves them most alike. Separators the face has no figure for (a space)
/// still mark where a line may break.
List<List<String>> yearLines(String number) {
  final cs = <String>[], breaks = <int>[];
  for (final c in number.split('')) {
    if (kYearGlyphs.containsKey(c)) cs.add(c);
    if (!_isDigit(c) && cs.isNotEmpty) breaks.add(cs.length);
  }
  if (cs.where(_isDigit).length < 6) return [cs];
  var best = 0;
  var least = double.infinity;
  for (final b in breaks) {
    if (b >= cs.length) continue;
    final d = (_width(cs.sublist(0, b), 50) - _width(cs.sublist(b), 50)).abs();
    if (d < least) {
      least = d;
      best = b;
    }
  }
  return best == 0 ? [cs] : [cs.sublist(0, best), cs.sublist(best)];
}

/// [lines] filling [width] from the top left at [origin], every line widened to
/// the same measure and none taller than [maxHeight] allows.
List<YearDigit> yearBlock(
  List<List<String>> lines, {
  required Offset origin,
  required double width,
  required double maxHeight,
  double gap = 26,
  double tall = 1.32,
}) {
  final long = lines.map((l) => _width(l, 50)).reduce(math.max);
  // Never flat or upside down, however little room there is.
  final h = math.max(
      12.0,
      math.min(_cap * width / long * tall,
          (maxHeight - gap * (lines.length - 1)) / lines.length));
  final out = <YearDigit>[];
  for (final (j, line) in lines.indexed) {
    var lo = 50.0, hi = 150.0;
    final want = width / (h / _cap / math.min(1.5, tall * .91));
    for (var k = 0; k < 24; k++) {
      final mid = (lo + hi) / 2;
      _width(line, mid) < want ? lo = mid : hi = mid;
    }
    // A short number at its widest would still be stretched: leave it narrower
    // than the measure instead.
    final sx = math.min(width / _width(line, lo), h / _cap * 1.5);
    final y = origin.dy + j * (h + gap) + h;
    var x = origin.dx;
    for (final c in line) {
      final adv = _advance(c, lo) * sx;
      out.add(YearDigit(c, _glyph(c, lo, x - _bearing * sx, y, sx, h / _cap),
          Rect.fromLTWH(x, y - h, adv, h), j));
      x += adv;
    }
  }
  return out;
}

/// The tallest a number may stand: one or two slanted figures any taller would
/// lean out of the screen.
double yearNumberHeight(String number, double room) =>
    number.length < 3 ? math.min(280, room) : room;

Rect yearBounds(List<YearDigit> digits) =>
    digits.map((d) => d.box).reduce((a, b) => a.expandToInclude(b));

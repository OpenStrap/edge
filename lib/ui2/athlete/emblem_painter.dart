// Draws an athlete type emblem: the plate, its rim and glow, and the dots of
// the figure. A port of the design hand-off's reference renderer; colours,
// stops and sizes are the design's own and are not theme tokens, because the
// plate is the same dark object on a light and on a dark surface.
//
// Everything is in view units (a 1000 wide board) and scaled at the end.
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'emblem_model.dart';

/// The part of the board a dotted emblem is painted into. Blades, wings and the
/// glow go past the plate.
const emblemWindow = Rect.fromLTWH(0, -60, 1000, 1060);

/// The part a solid (small) emblem fills. An emblem's stated size is the width
/// of this box, so both kinds line up.
const emblemBox = Rect.fromLTWH(70, -20, 860, 990);

/// The board the plate pictures are made on, with room for the blur.
const _sheet = Rect.fromLTWH(-120, -120, 1240, 1240);

/// A `#rrggbb` from the emblem file, at [alpha].
Color emblemColor(String hex, [double alpha = 1]) =>
    Color(int.parse('ff${hex.substring(1)}', radix: 16))
        .withValues(alpha: alpha);

Path _polygon(int n, Offset Function(int i) at) =>
    Path()..addPolygon([for (var i = 0; i < n; i++) at(i)], true);

/// The plate's outline, bevel and rim for one size row.
class _Plate {
  final Path plate, inner, ring;
  _Plate._(this.plate, this.inner, this.ring);

  factory _Plate(EmblemSpec sp, EmblemSize size) {
    final o = sp.outline, d = sp.inward, n = o.length ~/ 2;
    Offset moved(int i, double by) => Offset(
        o[i * 2] + d[i * 2] * by, o[i * 2 + 1] + d[i * 2 + 1] * by);
    // The rim is thick toward the light and thin away from it.
    double width(int i) {
      final a = math.atan2(500 - o[i * 2 + 1], o[i * 2] - 500) - sp.rimAngle;
      return size.rimLo +
          (size.rimHi - size.rimLo) *
              math.pow(.5 + .5 * math.cos(a), sp.rimPower);
    }

    final plate = _polygon(n, (i) => moved(i, 0));
    return _Plate._(
      plate,
      _polygon(n, (i) => moved(i, sp.bevel)),
      Path()
        ..fillType = PathFillType.evenOdd
        ..addPath(plate, Offset.zero)
        ..addPath(_polygon(n, (i) => moved(i, width(i))), Offset.zero),
    );
  }
}

Paint _linear(Offset a, Offset b, List<Color> colors, List<double> stops) =>
    Paint()..shader = ui.Gradient.linear(a, b, colors, stops);

Paint _radial(Offset c, double r, List<Color> colors, [List<double>? stops]) =>
    Paint()..shader = ui.Gradient.radial(c, r, colors, stops);

/// [path] as light: blurred, with an optional stroke to widen it.
void _blurred(Canvas g, Path path, double sigma, Color color,
    [double stroke = 0]) {
  final paint = Paint()
    ..color = color
    ..maskFilter = MaskFilter.blur(BlurStyle.normal, sigma);
  g.drawPath(path, paint);
  if (stroke > 0) {
    g.drawPath(
        path,
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke);
  }
}

/// The dots as one path, each grown by [grow]; with [bladeOnly], just the ones
/// that cut the rim.
Path emblemDotPath(EmblemDots d, {double grow = 0, bool bladeOnly = false}) {
  final path = Path();
  for (var i = 0; i < d.length; i++) {
    if (bladeOnly && d.cutsRim[i] == 0) continue;
    path.addOval(Rect.fromCircle(
        center: Offset(d.xyr[i * 3], d.xyr[i * 3 + 1]),
        radius: d.xyr[i * 3 + 2] + grow));
  }
  return path;
}

/// Everything about one emblem that is made once: the plate's flat pictures,
/// blurs included, and the finished emblem at rest. Turning only moves these
/// and draws new dots. Made with `turns: false` it keeps only the finished
/// emblem. [dispose] it.
class EmblemArt {
  final EmblemSpec _sp;
  final EmblemSampler _sampler;
  final Map<String, String> _c;
  final bool _light;
  final _Plate _plate;

  /// Whether the flat pictures are kept for turning.
  final bool _turns;
  late final ui.Image _glow, _face, _halo, _rim;

  /// The dots at rest, in view units.
  late final Path restDots;

  /// The emblem facing forward, covering [emblemWindow].
  late final ui.Image still;

  EmblemArt._(this._sp, this._sampler, this._c, this._light, this._plate,
      this._turns);

  /// [width] is how wide [emblemWindow] will be drawn, in device pixels.
  static Future<EmblemArt> make({
    required EmblemModel model,
    required EmblemType type,
    required EmblemSize size,
    required double width,
    required bool light,
    required bool turns,
  }) async {
    final sp = model.spec;
    final a = EmblemArt._(
        sp, EmblemSampler(model, size), type.color, light, _Plate(sp, size),
        turns);
    final k = width / emblemWindow.width;
    final made = <ui.Image>[];
    Future<ui.Image> picture(Rect board, void Function(Canvas g) draw) async {
      final rec = ui.PictureRecorder();
      final g = Canvas(rec)
        ..scale(k)
        ..translate(-board.left, -board.top);
      draw(g);
      final pic = rec.endRecording();
      try {
        final image = await pic.toImage(
            (board.width * k).ceil(), (board.height * k).round());
        made.add(image);
        return image;
      } finally {
        pic.dispose();
      }
    }

    try {
      a._glow = await picture(_sheet, a._drawGlow);
      a._face = await picture(_sheet, a._drawFace);
      final rest = a.restDots = emblemDotPath(a._sampler.dots(0, 0));
      a._halo = await picture(_sheet, (g) {
        g.clipPath(a._plate.plate);
        _blurred(g, rest, 26, a._col('core', .42));
      });
      a._rim = await picture(
          _sheet, (g) => g.drawPath(a._plate.ring, a._rimPaint()));
      a.still = await picture(emblemWindow, (g) => a._draw(g, 0, 0));
      if (!turns) a._disposeFlat();
      return a;
    } catch (_) {
      for (final i in made) {
        i.dispose();
      }
      rethrow;
    }
  }

  void dispose() {
    if (_turns) _disposeFlat();
    still.dispose();
  }

  void _disposeFlat() {
    for (final i in [_glow, _face, _halo, _rim]) {
      i.dispose();
    }
  }

  Color _col(String name, [double alpha = 1]) => emblemColor(_c[name]!, alpha);

  Paint _rimPaint() => _linear(const Offset(80, 700), const Offset(920, 260),
      [_col('rim0'), _col('core'), _col('hot'), _col('rim1')], [0, .5, .86, 1]);

  void _drawGlow(Canvas g) {
    if (_light) {
      // On a light surface the light around the plate becomes its shadow.
      g.translate(0, 16);
      _blurred(g, _plate.plate, 26, emblemColor('#1a1420', .30));
    } else {
      _blurred(g, _plate.ring, 26, _col('core', .40), 10);
    }
  }

  void _drawFace(Canvas g) {
    g.clipPath(_plate.plate);
    g.drawRect(
        _sheet,
        _linear(const Offset(138, 0), const Offset(380, 990), [
          emblemColor('#241a2b'),
          emblemColor('#120c15'),
          emblemColor('#0c080e'),
        ], [0, .45, 1]));
    // Warm light from below, wider than it is tall.
    g.save();
    g.translate(520, 1010);
    g.scale(620, 330);
    g.drawRect(
        const Rect.fromLTWH(-2, -4, 4, 8),
        _radial(Offset.zero, 1, [
          _col('core', .62),
          emblemColor('#a23f78', .30),
          emblemColor('#5236be', .10),
          emblemColor('#5236be', 0),
        ], [0, .38, .72, 1]));
    g.restore();
    g.drawRect(_sheet,
        _radial(const Offset(930, 250), 520, [_col('core', .14), _col('core', 0)]));
    // The bevel band, the sheen on the glass inside it, and its fine line.
    g.drawPath(
        Path()
          ..fillType = PathFillType.evenOdd
          ..addPath(_plate.plate, Offset.zero)
          ..addPath(_plate.inner, Offset.zero),
        Paint()..color = _col('inn', .07));
    g.drawPath(
        _plate.inner,
        _linear(const Offset(114, 102), const Offset(593, 680),
            [emblemColor('#ffffff', 31 / 255), emblemColor('#ffffff', 0)],
            [0, .6]));
    g.drawPath(
        _plate.inner,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..color = _col('line', .16));
    _blurred(g, _plate.ring, 9, _col('core', .70), 6);
  }

  /// Paint the emblem into [box], the place [emblemWindow] takes on screen.
  void paint(Canvas g, Rect box, double yaw, double pitch) {
    if (!_turns || (yaw == 0 && pitch == 0)) {
      g.drawImageRect(
          still,
          Rect.fromLTWH(0, 0, still.width.toDouble(), still.height.toDouble()),
          box,
          Paint()..filterQuality = FilterQuality.medium);
      return;
    }
    g.save();
    g.translate(box.left, box.top);
    g.scale(box.width / emblemWindow.width);
    g.translate(-emblemWindow.left, -emblemWindow.top);
    _draw(g, yaw, pitch);
    g.restore();
  }

  /// Move the canvas onto the plane at depth [z] of the turned plate.
  void _plane(Canvas g, double z, double yaw, double pitch) {
    final s = _sp.s;
    final x0 = _sp.origin[0] + _sp.pivot[0] * s;
    final y0 = _sp.origin[1] - _sp.pivot[1] * s;
    final d = (z - _sp.pivot[2]) * s;
    final c = math.cos(yaw), sn = math.sin(yaw);
    final cb = math.cos(pitch), sb = math.sin(pitch);
    g.transform(Float64List.fromList([
      c, -sn * sb, 0, 0, //
      0, cb, 0, 0, //
      0, 0, 1, 0, //
      x0 * (1 - c) + d * sn, y0 * (1 - cb) + x0 * sn * sb + d * c * sb, 0, 1,
    ]));
  }

  void _put(Canvas g, ui.Image i, [double alpha = 1]) => g.drawImageRect(
      i,
      Rect.fromLTWH(0, 0, i.width.toDouble(), i.height.toDouble()),
      _sheet,
      Paint()
        ..filterQuality = FilterQuality.medium
        ..color = emblemColor('#ffffff', alpha));

  void _draw(Canvas g, double yaw, double pitch) {
    final dots = _sampler.dots(yaw, pitch);
    final dir = math.sin(yaw), t = math.min(1.0, dir.abs() * 1.6);

    // Step 7: glow, the glass edge, the glass, and a band of light across it.
    g.save();
    _plane(g, _sp.front, yaw, pitch);
    _put(g, _glow, .45 + .55 * math.cos(yaw));
    g.restore();
    if (t > 0) _edge(g, yaw, pitch);
    g.save();
    _plane(g, _sp.front, yaw, pitch);
    _put(g, _face);
    _put(g, _halo, 1 - .85 * t);
    if (t > 0) {
      g.clipPath(_plate.plate);
      final x = 500 - dir * 620;
      g.drawRect(
          const Rect.fromLTWH(0, 0, 1000, 1000),
          _linear(Offset(x - 190, 80), Offset(x + 190, 240),
              [_col('rim1', 0), _col('rim1', 43 / 255 * t), _col('rim1', 0)],
              [0, .5, 1]));
    }
    g.restore();

    // Step 8: the rim on its own layer, so the blade can cut it.
    g.saveLayer(emblemWindow, Paint());
    g.save();
    _plane(g, _sp.front, yaw, pitch);
    _put(g, _rim);
    if (t > 0) {
      g.drawRect(
          const Rect.fromLTWH(-60, -60, 1120, 1120),
          _radial(Offset(500 - dir * 520, 210), 420,
              [_col('rim1', t), _col('rim1', 0)])
            ..blendMode = BlendMode.srcATop);
    }
    g.restore();
    g.drawPath(emblemDotPath(dots, grow: 7, bladeOnly: true),
        Paint()..blendMode = BlendMode.dstOut);
    g.restore();

    // Step 9: the dots.
    g.drawPath(
        emblemDotPath(dots),
        _linear(const Offset(250, 760), const Offset(800, 120),
            [_col('low'), _col('core'), _col(_light ? 'light1' : 'lite')],
            [0, .55, 1]));
  }

  /// The glass has a thickness: quads between its front and back outline, on
  /// the side that faces the viewer.
  void _edge(Canvas g, double yaw, double pitch) {
    final s = _sp.s, ox = _sp.origin[0], oy = _sp.origin[1];
    final px = _sp.pivot[0], py = _sp.pivot[1], pz = _sp.pivot[2];
    final c = math.cos(yaw), sn = math.sin(yaw);
    final cb = math.cos(pitch), sb = math.sin(pitch);
    final o = _sp.outline, d = _sp.inward, n = o.length ~/ 2;
    Offset at(int i, double depth) {
      final x = (o[i * 2] - ox) / s - px, y = (oy - o[i * 2 + 1]) / s - py;
      final z = depth - pz, z1 = z * c - x * sn;
      return Offset(ox + (x * c + z * sn + px) * s,
          oy - (y * cb - z1 * sb + py) * s);
    }

    final key = _sp.key;
    final dark = Color.lerp(_col('rim0'), emblemColor('#140a18'), .25)!;
    final bright = _col('rim1');
    final fill = Paint();
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = .8;
    for (var i = 0; i < n; i++) {
      final nx = -d[i * 2], ny = d[i * 2 + 1];
      final w = -nx * sn * cb + ny * sb;
      if (w <= .001) continue;
      final lit = math.pow(
              (nx * c * key[0] + (nx * sn * sb + ny * cb) * key[1] + w * key[2])
                  .clamp(0.0, 1.0),
              1.4) *
          .75;
      final color = Color.lerp(dark, bright, lit)!;
      final j = (i + 1) % n;
      final quad = Path()
        ..addPolygon(
            [at(i, _sp.front), at(j, _sp.front), at(j, _sp.back), at(i, _sp.back)],
            true);
      g.drawPath(quad, fill..color = color);
      g.drawPath(quad, line..color = color);
    }
  }
}

/// The emblem under 48 pt: solid shapes, no dots, never turned. Drawn straight
/// from the shared file into [box], the place [emblemBox] takes on screen.
void paintSolidEmblem(Canvas g, Rect box, EmblemSpec sp, EmblemType type,
    EmblemSize size) {
  Color col(String name) => emblemColor(type.color[name]!);
  final plate = _Plate(sp, size);
  g.save();
  g.translate(box.left, box.top);
  g.scale(box.width / emblemBox.width);
  g.translate(-emblemBox.left, -emblemBox.top);
  g.drawPath(
      plate.plate,
      _linear(const Offset(138, 0), const Offset(380, 990), [
        emblemColor('#2a1d30'),
        emblemColor('#140d17'),
        emblemColor('#2a1222'),
      ], [0, .5, 1]));
  g.drawPath(
      plate.ring,
      _linear(const Offset(80, 700), const Offset(920, 260),
          [col('rim0'), col('core'), col('hot')], [0, .5, 1]));
  final figure = Path()..fillType = PathFillType.evenOdd;
  for (final p in identical(size, sp.small) ? type.small : type.tiny) {
    figure.addPolygon(
        [for (var i = 0; i < p.length; i += 2) Offset(p[i], p[i + 1])], true);
  }
  g.drawPath(figure, Paint()..color = col('core'));
  g.restore();
}

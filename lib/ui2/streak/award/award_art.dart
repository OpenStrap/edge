// award_art.dart: what a tier painter is, and the drawing helpers they share.
//
// Everything is painted on the mock's 260 x 290 "stage": the shield box
// (64 x 72 units, scaled 2.4) sits at (53, 55.6), the art's centre at (130, 145).
// AwardHero maps the stage onto its widget. Light comes from the top left.
// No blur, no saveLayer, no ImageFilter: glows are radial gradients.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import '../../theme.dart';
import '../award_tier.dart';
import 'award_core.dart';

const double kStageW = 260, kStageH = 290;
const double kCX = 130, kCY = 145, kOX = 130, kOY = 190;
const double kShX = 53, kShY = 55.6, kShK = 2.4;

/// Per-paint environment: theme and the palette override the locked states use.
class AwardEnv {
  final bool light;

  /// Unlit greys, top / middle / bottom. Locked tiers pass slate or ember tones.
  final List<Color> unl;

  /// Ghost shield alpha multiplier (0 hides it), warmth and hairline width.
  final double ghostA, ghostW, ghostLw;
  const AwardEnv({
    required this.light,
    required this.unl,
    this.ghostA = 1,
    this.ghostW = 0,
    this.ghostLw = 1.5,
  });
  factory AwardEnv.of(bool light) =>
      AwardEnv(light: light, unl: light ? Award.unlitLt : Award.unlitDk);

  /// Additive glow is dark-theme only.
  bool get add => !light;
  AwardEnv copyWith({
    List<Color>? unl,
    double? ghostA,
    double? ghostW,
    double? ghostLw,
  }) => AwardEnv(
    light: light,
    unl: unl ?? this.unl,
    ghostA: ghostA ?? this.ghostA,
    ghostW: ghostW ?? this.ghostW,
    ghostLw: ghostLw ?? this.ghostLw,
  );
}

/// One tier's art: its pose track, painter and tracked points.
abstract class AwardArt {
  AwardTier get tier;
  AwardTrack get track;

  /// Paint at [ms] (real unlock ms, or loop time when [idle]) on the stage.
  /// [reduce] paints the settled frame at t = 0. Returns the sample drawn.
  AwardSample paint(
    Canvas c,
    double ms, {
    required bool idle,
    required AwardEnv env,
    bool reduce = false,
  });

  /// The tracked points (stage px) the seam test differentiates.
  List<Offset> pts(AwardSample s);

  /// Colour of the soft light behind the unlock sheet.
  Color get sheetLight;

  /// Opacity and scale of that light at a frame: it builds with the lit ramp,
  /// flashes once at the signature moment (1940-2350) and breathes with the idle.
  ({double a, double scale}) sheetGlow(AwardSample s, bool light) {
    final fl = s.idle
        ? 0.0
        : (s.t > 1940 && s.t < 2350 ? 1 - sg(s.t, 1940, 2350) : 0.0);
    return (
      a: math.min(
        1.0,
        (light ? .3 : .55) * cl(s.gl * 2) * s.lit + fl * (light ? .25 : .4),
      ),
      scale: 1 + .04 * math.sin(kTau * s.ck / 3240) + .25 * fl,
    );
  }
}

// ---- colour ---------------------------------------------------------------

Color rgba(Color c, double a) =>
    c.withValues(alpha: a < 0 ? 0 : (a > 1 ? 1 : a));
Color lerpC(Color a, Color b, double t) => Color.lerp(a, b, t)!;

// ---- paint shortcuts ------------------------------------------------------

Paint fillP(Color c) => Paint()..color = c;
Paint fillS(Shader s) => Paint()..shader = s;
Paint strokeP(
  Color c,
  double w, {
  StrokeCap cap = StrokeCap.butt,
  StrokeJoin join = StrokeJoin.round,
}) => Paint()
  ..color = c
  ..style = PaintingStyle.stroke
  ..strokeWidth = w
  ..strokeCap = cap
  ..strokeJoin = join;

Shader linear(
  double x0,
  double y0,
  double x1,
  double y1,
  List<Color> cols, [
  List<double>? stops,
]) => Gradient.linear(
  Offset(x0, y0),
  Offset(x1, y1),
  cols,
  stops ??
      (cols.length == 2
          ? null
          : [for (var i = 0; i < cols.length; i++) i / (cols.length - 1)]),
);

// ---- glow -----------------------------------------------------------------

final Map<int, Shader> _glowShaders = {};

/// A radial back light: alpha [a] at the centre, .45a at .35 r, .12a at .7 r,
/// clear at r. [add] = additive (BlendMode.plus), dark theme only. The
/// gradient is built once per colour in unit space; each call only moves it.
void glow(
  Canvas c,
  double x,
  double y,
  double r,
  double a,
  Color col,
  bool add,
) {
  if (a <= .01 || r <= 0) return;
  final base = col.withValues(alpha: 1);
  final sh = _glowShaders.putIfAbsent(
    base.toARGB32(),
    () => Gradient.radial(
      Offset.zero,
      1,
      [base, rgba(base, .45), rgba(base, .12), rgba(base, 0)],
      const [0, .35, .7, 1],
    ),
  );
  c.save();
  c.translate(x, y);
  c.scale(r);
  c.drawRect(
    const Rect.fromLTWH(-1, -1, 2, 2),
    Paint()
      ..shader = sh
      ..blendMode = add ? BlendMode.plus : BlendMode.srcOver
      ..colorFilter = ColorFilter.mode(
        Award.white.withValues(alpha: a > 1 ? 1 : a),
        BlendMode.modulate,
      ),
  );
  c.restore();
}

// ---- shapes ---------------------------------------------------------------

/// Closed Catmull-Rom through [m]: one cubic per point, the same verb count
/// in every pose (so poses can be lerped).
Path csp(List<Offset> m) {
  final n = m.length, p = Path()..moveTo(m[0].dx, m[0].dy);
  for (var i = 0; i < n; i++) {
    final p0 = m[(i - 1 + n) % n],
        p1 = m[i],
        p2 = m[(i + 1) % n],
        p3 = m[(i + 2) % n];
    p.cubicTo(
      p1.dx + (p2.dx - p0.dx) / 6,
      p1.dy + (p2.dy - p0.dy) / 6,
      p2.dx - (p3.dx - p1.dx) / 6,
      p2.dy - (p3.dy - p1.dy) / 6,
      p2.dx,
      p2.dy,
    );
  }
  return p..close();
}

/// A small irregular tapered fragment (Fire's teardrops).
void teardrop(
  Canvas c,
  double x,
  double y,
  double len,
  double wd,
  double ang,
  Color col,
  double a,
) {
  if (a <= .02 || len < .4) return;
  c.save();
  c.translate(x, y);
  c.rotate(ang);
  c.drawPath(
    Path()
      ..moveTo(len, 0)
      ..quadraticBezierTo(len * .2, -wd, -len * .5, 0)
      ..quadraticBezierTo(len * .2, wd, len, 0),
    fillP(rgba(col, a)),
  );
  c.restore();
}

void seg(
  Canvas c,
  double x0,
  double y0,
  double x1,
  double y1,
  double w,
  Color col,
  double a,
) {
  if (a <= .02) return;
  c.drawLine(
    Offset(x0, y0),
    Offset(x1, y1),
    strokeP(rgba(col, a), w, cap: StrokeCap.round),
  );
}

// ---- shield geometry and clips -------------------------------------------

Float64List _mat(
  double s,
  double tx,
  double ty, [
  double cx = 0,
  double cy = 0,
]) =>
    // scale s about (cx, cy), then translate (tx, ty): column-major 4x4
    Float64List.fromList([
      s,
      0,
      0,
      0,
      0,
      s,
      0,
      0,
      0,
      0,
      1,
      0,
      tx + cx - s * cx,
      ty + cy - s * cy,
      0,
      1,
    ]);

/// The shield outline in its own 64 x 72 space.
final Path kShieldPath = Path()
  ..moveTo(32, 4)
  ..lineTo(56, 12)
  ..lineTo(56, 34)
  ..cubicTo(56, 50, 46, 62, 32, 68)
  ..cubicTo(18, 62, 8, 50, 8, 34)
  ..lineTo(8, 12)
  ..close();

/// The inset rim (shapes stay inside the bevel).
final Path kRimPath = Path()
  ..moveTo(32, 10)
  ..lineTo(50, 16)
  ..lineTo(50, 34)
  ..cubicTo(50, 46, 43, 56, 32, 61)
  ..cubicTo(21, 56, 14, 46, 14, 34)
  ..lineTo(14, 16)
  ..close();

/// Length of the shield outline (for the draw-on).
final double kShieldLen = kShieldPath.computeMetrics().first.length;

final Path _rimStage = kRimPath.transform(_mat(kShK, kShX, kShY));
final Path _faceStage = kShieldPath.transform(
  _mat(
    kShK * .92,
    kShX + 32 * (kShK - kShK * .92),
    kShY + 37 * (kShK - kShK * .92),
  ),
);

/// Clip to the inset of the shield: shapes stay inside the bevel, glows spill.
void clipRim(Canvas c) => c.clipPath(_rimStage);

/// Clip to the shield face (outline inset 8 percent): a hero that may cross the
/// inset rim lines but never the shield edge.
void clipFace(Canvas c) => c.clipPath(_faceStage);

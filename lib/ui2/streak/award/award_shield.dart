// award_shield.dart: the shield as a material, one painter for every tier.
//
// One dark face (tiers 2 to 5), a surface gradient lit from the top left, an
// inner bevel, an outer edge lit to unlit, inset rims from Comet up, a light
// spill from the art, and a slow specular sweep once per 3240 ms of the idle
// loop. Surface, bevel and edge are static once the shield is complete: they
// are recorded into two cached ui.Pictures and only the spill and the sweep
// repaint. Also the ghost shield the locked states and the first beat use.

import 'dart:math' as math;
import 'dart:ui';

import '../../theme.dart';
import 'award_art.dart';
import 'award_core.dart';

/// Light thrown onto the shield face by the art: colour, alpha and a circle on the stage.
class AwardSpill {
  final Color color;
  final double a, x, y, r;
  const AwardSpill(this.color, this.a, this.x, this.y, this.r);
}

const List<double> _bevelK = [.4, .48, .62, .78, .95];
const List<double> _edgeW = [0, 0, .1, .2, .4];
const List<double> _rimA = [0, 0, 0, .45, .75];
const List<double> _hiMix = [0, 0, 0, .2, .5];

final Map<int, Picture> _baseCache = {}, _topCache = {};
Shader? _sweepShader;

Picture _record(void Function(Canvas) f) {
  final r = PictureRecorder();
  f(Canvas(r));
  return r.endRecording();
}

/// Face wash and surface gradient (shield space, full strength unless [w] < 1).
void _base(Canvas c, bool light, int g, double w) {
  if (g == 0) {
    c.drawPath(
      kShieldPath,
      fillP(rgba(Award.shieldWash, (light ? .07 : .05) * w)),
    );
  } else {
    c.drawPath(
      kShieldPath,
      fillP(rgba(Award.shieldWash, (light ? .11 : .18) * w)),
    );
  }
  c.drawPath(
    kShieldPath,
    fillS(
      linear(
        8,
        4,
        56,
        68,
        [
          rgba(Award.white, .08 * w),
          rgba(Award.white, 0),
          rgba(Award.black, .12 * w),
        ],
        const [0, .5, 1],
      ),
    ),
  );
}

/// Rims, bevel and edge ([sh] = how much of the edge is drawn on).
void _top(Canvas c, bool light, int g, double w, double sh) {
  final on = light ? Award.shieldOnLt : Award.shieldOnDk;
  if (g >= 3) {
    c.drawPath(
      kRimPath,
      strokeP(
        light ? rgba(on, _rimA[g] * w) : rgba(Award.white, _rimA[g] * w),
        1.5,
      ),
    );
    if (g >= 4) {
      c.save();
      c.translate(32, 37);
      c.scale(.86);
      c.translate(-32, -37);
      c.drawPath(
        kRimPath,
        strokeP(
          light ? rgba(on, .4 * w) : rgba(Award.white, .42 * w),
          1.1 / .86,
        ),
      );
      c.restore();
    }
  }
  c.drawPath(
    kRimPath,
    strokeP(Award.white, 1.1)
      ..shader = linear(
        14,
        10,
        50,
        61,
        [
          rgba(Award.white, _bevelK[g] * w),
          rgba(Award.white, 0),
          rgba(Award.black, .45 * w),
        ],
        const [0, .5, 1],
      ),
  );
  if (sh > 0) {
    final hi = lerpC(
      light ? Award.shieldHiLt : Award.shieldHiDk,
      light ? Award.shieldHiTopLt : Award.shieldHiTopDk,
      _hiMix[g],
    );
    final p = sh >= 1
        ? kShieldPath
        : kShieldPath.computeMetrics().first.extractPath(0, kShieldLen * sh);
    c.drawPath(
      p,
      strokeP(Award.white, 2 + _edgeW[g])
        ..shader = linear(8, 4, 56, 68, [hi, on]),
    );
  }
}

/// The ghost shield: a hairline in the shield's own space, lit on the top-left
/// edge; [w] = warmth moves the colour from slate toward the ember orange.
void ghostShield(Canvas c, bool light, double w, double a, double lw) {
  if (a <= .01) return;
  final on = light ? Award.shieldOnLt : Award.shieldOnDk;
  final col = lerpC(
    light ? Award.ghostLt : Award.ghostDk,
    on,
    math.min(1.0, w * .9),
  );
  c.drawPath(kShieldPath, strokeP(rgba(col, a), lw));
  c.drawPath(
    kShieldPath,
    strokeP(Award.white, lw)
      ..shader = linear(
        8,
        4,
        56,
        68,
        [
          rgba(Award.white, (light ? .7 : .34 + .3 * w) * a),
          rgba(Award.white, 0),
        ],
        const [0, .45],
      ),
  );
}

/// Paint the shield material in stage space for tier level [g] (0..4).
void paintShield(
  Canvas c,
  AwardSample s,
  AwardEnv env,
  int g, [
  AwardSpill? spill,
]) {
  final light = env.light, w = s.wash, sh = s.shield;
  final settled = w >= 1 && sh >= 1;
  c.save();
  c.translate(kShX, kShY);
  c.scale(kShK);
  if (s.ghostA > 0) {
    ghostShield(
      c,
      light,
      env.ghostW,
      s.ghostA * (1 - sh) * env.ghostA,
      env.ghostLw,
    );
  }
  final key = g * 2 + (light ? 1 : 0);
  if (w > 0) {
    if (settled) {
      c.drawPicture(
        _baseCache.putIfAbsent(
          key,
          () => _record((r) => _base(r, light, g, 1)),
        ),
      );
    } else {
      _base(c, light, g, w);
    }
  }
  if (spill != null && w > 0 && spill.a > .004) {
    final sx = (spill.x - kShX) / kShK, sy = (spill.y - kShY) / kShK;
    c.save();
    c.clipPath(kShieldPath);
    c.drawRect(
      const Rect.fromLTWH(0, 0, 64, 72),
      fillS(
        Gradient.radial(Offset(sx, sy), spill.r / kShK, [
          rgba(spill.color, spill.a * w),
          rgba(spill.color, 0),
        ]),
      ),
    );
    c.restore();
  }
  if (w > 0 || sh > 0) {
    if (settled) {
      c.drawPicture(
        _topCache.putIfAbsent(
          key,
          () => _record((r) => _top(r, light, g, 1, 1)),
        ),
      );
    } else {
      _top(c, light, g, w, sh);
    }
  }
  _sweep(c, s, w);
  c.restore();
}

/// The specular band crossing the shield once per 3240 ms (clipped to the shield).
void _sweep(Canvas c, AwardSample s, double w) {
  final ph =
      (((s.ck % kAwardPeriodMs) + kAwardPeriodMs) % kAwardPeriodMs) /
      kAwardPeriodMs;
  final a0 = s.idle ? 1.0 : sq(sg(s.t, 2800, 3260));
  if (ph >= .5 || a0 <= 0 || w <= .9) return;
  final u = -.35 + 1.7 * (ph / .5), a = .2 * a0 * math.sin(math.pi * ph / .5);
  if (a <= .002) return;
  final sh = _sweepShader ??= linear(
    0,
    0,
    14,
    10,
    [rgba(Award.white, 0), Award.white, rgba(Award.white, 0)],
    const [0, .5, 1],
  );
  final ox = 8 + u * 48, oy = 4 + u * 64;
  c.save();
  c.clipPath(kShieldPath);
  c.translate(ox, oy);
  c.drawRect(
    Rect.fromLTWH(-ox, -oy, 64, 72),
    Paint()
      ..shader = sh
      ..colorFilter = ColorFilter.mode(
        Award.white.withValues(alpha: a),
        BlendMode.modulate,
      ),
  );
  c.restore();
}

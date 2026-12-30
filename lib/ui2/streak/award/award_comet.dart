// award_comet.dart: Comet (180 days), one flame with a rounded, fuller head.
//
// The whole comet is Fire's flame laid along a path with its base lobe as the
// head and its tip trailing, hanging down and curving with the path. Three
// layers: outer (the whole form), inner (90 ms behind, hotter), core (170 ms
// behind, white-gold), the last two seated inside the head lobe. The form
// draws back 58 px along its path, streams in on an arc with the tail
// stretched to 1.22x, flashes on arrival and relaxes to 1.04x. No sphere,
// halo, trail or spark. Pose vector: 32 outline coordinates, distance behind
// rest, head size, coma glow, visibility.

import 'dart:math' as math;
import 'dart:ui';

import '../../theme.dart';
import '../award_tier.dart';
import 'award_art.dart';
import 'award_core.dart';
import 'award_fire.dart';
import 'award_shield.dart';

const double _cfx = kCX + 20, _cfy = kCY - 36, _kb = .8;
const double _cdx = -.4, _cdy = .916, _cnx = .916, _cny = .4;

List<double> _cp(
  double hs,
  double rh,
  double g,
  double v, {
  double sx = .8,
  double sy = 1,
  double lean = 0,
  double tip = 0,
  double tongue = 0,
}) => [
  ...firePose(sx: sx, sy: sy, lean: lean, tip: tip, tongue: tongue),
  hs,
  rh,
  g,
  v,
];

final AwardTrack _comet = AwardTrack(
  poses: {
    'LOCKED': _cp(0, 23, 0, 1, sy: 1.04),
    'UNLIT': _cp(0, 15, 0, 1, sy: .42, tip: -.2),
    'SAG': _cp(5, 14, .05, 1, sy: .4, tip: -.2),
    'COIL': _cp(26, 11, .7, 1, sx: .6, sy: .22, tip: -.3),
    'BACK': _cp(58, 11, .9, 1, sx: .6, sy: .2, tip: -.2),
    'IN': _cp(18, 24, 1.5, 1, sy: 1.15, tip: .2, lean: .1),
    'ARRIVE': _cp(0, 33, 2, 1, sy: 1.22, lean: .2, tip: .3, tongue: .5),
    'DROOP': _cp(0, 28, 1.2, 1, sy: 1.14, lean: .1, tip: .1),
    'A': _cp(0, 23, 1, 1, sy: 1.04),
    'B': _cp(0, 23.5, 1.1, 1, sy: 1.06, lean: -.06, tip: .12, tongue: .2),
    'LICK': _cp(0, 28, 1.25, 1, sy: 1.12, tip: .22, tongue: .3, lean: .03),
    'C': _cp(0, 27, .95, 1, sy: 1.02, lean: .1, tip: -.05, tongue: -.2),
  },
  lagw: [...fireLagWeights(), 0, .3, .2, 0],
  unlockKeys: const [
    UnlockKey(0, 'LOCKED', .5),
    UnlockKey(250, 'UNLIT', .5),
    UnlockKey(500, 'SAG', .5),
    UnlockKey(860, 'COIL', 1),
    UnlockKey(1150, 'BACK', .9),
    UnlockKey(1560, 'IN', 1),
    UnlockKey(1940, 'ARRIVE', .5, sc: 1.02),
    UnlockKey(2460, 'DROOP', .8),
    UnlockKey(kAwardSettle, 'A', .6),
  ],
  idleKeys: const [
    IdleKey(0, 'A', .6),
    IdleKey(900, 'B', .7),
    IdleKey(1710, 'LICK', 1),
    IdleKey(2340, 'C', .7),
  ],
);

/// The approach is a smooth arc: lateral offset -34 sin^4(pi s / 200), smooth
/// through s = 0, so an overshoot past rest cannot put a kink in the tail angle.
double _arc(double s) =>
    -34 * math.pow(math.sin(math.pi * math.min(s, 100) / 200), 4).toDouble();
double _arcD(double s) {
  if (s >= 100) return 0;
  final sn = math.sin(math.pi * s / 200);
  return -34 * 4 * sn * sn * sn * math.cos(math.pi * s / 200) * math.pi / 200;
}

class _Head {
  final double x, y, phi;
  const _Head(this.x, this.y, this.phi);
}

_Head _head(AwardSample s) {
  final hs = s.v[32], a = _arc(hs), d = _arcD(hs);
  final dvx = _cdx + _cnx * d,
      dvy = _cdy + _cny * d,
      dl = math.sqrt(dvx * dvx + dvy * dvy);
  return _Head(
    _cfx + _cdx * hs + _cnx * a,
    _cfy + _cdy * hs + _cny * a + s.dy,
    math.atan2(dvx / dl, -dvy / dl),
  );
}

/// Flame space (Fire's box, base at 48,113) to stage: base on the head, tip
/// trailing; the ripple on the tip points is Fire's.
List<Offset> _flame(AwardSample s, double k, _Head h, double ax) {
  final r = s.rip, ck = s.ck, cs = math.cos(h.phi), sn = math.sin(h.phi);
  return [
    for (var i = 0; i < 16; i++)
      () {
        final w = (i <= 3 || i >= 13) ? 1.0 : .3;
        final fx =
            s.v[2 * i] +
            r *
                (1.3 * w * math.sin(kTau * ck / 1080 + i * 1.7) +
                    .7 * w * math.sin(kTau * ck / 810 + i));
        final fy =
            s.v[2 * i + 1] + r * 1.1 * w * math.sin(kTau * ck / 810 + i * 2.3);
        final x = (fx - 48) * k, y = -(113 - fy) * k;
        return Offset(
          h.x + ax * sn + x * cs - y * sn,
          h.y - ax * cs + x * sn + y * cs,
        );
      }(),
  ];
}

List<Offset> cometPts(AwardSample s) {
  final h = _head(s);
  return [
    ..._flame(s, _kb, h, 0),
    Offset(h.x, h.y),
    Offset(kCX + s.v[33], kCY + s.v[34] * 10),
  ];
}

class _CometArt extends AwardArt {
  @override
  Color get sheetLight => Award.fireSpeckA;
  @override
  AwardTier get tier => AwardTier.comet;
  @override
  AwardTrack get track => _comet;
  @override
  List<Offset> pts(AwardSample s) => cometPts(s);

  @override
  AwardSample paint(
    Canvas c,
    double ms, {
    required bool idle,
    required AwardEnv env,
    bool reduce = false,
  }) {
    final t0 = reduce ? 0.0 : ms, id = idle || reduce, lt = env.light;
    final s = _comet.sample(t0, idle: id),
        s2 = _comet.sample(t0 - 90, idle: id),
        s3 = _comet.sample(t0 - 170, idle: id);
    final v = s.v, lit = s.lit, vis = cl(v[35]), gl = v[34], h = _head(s);
    final al = vis * math.min(1.0, gl.abs() + .4);
    final out = _flame(s, _kb, h, 0),
        inn = _flame(s2, _kb * .62, h, 7),
        core = _flame(s3, _kb * .32, h, 11);
    paintShield(
      c,
      s,
      env,
      3,
      AwardSpill(
        Award.cometSpill,
        .14 * lit * cl(gl - .3) * vis,
        h.x,
        h.y,
        110,
      ),
    );
    glow(
      c,
      h.x + _cdx * 14,
      h.y + _cdy * 14,
      64,
      (env.add ? .34 : .26) * cl(gl - .3) * lit * vis * (1 - .65 * s.wash),
      Award.cometComa,
      env.add,
    );
    c.save();
    if (s.idle || s.wash > .5) clipRim(c);
    if (al >= .02) {
      c.save();
      c.translate(4, 6);
      c.drawPath(csp(out), fillP(rgba(Award.cometShadow, .12 * lit * al)));
      c.restore();
      void tail(List<Offset> pts, List<Color> cols, double a, bool outer) {
        final tip = pts[0], p = csp(pts);
        final u1 = env.unl[1];
        c.drawPath(
          p,
          fillS(
            linear(
              h.x,
              h.y,
              tip.dx,
              tip.dy,
              [
                rgba(lerpC(u1, cols[0], lit), a * al),
                rgba(lerpC(u1, cols[1], lit), .7 * a * al),
                rgba(lerpC(u1, cols[2], lit), 0),
              ],
              const [0, .5, 1],
            ),
          ),
        );
        if (outer) {
          c.drawPath(
            p,
            strokeP(Award.white, 1.5)
              ..shader = linear(
                h.x,
                h.y,
                tip.dx,
                tip.dy,
                [rgba(Award.cometRim, .7 * lit * al), rgba(Award.cometRim, 0)],
                const [0, .6],
              ),
          );
        }
      }

      tail(
        out,
        lt ? Award.cometOuterLt : Award.cometOuterDk,
        .85 + .1 * lit,
        true,
      );
      tail(inn, lt ? Award.cometInnerLt : Award.cometInnerDk, lit, false);
      tail(core, lt ? Award.cometCoreLt : Award.cometCoreDk, lit, false);
    }
    c.restore();
    return s;
  }
}

final AwardArt cometArt = _CometArt();

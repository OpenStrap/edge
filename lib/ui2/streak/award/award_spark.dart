// award_spark.dart: Spark (7 days), one four-point star lit from inside.
//
// Layers: shield material (with the gold spill), glare (two soft radial glows,
// intensity only, never size), contact shadow, body (lit-to-shadow gradient),
// core (a smaller rotated star on its own phase), edges (lit rim, shadow
// contour). Nothing else: no particles, rings or twinkles.
// Pose vector: 4 tip lengths, notch radius, rotation, glare.

import 'dart:math' as math;
import 'dart:ui';

import '../../theme.dart';
import '../award_tier.dart';
import 'award_art.dart';
import 'award_core.dart';
import 'award_shield.dart';

final AwardTrack _spark = AwardTrack(
  poses: const {
    'LOCKED': [41, 41, 41, 41, 19, 0, 0],
    'UNLIT': [30, 30, 30, 30, 16, -.06, 0],
    'SAG': [29, 29, 29, 29, 15.5, -.08, 0],
    'COIL': [33, 33, 33, 33, 17, 0, .35],
    'POP': [40, 38, 40, 38, 18, .04, .7],
    'CHARGE': [40, 40, 40, 40, 19, .03, .85],
    'BURST': [48, 46, 48, 46, 20, .08, 1.6],
    'DROOP': [42, 42, 42, 42, 19, .02, 1.15],
    'A': [41, 41, 41, 41, 19, 0, 1],
    'B': [41, 41, 41, 41, 19, 0, 1.08],
    'TW': [41, 41, 41, 41, 19, 0, 1.25],
    'C': [41, 41, 41, 41, 19, 0, .95],
  },
  lagw: const [0, .33, .66, 1, .2, .5, .3],
  unlockKeys: const [
    UnlockKey(0, 'LOCKED', .5),
    UnlockKey(250, 'UNLIT', .5),
    UnlockKey(500, 'SAG', .5),
    UnlockKey(860, 'COIL', 1),
    UnlockKey(1200, 'POP', 1),
    UnlockKey(1840, 'CHARGE', .6),
    UnlockKey(1940, 'BURST', .9, sc: 1.02),
    UnlockKey(2460, 'DROOP', .8),
    UnlockKey(kAwardSettle, 'A', .6),
  ],
  idleKeys: const [
    IdleKey(0, 'A', .6),
    IdleKey(900, 'B', .7),
    IdleKey(1710, 'TW', 1),
    IdleKey(2340, 'C', .7),
  ],
);

/// 8 anchors: tip, notch, tip, notch ... (stage px).
List<Offset> sparkPts(AwardSample s) {
  final v = s.v, k = s.sc, cy = kCY + s.dy, o = <Offset>[];
  for (var i = 0; i < 4; i++) {
    final len = v[i] * k,
        a = v[5] + i * math.pi / 2 - math.pi / 2,
        b = v[5] + i * math.pi / 2 - math.pi / 4;
    o.add(Offset(kCX + math.cos(a) * len, cy + math.sin(a) * len));
    o.add(Offset(kCX + math.cos(b) * v[4] * k, cy + math.sin(b) * v[4] * k));
  }
  return o;
}

Path _star(List<Offset> p, double cy) {
  final path = Path()..moveTo(p[0].dx, p[0].dy);
  for (var i = 0; i < 4; i++) {
    final n = p[2 * i + 1], t1 = p[(2 * i + 2) % 8];
    path.quadraticBezierTo(
      kCX + (n.dx - kCX) * .3,
      cy + (n.dy - cy) * .3,
      t1.dx,
      t1.dy,
    );
  }
  return path..close();
}

class _SparkArt extends AwardArt {
  @override
  Color get sheetLight => Award.sparkMid;
  @override
  AwardTier get tier => AwardTier.spark;
  @override
  AwardTrack get track => _spark;
  @override
  List<Offset> pts(AwardSample s) => sparkPts(s);

  @override
  AwardSample paint(
    Canvas c,
    double ms, {
    required bool idle,
    required AwardEnv env,
    bool reduce = false,
  }) {
    final s = _spark.sample(reduce ? 0 : ms, idle: idle || reduce);
    final add = env.add,
        cy = kCY + s.dy,
        lit = s.lit,
        g = math.max(0.0, s.v[6]);
    paintShield(
      c,
      s,
      env,
      0,
      AwardSpill(Award.sparkMid, .3 * lit * cl(g), kCX, cy, 100),
    );
    final p = sparkPts(s);
    var lm = 0.0;
    for (final i in [0, 2, 4, 6]) {
      lm = math.max(lm, (p[i] - Offset(kCX, cy)).distance);
    }
    lm += 1;
    glow(
      c,
      kCX,
      cy,
      72,
      (add ? .55 : .4) * cl(g / 1.2) * lit,
      Award.sparkMid,
      add,
    );
    glow(
      c,
      kCX,
      cy,
      34,
      (add ? .5 : .36) * cl(g / 1.4) * lit,
      Award.sparkGlare,
      add,
    );
    c.save();
    if (s.idle || s.wash > .5) clipRim(c);
    for (final (dx, dy, a) in const [(6.0, 8.0, .28), (11.0, 15.0, .11)]) {
      c.save();
      c.translate(dx, dy);
      c.drawPath(_star(p, cy), fillP(rgba(Award.sparkShadow, a * lit)));
      c.restore();
    }
    final star = _star(p, cy);
    c.drawPath(
      star,
      fillS(
        linear(
          kCX - lm * .7,
          cy - lm * .7,
          kCX + lm * .7,
          cy + lm * .7,
          [
            lerpC(env.unl[0], add ? Award.sparkCoreDk : Award.sparkTopLt, lit),
            lerpC(env.unl[1], add ? Award.sparkMid : Award.sparkMidLt, lit),
            lerpC(env.unl[2], add ? Award.sparkEndDk : Award.sparkEndLt, lit),
          ],
          const [0, .5, 1],
        ),
      ),
    );
    c.drawPath(
      star,
      fillS(
        Gradient.radial(
          Offset(kCX, cy),
          lm * .6,
          [rgba(Award.white, .5 * lit), rgba(Award.white, 0)],
          null,
          TileMode.clamp,
          null,
          Offset(kCX - lm * .12, cy - lm * .12),
          0,
        ),
      ),
    );
    final br = 1 + .06 * math.sin(kTau * s.ck / 1620) * s.rip;
    c.save();
    c.translate(kCX - 2, cy - 2);
    c.rotate(math.pi / 4 + .08 * math.sin(kTau * s.ck / 3240));
    c.scale(.32 * br);
    c.translate(-kCX, -cy);
    c.drawPath(star, fillP(rgba(Award.white, .9 * lit)));
    c.restore();
    c.drawPath(
      star,
      strokeP(Award.white, 1.7)
        ..shader = linear(
          kCX - lm,
          cy - lm,
          kCX + lm,
          cy + lm,
          [rgba(Award.sparkRim, .95 * lit), rgba(Award.sparkRim, 0)],
          const [0, .55],
        ),
    );
    c.drawPath(
      star,
      strokeP(Award.white, add ? 1.4 : 1.9)
        ..shader = linear(
          kCX - lm,
          cy - lm,
          kCX + lm,
          cy + lm,
          [rgba(Award.sparkContourFade, 0), rgba(Award.sparkContour, .7 * lit)],
          const [.45, 1],
        ),
    );
    c.restore();
    return s;
  }
}

final AwardArt sparkArt = _SparkArt();

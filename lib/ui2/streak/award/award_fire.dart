// award_fire.dart: Fire (30 days), a tall flame, the benchmark tier.
//
// A 16-point silhouette (closed Catmull-Rom, one cubic per point) morphs
// through poses on the Hermite track; each point lags by its height. Layers:
// shield material, bloom, body gradient, inner flame (220 ms behind), core
// glow, clipped sheen with base tint, rim, specks. The unlock adds two crown
// wisps, a flash, a ring and 18 teardrops (live only).

import 'dart:math' as math;
import 'dart:ui';

import '../../theme.dart';
import '../award_tier.dart';
import 'award_art.dart';
import 'award_core.dart';
import 'award_shield.dart';

const List<List<double>> fireRest = [
  [54, 4],
  [63, 24],
  [70, 42],
  [82, 28],
  [88, 50],
  [90, 74],
  [82, 94],
  [66, 108], //
  [48, 113],
  [30, 106],
  [16, 92],
  [10, 72],
  [14, 52],
  [22, 40],
  [28, 22],
  [38, 27],
];

/// A flame pose: 16 (x, y) points in flame space (100 x 120 box, base at 48,113).
List<double> firePose({
  double sx = 1.1,
  double sy = 1,
  double lean = 0,
  double tip = 0,
  double tongue = 0,
  double bump = 0,
}) {
  final o = <double>[];
  for (var i = 0; i < fireRest.length; i++) {
    final x = fireRest[i][0], y = fireRest[i][1];
    final h = (113 - y) / 109,
        wt = i == 0 ? 1.0 : (i == 1 || i == 15 ? .5 : 0.0);
    var ny = 113 - (113 - y) * sy * (1 + tip * wt),
        nx = 50 + (x - 50) * sx + lean * h * 40;
    if (i >= 2 && i <= 4) ny -= tongue * 10 * (i == 3 ? 1 : .6);
    if (i >= 13) {
      ny -= bump * 8 * (i == 14 ? 1 : .6);
      nx -= bump * 2;
    }
    o
      ..add(nx)
      ..add(ny);
  }
  return o;
}

/// Fire's lag weights (by height^1.3, shared with Comet's outline).
List<double> fireLagWeights() => [
  for (final p in fireRest) ...[
    math.pow((113 - p[1]) / 109, 1.3).toDouble(),
    math.pow((113 - p[1]) / 109, 1.3).toDouble(),
  ],
];

final Map<String, List<double>> _firePoses = {
  'UNLIT': firePose(sx: 1.1, sy: .94, tip: -.2, tongue: -.3, bump: -.2),
  'SQUASH': firePose(sx: 1.42, sy: .5, tip: -.6, tongue: -1, bump: -.8),
  'STRETCH': firePose(sx: 1.02, sy: 1.14, tip: 0, lean: .03),
  'CHARGE': firePose(sx: 1, sy: .88, tip: -.2),
  'BURST': firePose(sx: 1.3, sy: 1.08, tip: .2, tongue: 2, bump: 1.8),
  'A': firePose(),
  'B': firePose(lean: -.11, tip: .15, tongue: .3, bump: -.2),
  'C': firePose(lean: .1, tip: -.05, tongue: -.3, bump: .4),
  'LICK': firePose(sy: 1.05, sx: 1, tip: .1, tongue: .4, bump: .3, lean: .03),
  'SAG': firePose(sx: 1.14, sy: .82, tip: -.4, tongue: -.6, bump: -.5),
  'LOCKED': firePose(sx: 1.1, sy: 1, tip: -.05),
  'DROOP': firePose(sx: 1.16, sy: .93, tip: -.1),
};

/// The flame pose set, shared with Comet.
Map<String, List<double>> get firePoses => _firePoses;

final AwardTrack _fire = AwardTrack(
  poses: _firePoses,
  lagw: fireLagWeights(),
  unlockKeys: const [
    UnlockKey(0, 'LOCKED', .5),
    UnlockKey(250, 'UNLIT', .5),
    UnlockKey(500, 'SAG', .5),
    UnlockKey(860, 'SQUASH', 1),
    UnlockKey(1200, 'STRETCH', 1, dy: -14),
    UnlockKey(1840, 'CHARGE', .6, dy: -8, sc: .94),
    UnlockKey(1940, 'BURST', .9, dy: -6, sc: 1.1),
    UnlockKey(2460, 'DROOP', .8, sc: 1.01),
    UnlockKey(kAwardSettle, 'A', .6),
  ],
  idleKeys: const [
    IdleKey(0, 'A', .6),
    IdleKey(900, 'B', .7),
    IdleKey(1710, 'LICK', 1),
    IdleKey(2340, 'C', .7),
  ],
);

double fireK(AwardSample s) =>
    s.sc * (1 + .025 * s.rip * math.sin(kTau * s.ck / 2160));

/// The 16 outline points with the idle ripple (flame space).
List<Offset> firePts(AwardSample s) {
  final r = s.rip, ck = s.ck;
  return [
    for (var i = 0; i < 16; i++)
      () {
        final w = (i <= 3 || i >= 13) ? 1.0 : .3;
        return Offset(
          s.v[2 * i] +
              r *
                  (1.3 * w * math.sin(kTau * ck / 1080 + i * 1.7) +
                      .7 * w * math.sin(kTau * ck / 810 + i)),
          s.v[2 * i + 1] + r * 1.1 * w * math.sin(kTau * ck / 810 + i * 2.3),
        );
      }(),
  ];
}

List<Offset> _fireCyc(double t) => [
  for (var i = 0; i < 16; i++)
    Offset(_fire.cyc(t, 2 * i), _fire.cyc(t, 2 * i + 1)),
];

List<Offset> _toStage(List<Offset> pts, double ox, double oy, double k) => [
  for (final p in pts) Offset(ox + (p.dx - 50) * k, oy - (113 - p.dy) * k),
];

Shader _grad(
  double y0,
  double y1,
  List<Color> cols,
  double lit,
  List<Color>? unl,
) => linear(0, y0, 0, y1, [
  for (var i = 0; i < cols.length; i++)
    unl != null ? lerpC(unl[i], cols[i], lit) : cols[i],
]);

/// One flame stack for a pose. [a] is the global alpha of the stack.
void drawFlame(
  Canvas c,
  List<Offset> pts,
  AwardEnv env, {
  double k = 1,
  double dy = 0,
  double lit = 1,
  double a = 1,
  double core = 1,
  List<Offset>? inner,
  double ia = 1,
  double rimA = 1,
}) {
  final oy = kOY + dy, top = oy - 100 * k, add = env.add;
  final path = csp(_toStage(pts, kOX, oy, k));
  if (lit > .05) {
    glow(
      c,
      kOX,
      oy - 48 * k,
      72 * k,
      (add ? .5 : .42) * lit * a,
      Award.fireGlow,
      add,
    );
  }
  c.drawPath(
    path,
    fillS(_grad(top, oy, Award.fireBody, lit, env.unl))
      ..colorFilter = a < 1
          ? ColorFilter.mode(
              Award.white.withValues(alpha: a),
              BlendMode.modulate,
            )
          : null,
  );
  if (inner != null && lit > .05) {
    final ga = lit * ia * a;
    c.drawPath(
      csp(_toStage(inner, kOX, oy - 2 * k, k * .6)),
      fillS(_grad(oy - 70 * k, oy, Award.fireInner, 1, null))
        ..colorFilter = ColorFilter.mode(
          Award.white.withValues(alpha: ga),
          BlendMode.modulate,
        ),
    );
  }
  if (lit > .05) {
    glow(
      c,
      kOX,
      oy - 26 * k,
      30 * k * core,
      (add ? .75 : .5) * lit * core * a,
      Award.fireCore,
      add,
    );
    c.save();
    c.clipPath(path);
    glow(
      c,
      kOX - 16 * k,
      oy - 62 * k,
      30 * k,
      .16 * lit * a,
      Award.white,
      false,
    );
    c.drawPath(
      path,
      strokeP(Award.white, 2.4 * k)
        ..shader = linear(0, oy - 60 * k, 0, oy, [
          rgba(Award.fireEdgeShade, 0),
          rgba(Award.fireEdgeShade, .55 * a),
        ]),
    );
    c.restore();
    c.drawPath(
      path,
      strokeP(Award.white, 1.8)
        ..shader = linear(0, top, 0, oy - 30 * k, [
          rgba(Award.fireRim, lit * rimA * a),
          rgba(Award.fireRim, 0),
        ]),
    );
  }
}

void _dot(Canvas c, double x, double y, double r, Color col, double a) {
  if (a <= .01) return;
  c.drawCircle(Offset(x, y), math.max(.05, r), fillP(rgba(col, a)));
}

void _specks(Canvas c, AwardSample s, List<Offset> pts, double k) {
  final a0 = s.idle ? 1.0 : sq(sg(s.t, 2800, 3260));
  if (a0 <= 0) return;
  for (var i = 0; i < 8; i++) {
    final age = (((s.ck + i * 202.5) % 1620) + 1620) % 1620, x = age / 1620;
    final tx = kOX + (pts[0].dx - 50) * k,
        ty = kOY + s.dy - (113 - pts[0].dy) * k;
    _dot(
      c,
      tx - 22 + i * 4 + 5 * math.sin(kTau * age / 1620 * 3 + i),
      ty + 30 - 70 * x,
      1.5 * (1 - x) + .5,
      i.isOdd ? Award.fireSpeckA : Award.fireSpeckB,
      (1 - x) * .95 * sg(x, 0, .1) * a0,
    );
  }
}

/// The unlock's own sparks, orbit bits, flash, ring and teardrops (live only).
void _burst(Canvas c, double t) {
  const cy = 146.0;
  for (var i = 0; i < 8; i++) {
    final age = t - (960 + i * 18);
    if (age < 0 || age > 420) continue;
    final x = age / 420, a = math.pi / 2 + (i - 3.5) * .3, v = 60 + rn(i) * 50;
    final x0 = kOX + math.cos(a) * (18 + v * x * .9),
        y0 = kOY - 30 + math.sin(a) * (18 + v * x),
        l = 10 * (1 - x) + 2;
    c.drawLine(
      Offset(x0, y0),
      Offset(x0 + math.cos(a) * l, y0 + math.sin(a) * l),
      strokeP(rgba(Award.fireSpeckA, (1 - x) * .9), 1.6, cap: StrokeCap.round),
    );
  }
  final ox = sg(t, 1500, 1900);
  if (ox > 0 && ox < 1) {
    for (var i = 0; i < 6; i++) {
      final a = i * math.pi / 3 + ox * 5.2,
          r = lerp(62, 34, eo(ox)),
          al = math.sin(math.pi * ox);
      if (i.isOdd) {
        _dot(
          c,
          kOX + math.cos(a) * r,
          cy - 4 + math.sin(a) * r,
          4,
          Award.fireSpeckA,
          al,
        );
      } else {
        c.drawLine(
          Offset(kOX + math.cos(a) * r, cy - 4 + math.sin(a) * r),
          Offset(
            kOX + math.cos(a + .22) * (r - 3),
            cy - 4 + math.sin(a + .22) * (r - 3),
          ),
          strokeP(rgba(Award.fireBurstSpark, al), 3, cap: StrokeCap.round),
        );
      }
    }
  }
  if (t > 1940 && t < 2200) {
    glow(c, kOX, cy, 56, .55 * (1 - sg(t, 1940, 2200)), Award.fireFlash, false);
  }
  if (t > 1940 && t < 2480) {
    final x = sg(t, 1940, 2480), r = lerp(14, 112, eo(x));
    c.drawCircle(
      Offset(kOX, cy),
      r,
      strokeP(rgba(Award.fireCore, .8 * (1 - x)), 4 - 3.4 * x),
    );
  }
  for (var i = 0; i < 18; i++) {
    final life = 630 + rn(i + 40) * 270, age = t - 1940;
    if (age < 0 || age > life) continue;
    final u = age / 1000,
        a = -math.pi / 2 + (i - 8.5) / 9 * math.pi * 1.1 + (rn(i) - .5) * .3,
        v = 140 + rn(i + 9) * 130;
    final x = kOX + math.cos(a) * v * u,
        y = cy + math.sin(a) * v * u + .5 * 260 * u * u;
    final va = math.atan2(math.sin(a) * v + 260 * u, math.cos(a) * v);
    teardrop(
      c,
      x,
      y,
      11 + rn(i + 3) * 6,
      5.2,
      va,
      i.isOdd ? Award.fireSpeckA : Award.fireGlow,
      1 - sg(age, life * .5, life),
    );
  }
}

class _FireArt extends AwardArt {
  @override
  Color get sheetLight => Award.phoenixGlow;
  @override
  AwardTier get tier => AwardTier.fire;
  @override
  AwardTrack get track => _fire;
  @override
  List<Offset> pts(AwardSample s) =>
      _toStage(firePts(s), kOX, kOY + s.dy, fireK(s));

  @override
  AwardSample paint(
    Canvas c,
    double ms, {
    required bool idle,
    required AwardEnv env,
    bool reduce = false,
  }) {
    final s = _fire.sample(reduce ? 0 : ms, idle: idle || reduce);
    final live = !idle && !reduce;
    paintShield(c, s, env, 1);
    final k = fireK(s), pts = firePts(s);
    if (live && s.t > 1940 && s.t < 2420) {
      final x = sg(s.t, 1940, 2060), y = sg(s.t, 2060, 2420);
      final rot = lerp(.25, 1.15, eb(x)) * (1 - eo(y)),
          ws = (.55 + .45 * eb(x)) * (1 - .75 * y);
      final a = firePose(),
          wisp = [for (var i = 0; i < 16; i++) Offset(a[2 * i], a[2 * i + 1])];
      for (final sd in [-1.0, 1.0]) {
        final px = kOX + sd * 14, py = kOY + s.dy - 8;
        c.save();
        c.translate(px, py);
        c.rotate(sd * rot);
        c.translate(-px, -py);
        drawFlame(
          c,
          wisp,
          env,
          k: k * ws,
          dy: s.dy,
          a: 1 - y * y,
          core: 0,
          rimA: .6,
        );
        c.restore();
      }
    }
    final c1 = _fireCyc(s.ck - 220 + kAwardPeriodMs / 3),
        c2 = _fireCyc(s.ck - 220);
    final inn = [
      for (var i = 0; i < 16; i++)
        Offset(lerp(c1[i].dx, c2[i].dx, .5), lerp(c1[i].dy, c2[i].dy, .5)),
    ];
    drawFlame(
      c,
      pts,
      env,
      k: k,
      dy: s.dy,
      lit: s.lit,
      inner: inn,
      ia: (idle || reduce) ? 1 : sg(s.t, 1990, 2600),
    );
    if (live) _burst(c, s.t);
    _specks(c, s, pts, k);
    return s;
  }
}

final AwardArt fireArt = _FireArt();

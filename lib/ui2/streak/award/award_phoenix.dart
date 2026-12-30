// award_phoenix.dart: Phoenix (365 days), the owner's emblem as a bird whose
// wings are jointed chains.
//
// The reference art (128 box, "u" units) is split into left wing, right wing,
// head and crest, torso, tail and gem. A wing is the reference outline skinned
// to a three-joint chain (shoulder, wrist, tip): each of its 24 outline points
// stores its distance along the chain and its offset from it, so the glide pose
// reproduces the art exactly and every other pose bends smoothly at the wrist.
// Joint angles are tracked with the Hermite machinery, each with its own lag,
// so motion travels outward. The wings are recomputed every frame from the
// chain (nothing is baked, so the per-joint lag survives). The right wing is
// the same chain 35 ms later. Flap period 1620 ms, four per loop.
// Pose vector: arm, hand (relative), tip flex, fold, body, tail sway, tail
// length, gem, foreshortening, chord.

import 'dart:math' as math;
import 'dart:ui';

import '../../theme.dart';
import '../award_tier.dart';
import 'award_art.dart';
import 'award_core.dart';
import 'award_shield.dart';

typedef _P = List<double>;

const double _d2r = math.pi / 180,
    _k = 2.06,
    _x0 = kCX,
    _y0 = kCY - 4,
    _l1 = 13.7,
    _l2 = 16;
const List<double> _ps = [58, 62], _pgl = [33, 59];

Offset _pu(double x, double y) =>
    Offset(_x0 + (x - 64) * _k, _y0 + (y - 65) * _k);

List<_P> _bz(_P a, _P b, _P c, _P d, int n) => [
  for (var i = 0; i <= n; i++)
    () {
      final t = i / n, u = 1 - t;
      return [
        u * u * u * a[0] +
            3 * u * u * t * b[0] +
            3 * u * t * t * c[0] +
            t * t * t * d[0],
        u * u * u * a[1] +
            3 * u * u * t * b[1] +
            3 * u * t * t * c[1] +
            t * t * t * d[1],
      ];
    }(),
];

/// The reference outline of the left wing: inner edge tip to base, a hidden
/// closure under the torso, outer (leading) edge base to tip. 24 points.
final List<_P> _wref = [
  ..._bz([47, 38.5], [44.8, 52.2], [55.8, 53.8], [59.5, 57.1], 10),
  [62.5, 59.5],
  [63, 63.5],
  [60.5, 66.5],
  ..._bz([54.7, 65.9], [44, 61.6], [38.2, 52.8], [47, 38.5], 10).sublist(0, 10),
];
const List<int> _lead = [14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 0];

double _sm(double x) => sq(cl(x));

class _Chain {
  final List<double> x, y, th;
  final double ds, fold;
  final int k;
  const _Chain(this.x, this.y, this.th, this.ds, this.k, this.fold);
}

/// Direction theta(s) = arm angle + wrist bend + tip flex; [fold] shortens and
/// narrows the hand. A lookup every .25 u of nominal length.
_Chain _chain(double phi, double del, double flex, double fold, double dy) {
  const ds = .25;
  final k = ((_l1 + _l2 + 6) / ds).round();
  final xs = [_ps[0]], ys = [_ps[1] + dy], th = <double>[];
  double t(double s) =>
      (phi +
          del * _sm((s - (_l1 - 6)) / 12) +
          flex * _sm((s - (_l1 + .35 * _l2)) / (.65 * _l2 + 3))) *
      _d2r;
  for (var i = 0; i <= k; i++) {
    final s = i * ds, a = t(s + ds / 2), w = s >= _l1 ? fold : 1.0;
    th.add(t(s));
    xs.add(xs[i] - math.cos(a) * ds * w);
    ys.add(ys[i] - math.sin(a) * ds * w);
  }
  return _Chain(xs, ys, th, ds, k, fold);
}

/// Point and direction on the chain at distance [s].
List<double> _at(_Chain ch, double s) {
  if (s < 0) {
    final a = ch.th[0];
    return [ch.x[0] - math.cos(a) * s, ch.y[0] - math.sin(a) * s, a];
  }
  final kk = s / ch.ds,
      i = math.min(ch.k - 1, kk.floor()),
      f = math.min(1.0, kk - i);
  if (kk > ch.k) {
    final a = ch.th[ch.k], r = s - ch.k * ch.ds;
    return [
      ch.x[ch.k] - math.cos(a) * r * ch.fold,
      ch.y[ch.k] - math.sin(a) * r * ch.fold,
      a,
    ];
  }
  return [
    ch.x[i] + (ch.x[i + 1] - ch.x[i]) * f,
    ch.y[i] + (ch.y[i + 1] - ch.y[i]) * f,
    ch.th[i] + (ch.th[i + 1] - ch.th[i]) * f,
  ];
}

/// Bind the reference outline to the glide chain: (s, d) by Newton projection,
/// so the glide pose is the reference to the pixel.
final List<_P> _wbind = () {
  final g = _chain(_pgl[0], _pgl[1], 0, 1, 0);
  return [
    for (final p in _wref)
      () {
        var s = 0.0;
        for (var i = 0; i < 6; i++) {
          final q = _at(g, s);
          s +=
              (p[0] - q[0]) * -math.cos(q[2]) + (p[1] - q[1]) * -math.sin(q[2]);
        }
        final q = _at(g, s);
        return [
          s,
          (p[0] - q[0]) * math.sin(q[2]) + (p[1] - q[1]) * -math.cos(q[2]),
        ];
      }(),
  ];
}();

/// One wing outline in u. [rho] < 1 foreshortens it toward the body (the wing
/// sweeps forward on the down-stroke), [om] is the chord (the twist edge-on).
List<_P> _wing(_Chain ch, bool mirror, double rho, double om) => [
  for (final b in _wbind)
    () {
      final s = b[0], q = _at(ch, s);
      final w = 1 - (1 - math.pow(ch.fold, 1.25)) * _sm((s - _l1 + 2) / 8),
          dd = b[1] * w * om;
      final x = q[0] + math.sin(q[2]) * dd,
          y = q[1] - math.cos(q[2]) * dd,
          xr = 64 + (x - 64) * rho;
      return [mirror ? 128 - xr : xr, y];
    }(),
];

final List<_P> _head = [
  ..._bz([59.5, 60.5], [59.5, 58.5], [59.5, 57.6], [59.5, 57.1], 2),
  ..._bz([59.5, 57.1], [59.7, 53.8], [60.8, 50.6], [62, 48.4], 4).sublist(1),
  ..._bz([62, 48.4], [60.8, 48.2], [59.8, 47.6], [59, 46.9], 3).sublist(1),
  ..._bz([59, 46.9], [62.2, 46.8], [63.6, 44.9], [66.2, 44.9], 4).sublist(1),
  ..._bz([66.2, 44.9], [67.6, 44.9], [68.7, 45.3], [69.2, 46], 2).sublist(1),
  ..._bz([69.2, 46], [70.4, 46.1], [71.2, 46.5], [71.8, 47.1], 2).sublist(1),
  ..._bz([71.8, 47.1], [67.2, 47.6], [65.5, 51.4], [67, 54.6], 4).sublist(1),
  [67.8, 56],
  [68.7, 57.1],
  [68.7, 60.5],
];
const List<_P> _torso = [
  [58.6, 56.6],
  [64, 56],
  [69.6, 56.6],
  [72.6, 62.5],
  [71, 67],
  [67.9, 69.8],
  [64, 71.5],
  [60.3, 72.6],
  [57, 67.5],
  [55.6, 62.5], //
];
final List<_P> _tail = [
  [67.9, 66.5],
  ..._bz([67.9, 69.3], [73.2, 80.2], [62.8, 81.8], [64, 91.5], 9),
  ..._bz([64, 91.5], [56.8, 83], [56.5, 78.7], [60.3, 72.3], 9).sublist(1),
  [60, 66.5],
];
const List<_P> _gem = [
  [64, 57], [66.6, 61.6], [64, 68.5], [61.4, 61.6], //
];

final AwardTrack _phoenix = AwardTrack(
  period: 1620,
  poses: const {
    'UNLIT': [-78, -14, 0, .62, 0, 0, 1, 0, 1, .9],
    'SAG': [-80, -16, 0, .6, .6, -.4, 1, 0, 1, .9],
    'COIL': [-86, -22, 0, .55, 1.2, -.8, .96, 0, 1, .9],
    'SWING': [-24, 34, 2, .8, .5, .2, 1, .1, .58, .8],
    'UNFURL': [10, 56, 4, .88, .2, .3, 1, .2, .76, .95],
    'RAISE': [38, 60, -6, 1.02, 0, .6, 1.04, .4, .9, 1.05],
    'PEAK': [44, 64, -8, 1.06, -.2, .4, 1.06, .5, .9, 1.08],
    'TOP': [33, 59, 0, 1, 0, 0, 1, .5, 1, 1],
    'BOWL': [18, 60, 6, 1, 0, .6, 1.02, .6, .9, .92],
    'FLAT': [0, 22, 6, .94, 0, 1.2, 1.04, .9, .72, .45],
    'SLOPE': [-14, -14, -6, .88, 0, .8, 1.04, 1, .68, .36],
    'DROOP': [-26, -44, -14, .82, 0, 0, 1.02, .8, .62, .36],
    'RISE': [-6, -40, -12, .8, 0, -.8, 1, .6, .66, .48],
    'FLATTEN': [8, -8, -6, .88, 0, -.4, 1, .5, .72, .7],
    'WIDE': [16, 18, -2, .94, 0, 0, 1, .5, .74, .95],
    'NEAR': [28, 48, 0, 1, 0, .2, 1, .5, .9, 1],
  },
  lagw: const [0, .8, 1.2, .45, .6, 1.6, 1.3, 1, .25, .3],
  unlockKeys: const [
    UnlockKey(0, 'UNLIT', .5),
    UnlockKey(500, 'SAG', .5),
    UnlockKey(860, 'COIL', 1),
    UnlockKey(1050, 'SWING', .9),
    UnlockKey(1300, 'UNFURL', .9),
    UnlockKey(1700, 'RAISE', .8),
    UnlockKey(1940, 'PEAK', .5, sc: 1.02),
    UnlockKey(2108, 'BOWL', .8),
    UnlockKey(2286, 'FLAT', .8),
    UnlockKey(2398, 'SLOPE', .8),
    UnlockKey(2533, 'DROOP', .6),
    UnlockKey(2667, 'RISE', .8),
    UnlockKey(2778, 'FLATTEN', .8),
    UnlockKey(2879, 'WIDE', .8),
    UnlockKey(2980, 'NEAR', .8),
    UnlockKey(kAwardSettle, 'TOP', .5),
  ],
  idleKeys: const [
    IdleKey(0, 'TOP', .5),
    IdleKey(243, 'BOWL', .8),
    IdleKey(502, 'FLAT', .8),
    IdleKey(664, 'SLOPE', .8),
    IdleKey(859, 'DROOP', .6),
    IdleKey(1053, 'RISE', .8),
    IdleKey(1215, 'FLATTEN', .8),
    IdleKey(1361, 'WIDE', .8),
    IdleKey(1507, 'NEAR', .8),
  ],
);

class _Shapes {
  final List<Offset> wl, wr, tail, torso, head, gem;
  const _Shapes(this.wl, this.wr, this.tail, this.torso, this.head, this.gem);
}

/// Every piece in stage coordinates. [r] is the right wing's sample (35 ms later).
_Shapes _shapes(AwardSample s, AwardSample r) {
  final v = s.v, rv = r.v, body = v[4], hd = .25 * v[4];
  List<Offset> m(List<_P> a, [double dy = 0]) => [
    for (final p in a) _pu(p[0], p[1] + dy),
  ];
  final chl = _chain(v[0], v[1], v[2], v[3], body),
      chr = _chain(rv[0], rv[1], rv[2], rv[3], rv[4]);
  final wl = m(_wing(chl, false, v[8], v[9])),
      wr = m(_wing(chr, true, rv[8], rv[9]));
  final len = v[6], sw = v[5];
  final tail = [
    for (final p in _tail)
      () {
        final u = cl((p[1] - 66.5) / 25);
        final wave =
            .9 *
            math.sin(kTau * s.ck / 1620 - u * 3.4) *
            s.rip *
            (s.idle ? 1 : cl(s.lit));
        final dx = (sw + wave) * math.pow(u, 1.4);
        return _pu(p[0] + dx, 66.5 + (p[1] - 66.5) * len + body);
      }(),
  ];
  return _Shapes(wl, wr, tail, m(_torso, body), m(_head, hd), m(_gem, body));
}

List<Offset> phoenixPts(AwardSample s, AwardSample r) {
  final f = _shapes(s, r);
  return [...f.wl, ...f.wr, ...f.tail, ...f.head, ...f.torso, ...f.gem];
}

Path _open(List<Offset> m) {
  final p = Path()..moveTo(m[0].dx, m[0].dy);
  for (var i = 1; i < m.length - 1; i++) {
    p.quadraticBezierTo(
      m[i].dx,
      m[i].dy,
      (m[i].dx + m[i + 1].dx) / 2,
      (m[i].dy + m[i + 1].dy) / 2,
    );
  }
  return p..lineTo(m.last.dx, m.last.dy);
}

class _PhoenixArt extends AwardArt {
  @override
  Color get sheetLight => Award.phoenixGlow;
  @override
  AwardTier get tier => AwardTier.phoenix;
  @override
  AwardTrack get track => _phoenix;

  AwardSample _right(double ms, bool idle) =>
      _phoenix.sample(ms - 35, idle: idle);

  @override
  List<Offset> pts(AwardSample s) => phoenixPts(
    s,
    _phoenix.sample(s.idle ? s.t - 35 : _phoenix.real(s.t) - 35, idle: s.idle),
  );

  @override
  AwardSample paint(
    Canvas c,
    double ms, {
    required bool idle,
    required AwardEnv env,
    bool reduce = false,
  }) {
    final id = idle || reduce,
        t0 = reduce ? 0.0 : ms,
        lt = env.light,
        add = env.add;
    final s = _phoenix.sample(t0, idle: id), r = _right(t0, id);
    final v = s.v, lit = s.lit, f = _shapes(s, r), gem = cl(v[7]);
    final yt = _pu(64, 38.5).dy, yb = _pu(64, 91.5).dy;
    paintShield(
      c,
      s,
      env,
      4,
      AwardSpill(Award.phoenixGlow, .1 * lit, kCX, kCY + 6, 104),
    );
    glow(
      c,
      kCX,
      kCY + 6,
      86,
      (add ? .42 : .3) * lit * (.8 + .2 * cl(v[0] / 50)) * (1 - .7 * s.wash),
      Award.phoenixGlow,
      add,
    );
    c.save();
    if (s.idle || s.wash > .5) clipFace(c);
    final pieces = [f.tail, f.wl, f.wr, f.torso, f.head];
    c.save();
    c.translate(3, 4.5);
    for (final p in pieces) {
      c.drawPath(csp(p), fillP(rgba(Award.phoenixCast, .24 * lit)));
    }
    c.restore();
    final body = lt ? Award.phoenixBodyLt : Award.phoenixBodyDk;
    final grad = fillS(
      linear(
        0,
        yt,
        0,
        yb,
        [
          lerpC(env.unl[0], body[0], lit),
          lerpC(env.unl[1], body[1], lit),
          lerpC(env.unl[2], body[2], lit),
        ],
        const [0, .52, 1],
      ),
    );
    final form = fillS(
      linear(
        kCX - 54,
        yt,
        kCX + 54,
        yb,
        [
          rgba(Award.white, .3 * lit),
          rgba(Award.white, 0),
          rgba(Award.phoenixShade, .36 * lit),
        ],
        const [0, .42, 1],
      ),
    );
    for (final p in pieces) {
      final path = csp(p);
      c.drawPath(path, grad);
      c.drawPath(path, form);
    }
    final open = cl((v[0] + 55) / 45);
    if (lit >= .05 && open >= .02) {
      for (final (w, k) in [(f.wl, 1.0), (f.wr, .45)]) {
        final e = [for (final i in _lead) w[i]];
        c.drawPath(
          _open(e),
          strokeP(Award.white, 1.3, cap: StrokeCap.round)
            ..shader = linear(
              e.first.dx,
              e.first.dy,
              e.last.dx,
              e.last.dy,
              [
                rgba(Award.phoenixRim, 0),
                rgba(Award.phoenixRim, .55 * k * lit * open),
                rgba(Award.white, .95 * k * lit * open),
              ],
              const [0, .35, 1],
            ),
        );
      }
    }
    final q = f.gem, gx = (q[0].dx + q[2].dx) / 2, gy = (q[0].dy + q[2].dy) / 2;
    final gp = Path()..moveTo(q[0].dx, q[0].dy);
    for (final p in q.skip(1)) {
      gp.lineTo(p.dx, p.dy);
    }
    gp.close();
    c.drawPath(
      gp,
      fillS(
        linear(q[3].dx, q[0].dy, q[1].dx, q[2].dy, [
          lerpC(env.unl[0], Award.phoenixGemTop, lit),
          lerpC(env.unl[1], Award.phoenixGemEnd, lit),
        ]),
      ),
    );
    if (gem > .5 && lit > .5) {
      c.save();
      c.clipPath(gp);
      c.drawRect(
        Rect.fromLTWH(gx - 8, gy - 12, 16, 24),
        fillP(rgba(Award.white, .8 * sq((gem - .5) * 2) * lit)),
      );
      c.restore();
      glow(
        c,
        gx,
        gy,
        12,
        .4 * sq((gem - .5) * 2) * lit,
        Award.phoenixGemTop,
        false,
      );
    }
    c.drawPath(
      Path()
        ..moveTo(q[3].dx, q[3].dy)
        ..lineTo(q[0].dx, q[0].dy)
        ..lineTo(q[1].dx, q[1].dy),
      strokeP(rgba(Award.phoenixRim, .7 * lit), .8),
    );
    c.restore();
    return s;
  }
}

final AwardArt phoenixArt = _PhoenixArt();

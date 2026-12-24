// award_thunder.dart: Thunder (60 days), one forked bolt and a thunderclap.
//
// The bolt is the classic two-stroke zigzag polygon scaled 1.2 to fill the
// shield face, with two short angular zigzag branches (mitered ribbons that
// taper to a point). The strike is a reveal (a growing clip rect, top to
// bottom, smoothstep). What makes it thunder: the glow and a dark veil dim for
// 80 ms, the strike at 600 ms, a main flash then a weaker one 130 ms later, a
// damped 2 px tremor of the whole painting, an afterglow with a pulse crawling
// down the core. Photosensitivity: two flashes 130 ms apart (never more than
// 3 in a second), the flash is the glow behind the shield, nothing full-screen.
// Reduce motion paints the lit final frame (no dim, no second flash, no tremor).
// Haptics (sheet): heavyImpact at 600, lightImpact at 720.
// Pose vector: glow, white-hot (lag 0, .3); the tremor is analytic.

import 'dart:math' as math;
import 'dart:ui';

import '../../theme.dart';
import '../award_tier.dart';
import 'award_art.dart';
import 'award_core.dart';
import 'award_shield.dart';

typedef _P = List<double>;

const List<_P> _lbp = [
  [8, -54], [-16, 2], [-3, 2], [-11, 47], [18, -10], [4, -10], [16, -34], //
];
const List<_P> _lbc = [
  [10, -48], [-10, -4], [2, -4], [-8, 36], //
];
const List<List<_P>> _lbfPts = [
  [
    [-6, -10],
    [-21, -3],
    [-17, 6],
    [-31, 13],
  ],
  [
    [6, -20],
    [22, -14],
    [19, -5],
    [34, 3],
  ],
];
const List<double> _lbfW = [3, 2.7, 2, 0];
const double _lbs = 1.2, _lby = -3, _top = -52, _bot = 48;
const List<List<double>> _fk = [
  [-10, 13],
  [-20, 3],
]; // fork reveal y range

class _Ribbon {
  final List<_P> poly, lit, dark, left, right;
  const _Ribbon(this.poly, this.lit, this.dark, this.left, this.right);
}

/// A polygon around a centre line: per-vertex miter (capped), half widths [w],
/// a point where w = 0.
_Ribbon _ribbon(List<_P> p, List<double> w) {
  final n = p.length;
  final l = <_P>[], r = <_P>[];
  for (var i = 0; i < n; i++) {
    final a = p[math.max(0, i - 1)], b = p[i], d = p[math.min(n - 1, i + 1)];
    final t1 = [b[0] - a[0], b[1] - a[1]], t2 = [d[0] - b[0], d[1] - b[1]];
    final l1 = math.sqrt(t1[0] * t1[0] + t1[1] * t1[1]),
        l2 = math.sqrt(t2[0] * t2[0] + t2[1] * t2[1]);
    final n1 = [-t1[1] / (l1 == 0 ? 1 : l1), t1[0] / (l1 == 0 ? 1 : l1)];
    final n2 = [-t2[1] / (l2 == 0 ? 1 : l2), t2[0] / (l2 == 0 ? 1 : l2)];
    final m = [n1[0] + n2[0], n1[1] + n2[1]];
    final ml0 = math.sqrt(m[0] * m[0] + m[1] * m[1]), ml = ml0 == 0 ? 1 : ml0;
    final mu = [m[0] / ml, m[1] / ml];
    final cs = math.max(.45, mu[0] * n1[0] + mu[1] * n1[1]), k = w[i] / cs;
    l.add([b[0] + mu[0] * k, b[1] + mu[1] * k]);
    r.add([b[0] - mu[0] * k, b[1] - mu[1] * k]);
  }
  final sl = l.fold(0.0, (s, p) => s + p[0]),
      sr = r.fold(0.0, (s, p) => s + p[0]);
  final lite = sl < sr ? l : r, dark = identical(lite, l) ? r : l;
  return _Ribbon([...l, ...r.reversed], lite, dark, l, r);
}

final List<_Ribbon> _rb = [
  _Ribbon(
    _lbp,
    [_lbp[0], _lbp[1], _lbp[2], _lbp[3]],
    [_lbp[3], _lbp[4], _lbp[5], _lbp[6], _lbp[0]],
    _lbp,
    _lbp,
  ),
  for (final f in _lbfPts) _ribbon(f, _lbfW),
];
final List<List<_P>> _cores = [_lbc, ..._lbfPts];

final AwardTrack _thunder = AwardTrack(
  noWarp: true,
  skip: 1340,
  litOverride: (tw) => sq(cl((tw - 1940) / 100)),
  poses: const {
    'LOCKED': [0, 0],
    'CHARGE': [.15, 0],
    'PRE': [.4, 0],
    'DIM': [.03, 0],
    'STRIKE': [2.4, 1],
    'DIP': [.9, .5],
    'RET': [1.6, .7],
    'AFT': [1.3, .5],
    'DROOP': [1.12, .15],
    'A': [1, 0],
    'B': [1.08, 0],
    'D': [.95, 0],
    'C': [1.03, 0],
  },
  lagw: const [0, .3],
  unlockKeys: const [
    UnlockKey(0, 'LOCKED', .5),
    UnlockKey(1340, 'LOCKED', .5),
    UnlockKey(1700, 'CHARGE', .5),
    UnlockKey(1860, 'PRE', .3),
    UnlockKey(1935, 'DIM', .2),
    UnlockKey(1990, 'STRIKE', .25),
    UnlockKey(2050, 'DIP', .25),
    UnlockKey(2110, 'RET', .25),
    UnlockKey(2230, 'AFT', .6),
    UnlockKey(2460, 'DROOP', .8),
    UnlockKey(kAwardSettle, 'A', .6),
  ],
  idleKeys: const [
    IdleKey(0, 'A', .6),
    IdleKey(900, 'B', .7),
    IdleKey(1710, 'D', 1),
    IdleKey(2340, 'C', .7),
  ],
);

/// Strike time on the track clock (the strike lands 600 ms into the unlock).
const double kThunderStrikeMs = 600;

/// The tremor: 2 px, 19 Hz across and 15 Hz down, ramped in over 10 ms, damped
/// with a 295 ms time constant (negligible by 1.3 s).
Offset thunderShake(AwardSample s) {
  if (s.idle || s.t < 1990) return Offset.zero;
  final u = (s.t - 1990) / 1000,
      a = 2 * sq(sg(s.t, 1990, 2000)) * math.exp(-3.4 * u);
  return Offset(
    a * math.sin(kTau * 19 * u),
    .65 * a * math.sin(kTau * 15 * u + 1.2),
  );
}

/// Reveal heights (relative to the centre): the main bolt, then each fork on its own lag.
List<double> _reveal(AwardSample s) {
  if (s.idle) return [_bot + 9, ..._fk.map((f) => f[1] + 9)];
  double e(double t0, double d) => sq(cl((s.t - t0) / d));
  return [
    _top - 9 + (_bot - _top + 18) * e(1940, 100),
    for (var i = 0; i < 2; i++)
      _fk[i][0] - 9 + (_fk[i][1] - _fk[i][0] + 18) * e(1975 + i * 20, 70),
  ];
}

List<Offset> thunderPts(AwardSample s) {
  const cy = kCY - 1;
  final r = _reveal(s), sk = thunderShake(s);
  Offset q(_P p) => Offset(kCX + _lbs * p[0], cy + _lby + _lbs * p[1]);
  return [
    for (final b in _rb) ...b.poly.map(q),
    Offset(kCX, cy + _lby + _lbs * r[0]),
    Offset(kCX - 12, cy + _lby + _lbs * r[1]),
    Offset(kCX + 12, cy + _lby + _lbs * r[2]),
    Offset(kCX + s.v[0] * 10, kCY),
    Offset(kCX + s.v[1] * 10, kCY),
    Offset(kCX + 15 * math.sin(kTau * s.ck / 3240), kCY),
    Offset(kCX + sk.dx, kCY + sk.dy),
  ];
}

Path _poly(List<_P> pts, double cy, {bool close = true}) {
  final p = Path();
  for (var i = 0; i < pts.length; i++) {
    final x = kCX + pts[i][0], y = cy + pts[i][1];
    i == 0 ? p.moveTo(x, y) : p.lineTo(x, y);
  }
  return close ? (p..close()) : p;
}

class _ThunderArt extends AwardArt {
  @override
  Color get sheetLight => Award.thunderHalo2;

  /// Thunder's sheet light follows the bolt's own glow; no separate flash
  /// (the clap's flashes are the glow behind the shield, capped at .55).
  @override
  ({double a, double scale}) sheetGlow(AwardSample s, bool light) => (
    a: (light ? .3 : .55) * cl(math.max(0.0, s.v[0]) / 2.4),
    scale: 1 + .04 * math.sin(kTau * s.ck / 3240),
  );

  @override
  AwardTier get tier => AwardTier.thunder;
  @override
  AwardTrack get track => _thunder;
  @override
  List<Offset> pts(AwardSample s) => thunderPts(s);

  @override
  AwardSample paint(
    Canvas c,
    double ms, {
    required bool idle,
    required AwardEnv env,
    bool reduce = false,
  }) {
    final s = _thunder.sample(reduce ? 0 : ms, idle: idle || reduce);
    final add = env.add,
        lt = env.light,
        v = s.v,
        ck = s.ck,
        t = s.t,
        cy = kCY - 1;
    final g = math.max(0.0, v[0]),
        hot = cl(v[1]),
        rv = _reveal(s),
        live = s.idle || t > 1940;
    final sk = thunderShake(s);
    final dim = s.idle
        ? 0.0
        : sq(sg(t, 1860, 1900)) * (1 - sq(sg(t, 1936, 1946)));
    c.save();
    c.translate(sk.dx, sk.dy);
    paintShield(
      c,
      s,
      env,
      2,
      AwardSpill(Award.thunderSpill, .24 * cl(g / 1.2), kCX, kCY, 110),
    );
    if (dim > .01) glow(c, kCX, cy, 120, .38 * dim, Award.thunderVeil, false);
    glow(
      c,
      kCX,
      cy,
      90,
      (add ? .5 : .34) * cl(g / 1.5) * (1 + .35 * hot),
      Award.thunderHalo2,
      add,
    );
    c.save();
    if (s.idle || s.wash > .5) clipFace(c);
    c.translate(kCX, cy + _lby);
    c.scale(_lbs);
    c.translate(-kCX, -cy);
    final ranges = [
      [_top - 4, rv[0]],
      for (var i = 0; i < 2; i++) [_fk[i][0] - 4, rv[i + 1]],
    ];
    void rect(int i, void Function() fn) {
      final y0 = ranges[i][0], y1 = ranges[i][1];
      if (y1 <= y0) return;
      c.save();
      c.clipRect(Rect.fromLTRB(kCX - 80, cy + y0, kCX + 80, cy + y1));
      fn();
      c.restore();
    }

    // halo: two wide soft strokes round the bolt
    if (live && g >= .02) {
      for (var i = 0; i < _rb.length; i++) {
        rect(i, () {
          for (final (w, col, a) in [
            (14.0, Award.thunderHalo1, .16),
            (8.0, Award.thunderHalo2, .26),
          ]) {
            c.drawPath(
              _poly(_rb[i].poly, cy),
              strokeP(
                rgba(col, a * cl(g / 1.3) * (lt ? .7 : 1)),
                w,
                cap: StrokeCap.round,
              ),
            );
          }
        });
      }
    }
    // bolt: grey underlay, gold-orange body, lit edge, contour
    final under = linear(0, cy + _top, 0, cy + _bot, [env.unl[0], env.unl[2]]);
    final body = lt ? Award.thunderBodyLt : Award.thunderBodyDk,
        hotC = lt ? Award.thunderHotLt : Award.thunderHotDk;
    final litS = linear(
      0,
      cy + _top,
      0,
      cy + _bot,
      [
        lerpC(body[0], hotC[0], hot * .8),
        lerpC(body[1], hotC[1], hot * .6),
        lerpC(body[2], hotC[2], hot * .4),
      ],
      const [0, .5, 1],
    );
    for (final rb in _rb) {
      final p = _poly(rb.poly, cy);
      c.drawPath(p, fillS(under));
      c.drawPath(p, strokeP(Award.white, 1.6)..shader = under);
    }
    for (var i = 0; i < _rb.length; i++) {
      final rb = _rb[i];
      rect(i, () {
        final p = _poly(rb.poly, cy);
        c.drawPath(p, fillS(litS));
        c.drawPath(p, strokeP(Award.white, 1.6)..shader = litS);
        c.drawPath(
          _poly(rb.lit, cy, close: false),
          strokeP(rgba(Award.thunderEdge, .9), 1.3, cap: StrokeCap.round),
        );
        c.drawPath(
          _poly(rb.dark, cy, close: false),
          strokeP(
            rgba(lt ? Award.thunderContourLt : Award.thunderContourDk, .55),
            1.3,
            cap: StrokeCap.round,
          ),
        );
      });
    }
    // core: the hot line inside the bolt, a pulse crawling down it
    for (var i = 0; i < _cores.length; i++) {
      final pts = _cores[i];
      final lens = [
        for (var k = 1; k < pts.length; k++)
          math.sqrt(
            math.pow(pts[k][0] - pts[k - 1][0], 2) +
                math.pow(pts[k][1] - pts[k - 1][1], 2),
          ),
      ];
      final tot = lens.fold(0.0, (a, b) => a + b);
      var acc = 0.0;
      for (var k = 0; k < lens.length; k++) {
        final s0 = acc / tot, s1 = (acc + lens[k]) / tot, sm = (s0 + s1) / 2;
        acc += lens[k];
        final a = Offset(kCX + pts[k][0], cy + pts[k][1]),
            b = Offset(kCX + pts[k + 1][0], cy + pts[k + 1][1]);
        if (live) {
          final ii =
              .62 +
              .38 * math.sin(kTau * (ck / 3240 - sm * (i > 0 ? .5 : 1))) +
              .3 * hot;
          rect(
            i,
            () => c.drawLine(
              a,
              b,
              strokeP(
                rgba(Award.thunderCore, cl(ii) * (.55 + .45 * (1 - sm * .4))),
                (i > 0 ? 1.1 : 1.7) * (1 - sm * .35),
                cap: StrokeCap.round,
              ),
            ),
          );
        }
        if (i == 0 && !s.idle && t > 1520 && t < 1900) {
          final pc = sq(cl((t - 1540) / 320));
          final bb =
              math.exp(-math.pow((sm - pc) / .1, 2)) *
              .75 *
              math.sin(math.pi * cl((t - 1520) / 380));
          if (bb > .02) {
            rect(
              i,
              () => c.drawLine(
                a,
                b,
                strokeP(
                  rgba(Award.thunderPulse, bb),
                  1.6,
                  cap: StrokeCap.round,
                ),
              ),
            );
          }
        }
      }
    }
    c.restore();
    c.restore();
    return s;
  }
}

final AwardArt thunderArt = _ThunderArt();

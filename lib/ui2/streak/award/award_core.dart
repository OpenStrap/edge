// award_core.dart: the motion engine every streak tier shares. Pure Dart (no
// dart:ui), so the sign-off test can track points at 240 Hz without a canvas.
//
// A tier is a set of same-length pose vectors. Between keys the value follows a
// cardinal Hermite curve: the tangent at a key is k x the mean of the incoming
// and outgoing velocity, so position and velocity are continuous through every
// key (no per-segment ease-in-out, which would stop the motion at every pose).
// Each component samples the same track at t - LAG x w, so nothing moves in
// lockstep. Source of truth: streak-design/src/core.js.

import 'dart:math' as math;

const double kTau = math.pi * 2;

/// Idle loop: two pose cycles. Every layered motion period divides it.
const int kAwardIdleMs = 6480;

/// One pose cycle (Phoenix: one flap, 1620).
const int kAwardPeriodMs = 3240;

/// The shared unlock choreography, shield to buttons (real ms).
const int kAwardUnlockMs = 3685;

/// Thunder's own clock starts 1340 ms into the shared timeline.
const int kAwardThunderUnlockMs = 2670;

/// Follow-through per unit of lag weight.
const double kAwardLagMs = 140;

/// Settle key on the warped clock (2735 ms real).
const double kAwardSettle = 3060;

/// The idle time each tier is frozen at for the share card (ms into the loop).
const List<double> kShareFrame = [400, 1080, 600, 1000, 60];

double cl(double x) => x < 0 ? 0 : (x > 1 ? 1 : x);
double sg(double t, double a, double b) => cl((t - a) / (b - a));
double sq(double x) => x * x * (3 - 2 * x);
double eo(double x) => 1 - math.pow(1 - x, 3).toDouble();
double eo4(double x) => 1 - math.pow(1 - x, 4).toDouble();
double eb(double x) {
  const c1 = 1.70158;
  return 1 + (c1 + 1) * math.pow(x - 1, 3) + c1 * math.pow(x - 1, 2);
}

double lerp(double a, double b, double t) => a + (b - a) * t;

/// Stable pseudo-random in 0..1 (a pool index, never a clock).
double rn(num i) {
  final x = math.sin(i * 127.1 + 311.7) * 43758.5453;
  return x - x.floorToDouble();
}

/// Bump: 0 before a, smooth up to 1 at b, hold, smooth down to 0 at c.
double bump(double t, double a, double b, double c) => t < a
    ? 0
    : t < b
    ? sq((t - a) / (b - a))
    : t < c
    ? 1 - sq((t - b) / (c - b))
    : 0;

// ---- the first beat: unlit, sag and first action play in 535 ms ----------

const double _warpA = 325, _warpB = 535;

/// Real ms to the warped (authored) clock. Slope 1 at both ends.
double warp(double t) => t + _warpA * sq(math.min(1, math.max(0, t / _warpB)));

double unwarp(double w) {
  if (w >= _warpB + _warpA) return w - _warpA;
  var lo = 0.0, hi = _warpB;
  for (var i = 0; i < 40; i++) {
    final m = (lo + hi) / 2;
    if (warp(m) < w) {
      lo = m;
    } else {
      hi = m;
    }
  }
  return (lo + hi) / 2;
}

// ---- keyed Hermite tracks -------------------------------------------------

class AwardKey {
  final double t;
  final List<double> v;
  final double k;
  const AwardKey(this.t, this.v, this.k);
}

/// One component [c] of the track at [t]. With [period] the key list is
/// cyclic (the last key's tangent uses the first key at +period).
double hermite(List<AwardKey> keys, double t, int c, {double? period}) {
  final n = keys.length;
  final cyc = period != null;
  var tt = t;
  if (cyc) tt = ((t % period) + period) % period;
  int idx(int j) =>
      cyc ? ((j % n) + n) % n : (j < 0 ? 0 : (j > n - 1 ? n - 1 : j));
  double tm(int j) =>
      cyc ? keys[idx(j)].t + (j / n).floor() * period : keys[idx(j)].t;
  if (!cyc) {
    if (tt <= keys[0].t) return keys[0].v[c];
    if (tt >= keys[n - 1].t) return keys[n - 1].v[c];
  }
  var i = 0;
  while (i < n - 1 && keys[i + 1].t <= tt) {
    i++;
  }
  final j = i + 1;
  final h = tm(j) - tm(i);
  final s = (tt - tm(i)) / h, s2 = s * s, s3 = s2 * s;
  double v(int q) => keys[idx(q)].v[c];
  double m(int q) {
    final dn = tm(q + 1) - tm(q), dp = tm(q) - tm(q - 1);
    final r = dn > 0 ? (v(q + 1) - v(q)) / dn : 0.0;
    final l = dp > 0 ? (v(q) - v(q - 1)) / dp : r;
    return keys[idx(q)].k * (dn > 0 && dp > 0 ? (r + l) / 2 : (dn > 0 ? r : l));
  }

  return (2 * s3 - 3 * s2 + 1) * v(i) +
      (s3 - 2 * s2 + s) * h * m(i) +
      (-2 * s3 + 3 * s2) * v(j) +
      (s3 - s2) * h * m(j);
}

/// Unlock key of a tier: time on the warped clock, pose name, tension.
class UnlockKey {
  final double t;
  final String pose;
  final double dy, sc, k;
  const UnlockKey(this.t, this.pose, this.k, {this.dy = 0, this.sc = 1});
}

/// Idle key: time inside the cycle, pose name, tension.
class IdleKey {
  final double t;
  final String pose;
  final double k;
  const IdleKey(this.t, this.pose, this.k);
}

/// What the unlock sheet reads around the art (number, label, strip, buttons).
class AwardUi {
  final double roll, num, label, shift, strip, fill, b1, b2;
  const AwardUi(
    this.roll,
    this.num,
    this.label,
    this.shift,
    this.strip,
    this.fill,
    this.b1,
    this.b2,
  );
}

const AwardUi kAwardUiAll = AwardUi(1, 1, 1, -8, 1, 1, 1, 1);

/// The shared choreography on the warped clock [t].
AwardUi awardUi(double t) => AwardUi(
  eo(sg(t, 2540, 2820)),
  eo(sg(t, 2540, 2820)),
  sq(sg(t, 2760, 3040)),
  -8 * sq(sg(t, 2880, 3420)),
  sq(sg(t, 3060, 3290)),
  sg(t, 3250, 3850),
  eo(sg(t, 3750, 3950)),
  eo(sg(t, 3810, 4010)),
);

/// One evaluated frame of a track: pose components [v] (lag applied), the
/// shared vertical offset and scale, and the scene scalars.
class AwardSample {
  final List<double> v;
  final double dy, sc;

  /// Warped clock (unlock) or idle time.
  final double t;

  /// Idle clock: time since the settle, or the loop time when idle.
  final double ck;
  final bool idle;

  /// Ripple strength (fades in over the settle).
  final double rip;

  /// Colour ramp 0..1 (grey to lit).
  final double lit;

  /// Sheet light and shield material progress.
  final double gl, shield, wash, ghostA;
  final AwardUi ui;
  const AwardSample(
    this.v,
    this.dy,
    this.sc,
    this.t,
    this.ck,
    this.idle,
    this.rip,
    this.lit,
    this.gl,
    this.shield,
    this.wash,
    this.ghostA,
    this.ui,
  );
}

class AwardTrack {
  /// Pose vectors by name (same length, [lagw].length components each).
  final Map<String, List<double>> poses;

  /// Lag weight per component (x 140 ms).
  final List<double> lagw;
  final double period;

  /// Added to the warped clock (Thunder: 1340) and no warp (Thunder).
  final double skip;
  final bool noWarp;

  /// Colour ramp override for the locked hand-off (Thunder lights with the
  /// strike, not at 620 ms).
  final double Function(double tw)? litOverride;

  /// The colour ramp the locked picture cross-fades out over (track clock).
  double lit0(double tw) =>
      litOverride != null ? litOverride!(tw) : sq(sg(tw, 620, 960));

  late final List<AwardKey> _ki, _ku;
  late final double _last;
  late final int n;
  final List<UnlockKey> unlockKeys;
  final List<IdleKey> idleKeys;

  AwardTrack({
    required this.poses,
    required this.lagw,
    required this.unlockKeys,
    required this.idleKeys,
    this.period = kAwardPeriodMs * 1.0,
    this.skip = 0,
    this.noWarp = false,
    this.litOverride,
  }) {
    n = lagw.length;
    List<double> fl(String p, [double dy = 0, double sc = 1]) => [
      ...poses[p]!,
      dy,
      sc,
    ];
    _ki = [for (final k in idleKeys) AwardKey(k.t, fl(k.pose), k.k)];
    _last = idleKeys.last.t;
    final ku = <AwardKey>[
      for (final k in unlockKeys) AwardKey(k.t, fl(k.pose, k.dy, k.sc), k.k),
    ];
    for (var cy = 0; cy < 2; cy++) {
      for (var i = 0; i < idleKeys.length; i++) {
        if (cy == 0 && i == 0) continue;
        final k = idleKeys[i];
        ku.add(AwardKey(kAwardSettle + cy * period + k.t, fl(k.pose), k.k));
      }
    }
    _ku = ku;
  }

  /// Real unlock ms to the track clock.
  double clock(double real) => (noWarp ? real : warp(real)) + skip;

  /// Track clock to real unlock ms.
  double real(double w) => noWarp ? w - skip : unwarp(w - skip);

  /// Unlock key times (track clock) strictly inside the unlock, and idle keys.
  List<double> get keysU =>
      [for (final k in unlockKeys) k.t].followedBy([kAwardSettle]).toList();
  List<double> get keysI => [for (final k in idleKeys) k.t];
  double get idleLast => _last;

  /// Total unlock length in real ms (buttons settled).
  double get unlockMs => noWarp ? 4010 - skip : 4010 - 325;

  /// Pose component [c] for the idle cycle at [t] (test hook).
  double cyc(double t, int c) => hermite(_ki, t, c, period: period);

  double _trk(double tt, int c, bool idle) {
    if (idle || tt >= kAwardSettle + _last) {
      return hermite(_ki, idle ? tt : tt - kAwardSettle, c, period: period);
    }
    return hermite(_ku, math.max(0, tt), c);
  }

  /// Sample at [t0]: real ms into the unlock, or the idle loop time.
  AwardSample sample(double t0, {required bool idle}) {
    final t = idle ? t0 : clock(t0);
    final ck = idle ? t : t - kAwardSettle;
    final v = [
      for (var i = 0; i < n; i++) _trk(t - kAwardLagMs * lagw[i], i, idle),
    ];
    final dy = _trk(t, n, idle), sc = _trk(t, n + 1, idle);
    final rip = idle ? 1.0 : sq(sg(t, 2640, 3340));
    final br = .5 + .1 * math.sin(kTau * ck / 3240);
    if (idle) {
      return AwardSample(
        v,
        dy,
        sc,
        t,
        ck,
        true,
        rip,
        1,
        br,
        1,
        1,
        0,
        kAwardUiAll,
      );
    }
    return AwardSample(
      v,
      dy,
      sc,
      t,
      ck,
      false,
      rip,
      sq(sg(t, 620, 960)),
      sq(sg(t, 800, 2250)) * br,
      eo(sg(t, 2020, 2600)),
      sq(sg(t, 2280, 2800)),
      1,
      awardUi(t),
    );
  }
}

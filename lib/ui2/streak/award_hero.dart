// award_hero.dart: the tier badge (shield plus art) as one widget.
//
// THIS FILE IS THE PUBLIC CONTRACT between the painters and the screens. The
// screens (tile, sheet, share card) only ever build an [AwardHero]; the
// painters live behind it. Keep the constructor stable.
//
// Modes
//   locked: the tier's own unlit silhouette in a ghost shield. [next] gives the
//           next tier an ember whose warmth follows [warmth] (0..0.85) and a
//           slow breath; every other locked tier is one still picture.
//   idle:   the earned tier, calm loop (closed 6480 ms), paused off-screen and
//           while the app is paused, one still frame with reduced motion.
//   frozen: the earned tier painted once at its share frame, no ticker. Used by
//           the share card, which is exported off-screen.
//
// The widget is [size] wide and size * 72 / 64 tall (the 64 x 72 shield box).

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../theme.dart';
import 'award/award_art.dart';
import 'award/award_core.dart';
import 'award/award_lock.dart';
import 'award/award_registry.dart';
import 'award_tier.dart';
import 'streak_logic.dart';
import '../skeleton/guide_plot.dart' show GuideDecoration;

enum AwardMode { locked, idle, frozen }

class AwardHero extends StatefulWidget {
  final AwardTier tier;

  /// Width in logical pixels. Height is size * 72 / 64.
  final double size;
  final AwardMode mode;

  /// Locked and [next] only: ember warmth, 0..0.85.
  final double warmth;

  /// Locked only: this is the next tier to earn.
  final bool next;

  /// Paint the dark variant whatever the app theme (the share card).
  final bool forceDark;

  /// Screen reader label. Null leaves the badge decorative.
  final String? semanticLabel;

  const AwardHero({
    super.key,
    required this.tier,
    required this.size,
    this.mode = AwardMode.idle,
    this.warmth = 0,
    this.next = false,
    this.forceDark = false,
    this.semanticLabel,
  });

  @override
  State<AwardHero> createState() => _AwardHeroState();
}

class _AwardHeroState extends State<AwardHero>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final Ticker _ticker = createTicker(_tick);
  final ValueNotifier<double> _clock = ValueNotifier(0);
  double _base = 0, _el = 0, _last = -1000;
  bool _paused = false;

  /// Idle loops, and the next tier's ember breath. Everything else is still.
  bool get _wantsTicker =>
      widget.mode == AwardMode.idle ||
      (widget.mode == AwardMode.locked && widget.next && widget.warmth > 0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final s = WidgetsBinding.instance.lifecycleState;
    _paused = s != null && s != AppLifecycleState.resumed;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(AwardHero old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    _paused = s != AppLifecycleState.resumed;
    _sync();
  }

  /// Reduce motion, a paused app or a still mode: no ticker. TickerMode (an
  /// offstage route) mutes the ticker by itself.
  void _sync() {
    final want = _wantsTicker && Motion.enabled(context) && !_paused;
    if (want && !_ticker.isActive) {
      _ticker.start();
    } else if (!want && _ticker.isActive) {
      _base += _el;
      _el = 0;
      _ticker.stop();
    }
  }

  void _tick(Duration e) {
    _el = e.inMicroseconds / 1000;
    final ms = _base + _el;
    if (ms - _last < Motion.awardFrame.inMilliseconds) return; // 30 fps
    _last = ms;
    _clock.value = ms;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final w = widget;
    final light = !w.forceDark && !P.of(context).dark;
    final reduce = !Motion.enabled(context);
    final art = CustomPaint(
      size: Size(w.size, w.size * 72 / 64),
      painter: AwardPainter(
        art: awardArtOf(w.tier),
        light: light,
        kind: switch (w.mode) {
          AwardMode.locked => AwardKind.locked,
          AwardMode.idle => AwardKind.idle,
          AwardMode.frozen => AwardKind.frozen,
        },
        warmth: w.warmth,
        next: w.next,
        reduce: reduce,
        clock: _wantsTicker && !reduce ? _clock : null,
      ),
    );
    final boxed = RepaintBoundary(child: art);
    if (w.semanticLabel == null) return ExcludeSemantics(child: boxed);
    return Semantics(label: w.semanticLabel, image: true, child: boxed);
  }
}

enum AwardKind { locked, idle, frozen, unlock }

/// The soft light behind the unlock sheet: one unit radial gradient per colour.
final Map<int, ui.Shader> _sheetLights = {};

/// Paints one tier on its stage. By default the shield box fills the canvas;
/// with [stage] the whole 260 x 290 stage does (the unlock sheet).
///
/// [AwardKind.unlock] plays the shared choreography from [clock] (real ms) and
/// keeps running the idle loop after it; it starts from the locked picture of
/// the last day ([startWarmth]) so there is no jump. With [reduce] it paints
/// the settled frame.
class AwardPainter extends CustomPainter implements GuideDecoration {
  final AwardArt art;
  final bool light, next, reduce, stage, sheetLight;
  final AwardKind kind;
  final double warmth;

  /// Loop time in ms (idle), breath time (locked) or unlock time. Null = frame 0.
  final ValueListenable<double>? clock;

  AwardPainter({
    required this.art,
    required this.light,
    required this.kind,
    this.warmth = 0,
    this.next = false,
    this.reduce = false,
    this.stage = false,
    this.sheetLight = false,
    this.clock,
  }) : super(repaint: clock);

  @override
  void paint(Canvas canvas, Size size) {
    final k = size.width / (stage ? kStageW : 64 * kShK);
    canvas.save();
    canvas.scale(k);
    if (!stage) canvas.translate(-kShX, -kShY);
    final ms = clock?.value ?? 0;
    final env = AwardEnv.of(light);
    switch (kind) {
      case AwardKind.idle:
        art.paint(
          canvas,
          ms % kAwardIdleMs,
          idle: true,
          env: env,
          reduce: reduce,
        );
      case AwardKind.frozen:
        art.paint(canvas, kShareFrame[art.tier.index], idle: true, env: env);
      case AwardKind.locked:
        final w = reduce ? lockWarmthStep(warmth) : warmth;
        if (next && w > 0) paintLockGlow(canvas, light, w, reduce ? 0 : ms);
        canvas.drawPicture(lockedPicture(art, light, w, k));
      case AwardKind.unlock:
        _unlock(canvas, k, ms, env);
    }
    canvas.restore();
  }

  void _unlock(Canvas c, double k, double ms, AwardEnv env) {
    if (reduce) {
      if (sheetLight) _light(c, art.track.sample(0, idle: true));
      art.paint(c, 0, idle: true, env: env, reduce: true);
      return;
    }
    final track = art.track, s = track.sample(ms, idle: false);
    if (sheetLight) _light(c, s);
    final lit0 = track.lit0(track.clock(ms)), w = warmth * (1 - lit0);
    if (w > .01) paintLockGlow(c, light, w, 1400);
    final u = 1 / k;
    final body = lockPal(light, w);
    if (lit0 < .5) {
      // The lit-edge copy fades into the body tone as the colour ignites.
      final rim = lockPal(light, w, rim: true), f = lit0 * 2;
      c.save();
      c.translate(-1.2 * u * (1 - lit0), -1.2 * u * (1 - lit0));
      art.paint(
        c,
        ms,
        idle: false,
        env: AwardEnv(
          light: light,
          unl: [for (var i = 0; i < 3; i++) lerpC(rim[i], body[i], f)],
          ghostA: 0,
        ),
      );
      c.restore();
    }
    art.paint(
      c,
      ms,
      idle: false,
      env: AwardEnv(
        light: light,
        unl: body,
        ghostW: w,
        ghostLw: lockHairline(k),
      ),
    );
  }

  /// The 460 px light: a radial gradient, alpha through a modulate filter.
  void _light(Canvas c, AwardSample s) {
    final g = art.sheetGlow(s, light);
    if (g.a <= .004) return;
    final base = art.sheetLight.withValues(alpha: 1);
    final sh = _sheetLights.putIfAbsent(
      base.toARGB32(),
      () => ui.Gradient.radial(
        Offset.zero,
        1,
        [rgba(base, .95), rgba(base, .42), rgba(base, .12), rgba(base, 0)],
        const [0, .32, .62, 1],
      ),
    );
    c.save();
    c.translate(kCX, kCY + 5);
    c.scale(177 * g.scale);
    c.drawRect(
      const Rect.fromLTWH(-1, -1, 2, 2),
      Paint()
        ..shader = sh
        ..colorFilter = ColorFilter.mode(
          Award.white.withValues(alpha: g.a),
          BlendMode.modulate,
        ),
    );
    c.restore();
  }

  @override
  bool shouldRepaint(AwardPainter o) =>
      o.art != art ||
      o.light != light ||
      o.kind != kind ||
      o.warmth != warmth ||
      o.next != next ||
      o.reduce != reduce ||
      o.stage != stage ||
      o.sheetLight != sheetLight ||
      o.clock != clock;
}

import 'dart:math' show min;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;

import 'charts.dart';
import 'ring_bar.dart' show kFullLap;
import 'skeleton/async_section.dart';
import 'skeleton/guide_plot.dart' show mutedGuideColor;
import 'skeleton/skeleton.dart' show pulsedPlaceholder;
import 'sleep_ring_model.dart';
import 'theme.dart';

/// A day's target as fractions of the lap: where to aim, and the range.
typedef RingPlan = ({double at, double? low, double? high});

/// What a [RingDial] says.
@immutable
class RingReading {
  /// The ring's pigment, drawn with [P.mark]; center icons use [P.on].
  final Color color;

  /// What to sweep, in laps. Null when there is no reading: then no arc is drawn.
  final double? frac;

  /// A reading that can still move, drawn in muted ink.
  final bool muted;

  /// As on [Ring.solid].
  final bool solid;

  /// The night split by stage, or one solid arc. Null for every other ring.
  final List<SleepArc>? arcs;

  final RingPlan? plan;

  /// The day it was read for. One day's arc never moves to another's, also where
  /// no load section stands between the two. Null when a section does.
  final String? day;

  /// Draws a dial that is not a ring, with no sweep to move. It takes the default
  /// loading fade.
  final CustomPainter Function(P p, Color track, double stroke)? instead;

  const RingReading({
    required this.color,
    this.frac,
    this.muted = false,
    this.solid = true,
    this.arcs,
    this.plan,
    this.day,
    this.instead,
  });

  /// Drawn as one continuous arc on a track, with a sweep that can move.
  bool get fills => instead == null;
  bool get hasArc => fills && frac != null;

  /// The night's stages as separate arcs, not one solid arc.
  bool get staged =>
      arcs != null && !arcs!.every((a) => a.kind == SleepArcKind.solid);

  /// Two readings that draw the same dial. [instead] is a new closure on every
  /// build, so only whether there is one counts.
  @override
  bool operator ==(Object other) =>
      other is RingReading &&
      sameHue(other) &&
      sameNight(other) &&
      other.frac == frac &&
      other.solid == solid &&
      other.plan == plan &&
      other.day == day &&
      other.fills == fills;

  @override
  int get hashCode => Object.hash(color, muted, frac, solid, plan, day, fills);

  bool sameNight(RingReading o) => listEquals(
      [...?arcs?.map((a) => (a.kind, a.fraction))],
      [...?o.arcs?.map((a) => (a.kind, a.fraction))]);

  bool sameHue(RingReading o) =>
      o.color == color &&
      o.muted == muted;

  Color arc(P p) => muted ? p.ink3 : p.mark(color);
  Color ink(P p) => muted ? p.ink3 : p.on(color);
}

/// The scored night split by stage, in the hypnogram's own colours — or null
/// when the night is one solid arc (stage totals absent) or not a night.
/// [arcs] are the night's own unless it is still moving to them.
List<RingArc>? _stageArcs(RingReading r, P p, List<SleepArc>? arcs) {
  if (arcs == null || arcs.every((a) => a.kind == SleepArcKind.solid)) {
    return null;
  }
  final cols = Hypnogram.cols(p);
  return [
    for (final a in arcs)
      RingArc(
          // A provisional night is a figure that can still move, so its stage
          // arcs wear the same muted ink as the solid provisional arc and as
          // the recovery ring in the same state. The FRACTIONS are the night's
          // own and stay put: only the colour says "not settled yet".
          r.muted
              ? p.ink3
              : cols[switch (a.kind) {
                  SleepArcKind.deep => SleepStage.deep,
                  SleepArcKind.rem => SleepStage.rem,
                  SleepArcKind.light => SleepStage.light,
                  _ => SleepStage.awake,
                }]!,
          a.fraction,
      ),
  ];
}

/// A number in the middle of a ring, shrunk where large text would cross the
/// arc. Only a number: a word goes under the ring, where it has room in every
/// language.
class RingFigure extends StatelessWidget {
  /// The ring's own side and stroke.
  final double size, stroke;
  final Widget child;
  const RingFigure(
      {super.key,
      required this.size,
      required this.stroke,
      required this.child});

  @override
  Widget build(BuildContext c) => SizedBox.square(
        // A line of figures this wide keeps its corners off the circle.
        dimension: (size - 2 * stroke) * .75,
        child: FittedBox(fit: BoxFit.scaleDown, child: child),
      );
}

/// The one moving ring: a [Ring] or [StageRing] that draws in when its section's
/// first reading lands, moves from what it drew to what is true when a reading
/// changes, holds and dims through a refresh, and turns the placeholder into its
/// track. Home's dials, the Steps rings and the Recovery ring are all this widget.
///
/// It owns its loading boundary, so it cannot sit inside another one
/// ([OwnLoading]). Text beside it keeps the default fade in a [Slow] of its own.
class RingDial extends StatefulWidget {
  /// The section's reading, or the last accepted one about the same day while it
  /// is read again. The dial decides which of it can stay on screen.
  final RingReading reading;

  /// As on [Slow].
  final Object? section;
  final String? memoryId;

  /// The pigment of the blank ring while nothing about the day is known.
  final Color placeholder;
  final double stroke;

  /// The side of the dial. Null fills the space it is given.
  final double? size;

  /// Whether a reading that is absent leaves its empty track. False removes the
  /// dial, for a ring that only decorates a number.
  final bool keepsTrack;

  /// The mark at the ring's centre, in the hue of the arc. It says what the ring
  /// is about, not what was read, so it stands outside the loading region.
  final Widget Function(Color ink)? centre;

  const RingDial(this.reading,
      {super.key,
      required this.section,
      required this.placeholder,
      required this.stroke,
      this.memoryId,
      this.size,
      this.keepsTrack = true,
      this.centre});

  @override
  State<RingDial> createState() => _RingDialState();
}

// Owner: the dial owns its sweep, hue, dimming and track colour, and when they
// start. The loading boundary under it ([RingLoadMotion]) says when; the text
// beside it keeps the default fade.
class _RingDialState extends State<RingDial> with TickerProviderStateMixin {
  /// When the lighter part of a change begins to settle: as the arc slows down.
  static final _settle = Motion.reveal * .6;

  /// One change, from the frame it starts to the end of its trace. The arc and
  /// its hue are done at [Motion.reveal]. Runs in real time; the easing is in
  /// [_progress].
  late final _move = AnimationController(
      vsync: this, duration: _settle + Motion.ringTrace, value: 1)
    ..addListener(_watchPlus)
    ..addListener(_moveCentre);

  final _centreTick = _Tick();

  /// The centre stands beside the loading region, so it cannot be marked for a
  /// rebuild while that region builds. The dial is building too then, and
  /// rebuilds the centre after the region.
  void _moveCentre() {
    if (SchedulerBinding.instance.schedulerPhase !=
        SchedulerPhase.persistentCallbacks) {
      _centreTick.tell();
    }
  }

  /// 0 where the track still wears the placeholder's ink, 1 where it is the
  /// settled track.
  late final _handoff = AnimationController(
      vsync: this, duration: Motion.loadingFade, value: 1);

  /// 1 while a refresh holds the reading.
  late final _dim = AnimationController(vsync: this, duration: Motion.loadingFade);
  final _pulse = ValueNotifier<double>(1);

  /// Opens the plus on the frame the drawn arc passes 100%, in its own time: it
  /// is the same sign for any excess, so it does not follow the value.
  late final _plus = AnimationController(vsync: this, duration: Motion.ringPlus);
  bool _over = false;

  /// The day's target. It is a plan, not a reading, so it keeps its own clocks
  /// and stays on screen when the arc goes: through a read of another day it is
  /// dimmed in place ([_planDim]), and it moves when that day's reading lands.
  /// [_planFrom] is where it was when it began to move, null when it appears for
  /// the first time.
  RingPlan? _planFrom, _planTo;
  late final _planMove =
      AnimationController(vsync: this, duration: Motion.reveal, value: 1);
  late final _planDim =
      AnimationController(vsync: this, duration: Motion.loadingFade);

  /// The target arrived after the arc was drawn, so the arc fades into its
  /// sections instead of changing colour at once.
  bool _planLate = false;

  late final _frames = Listenable.merge(
      [_move, _handoff, _dim, _pulse, _plus, _planMove, _planDim]);

  /// What is drawn. While [_held] this stays the blank ring of the read, even
  /// once the reading is here: the placeholder has a minimum time on screen, and
  /// the arc may not move under it.
  late RingReading _drawn = widget.reading;

  /// The section is being read and nothing about it can stay on screen.
  bool _waiting = false;

  /// The placeholder is up. Set with it, cleared by the resolve that always ends
  /// it, or by a dial that takes the default fade instead.
  bool _held = false;

  /// Nothing about the next reading is on screen: it starts from an empty ring.
  bool _blank = true;

  /// The change under way: the sweep from [_from] to [_to], the hue it started
  /// in, and whether it leaves a trace over what was there ([_was]).
  double _from = 0, _to = 0;
  Color? _fromHue, _fromInk;
  bool _traced = false;
  List<RingArc>? _was;

  /// How much of each stage was drawn when the change began. Null on a load-in,
  /// where the stages slide out one from under another.
  Map<SleepArcKind, double>? _fromNight;

  /// The ring and pulse the placeholder was last drawn with.
  RingReading? _inkOf;
  double _inkPulse = 1, _inkFade = 1;

  @override
  void dispose() {
    _move.dispose();
    _centreTick.dispose();
    _handoff.dispose();
    _dim.dispose();
    _pulse.dispose();
    _plus.dispose();
    _planMove.dispose();
    _planDim.dispose();
    super.dispose();
  }

  bool _reduced = false;

  /// A reduced-motion change finishes active clocks at their directional ends,
  /// so dimming lands immediately and completed motion cannot resume.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = !Motion.enabled(context);
    if (_reduced != reduced) {
      for (final clock in [_move, _handoff, _dim, _plus, _planMove, _planDim]) {
        if (!clock.isAnimating) continue;
        clock.value = clock.status == AnimationStatus.reverse ? 0 : 1;
      }
    }
    _reduced = reduced;
  }

  void _run(AnimationController clock, bool run) =>
      run && Motion.enabled(context) ? clock.forward(from: 0) : clock.value = 1;

  void _onLoad(LoadMotionFrame frame) {
    switch (frame.phase) {
      case LoadMotionPhase.leave:
        _dim.value = 0;
        if (Motion.enabled(context)) {
          _planDim.forward();
        } else {
          _planDim.value = 1;
        }
      case LoadMotionPhase.refresh:
        _pulse.value = frame.pulse;
        if (_dim.isForwardOrCompleted) return;
        if (Motion.enabled(context)) {
          _dim.forward();
        } else {
          _dim.value = 1;
        }
      case LoadMotionPhase.resolve:
        // The value is here and the text beside the ring fades out. The ring
        // settles meanwhile: out of its dimming, or from ink to track.
        if (frame.held && !_held) {
          if (Motion.enabled(context)) {
            _dim.reverse();
          } else {
            _dim.value = 0;
          }
        } else {
          _inkOf = _drawn;
          _inkPulse = frame.pulse;
          _inkFade = frame.fade;
          _dim.value = 0;
          _run(_handoff, _held);
        }
        _undimPlan();
        if (frame.revealed) _reveal(frame);
      case LoadMotionPhase.reveal:
        _reveal(frame);
    }
  }

  /// The text beside the ring starts to fade in: the arc and the target go too.
  void _reveal(LoadMotionFrame frame) {
    if (!frame.held || _held) {
      // Another day, read or already at hand, is never reached by moving the
      // old day's arc.
      _held = false;
      _blank = true;
    }
    _aim();
  }

  /// Starts the change to [RingDial.reading]: from empty the first time the ring has a
  /// value (Home opening, or a placeholder resolving), and from what is drawn
  /// now, not from zero or from the last destination, when a sync changes it.
  /// The same value does not move. Reduced motion lands at once.
  void _aim() {
    final r = widget.reading, old = _drawn;
    final to = r.hasArc ? r.frac! : 0.0;
    final fresh = _blank || old.day != r.day;
    // Read before the target moves: the ghost keeps the shades it was drawn in.
    final shades = fresh || !old.hasArc
        ? null
        : _sections(context, P.of(context), _swept(context));
    _landPlan(fresh);
    if (!fresh && to == _to && old.sameHue(r) && old.hasArc == r.hasArc &&
        old.sameNight(r)) {
      _drawn = r;
      return;
    }
    // A reading that went away takes its arc with it: a draining arc would show
    // a value there is none of.
    if (fresh || !old.hasArc || !r.hasArc) {
      _from = 0;
      _fromHue = null;
      _fromInk = null;
      _fromNight = null;
      _traced = false;
    } else {
      final p = P.of(context);
      final at = _swept(context), night = _night(context);
      _fromHue = _hue(context, p);
      _fromInk = _hue(context, p, text: true);
      // In the colours it was drawn in, a tail too short for its own included.
      _was = shortTail(_stageArcs(old, p, _onOneLap(night)) ??
          shades ?? [RingArc(_fromHue!, at)]);
      _fromNight = {
        if (old.staged)
          for (final a in night!) a.kind: a.fraction
        else if (to > 0)
          for (final a in r.arcs ?? const <SleepArc>[])
            a.kind: a.fraction * at / to,
      };
      // The same total split another way sums to a hair more or less, and a trace
      // that short would still draw its round cap.
      _traced = (to - at).abs() > 1e-9;
      _from = at;
    }
    _drawn = r;
    _to = to;
    _blank = false;
    _run(_move, _from != _to || _fromHue != null);
  }

  /// Ends the change [_aim] started, on this frame.
  void _land() {
    // [_plus] must come last: ending [_move] runs [_watchPlus], which starts it.
    for (final clock in [_move, _planMove, _plus]) {
      clock.value = 1;
    }
  }

  /// Past 100% the ring drew each stage at its share of the night, so that is
  /// where a ghost of it belongs.
  static List<SleepArc>? _onOneLap(List<SleepArc>? night) {
    final total = night?.fold<double>(0, (s, a) => s + a.fraction) ?? 0;
    return total <= 1
        ? night
        : [for (final a in night!) SleepArc(a.kind, a.fraction / total)];
  }

  /// The day the target was dimmed for has been read.
  void _undimPlan() {
    if (_planDim.value == 0) return;
    if (_planTo != null && Motion.enabled(context)) {
      _planDim.reverse();
    } else {
      _planDim.value = 0;
    }
  }

  /// Takes the target that came with the reading. The same target neither moves
  /// nor fades, whatever the arc does.
  void _landPlan(bool fresh) {
    final to = widget.reading.plan;
    if (to == _planTo) return;
    _planFrom = _planNow(context);
    _planLate = _planFrom == null && !fresh && _drawn.hasArc;
    _planTo = to;
    _run(_planMove, to != null);
  }

  /// How far a part of the target's motion that starts at [delay] and takes
  /// [length] has come.
  double _planProgress(BuildContext c, Duration length,
      [Duration delay = Duration.zero]) {
    if (!Motion.enabled(c)) return 1;
    final at = (_planMove.value * Motion.reveal.inMicroseconds).round();
    return Curves.easeOutCubic.transform(
        ((at - delay.inMicroseconds) / length.inMicroseconds).clamp(0.0, 1.0));
  }

  RingPlan? _planNow(BuildContext c) {
    final from = _planFrom, to = _planTo;
    if (from == null || to == null) return to;
    final k = _planProgress(c, Motion.reveal);
    double mix(double a, double b) => a * (1 - k) + b * k;
    final low = to.low, high = to.high;
    return (
      at: mix(from.at, to.at),
      low: low == null ? null : mix(from.low ?? low, low),
      high: high == null ? null : mix(from.high ?? high, high),
    );
  }

  RingTarget? _target(BuildContext c, P p) {
    final plan = _planNow(c);
    if (plan == null) return null;
    final appears = _planFrom == null;
    return RingTarget.of(p, plan.at,
        low: plan.low,
        high: plan.high,
        // Dimmed muted ink is lost on the tinted placeholder ring, so the zone
        // borrows the tick's ink, as far as it is dimmed.
        zone: Color.lerp(p.ink3, p.ink, _planDim.value),
        zoneDrawn: appears ? _planProgress(c, Motion.ringZone) : 1,
        tickGrown: appears
            ? _planProgress(c, Motion.ringTick, Motion.ringTickDelay)
            : 1,
        opacity: 1 - .45 * _planDim.value);
  }

  /// The arc against the range as it is drawn now, or null with no range to
  /// split at: then the arc is one colour.
  List<RingArc>? _sections(BuildContext c, P p, double swept) {
    final plan = _planNow(c), low = plan?.low, high = plan?.high;
    if (low == null || high == null) return null;
    return strainSections(p, swept, low, high,
        plain: _drawn.arc(p),
        tint: _planLate ? _planProgress(c, Motion.ringZone) : 1);
  }

  void _watchPlus() {
    final over = _swept(context) > kFullLap;
    if (over == _over) return;
    _over = over;
    if (over) {
      _run(_plus, true);
    } else {
      _plus.value = 0;
    }
  }

  int get _elapsed =>
      (_move.value * _move.duration!.inMicroseconds).round();

  double get _progress => Curves.easeOutCubic.transform(
      (_elapsed / Motion.reveal.inMicroseconds).clamp(0.0, 1.0));

  /// The sweep is animated, not the painter's `t`: `t` scales up from zero and
  /// stops at 1, so it can draw a ring in but not take one down to a lower value.
  double _swept(BuildContext c) {
    final blank = _held || _waiting;
    final sweep = Tween(begin: _from, end: _to);
    final swept = _drawn.staged
        ? _night(c)!.fold<double>(0, (s, a) => s + a.fraction)
        : sweep.transform(_progress);
    return (
        // Reduced motion can come on during a fill, which goes on running.
        blank ? 0 : (Motion.enabled(c) ? swept : _to)
    );
  }

  /// The night's arcs as they are drawn now.
  List<SleepArc>? _night(BuildContext c) {
    final to = _drawn.arcs, from = _fromNight;
    if (!_drawn.staged ||
        _elapsed >= Motion.reveal.inMicroseconds ||
        !Motion.enabled(c)) {
      return to;
    }
    if (from == null) return _slideOut(to!);
    // Each stage moves from its own drawn length, so a new split never jumps.
    double of(SleepArcKind k) => to!
        .where((a) => a.kind == k).fold(0, (s, a) => s + a.fraction);
    return [
      for (final k in SleepArcKind.values)
        if (k != SleepArcKind.solid)
          SleepArc(k, (from[k] ?? 0) * (1 - _progress) + of(k) * _progress),
    ];
  }

  /// Each stage's tip leaves the tip of the stage before it, one stagger later,
  /// and travels to its own place; all land at [Motion.reveal]. A stage starts
  /// where the one before it is now, so there is never a gap. A stage the night
  /// did not have takes no beat.
  List<SleepArc> _slideOut(List<SleepArc> arcs) {
    final beats = arcs.where((a) => a.fraction > 0).length;
    if (beats == 0) return arcs;
    final reveal = Motion.reveal.inMicroseconds;
    final stagger = min(Motion.ringStagger.inMicroseconds, reveal ~/ beats);
    final travel = reveal - stagger * (beats - 1);
    final out = <SleepArc>[];
    var beat = 0;
    var place = 0.0, tip = 0.0;
    for (final a in arcs) {
      final start = tip;
      if (a.fraction > 0) {
        place += a.fraction;
        tip += (place - tip) * Curves.easeOutCubic.transform(
            ((_elapsed - stagger * beat++) / travel).clamp(0.0, 1.0));
      }
      out.add(SleepArc(a.kind, tip - start));
    }
    return out;
  }

  /// A ring coloured by its value fades to its new band as the arc moves.
  Color _hue(BuildContext c, P p, {bool text = false}) {
    final from = text ? _fromInk : _fromHue;
    final to = text ? _drawn.ink(p) : _drawn.arc(p), k = _progress;
    return from == null || k == 1 || !Motion.enabled(c)
        ? to
        : Color.lerp(from, to, k)!;
  }

  RingTrace? _trace(BuildContext c) {
    if (!_traced || !Motion.enabled(c)) return null;
    final settled = (_elapsed - _settle.inMicroseconds) /
        Motion.ringTrace.inMicroseconds;
    return settled >= 1
        ? null
        : RingTrace(_from, 1 - settled.clamp(0.0, 1.0), was: _was);
  }

  /// Dimmest when the placeholder ink beside it is dimmest (.78, the low end of
  /// the shared pulse).
  double get _opacity => 1 - .55 * _dim.value * (2 - _pulse.value) / (2 - .78);

  bool _waits(BuildContext c) =>
      widget.section != null && Shown.waiting(c, widget.section!);
  bool _has(BuildContext c) =>
      widget.section == null || Shown.has(c, widget.section!);
  bool _placeholder(BuildContext c) =>
      widget.section != null && Shown.placeholder(c, widget.section!);

  @override
  Widget build(BuildContext c) {
    final r = widget.reading, section = widget.section;
    final has = _has(c), placeholder = _placeholder(c);
    // A ring that already has a reading of this same day keeps it while it is
    // read again; everything else waits as a blank ring.
    final blank = _waiting = _waits(c) && !(r.fills && has);
    // The blank ring waits as a ring, unless it stands in for a dial that is
    // not one: those have no track to turn the placeholder into, so they leave
    // and arrive with the default fade.
    final ring = blank ? !has : r.fills;
    if (!blank && !ring) {
      _held = false;
      _dim.value = 0;
    } else if (blank && placeholder) {
      _held = true;
    }
    // In a loaded section the text beside the ring changes with a fade, so the
    // ring keeps what it shows until the boundary says that fade has turned.
    // A reading that went away does not wait: its arc would outlive it.
    final waits = section != null && Shown.decides(c, section);
    if (blank || _held) {
      _drawn = RingReading(color: widget.placeholder);
      _blank = true;
    } else if (_blank || !waits || !ring || !r.hasArc) {
      // A dial that mounts while its section is read again shows the reading that
      // was kept. That is not an arrival, so it does not draw in.
      final kept = _blank && placeholder;
      _undimPlan();
      _aim();
      if (kept) _land();
    }
    _watchPlus();
    // The pulse and the sweep repaint the dial alone, never the card under it.
    final dial = RepaintBoundary(
        child: Slow(
      section: section,
      memoryId: widget.memoryId,
      child: LoadMotionRegion(
        motion: ring
            ? RingLoadMotion(
                onFrame: _onLoad,
                reading: waits && !blank ? r : null,
                syncing: waits && Shown.syncing(c, section))
            : LoadMotion.fade,
        child: AnimatedBuilder(
            animation: _frames, builder: (c, _) => _paint(c, _swept(c))),
      ),
    ));
    final centre = widget.centre;
    if (centre == null) return dial;
    return Stack(alignment: Alignment.center, children: [
      dial,
      ListenableBuilder(
          listenable: _centreTick,
          builder: (c, _) => centre(_centreInk(c))),
    ]);
  }

  /// The arc's hue, also while it fades to a new band. Muted where there is no
  /// settled reading to take one from.
  Color _centreInk(BuildContext c) {
    final p = P.of(c), r = widget.reading;
    // A dial that is not a ring blanks [_drawn] for its whole read, but the centre
    // has no placeholder to hide behind: greying it would show even a quick read.
    if (!r.fills && _has(c)) return r.solid ? r.ink(p) : p.ink3;
    return _held || _waiting || !_drawn.solid
        ? p.ink3
        : _hue(c, p, text: true);
  }

  /// The placeholder ring becomes the track: from the ink it was drawn in, at
  /// the brightness its pulse had reached, to the settled colour.
  Color _track(BuildContext c, P p) {
    final ink = _inkOf;
    if (ink == null || _handoff.value == 1 || !Motion.enabled(c)) return p.track;
    // Ink that had not finished fading in was still partly the card.
    final start = Color.lerp(
        p.card,
        pulsedPlaceholder(mutedGuideColor(ink.arc(p)), _inkPulse),
        _inkFade)!;
    return Color.lerp(start, p.track, _handoff.value)!;
  }

  Widget _paint(BuildContext c, double swept) {
    final p = P.of(c);
    final r = _drawn, stroke = widget.stroke, track = _track(c, p);
    final instead = r.instead, side = widget.size;
    if (!widget.keepsTrack && !_held && !_waiting && !r.hasArc) {
      return const SizedBox.shrink();
    }
    final plus = Motion.enabled(c)
        ? Curves.easeOutCubic.transform(_plus.value)
        : 1.0;
    final stages = r.fills ? _stageArcs(r, p, _night(c)) : null;
    return CustomPaint(
        size: side == null ? Size.infinite : Size.square(side),
        painter: instead != null
            ? instead(p, track, stroke)
            : stages != null
            ? StageRing(
                stages,
                track,
                stroke: stroke, background: p.card,
                trace: _trace(c), opacity: _opacity,
                ink: p.ink, plus: plus,
                )
            : Ring(swept, _hue(c, p), track,
                stroke: stroke,
                solid: r.solid,
                background: p.card,
                sections: _sections(c, p, swept),
                target: _target(c, p),
                trace: _trace(c), opacity: _opacity,
                ink: p.ink, plus: plus,
                ),
      );
  }
}

class _Tick extends ChangeNotifier {
  void tell() => notifyListeners();
}

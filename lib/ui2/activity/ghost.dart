// GHOST RUN: race a past run on the same route.
//
// The maths lives in lib/gps/ghost_math.dart (pure, unit-tested); this file
// only draws it. Colour language, used everywhere in this feature:
//   green  + up arrow    ahead of the ghost
//   orange + down arrow  behind it (orange, not red: behind is not an error)
//   blue   + equals      level (inside GPS wander)
// Every state also carries an icon and words, so colour is never the only cue.
//
// LOCAL-FIRST: the ghost's route is read from this phone's own table. Nothing
// here talks to a network; the only outward call is the band buzz callback.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart' hide Path;
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../gps/ghost_math.dart';
import '../../gps/route_models.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../l10n/decimal_text.dart';
import '../../state/units_controller.dart';
import '../grammar.dart';
import '../screens/detail_load.dart';
import '../screens/home_screen.dart' show unitsOf;
import '../skeleton/guide_plot.dart';
import '../theme.dart';
import 'live.dart' show say;

/// One past session that could be a ghost, summarised for the picker.
class GhostCandidate {
  final String id;
  final DateTime start;
  final int durationSec;
  final double distanceM;

  /// Why it can not be raced, or null when it can.
  final GhostRefusal? refusal;
  const GhostCandidate({
    required this.id,
    required this.start,
    required this.durationSec,
    required this.distanceM,
    this.refusal,
  });
}

/// Past sessions of one activity type that have a stored route, newest first.
typedef GhostCandidatesLoader =
    Future<List<GhostCandidate>> Function(String typeKey);

/// The stored route points of one session, or null when there are none.
typedef GhostRouteLoader = Future<List<RoutePoint>?> Function(String sessionId);

/// "12 m", or "1.2 km" past a kilometre. Whole metres: a decimal metre is
/// finer than the GPS can tell.
String ghostGapText(double meters, [UnitsController? u]) {
  final m = meters.abs();
  if (u != null && u.isImperial) {
    final ft = m / 0.3048;
    return ft >= 528
        ? '${displayFixed(m / 1609.344, 1)} mi'
        : '${ft.round()} ft';
  }
  if (m >= 1000) return '${displayFixed(m / 1000, 1)} km';
  return '${m.round()} m';
}

/// The {km} of a split: its number for a whole kilometre, else the stretch it
/// really covers ("0.0-0.6", "0.1-1.1"), since a partial split is not "km 1".
/// [unitM] is the split length: a kilometre, or a mile for miles users.
String ghostSplitKm(GhostSplit s, [double unitM = 1000]) {
  final whole =
      (s.fromM % unitM < 1 || s.fromM % unitM > unitM - 1) &&
      (s.toM - s.fromM - unitM).abs() < 1;
  if (whole) return '${(s.fromM / unitM).round() + 1}';
  String k(double m) => displayFixed(m / unitM, 1);
  return '${k(s.fromM)}-${k(s.toM)}';
}

/// "23 s", or "1:05" from a minute up.
String ghostTimeText(double seconds) {
  final s = seconds.abs().round();
  if (s < 60) return '$s s';
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

String _refusalText(AppLocalizations? l, GhostRefusal r) => switch (r) {
  GhostRefusal.tooFewPoints => l?.ghostRefusedFewPoints ?? 'Too few GPS points',
  GhostRefusal.tooShort => l?.ghostRefusedShort ?? 'Too short to race',
  GhostRefusal.tooBrief => l?.ghostRefusedBrief ?? 'Too brief to race',
  GhostRefusal.brokenClock =>
    l?.ghostRefusedClock ?? 'Timing in this route is unreadable',
  GhostRefusal.gappy =>
    l?.ghostRefusedGappy ?? 'Too much of it was not recorded',
};

/// The state's accent, icon and one-line words.
(Color, IconData) _look(GhostState s, [double? gapSec]) => switch (s) {
  GhostState.ahead => (C.green, LucideIcons.arrowUp),
  GhostState.behind => (C.orange, LucideIcons.arrowDown),
  GhostState.finished when (gapSec ?? 0) <= -1 => (C.orange, LucideIcons.arrowDown),
  GhostState.finished when (gapSec ?? 0).abs() < 1 => (C.blue, LucideIcons.equal),
  GhostState.finished => (C.green, LucideIcons.arrowUp),
  GhostState.level => (C.blue, LucideIcons.equal),
  GhostState.offRoute => (C.indigo, LucideIcons.mapPinOff),
  GhostState.waiting => (C.indigo, LucideIcons.locateFixed),
  GhostState.unavailable => (C.indigo, LucideIcons.mapPinOff),
};

// ══════════════ LIVE ══════════════

/// Loads the ghost's route, then shows [GhostPanel]. Rebuilt by the live
/// screen every second with the latest clock and fix.
class GhostLive extends StatefulWidget {
  final String ghostId;
  final GhostRouteLoader? loadRoute;
  final int elapsedSec;
  final LatLng? fix;
  final Future<void> Function()? buzz;
  final bool buzzOn;
  final GhostKeep? keep;
  const GhostLive({
    super.key,
    required this.ghostId,
    required this.loadRoute,
    required this.elapsedSec,
    required this.fix,
    this.buzz,
    this.buzzOn = true,
    this.keep,
  });

  @override
  State<GhostLive> createState() => _GhostLiveState();
}

/// The live clock rebuilds every second. Only a different route or a retry
/// starts another read, and only the newest can publish. The reads return
/// stored values; locale and units only format them while drawing, so a
/// change to either redraws without a read and keeps the live panel up.
abstract class _GhostRead<W extends StatefulWidget, T> extends State<W> {
  _GhostRead(String section) : model = DetailLoad<T>(section);
  final DetailLoad<T> model;
  String get identity;
  Future<T> read();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _bind();
  }

  @override
  void didUpdateWidget(W old) {
    super.didUpdateWidget(old);
    _bind();
  }

  void _bind([LoadCause? cause]) {
    final about = About.undated(model.key, [identity]);
    final current = model.section(model.key);
    if (cause == null && current?.about == about) return;
    model.refresh(about,
        cause ?? (current == null ? LoadCause.initial : LoadCause.dependencies),
        read, (_) => about);
  }

  void retry() => _bind(LoadCause.retry);

  /// The value the held placeholder is drawn from. Null draws each panel's
  /// own card with nothing in it (the refusal card, which carries no time).
  T? shape(T? last) => null;

  // The value rides in a record so a read that found nothing (null) stays
  // apart from no value at all.
  Widget region(Widget Function(BuildContext, T?, bool) builder) =>
      ShownScope(source: model, builder: (c) {
        final failed = Shown.failed(c, model.key);
        if (failed) return builder(c, null, true);
        return detailRegion<(T?,)>(c, model.key,
            value: Shown.waiting(c, model.key)
                ? null
                : (Shown.data<T>(c, model.key),),
            shape: () => (shape(model.last),),
            body: (v) => builder(c, v.$1, false));
      });

  @override
  void dispose() {
    model.dispose();
    super.dispose();
  }
}

class _GhostLiveState extends _GhostRead<GhostLive, GhostTrack?> {
  _GhostLiveState() : super('ghost-track');

  @override
  String get identity => widget.ghostId;

  @override
  Future<GhostTrack?> read() async {
    final pts = await widget.loadRoute?.call(widget.ghostId);
    return pts == null ? null : GhostTrack.tryBuild(pts);
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return region((c, t, failed) {
      if (failed) return _GhostReadFailed(onRetry: retry);
      if (t == null) {
        // Held, the note's card stands in with no claim on it: the read has
        // not said the route could not be loaded.
        final held = Shown.placeholder(c, model.key);
        return _note(
          p,
          held ? LucideIcons.route : LucideIcons.triangleAlert,
          held ? '' : l?.ghostLoadFailed ?? 'Could not load that ghost\'s route',
        );
      }
      return GhostPanel(
        track: t,
        elapsedSec: widget.elapsedSec,
        fix: widget.fix,
        buzz: widget.buzz,
        buzzOn: widget.buzzOn,
        keep: widget.keep,
      );
    });
  }

  Widget _note(P p, IconData i, String s) => Surface(
    child: Row(
      children: [
        Icon(i, size: 18, color: p.ink2),
        const SizedBox(width: S.x3),
        Expanded(
          child: Text(s, style: F.body.copyWith(color: p.ink2)),
        ),
        if (widget.loadRoute != null)
          TextButton(
            onPressed: retry,
            child: Text(AppLocalizations.of(context)?.homeTryAgain ?? 'Try again'),
          ),
      ],
    ),
  );
}

/// How a race keeps going while its screen is minimised or the phone is
/// locked: the race and buzz state live in [_keeps] under [key], and a
/// one-second timer carries on from [elapsedSec] (null = the session is over) and [fix].
class GhostKeep {
  final String key;
  final int? Function() elapsedSec;
  final LatLng? Function() fix;

  /// While true the timer idles (no steps, no buzz) but the race is kept.
  final bool Function()? paused;
  const GhostKeep(this.key, this.elapsedSec, this.fix, {this.paused});
}

class _Keep {
  final GhostRace race;
  final GhostBuzzPolicy policy = GhostBuzzPolicy();
  Timer? timer;
  _Keep(GhostTrack t) : race = GhostRace(t);
}

final Map<String, _Keep> _keeps = {};

/// One tick of a race with no panel being drawn.
void _keepRacing(Timer t, _Keep k, GhostKeep keep,
    Future<void> Function()? buzz, bool on) {
  final e = keep.elapsedSec();
  if (e == null) {
    t.cancel();
    _keeps.remove(keep.key);
    return;
  }
  if (keep.paused?.call() ?? false) return;
  final f = keep.fix();
  final r = k.race.update(e * 1000, lat: f?.latitude, lng: f?.longitude);
  if (on && k.policy.shouldBuzz(r, e * 1000)) {
    HapticFeedback.mediumImpact();
    if (buzz != null) unawaited(buzz().catchError((_) {}));
  }
}

/// The live gap, the mini route and the finish moment. Takes the race clock
/// and the latest fix; owns the race state, the trail and the buzz debounce.
/// A fake feed (elapsed + fix) is all a test needs.
class GhostPanel extends StatefulWidget {
  final GhostTrack track;
  final int elapsedSec;
  final LatLng? fix;
  final Future<void> Function()? buzz;
  final bool buzzOn;
  final GhostKeep? keep;
  const GhostPanel({
    super.key,
    required this.track,
    required this.elapsedSec,
    required this.fix,
    this.buzz,
    this.buzzOn = true,
    this.keep,
  });

  @override
  State<GhostPanel> createState() => _GhostPanelState();
}

class _GhostPanelState extends State<GhostPanel> {
  late final _Keep _k = widget.keep == null
      ? _Keep(widget.track)
      : _keeps.putIfAbsent(widget.keep!.key, () => _Keep(widget.track));
  GhostRace get _race => _k.race;
  GhostBuzzPolicy get _policy => _k.policy;
  final List<LatLng> _trail = [];
  // the ghost's route never changes while the panel lives
  late final List<LatLng> _ghostPts = [
    for (final q in _thin(widget.track.pts)) LatLng(q.lat, q.lng),
  ];
  late GhostReading _r;
  bool _wonHaptic = false;

  @override
  void initState() {
    super.initState();
    _k.timer?.cancel();
    // No frame is drawn while the phone is locked, so didUpdateWidget stops
    // with it and this timer runs the race until frames are back.
    _k.timer = widget.keep == null
        ? null
        : Timer.periodic(Motion.tick, (t) {
            final keep = widget.keep;
            if (keep == null || WidgetsBinding.instance.framesEnabled) return;
            _keepRacing(t, _k, keep, widget.buzz, widget.buzzOn);
          });
    _r = _step();
  }

  @override
  void dispose() {
    final keep = widget.keep;
    _k.timer?.cancel();
    // Minimised, not finished: carry on buzzing from the session clock.
    if (keep != null && keep.elapsedSec() != null) {
      final buzz = widget.buzz, on = widget.buzzOn;
      final k = _k;
      k.timer = Timer.periodic(
          Motion.tick, (t) => _keepRacing(t, k, keep, buzz, on));
    } else if (keep != null) {
      _keeps.remove(keep.key);
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(GhostPanel old) {
    super.didUpdateWidget(old);
    if (old.elapsedSec == widget.elapsedSec && old.fix == widget.fix) return;
    final before = _r.state;
    _r = _step();
    final l = AppLocalizations.of(context);
    if (widget.buzzOn && _policy.shouldBuzz(_r, widget.elapsedSec * 1000)) {
      // The phone is in a pocket: the band is the cue that reaches you. Best
      // effort, never awaited, never an error.
      HapticFeedback.mediumImpact();
      final b = widget.buzz;
      if (b != null) unawaited(b().catchError((_) {}));
      say(
        context,
        _r.gapM! > 0
            ? (l?.ghostAhead(ghostGapText(_r.gapM!, unitsOf(context))) ??
                  '${ghostGapText(_r.gapM!, unitsOf(context))} ahead')
            : (l?.ghostBehind(ghostGapText(_r.gapM!, unitsOf(context))) ??
                  '${ghostGapText(_r.gapM!, unitsOf(context))} behind'),
      );
    }
    if (_r.state == GhostState.finished &&
        before != GhostState.finished &&
        !_wonHaptic) {
      _wonHaptic = true;
      if ((_r.gapSec ?? 0) >= 1) HapticFeedback.heavyImpact();
    }
  }

  GhostReading _step() {
    final f = widget.fix;
    if (f != null &&
        (_trail.isEmpty ||
            const Distance().as(LengthUnit.Meter, _trail.last, f) >= 3)) {
      _trail.add(f);
      // ponytail: drop every other point past 600 (keeps the shape, bounds work)
      if (_trail.length > 600) {
        final keep = [for (var i = 0; i < _trail.length; i += 2) _trail[i]];
        _trail
          ..clear()
          ..addAll(keep);
      }
    }
    return _race.update(
      widget.elapsedSec * 1000,
      lat: f?.latitude,
      lng: f?.longitude,
    );
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final r = _r;
    final (accent, icon) = _look(r.state, r.gapSec);
    final gap = r.gapM;
    final sec = r.gapSec;

    final String head = switch (r.state) {
      GhostState.waiting => l?.ghostWaiting ?? 'Waiting for GPS',
      GhostState.unavailable =>
        l?.ghostUnavailable ??
            'Can\'t race this one: you started away from the route start',
      GhostState.offRoute =>
        l?.ghostOffRoute ??
            'Not on the ghost\'s route, so there is no gap to show',
      GhostState.level => l?.ghostLevel ?? 'Level with your ghost',
      GhostState.finished when (sec ?? 0) >= 1 =>
        l?.ghostWon(ghostTimeText(sec!)) ??
            'You beat your ghost by ${ghostTimeText(sec!)}',
      GhostState.finished when (sec ?? 0) <= -1 =>
        l?.ghostLost(ghostTimeText(sec!)) ??
            'Your ghost won by ${ghostTimeText(sec!)}',
      GhostState.finished => l?.ghostTied ?? 'Dead level with your ghost',
      GhostState.ahead =>
        l?.ghostAhead(ghostGapText(gap!, unitsOf(c))) ??
            '${ghostGapText(gap!, unitsOf(c))} ahead',
      GhostState.behind =>
        l?.ghostBehind(ghostGapText(gap!, unitsOf(c))) ??
            '${ghostGapText(gap!, unitsOf(c))} behind',
    };
    final bool big =
        r.state == GhostState.ahead ||
        r.state == GhostState.behind ||
        r.state == GhostState.finished;
    // Seconds ride underneath; a sub-two-second figure is noise.
    final String? sub =
        (r.state == GhostState.ahead || r.state == GhostState.behind) &&
            sec != null &&
            sec.abs() >= 2
        ? (sec > 0
              ? (l?.ghostSecAhead(ghostTimeText(sec)) ??
                    '${ghostTimeText(sec)} ahead of your ghost')
              : (l?.ghostSecBehind(ghostTimeText(sec)) ??
                    '${ghostTimeText(sec)} behind your ghost'))
        : null;

    final won = r.state == GhostState.finished && (sec ?? 0) >= 1;
    return Semantics(
      container: true,
      label: sub == null ? head : '$head. $sub',
      child: ExcludeSemantics(
        child: Surface(
          key: const Key('ghost-panel'),
          color: p.wash(accent),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  TweenAnimationBuilder<double>(
                    key: ValueKey(r.state),
                    tween: Tween(begin: Motion.enabled(c) ? .6 : 1, end: 1),
                    duration: motion(c, Motion.slow),
                    curve: Curves.easeOutBack,
                    builder: (_, s, child) =>
                        Transform.scale(scale: s, child: child),
                    child: Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: p.fill(accent),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        won ? LucideIcons.trophy : icon,
                        size: 22,
                        color: p.inkOnFill,
                      ),
                    ),
                  ),
                  const SizedBox(width: S.x3),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          head,
                          key: const Key('ghost-gap'),
                          style: (big ? F.t1 : F.body).copyWith(
                            color: p.on(accent),
                          ),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (sub != null)
                          Text(
                            sub,
                            key: const Key('ghost-gap-sec'),
                            style: F.cap.copyWith(color: p.ink2),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: S.x4),
              RepaintBoundary(child: ClipRRect(
                borderRadius: R.rMd,
                child: Container(
                  height: 128,
                  color: p.card2,
                  child: CustomPaint(
                    size: Size.infinite,
                    painter: _GhostMapPainter(
                      ghost: _ghostPts,
                      trail: List.of(_trail),
                      ghostNow: LatLng(r.ghostLat, r.ghostLng),
                      pathInk: p.ink3.withValues(alpha: .55),
                      youInk: p.on(C.blue),
                      ghostInk: p.on(C.purple),
                      haloInk: p.card,
                    ),
                  ),
                ),
              )),
              const SizedBox(height: S.x2),
              Row(
                children: [
                  _legend(p, p.on(C.blue), true, l?.ghostYou ?? 'You'),
                  const SizedBox(width: S.x4),
                  _legend(
                    p,
                    p.on(C.purple),
                    false,
                    l?.ghostGhostLegend ?? 'Ghost',
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// At most ~200 points of the ghost's path: enough to draw the shape.
  static List<RoutePoint> _thin(List<RoutePoint> pts) {
    if (pts.length <= 200) return pts;
    final step = (pts.length / 200).ceil();
    return [for (var i = 0; i < pts.length; i += step) pts[i], pts.last];
  }

  Widget _legend(P p, Color ink, bool filled, String text) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: filled ? ink : null,
          border: filled ? null : Border.all(color: ink, width: 2),
        ),
      ),
      const SizedBox(width: S.x1),
      Text(text, style: F.over.copyWith(color: p.ink3)),
    ],
  );
}

/// The ghost's path, your trail, and the two markers: you filled, the ghost
/// hollow. Uniform scale with the cos(lat) squeeze, so the shape drawn is the
/// shape run.
class _GhostMapPainter extends CustomPainter implements GuidePlot {
  final List<LatLng> ghost, trail;
  final LatLng ghostNow;
  final Color pathInk, youInk, ghostInk, haloInk;
  _GhostMapPainter({
    required this.ghost,
    required this.trail,
    required this.ghostNow,
    required this.pathInk,
    required this.youInk,
    required this.ghostInk,
    required this.haloInk,
  });

  @override
  Color get guideLineColor => pathInk;

  @override
  void paint(Canvas cv, Size s) {
    final all = [...ghost, ...trail, ghostNow];
    var minLa = all.first.latitude, maxLa = minLa;
    var minLo = all.first.longitude, maxLo = minLo;
    for (final q in all) {
      minLa = math.min(minLa, q.latitude);
      maxLa = math.max(maxLa, q.latitude);
      minLo = math.min(minLo, q.longitude);
      maxLo = math.max(maxLo, q.longitude);
    }
    final kx = math.cos((minLa + maxLa) / 2 * math.pi / 180);
    final w = math.max((maxLo - minLo) * kx, 1e-6);
    final h = math.max(maxLa - minLa, 1e-6);
    const pad = 14.0;
    final k = math.min((s.width - 2 * pad) / w, (s.height - 2 * pad) / h);
    final ox = (s.width - w * k) / 2, oy = (s.height - h * k) / 2;
    Offset at(LatLng q) => Offset(
      ox + (q.longitude - minLo) * kx * k,
      oy + (maxLa - q.latitude) * k,
    );

    Path line(List<LatLng> pts) {
      final p = Path();
      for (var i = 0; i < pts.length; i++) {
        final o = at(pts[i]);
        i == 0 ? p.moveTo(o.dx, o.dy) : p.lineTo(o.dx, o.dy);
      }
      return p;
    }

    Paint stroke(Color c, double w) => Paint()
      ..color = c
      ..style = PaintingStyle.stroke
      ..strokeWidth = w
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    cv.drawPath(line(ghost), stroke(pathInk, 3));
    if (trail.length > 1) cv.drawPath(line(trail), stroke(youInk, 3.5));

    final g = at(ghostNow);
    cv.drawCircle(g, 8, Paint()..color = haloInk);
    cv.drawCircle(g, 7, stroke(ghostInk, 2.5));
    if (trail.isNotEmpty) {
      final y = at(trail.last);
      cv.drawCircle(y, 8, Paint()..color = haloInk);
      cv.drawCircle(y, 6, Paint()..color = youInk);
    }
  }

  @override
  bool shouldRepaint(_GhostMapPainter o) => true;
}

// ══════════════ PICKER (setup) ══════════════

/// What the picker returns: [picked] null means "no ghost". A dismissed sheet
/// returns null from [pickGhost] itself, which leaves the choice alone.
typedef GhostPick = ({GhostCandidate? picked});

String ghostCandidateLabel(BuildContext c, GhostCandidate g) {
  final dist =
      unitsOf(c)?.distance(g.distanceM) ??
      '${displayFixed(g.distanceM / 1000, 2)} km';
  return '${displayDate(c, g.start)} · $dist · ${_clock(g.durationSec)}';
}

String _clock(int sec) {
  final h = sec ~/ 3600, m = (sec ~/ 60) % 60, s = sec % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

/// Bottom sheet listing earlier runs that can be raced. Refused ones are
/// listed greyed with the plain reason, so a missing run is explained rather
/// than silently absent.
Future<GhostPick?> pickGhost(
  BuildContext context, {
  required String typeKey,
  required GhostCandidatesLoader load,
  String? selectedId,
}) {
  return showModalBottomSheet<GhostPick>(
    context: context,
    isScrollControlled: true,
    sheetAnimationStyle: AnimationStyle(
      duration: motion(context, Motion.slow),
      reverseDuration: motion(context, Motion.base),
    ),
    builder: (_) => _GhostPicker(typeKey, load, selectedId),
  );
}

class _GhostPicker extends StatefulWidget {
  final String typeKey;
  final GhostCandidatesLoader load;
  final String? selectedId;
  const _GhostPicker(this.typeKey, this.load, this.selectedId);

  @override
  State<_GhostPicker> createState() => _GhostPickerState();
}

class _GhostPickerState extends _GhostRead<_GhostPicker, List<GhostCandidate>> {
  // The saved routes last listed: which routes exist, not a reading.
  @override
  List<GhostCandidate>? shape(List<GhostCandidate>? last) => last;

  _GhostPickerState() : super('ghost-candidates');

  @override
  String get identity => widget.typeKey;

  @override
  Future<List<GhostCandidate>> read() => widget.load(widget.typeKey);

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Container(
      color: p.bg,
      child: SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(c).height * .75,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(S.x4, S.x5, S.x4, S.x4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(LucideIcons.ghost, size: 22, color: p.on(C.purple)),
                    const SizedBox(width: S.x3),
                    Expanded(
                      child: Text(
                        l?.ghostPickerTitle ?? 'Pick a ghost',
                        style: F.t2.copyWith(color: p.ink),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: S.x3),
                Flexible(
                  child: region((c, candidates, failed) {
                    final list = candidates ?? const <GhostCandidate>[];
                    return ListView(
                      shrinkWrap: true,
                      children: [
                        if (failed)
                          _tile(
                            p,
                            title:
                                l?.ghostReadFailed ??
                                'Could not read your saved routes. Tap to retry.',
                            icon: LucideIcons.refreshCw,
                            onTap: retry,
                          )
                        else if (list.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(S.x4),
                            // Held, nothing has said there are no routes.
                            child: Text(
                              Shown.placeholder(c, model.key)
                                  ? ''
                                  : l?.ghostPickerEmpty ??
                                  'No earlier session of this activity has a '
                                      'recorded route yet. Finish one with '
                                      'location on, then come back.',
                              style: F.body.copyWith(color: p.ink2),
                            ),
                          ),
                        for (final g in list) _row(c, p, l, g),
                        if (widget.selectedId != null)
                          _tile(
                            p,
                            title: l?.ghostPickerNone ?? 'No ghost',
                            icon: LucideIcons.x,
                            onTap: () => Navigator.of(
                              c,
                            ).pop<GhostPick>((picked: null)),
                          ),
                      ],
                    );
                  }),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _row(BuildContext c, P p, AppLocalizations? l, GhostCandidate g) {
    final r = g.refusal;
    return _tile(
      p,
      title: ghostCandidateLabel(c, g),
      sub: r == null ? null : _refusalText(l, r),
      icon: g.id == widget.selectedId
          ? LucideIcons.circleCheck
          : LucideIcons.ghost,
      enabled: r == null,
      onTap: () => Navigator.of(c).pop<GhostPick>((picked: g)),
    );
  }

  Widget _tile(
    P p, {
    required String title,
    String? sub,
    required IconData icon,
    bool enabled = true,
    required VoidCallback onTap,
  }) => Pressable(
    semanticLabel: sub == null ? title : '$title, $sub',
    onTap: enabled ? onTap : null,
    child: Container(
      constraints: const BoxConstraints(minHeight: S.tap),
      padding: const EdgeInsets.symmetric(vertical: S.x3),
      child: Row(
        children: [
          Icon(icon, size: 18, color: enabled ? p.ink2 : p.ink3),
          const SizedBox(width: S.x3),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: F.body.copyWith(color: enabled ? p.ink : p.ink3),
                ),
                if (sub != null)
                  Text(sub, style: F.over.copyWith(color: p.ink3)),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

// ══════════════ SUMMARY ══════════════

/// Loads both routes and draws the comparison.
class GhostSummary extends StatefulWidget {
  final String ghostId;
  final String sessionId;
  final GhostRouteLoader? loadRoute;
  final List<(int, int)> pausedMs;

  /// Epoch ms of the Start press; the race clock starts here.
  final int? startMs;
  const GhostSummary({
    super.key,
    required this.ghostId,
    required this.sessionId,
    required this.loadRoute,
    this.pausedMs = const [],
    this.startMs,
  });

  @override
  State<GhostSummary> createState() => _GhostSummaryState();
}

class _GhostSummaryState extends _GhostRead<GhostSummary, GhostComparison?> {
  _GhostSummaryState() : super('ghost-comparison');

  // Survives the card being unmounted by a tab switch: the comparison is not
  // re-read and the win haptic is not replayed.
  static final Map<String, Future<GhostComparison?>> _cache = {};

  /// Split length: a mile for miles users, as the live splits are.
  double _unitM = 1000;

  @override
  void didChangeDependencies() {
    _unitM = unitsOf(context)?.distanceUnitMeters ?? 1000;
    super.didChangeDependencies();
  }

  @override
  String get identity => '${widget.sessionId}|${widget.ghostId}|$_unitM';

  @override
  Future<GhostComparison?> read() => _cache.putIfAbsent(identity, () async {
    final request = widget;
    final splitM = _unitM;
    final load = request.loadRoute;
    if (load == null) return null;
    final you = await load(request.sessionId);
    final ghost = await load(request.ghostId);
    if (you == null || ghost == null) return null;
    return compareRuns(you, ghost,
        splitM: splitM,
        pausedMs: request.pausedMs, startMs: request.startMs);
  });

  @override
  Widget build(BuildContext c) => region((c, comparison, failed) => failed
      ? _GhostReadFailed(onRetry: () {
          _cache.remove(identity);
          retry();
        })
      : GhostSummaryCard(comparison,
          // Not [identity]: a units change is the same race.
          hapticKey: '${widget.sessionId}|${widget.ghostId}',
          held: comparison == null && Shown.placeholder(c, model.key)));
}

/// The result card. [comparison] null draws the refusal: never a time that
/// was not computed.
class GhostSummaryCard extends StatefulWidget {
  final GhostComparison? comparison;

  /// Set: the win haptic plays once per key for the life of the process.
  final String? hapticKey;
  /// The read is still out: draw the card with no verdict on it.
  final bool held;
  const GhostSummaryCard(this.comparison,
      {super.key, this.hapticKey, this.held = false});

  @override
  State<GhostSummaryCard> createState() => _GhostSummaryCardState();
}

final Set<String> _hapticDone = {};

/// A route read that threw: said as such, with a retry, never as "not the
/// same route".
class _GhostReadFailed extends StatelessWidget {
  final VoidCallback onRetry;
  const _GhostReadFailed({required this.onRetry});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Pressable(
      onTap: onRetry,
      child: Surface(
        child: Row(
          children: [
            Icon(LucideIcons.refreshCw, size: 18, color: p.ink2),
            const SizedBox(width: S.x3),
            Expanded(
              child: Text(
                l?.ghostReadFailed ??
                    'Could not read your saved routes. Tap to retry.',
                style: F.body.copyWith(color: p.ink2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GhostSummaryCardState extends State<GhostSummaryCard> {
  @override
  void initState() {
    super.initState();
    _winHaptic();
  }

  // A held read draws this card with no comparison and keeps the same State
  // when the comparison arrives, so the win is checked then too.
  @override
  void didUpdateWidget(GhostSummaryCard old) {
    super.didUpdateWidget(old);
    if (old.comparison == null && widget.comparison != null) _winHaptic();
  }

  // The win moment: one firm tap, once, when the card first shows a win.
  void _winHaptic() {
    if (widget.comparison?.won == true && widget.comparison!.finalGapSec >= 1) {
      final k = widget.hapticKey;
      if (k != null && !_hapticDone.add(k)) return;
      HapticFeedback.heavyImpact();
    }
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final cmp = widget.comparison;
    if (cmp == null) {
      return Surface(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(LucideIcons.ghost, size: 20, color: p.ink3),
            const SizedBox(width: S.x3),
            Expanded(
              child: Text(
                // Held, the card stands in with no verdict on it.
                widget.held
                    ? ''
                    : l?.ghostNoCompare ??
                        'Not compared: this was not the same route as the '
                            'ghost, or too little of it was covered.',
                style: F.body.copyWith(color: p.ink2),
              ),
            ),
          ],
        ),
      );
    }
    final gap = cmp.finalGapSec;
    final level = gap.abs() < 1;
    final accent = level ? C.blue : (gap > 0 ? C.green : C.orange);
    final head = level
        ? (l?.ghostTied ?? 'Dead level with your ghost')
        : gap > 0
        ? (l?.ghostWon(ghostTimeText(gap)) ??
              'You beat your ghost by ${ghostTimeText(gap)}')
        : (l?.ghostLost(ghostTimeText(gap)) ??
              'Your ghost won by ${ghostTimeText(gap)}');
    final maxAbs = cmp.splits.fold<double>(
      1,
      (m, s) => math.max(m, s.deltaSec.abs()),
    );

    final u = unitsOf(c);
    final mi = u?.isImperial ?? false;
    String km(GhostSplit s) => ghostSplitKm(s, u?.distanceUnitMeters ?? 1000);
    final best = cmp.biggestGain, worst = cmp.biggestLoss;
    return Surface(
      color: p.wash(accent),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              TweenAnimationBuilder<double>(
                tween: Tween(begin: Motion.enabled(c) ? .5 : 1, end: 1),
                duration: motion(c, Motion.slow),
                curve: Curves.easeOutBack,
                builder: (_, s, child) =>
                    Transform.scale(scale: s, child: child),
                child: Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: p.fill(accent),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    level
                        ? LucideIcons.equal
                        : gap > 0
                        ? LucideIcons.trophy
                        : LucideIcons.ghost,
                    size: 24,
                    color: p.inkOnFill,
                  ),
                ),
              ),
              const SizedBox(width: S.x3),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    head,
                    key: const Key('ghost-result'),
                    style: F.t2.copyWith(color: p.on(accent)),
                  ),
                ),
              ),
            ],
          ),
          if (cmp.splits.isNotEmpty) ...[
            const SizedBox(height: S.x4),
            for (final s in cmp.splits) _splitRow(c, p, l, s, maxAbs),
          ],
          if (best != null || worst != null) ...[
            const SizedBox(height: S.x3),
            if (best != null)
              Text(
                (mi
                        ? l?.ghostBestStretchMi(
                            km(best), ghostTimeText(best.deltaSec))
                        : l?.ghostBestStretch(
                            km(best), ghostTimeText(best.deltaSec))) ??
                    'Most time gained: ${mi ? 'mi' : 'km'} ${km(best)}, '
                        '${ghostTimeText(best.deltaSec)} up',
                style: F.cap.copyWith(color: p.ink2),
              ),
            if (worst != null)
              Text(
                (mi
                        ? l?.ghostWorstStretchMi(
                            km(worst), ghostTimeText(worst.deltaSec))
                        : l?.ghostWorstStretch(
                            km(worst), ghostTimeText(worst.deltaSec))) ??
                    'Most time lost: ${mi ? 'mi' : 'km'} ${km(worst)}, '
                        '${ghostTimeText(worst.deltaSec)} down',
                style: F.cap.copyWith(color: p.ink2),
              ),
          ],
          const SizedBox(height: S.x3),
          Text(
            l?.ghostEstimateNote ??
                'Gaps are GPS estimates.',
            style: F.over.copyWith(color: p.ink3),
          ),
        ],
      ),
    );
  }

  /// One split: label, a bar centred on zero (right = gained, left = lost),
  /// and the signed seconds.
  Widget _splitRow(
    BuildContext c,
    P p,
    AppLocalizations? l,
    GhostSplit s,
    double maxAbs,
  ) {
    final up = s.deltaSec >= 0;
    final accent = up ? C.green : C.orange;
    final f = (s.deltaSec.abs() / maxAbs).clamp(0.0, 1.0);
    final u = unitsOf(c);
    final mi = u?.isImperial ?? false;
    final n = ghostSplitKm(s, u?.distanceUnitMeters ?? 1000);
    final label = (mi ? l?.ghostSplitLabelMi(n) : l?.ghostSplitLabel(n)) ??
        '${mi ? 'mi' : 'km'} $n';
    final txt = '${up ? '+' : '-'}${ghostTimeText(s.deltaSec)}';
    return Semantics(
      label: '$label, $txt',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: S.x1),
          child: Row(
            children: [
              SizedBox(
                width: MediaQuery.textScalerOf(c).clamp(maxScaleFactor: 1.5).scale(56),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(label, style: F.cap.copyWith(color: p.ink2)),
                ),
              ),
              Expanded(
                child: SizedBox(
                  height: 14,
                  child: LayoutBuilder(
                    builder: (_, bc) {
                      final half = bc.maxWidth / 2;
                      final w = math.max(half * f, 2.0);
                      return Stack(
                        children: [
                          Positioned(
                            left: half - .5,
                            top: 0,
                            bottom: 0,
                            child: Container(width: 1, color: p.line),
                          ),
                          Positioned(
                            left: up ? half : half - w,
                            top: 2,
                            bottom: 2,
                            child: Container(
                              width: w,
                              decoration: BoxDecoration(
                                color: p.fill(accent),
                                borderRadius: R.rSm,
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
              SizedBox(
                width: MediaQuery.textScalerOf(c).clamp(maxScaleFactor: 1.5).scale(64),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: AlignmentDirectional.centerEnd,
                  child: Text(
                    txt,
                    textAlign: TextAlign.end,
                    style: F.cap.copyWith(color: p.on(accent)),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

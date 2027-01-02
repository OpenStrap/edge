// The live screens.
//
// Same interaction grammar — one shell, one clock, one pause/stop control —
// with a completely different middle. That difference is the point of the
// file: what the user is asked for depends on what nothing can measure.
//
//   MEASURED    route, journey, power        nothing to type; sensors do it
//   ENTERED     strength                     load, reps, RPE, rest
//               laps                         + LAP, pool length, stroke
//               flow                         pose, hold, breath
//               match                        score
//               interval                     rounds run themselves
//
// Nothing in here invents a measurement. [LiveFeed] is the seam to the band —
// every field nullable, and an absent one renders as a StatusCard rather than
// a zero. Calories are the one derived number, and they are derived from the
// activity's published MET and the user's weight (never from nothing), which
// is why they carry estimated confidence everywhere they appear.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:clock/clock.dart' as wall;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

// The permission enum only — a pure value type, no geolocator call from this
// file. The rule this file keeps is no AppState and no LocalDb: the live
// screens describe a session, the caller owns it. Prefs is a synchronous
// key/value façade, not the app.
import '../../gps/gps_source.dart' show GpsPermissionStatus;
import '../../gps/live_splits.dart';
import '../../gps/route_models.dart' show RoutePoint, RouteVertex;
import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart';
import '../../l10n/decimal_text.dart';
import '../../state/vitals_only.dart';
import '../../state/prefs.dart';
import '../../state/warmup_watch.dart' show kWarmupNoteFold;
import '../../state/units_controller.dart';
import '../screens/home_screen.dart' show unitsOf;
import '../charts.dart';
import '../grammar.dart';
import '../guides/guide_runner.dart' show GuideRunner;
import '../paint_activity.dart';
import '../skeleton/shown.dart';
import '../theme.dart';
import 'catalogue.dart';
import 'exercise_figure.dart';
import 'exercise_picker.dart';
import 'ghost.dart';
import 'live_map.dart';
import 'rest_time.dart';
import 'tiles.dart' show liveMapOn;
import 'summary.dart';
import '../../voice/voice_cues.dart';

/// What the band and the phone know right now. Read once per tick.
///
/// There is no `watts`: nothing in this stack measures power (see [Arch]).
class LiveFeed {
  final int? hr;

  /// Spike-suppressed session peak, from the same accumulator the finished
  /// session banks — not `max(hr seen by this screen)`.
  final int? maxHr;
  final int? zone; // 1..5
  final int? calories;
  final double? strain;
  final double? distanceKm;
  final int? steps;
  final List<double> zoneMinutes; // five, Z1..Z5

  /// The stamp on the set [zoneMinutes] is binned with, and the ceiling it is
  /// 100 % of — `LiveWorkoutState.zoneSet`, pinned at session start. Carried so
  /// the summary this screen hands over on stop describes the same anchors the
  /// live bar was drawn against.
  final String? zoneSource;
  final num? zoneMaxHr;

  /// The five lower edges, in bpm, of that same set.
  final List<num>? zoneLowerBpm;

  /// Per-minute mean heart rate for the session so far, DENSE — one slot per
  /// session minute, `null` where the band recorded nothing.
  ///
  /// It has to carry the holes: `ActivityResult.hr` is `List<double?>` and the
  /// painter breaks its line at a null, so a compacted list here drew a band
  /// dropout as continuous and shifted every later reading earlier.
  ///
  /// The average of this IS the session average — a single instantaneous
  /// sample is not.
  final List<double?> hrCurve;
  final List<Offset> route;

  /// Every accepted fix so far, real coordinates and timestamps, for the live
  /// splits. Empty without a recorder.
  final List<RoutePoint> points;

  /// The same path with each vertex's HR zone, for the live map.
  final List<RouteVertex> vertices;

  /// Per fix in [points]: true when the recorder started a new segment there
  /// (a gap), so the drawn route does not join it to the fix before.
  final List<bool> routeGaps;

  /// The latest GPS fix, or null before the first one. Real coordinates: the
  /// ghost race compares them with an old route, which [route] (normalised for
  /// drawing) can not do.
  final LatLng? position;

  /// Whether a route recorder is actually running and taking fixes. The
  /// catalogue's `gps` flag says an activity DESERVES a route; only this says
  /// one is being recorded.
  final bool gpsActive;

  /// Why no route is being recorded, when the reason is a location permission
  /// the user can still fix. Null when nothing is wrong. Without this a denied
  /// permission simply produced no map and no sentence.
  final GpsPermissionStatus? routeIssue;

  /// What to do about [routeIssue] — re-ask, or open Settings. It rides on the
  /// feed because the feed is the one thing every live screen already has, and
  /// the caller owns which of the two it is.
  final VoidCallback? onFixRoute;

  /// Whether the band is connected right now. An absent heart rate means one
  /// thing when the band is streaming and something else entirely when it
  /// dropped ten minutes ago.
  final bool bandConnected;

  /// Set once when the session jumped from rest to zone 4 inside its first
  /// minutes. The live screen shows a collapsible note while it is true.
  final bool warmupNudge;

  const LiveFeed({
    this.hr,
    this.maxHr,
    this.zone,
    this.calories,
    this.strain,
    this.distanceKm,
    this.steps,
    this.zoneMinutes = const [],
    this.zoneSource,
    this.zoneMaxHr,
    this.zoneLowerBpm,
    this.hrCurve = const [],
    this.route = const [],
    this.points = const [],
    this.vertices = const [],
    this.routeGaps = const [],
    this.position,
    this.gpsActive = false,
    this.routeIssue,
    this.onFixRoute,
    this.bandConnected = false,
    this.warmupNudge = false,
  });

  static const none = LiveFeed();

  /// Mean of the per-minute curve — the session's real average heart rate,
  /// null until a full minute has been folded in.
  /// Over the minutes that HAVE a reading. A dropout must not be averaged in
  /// as a zero, and it must not divide by minutes that measured nothing.
  int? get avgHr {
    final v = [for (final x in hrCurve) ?x];
    if (v.isEmpty) return null;
    return (v.reduce((a, b) => a + b) / v.length).round();
  }
}

typedef LiveFeedSource = LiveFeed Function();

/// Ends the session the app started: stops the live engine, persists what the
/// user typed against the session id, and returns the result ENRICHED with
/// whatever the stores now hold (the GPS route, above all).
///
/// It returns a result rather than taking one so this file stays free of
/// `AppState` and `LocalDb` — the live screens describe a session, the caller
/// owns it. A screen built without one still runs; it just does not persist,
/// which is exactly what the widget tests want.
typedef SessionFinish = Future<ActivityResult> Function(ActivityResult draft);

/// Starts a session in the app before the live screen opens. Returns false if
/// the app refused (one is already running).
typedef SessionStart = Future<bool> Function(Activity a);

/// Previous and best set for one exercise — the two references a lifter
/// actually uses. Absent for a lift they have never logged.
class SetHistory {
  final LoggedSet? previous, best;
  const SetHistory({this.previous, this.best});
}

/// Everything the activity screens need FROM the app, in one object.
///
/// Picker → setup → live is three constructors deep, and every one of these
/// used to be an optional parameter that no caller passed — which is how the
/// setup screen ended up saying "No band connected" while the band was
/// streaming. One object, threaded once, and a default that is honest about
/// having no app behind it (tests, previews).
class ActivityHost {
  /// The band and phone, read once per tick.
  final LiveFeedSource? feed;

  /// Opens a real session in the app. False means it refused — one is
  /// already running — and the live screen must not open.
  final SessionStart? onStart;

  /// Closes it, persists what was typed, and enriches the result.
  final SessionFinish? onFinish;

  /// Banks the sets logged SO FAR, on every change. A typed set is the one
  /// thing in a session that no sensor can reproduce, so it is written the
  /// moment it exists rather than at finish — the whole log used to live in
  /// widget state until the user pressed stop.
  final void Function(List<LoggedSet> sets)? onSets;

  /// The exercises of the running session, whenever one joins: the app has
  /// their figures ready by the time they are done.
  final void Function(List<String> keys)? onPlan;

  /// Previous and best set per exercise key, from the user's own log.
  final Map<String, SetHistory> history;

  /// Starts (or, with nulls, stops) the band's rep count for one exercise.
  /// See `AppState.countReps`. Absent means nothing counts.
  final void Function(String? exerciseKey, void Function(int reps)? onReps)?
      countReps;

  /// Whether the band is connected right now.
  final bool bandConnected;

  /// Whether a band is paired at all: with one, "not connected" is the
  /// answer; without one, there is no live heart rate to wait for.
  final bool bandPaired;

  /// Changes when the band connects or drops, and the reading to take then.
  /// [bandConnected] is only as old as this host.
  final Listenable? connection;
  final bool Function()? connectedNow;

  /// The running session's stored type, draft or no draft; null when none.
  final String? Function()? runningType;

  /// When the running session started, for reopening one that has no draft.
  final DateTime? Function()? runningStart;

  /// Awaited before the running session is reopened: puts what it already
  /// stored on its draft when that lacks it.
  final Future<void> Function(LiveDraft? draft)? prepareResume;

  /// One buzz on the band, best effort (silent with no band connected).
  final Future<void> Function()? buzz;

  /// Earlier sessions of an activity type that have a stored route, for the
  /// ghost picker. Absent means the feature is not offered.
  final GhostCandidatesLoader? ghostCandidates;

  /// A session's stored route points (the ghost's, or your own after the race).
  final GhostRouteLoader? ghostRoute;

  const ActivityHost({
    this.feed,
    this.onStart,
    this.onFinish,
    this.onSets,
    this.onPlan,
    this.history = const {},
    this.countReps,
    this.bandConnected = false,
    this.bandPaired = true,
    this.connection,
    this.connectedNow,
    this.runningType,
    this.runningStart,
    this.prepareResume,
    this.buzz,
    this.ghostCandidates,
    this.ghostRoute,
  });

  /// No app behind the screens: they still render, nothing is persisted.
  static const none = ActivityHost();
}

// ══════════════ THE SESSION, ABOVE THE ROUTE ══════════════

/// The clock of [mine] while it is still the live draft (paused or not); null
/// once it is replaced or cleared.
@visibleForTesting
int? Function() ownDraftClock(LiveDraft mine) => () {
      final d = LiveDraft.current;
      return identical(d, mine) ? d!.elapsedSec : null;
    };

/// The running session's own state, held above the screen that draws it.
///
/// The live screen used to own every byte of a session. The header's
/// "Minimise" called `Navigator.maybePop` and an iOS back-swipe did the same,
/// so the sets, laps and score the user had typed died with the route while
/// `AppState.activeWorkout` stayed open — after which the app refused every
/// further workout and offered no way back into the one it was holding.
///
/// The entries live here instead, mirrored into Prefs on every change: a
/// minimised session outlives its route, and a killed process loses the
/// screen rather than the typing. [begin] is called by whoever starts the
/// session (setup), [clear] by whoever ends it. A screen built without a
/// draft — a test, a preview — simply has nothing to restore and nothing to
/// save, which is exactly the old behaviour.
class LiveDraft {
  static const _key = 'live.session_draft';

  /// The catalogue key of the activity being done, so the bar that reopens a
  /// minimised session knows which screen to build.
  final String activityKey;
  /// Null: an unversioned draft saved as false, which only meant "toggle off
  /// at setup" back when a private-by-default activity stayed private anyway.
  final bool? private;
  final double? weightKg;
  final DateTime startedAt;

  /// Interval config chosen on the setup screen — null when the session runs
  /// no intervals (neither an interval sport nor an opted-in activity).
  final int? workSec;
  final int? restSec;
  final int? rounds;

  /// Seconds banked in earlier pauses, and when the current pause began. The
  /// clock is wall time minus these, so it stays true across a long
  /// background spell or a relaunch instead of counting screen-on seconds.
  int pausedSec;
  DateTime? pausedAt;

  /// The archetype's own entries — sets, laps, score. Opaque here: whichever
  /// screen wrote a key is the one that reads it back.
  final Map<String, Object?> data;

  LiveDraft._(this.activityKey,
      {required this.startedAt,
      this.private,
      this.weightKg,
      this.workSec,
      this.restSec,
      this.rounds,
      this.pausedSec = 0,
      this.pausedAt,
      Map<String, Object?>? data})
      : data = data ?? <String, Object?>{};

  static LiveDraft? _current;
  static bool _loaded = false;

  /// True while a stop is dropping the session as too short. A set logged in
  /// that moment would be deleted with it, so the log refuses new ones.
  static bool dropping = false;

  /// The session in progress, or null. Read from Prefs once per process, so a
  /// relaunch after a kill still finds a workout that was never finished.
  static LiveDraft? get current {
    if (!_loaded) {
      _loaded = true;
      _current = _decode(Prefs.getString(_key, ''));
    }
    return _current;
  }

  /// Open a draft for a session the app has just accepted.
  static LiveDraft begin(Activity a,
      {bool private = false,
      double? weightKg,
      int? workSec,
      int? restSec,
      int? rounds,
      DateTime? startedAt}) {
    _loaded = true;
    _current = LiveDraft._(a.typeKey,
        startedAt: startedAt ?? DateTime.now(),
        private: private,
        weightKg: weightKg,
        workSec: workSec,
        restSec: restSec,
        rounds: rounds);
    _save();
    return _current!;
  }

  /// The draft, opened on [startedAt] when the running session has none (a
  /// band gesture, a restore): without it the screen counts from zero and its
  /// Pause does not reach the session. Null when nothing is running.
  static LiveDraft? currentOrOpen(Activity a, DateTime? startedAt) =>
      current ??
      (startedAt == null
          ? null
          : begin(a, private: a.private, startedAt: startedAt));

  /// Drop the in-memory copy WITHOUT touching what was written. The next read
  /// comes off Prefs again — which is what a relaunch after a kill does, and
  /// the only way to test that the entries actually survive one.
  @visibleForTesting
  static void debugForget() {
    _loaded = false;
    _current = null;
  }

  /// True while [readAs] shows a draft that is no longer the live one: saving
  /// then would write an ended session back over the stored draft.
  static bool _readOnly = false;

  /// Run [f] with an already cleared draft readable again, in memory only:
  /// a session ended elsewhere still builds its summary from what it held.
  static T readAs<T>(LiveDraft ended, T Function() f) {
    final before = current;
    final wasReadOnly = _readOnly;
    _current = ended;
    _readOnly = !identical(before, ended);
    try {
      return f();
    } finally {
      _current = before;
      _readOnly = wasReadOnly;
    }
  }

  /// The session is over (or was never really there).
  static void clear() {
    _loaded = true;
    _current = null;
    Prefs.setString(_key, '');
  }

  /// Wall-clock seconds this session has been running, pauses removed.
  int get elapsedSec {
    final now = DateTime.now();
    final inPause = pausedAt == null ? 0 : now.difference(pausedAt!).inSeconds;
    final v = now.difference(startedAt).inSeconds - pausedSec - inPause;
    return v < 0 ? 0 : v;
  }

  /// True while the open pause is one the speed policy started. Lives in
  /// [data] so a relaunch mid-pause still knows whose pause it is.
  bool get pausedByAuto => pausedAt != null && data['pause_auto'] == true;

  void setPaused(bool on, {bool auto = false}) {
    if (on) {
      if (pausedAt == null && auto) {
        data['pause_auto'] = true;
      } else if (!auto) {
        // A tap on a stale Pause button after an auto-pause: the pause is the
        // user's now, the policy must not resume it.
        data.remove('pause_auto');
      }
      pausedAt ??= DateTime.now();
      // Time spent paused was not held, however short the pause.
      data.remove('hold_from');
    } else if (pausedAt != null) {
      data.remove('pause_auto');
      final now = DateTime.now();
      pausedSec += now.difference(pausedAt!).inSeconds;
      // Closed spans, kept so the ghost summary can take them out of the
      // route's raw timestamps (the route tracker runs through a pause).
      data['pauses'] = [
        ...(data['pauses'] as List? ?? const []),
        [pausedAt!.millisecondsSinceEpoch, now.millisecondsSinceEpoch],
      ];
      pausedAt = null;
    }
    _save();
  }

  /// Every pause so far as (start, end) epoch ms, the open one ending now.
  List<(int, int)> get pauseSpansMs => [
        for (final v in (data['pauses'] as List? ?? const []))
          if (v is List && v.length == 2)
            ((v[0] as num).toInt(), (v[1] as num).toInt()),
        if (pausedAt != null)
          (pausedAt!.millisecondsSinceEpoch,
              DateTime.now().millisecondsSinceEpoch),
      ];

  /// Record one of the archetype's entries. Written straight through — the
  /// point of the draft is that nothing waits for a "save".
  void put(String key, Object? value) {
    data[key] = value;
    _save();
  }

  /// Completes once the newest write of the draft has reached storage.
  static Future<void> stored = Future<void>.value();

  static void _save() {
    if (_readOnly) return;
    final d = _current;
    if (d == null) return Prefs.setString(_key, '');
    stored = Prefs.setStringAcked(
        _key,
        jsonEncode({
          'a': d.activityKey,
          'v': 2,
          'private': d.private,
          'weight': d.weightKg,
          'work_sec': d.workSec,
          'rest_sec': d.restSec,
          'rounds': d.rounds,
          'start': d.startedAt.millisecondsSinceEpoch,
          'paused_sec': d.pausedSec,
          'paused_at': d.pausedAt?.millisecondsSinceEpoch,
          'data': d.data,
        }));
  }

  static LiveDraft? _decode(String raw) {
    if (raw.isEmpty) return null;
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return null;
      final key = m['a'];
      final start = m['start'];
      if (key is! String || start is! num) return null;
      return LiveDraft._(
        key,
        startedAt: DateTime.fromMillisecondsSinceEpoch(start.toInt()),
        private: m['v'] == 2
            ? m['private'] == true
            : (m['private'] == true ? true : null),
        weightKg: (m['weight'] as num?)?.toDouble(),
        workSec: (m['work_sec'] as num?)?.toInt(),
        restSec: (m['rest_sec'] as num?)?.toInt(),
        rounds: (m['rounds'] as num?)?.toInt(),
        pausedSec: (m['paused_sec'] as num?)?.toInt() ?? 0,
        pausedAt: (m['paused_at'] as num?) == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(
                (m['paused_at'] as num).toInt()),
        data: (m['data'] as Map?)?.cast<String, Object?>(),
      );
    } catch (_) {
      // A draft we cannot read is a draft we do not have.
      return null;
    }
  }
}

/// The live screen for [a]. One switch, nine archetypes, six screens — route,
/// journey, power and basic all measure rather than ask, so they share one.
Widget liveFor(
  Activity a, {
  /// Null means the catalogue default. An explicit false wins over a
  /// private-by-default activity: the setup toggle flips either way.
  bool? private,
  double? weightKg,
  ActivityHost host = ActivityHost.none,

  /// Explicit interval config, from the setup screen that just chose it.
  /// Null falls back to [LiveDraft.current] (a resume/minimise, where the
  /// screen that reopens the session never chose anything itself) and then
  /// to the old 45/30/8 defaults.
  int? intervalWorkSec,
  int? intervalRestSec,
  int? intervalRounds,

  /// The setup screen's buzz switch for this session. Null (a resume) reads the
  /// saved preference instead.
  bool? intervalBuzz,

  /// The session to race, chosen on the setup screen. Null falls back to the
  /// draft (a resume), then to no ghost.
  String? ghostId,
}) {
  final p = private ?? a.private;
  final feed = host.feed;
  final history = host.history;
  final onFinish = host.onFinish;
  // The interval plan for a measured/route session that opted into intervals.
  // Explicit args win (setup just chose them); null falls back to the draft (a
  // resume/minimise reopens with no args). All three present ⇒ run the overlay.
  final iWork = intervalWorkSec ?? LiveDraft.current?.workSec;
  final iRest = intervalRestSec ?? LiveDraft.current?.restSec;
  final iRounds = intervalRounds ?? LiveDraft.current?.rounds;
  return switch (archOf(a)) {
    Arch.strength => LiveStrength(a,
        feed: feed,
        weightKg: weightKg,
        history: history,
        private: p,
        onFinish: onFinish,
        onSets: host.onSets,
        onPlan: host.onPlan,
        countReps: host.countReps),
    Arch.laps => LiveSwim(a,
        feed: feed, weightKg: weightKg, private: p, onFinish: onFinish),
    // MT-08: heat and cold have no poses, so no pose screen either.
    Arch.flow when thermalActivities.contains(a.name) => LiveMeasured(a,
        feed: feed,
        weightKg: weightKg,
        private: p,
        onFinish: onFinish,
        buzz: host.buzz,
        intervalWorkSec: iWork,
        intervalRestSec: iRest,
        intervalRounds: iRounds,
        intervalBuzz: intervalBuzz),
    Arch.flow => LiveFlow(a,
        feed: feed, weightKg: weightKg, private: p, onFinish: onFinish),
    Arch.match => LiveMatch(a,
        feed: feed, weightKg: weightKg, private: p, onFinish: onFinish),
    Arch.interval => LiveInterval(a,
        feed: feed,
        weightKg: weightKg,
        private: p,
        onFinish: onFinish,
        buzz: host.buzz,
        workSec: intervalWorkSec ?? LiveDraft.current?.workSec ?? 45,
        restSec: intervalRestSec ?? LiveDraft.current?.restSec ?? 30,
        rounds: intervalRounds ?? LiveDraft.current?.rounds ?? 8,
        buzzOn: intervalBuzz),
    _ => LiveMeasured(a,
        feed: feed,
        weightKg: weightKg,
        private: p,
        onFinish: onFinish,
        buzz: host.buzz,
        ghostRoute: host.ghostRoute,
        ghostId: ghostId ?? LiveDraft.current?.data['ghost_id'] as String?,
        intervalWorkSec: iWork,
        intervalRestSec: iRest,
        intervalRounds: iRounds,
        intervalBuzz: intervalBuzz),
  };
}

// ══════════════ THE SHELL ══════════════

/// A spoken cue only belongs to a session that is live: a draft exists, it is
/// not paused, and finish() has not started. Cues already queued when the
/// session ends must not fire over the summary.
@visibleForTesting
bool liveCueAllowed() {
  final d = LiveDraft.current;
  if (d == null || d.pausedAt != null) return false;
  // The cue producers (strength rest timer, interval flip) are the shell's
  // PARENTS (they build it), so an ancestor lookup can never see it. One live
  // session at a time, like LiveDraft.current: a static flag.
  return LiveShellState._finishers == 0;
}

class LiveShell extends StatefulWidget {
  final Activity a;
  final String subtitle;
  final bool private;
  final double? weightKg;

  /// The archetype's middle. Rebuilt every tick with elapsed seconds.
  final Widget Function(BuildContext c, int elapsed)? body;

  /// The whole screen in place of the header, [body] and transport, for an
  /// archetype with a layout of its own. Built once per rebuild of this shell;
  /// what follows the clock in it asks for the tick through [LiveTick].
  final Widget Function(BuildContext c, LiveShellState shell)? frame;

  /// What this session became, built when the user stops it.
  final ActivityResult Function(int elapsed) result;

  /// Hands the finished session to the app to be persisted, and takes back
  /// whatever the stores can add to it. Absent in tests and previews.
  final SessionFinish? onFinish;

  /// A card for the top of the summary, built from the saved result (the
  /// ghost race's comparison). Null for every session without one.
  final Widget? Function(ActivityResult saved, List<(int, int)> pausedMs)?
      summaryExtra;

  const LiveShell(
    this.a, {
    super.key,
    this.body,
    this.frame,
    required this.result,
    this.subtitle = '',
    this.private = false,
    this.weightKg,
    this.onFinish,
    this.summaryExtra,
  }) : assert((body == null) != (frame == null));

  @override
  State<LiveShell> createState() => LiveShellState();
}

class LiveShellState extends State<LiveShell> {
  /// Seeded from the draft, so reopening a minimised session — or relaunching
  /// after a kill — carries on from where the session actually is rather than
  /// from zero.
  ///
  /// A listenable rather than a field behind `setState`: the tick used to
  /// rebuild and re-lay-out this whole screen once a second for the length of
  /// a workout — header, transport controls and all — when the only thing that
  /// moves is the middle.
  late final ValueNotifier<int> clock =
      ValueNotifier<int>(LiveDraft.current?.elapsedSec ?? 0);
  int get elapsed => clock.value;
  late bool paused = LiveDraft.current?.pausedAt != null;
  Timer? _t;

  /// The draft this screen opened on; null without one (tests, previews).
  LiveDraft? _mine;
  bool _endedElsewhere = false;

  @override
  void initState() {
    super.initState();
    _mine = LiveDraft.current;
    // The session clock is real time, not motion: it runs whether or not the
    // platform wants animation, and it stops in dispose so nothing outlives
    // the screen. With a draft it is READ from wall time rather than counted
    // in ticks — a screen that was backgrounded for ten minutes must not come
    // back ten minutes behind the session it is drawing.
    _t = Timer.periodic(Motion.tick, (_) {
      if (!mounted) return;
      final d = LiveDraft.current;
      // Ended somewhere else (lock screen, band double-tap): finish here too,
      // so what was typed is saved and the screen does not count on.
      if (_mine != null && !identical(d, _mine)) {
        if (!_endedElsewhere) {
          _endedElsewhere = true;
          clock.value = _mine!.elapsedSec;
        }
        // A set being edited on top is kept or dropped by the user first:
        // finishing would take its dialog down with it.
        if (ModalRoute.of(context)?.isCurrent == false) return;
        finish();
        return;
      }
      if (d != null) {
        clock.value = d.elapsedSec;
        // The draft owns the pause: an auto-pause from the workout tick has to
        // reach the button and the chip.
        if ((d.pausedAt != null) != paused) {
          setState(() => paused = d.pausedAt != null);
          // An auto-pause too: a cue already queued must not speak into it.
          if (paused) VoiceCues.cancelPending();
        }
      } else if (!paused) {
        clock.value++;
      }
    });
  }

  @override
  void dispose() {
    // The route can go while the save is still running; the cue gate stays shut
    // for that case and is opened by finish() when the save settles.
    if (_finishing && !_saving) _release();
    _t?.cancel();
    clock.dispose();
    super.dispose();
  }

  // One count per session that is finishing. A counter, not a flag: a save that
  // settles must release only its own hold, never another session's.
  static int _finishers = 0;
  @visibleForTesting
  static bool get anyFinishingForTest => _finishers > 0;
  bool _counted = false;
  void _hold() {
    if (_counted) return;
    _counted = true;
    _finishers++;
  }

  void _release() {
    if (!_counted) return;
    _counted = false;
    _finishers--;
  }

  bool _saving = false;
  bool _finishing = false;

  Future<void> finish() async {
    // Stopping twice would stop the app's session twice and save the strength
    // log twice; the second tap must do nothing at all.
    if (_finishing) return;
    _finishing = true;
    // The guide's last step is done here, not on a tap that can be cancelled.
    // On the next frame: the guide notes the tap just after this has run.
    final guide = context.read<GuideRunner?>()?.activeRun;
    WidgetsBinding.instance
        .addPostFrameCallback((_) => guide?.lastActionSucceeded());
    _hold();
    _t?.cancel();
    // A rest cue still queued must not speak over the save; 'done' follows it.
    VoiceCues.cancelPending();
    final ended = _mine;
    final draft = ended == null
        ? widget.result(elapsed)
        : LiveDraft.readAs(ended, () => widget.result(elapsed));
    // Read now: the draft is cleared before the summary is built.
    final mine = _mine ?? LiveDraft.current;
    final pausedMs = mine?.pauseSpansMs ?? const <(int, int)>[];
    // The app writes the session, flushes the GPS tail and hands back what it
    // could add. A failure here must still land the user on their summary —
    // losing the screen is worse than losing the enrichment.
    var result = draft;
    // A throw here is `stopWorkout` or the strength write failing, which means
    // the session is NOT in the database. The summary still opens, because
    // losing the screen is worse — but it is told, so it can say so and offer
    // the retry instead of drawing a plausible summary of nothing.
    final hostFinish = widget.onFinish;
    // The host reads the draft as it is called: hand it this screen's own,
    // never a newer session's.
    final SessionFinish? onFinish = hostFinish == null || ended == null
        ? hostFinish
        : (d) => LiveDraft.readAs(ended, () => hostFinish(d));
    Future<ActivityResult> Function()? retrySave;
    try {
      _saving = true;
      result = await onFinish?.call(draft) ?? draft;
    } catch (_) {
      result = draft;
      // Freeze its clock: left running, a later resume would read hours.
      mine?.setPaused(true);
      // The draft stays: it is the only durable copy of a session that is not
      // in the database. A retry that lands clears it.
      retrySave = onFinish == null
          ? null
          : () async {
              final saved = await onFinish(draft);
              // Only the draft this session owned; a newer session's stays.
              if (identical(LiveDraft.current, mine)) LiveDraft.clear();
              // The finish cue skipped above; this is when the save lands.
              unawaited(VoiceCues.say('done'));
              return saved;
            };
    } finally {
      _saving = false;
      // Disposed while saving: nothing is left to clear the gate but us.
      if (!mounted) _release();
    }
    // Saved: the session is over, no draft to reopen and no resume bar.
    // A newer session's draft stays.
    if (retrySave == null && identical(LiveDraft.current, mine)) {
      LiveDraft.clear();
    }
    if (!mounted) return;
    // Dropped as too short: nothing is stored, so a notice, not a summary.
    // The stop decides, not this screen's clock: each truncates its own
    // pauses, and at the minute they can fall either side of it.
    if (result.dropped) {
      final l = AppLocalizations.of(context);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(l?.activityLiveTooShortToSave ?? 'Too short to save'),
        ),
      );
      Navigator.of(context).popUntil((r) => r.isFirst);
      return;
    }
    if (retrySave == null) unawaited(VoiceCues.say('done'));
    // Everything under the summary belongs to setting this session up —
    // picker, setup, the live screen itself. Back from a summary used to land
    // on "choose an activity", immediately after finishing one.
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute<void>(
        // `justFinished` — TS-09's prompt is asked here and only here. On a
        // failed write `result` is the draft, which carries no session id, so
        // the prompt does not appear over a session that is not in the
        // database.
        builder: (_) => ActivitySummary(result,
            weightKg: widget.weightKg,
            onRetrySave: retrySave,
            ghost: retrySave == null ? widget.summaryExtra?.call(result, pausedMs) : null,
            justFinished: true),
      ),
      (r) => r.isFirst,
    );
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final a = widget.a;
    if (widget.frame case final frame?) {
      return Scaffold(
        backgroundColor: p.bg,
        body: _LiveClock(clock, child: Builder(builder: (bc) => frame(bc, this))),
      );
    }
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x5),
            child: Row(children: [
              // A real minimise: the session lives on [LiveDraft], not on this
              // route, so leaving the screen — by this chevron, by Android
              // back, or by an iOS edge-swipe — puts it away rather than
              // destroying it. The bar above the tab bar brings it back.
              Pressable(
                semanticLabel: l?.activityLiveMinimiseLabel ?? 'Minimise',
                onTap: () => Navigator.maybePop(c),
                child:
                    Icon(LucideIcons.chevronDown, size: 24, color: p.ink3),
              ),
                  Expanded(
                    child: Column(
                      children: [
                        Text(
                          a.displayName(c).toUpperCase(),
                          style: F.over.copyWith(color: p.on(a.color)),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                  if (widget.subtitle.isNotEmpty)
                    Text(widget.subtitle,
                        style: F.over.copyWith(color: p.ink3),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                  if (paused)
                    Text(
                        LiveDraft.current?.pausedByAuto == true
                            ? (l?.activityLiveAutoPaused ?? 'Auto-paused')
                            : (l?.activityLivePaused ?? 'Paused'),
                        style: F.over.copyWith(color: p.ink3)),
                ]),
              ),
              if (widget.private)
                Icon(LucideIcons.lock, size: 18, color: p.ink3)
              else
                const SizedBox(width: S.x5),
            ]),
          ),
          Expanded(
            child: _LiveClock(
              clock,
              child: ValueListenableBuilder<int>(
                valueListenable: clock,
                builder: (bc, e, _) => ListView(
                  padding: const EdgeInsets.fromLTRB(S.x5, 0, S.x5, S.x4),
                  children: [widget.body!(bc, e)],
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(S.x5, S.x4, S.x5, S.x5),
            child: Row(children: [
              // A control with no callback is announced as content and does
              // nothing when activated. Locking the screen is not implemented,
              // so the affordance is not drawn.
              const SizedBox(width: 54),
              const SizedBox(width: S.x4),
              Expanded(
                child: Pressable(
                  semanticLabel: paused
                      ? (l?.activityLiveResumeLabel ?? 'Resume')
                      : (l?.activityLivePauseLabel ?? 'Pause'),
                  onTap: togglePause,
                  child: Container(
                    height: 60,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                        color: p.fill(a.color), borderRadius: R.rLg),
                    child: Icon(
                        paused ? LucideIcons.play : LucideIcons.pause,
                        size: 25,
                        color: p.inkOnFill),
                  ),
                ),
              ),
              const SizedBox(width: S.x4),
              _round(p, LucideIcons.square, p.card2, p.on(C.red),
                  l?.activityLiveFinishSessionLabel ?? 'Finish session',
                  () => _confirmFinish(c)),
            ]),
          ),
        ]),
      ),
    );
  }

  /// One stray tap on the stop square must not end the session. It keeps
  /// recording while the sheet is open.
  Future<void> _confirmFinish(BuildContext c) async {
    final l = AppLocalizations.of(c);
    final ok = await confirmRemove(c,
        title: l?.activityLiveFinishConfirmTitle ?? 'Finish session?',
        body: l?.activityLiveFinishConfirmBody ??
            'Recording stops and this session cannot be resumed.',
        remove: l?.activitySummaryFinish ?? 'Finish',
        keep: l?.activityLiveKeepGoing ?? 'Keep going',
        icon: LucideIcons.square);
    if (ok && mounted) await finish();
  }

  void togglePause() => setState(() {
        paused = !paused;
        LiveDraft.current?.setPaused(paused);
        // A cue already queued must not speak into a pause.
        if (paused) VoiceCues.cancelPending();
      });

  Widget _round(P p, IconData i, Color bg, Color fg, String label,
          VoidCallback? onTap) =>
      Pressable(
        semanticLabel: label,
        onTap: onTap,
        child: Container(
          width: 54,
          height: 54,
          decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
          child: Icon(i, size: 20, color: fg),
        ),
      );
}

/// The shell's clock, offered to the body without subscribing anyone to it.
/// Looked up with `getInheritedWidgetOfExactType` (see [LiveTick]) rather than
/// depended on, because depending on it is the 1 Hz whole-screen rebuild this
/// exists to avoid.
class _LiveClock extends InheritedWidget {
  final ValueNotifier<int> clock;
  const _LiveClock(this.clock, {required super.child});

  @override
  bool updateShouldNotify(_LiveClock old) => old.clock != clock;
}

/// The one part of a body that does follow the clock, in a body that mostly
/// does not. Outside a [LiveShell] it builds once at zero, which is what a
/// preview or a widget test wants.
class LiveTick extends StatelessWidget {
  final Widget Function(BuildContext c, int elapsed) builder;
  const LiveTick(this.builder, {super.key});

  @override
  Widget build(BuildContext c) {
    final clock = c.getInheritedWidgetOfExactType<_LiveClock>()?.clock;
    return clock == null
        ? builder(c, 0)
        : ValueListenableBuilder<int>(
            valueListenable: clock,
            builder: (bc, e, _) => builder(bc, e));
  }
}

/// Speaks whole minutes while idle. On accessibility focus it takes one
/// mm:ss snapshot and holds it until focus leaves, so a screen-reader user can
/// read the exact time on demand without the node changing every second.
class _DurationSem extends StatefulWidget {
  final int elapsed;
  final String label, minutes;
  final Widget child;
  const _DurationSem(
      {required this.elapsed,
      required this.label,
      required this.minutes,
      required this.child});

  @override
  State<_DurationSem> createState() => _DurationSemState();
}

class _DurationSemState extends State<_DurationSem> {
  String? _exact;

  @override
  Widget build(BuildContext c) => Semantics(
        container: true,
        label: widget.label,
        value: _exact ?? widget.minutes,
        onDidGainAccessibilityFocus: () =>
            setState(() => _exact = clock(widget.elapsed)),
        onDidLoseAccessibilityFocus: () => setState(() => _exact = null),
        child: widget.child,
      );
}

/// The big clock is excluded from the tree (1 Hz), so it speaks through this.
Widget _spokenTime(AppLocalizations? l, int elapsed, Widget child) =>
    _DurationSem(
        elapsed: elapsed,
        label: l?.activityLiveDurationHeader ?? 'Duration',
        minutes: l?.activityLengthMinutes(elapsed ~/ 60) ??
            '${elapsed ~/ 60} min',
        child: ExcludeSemantics(child: child));

// ══════════════ SHARED PIECES ══════════════

/// The one big number. [F.n48] and no bigger — a display size that only
/// exists on one screen is how seven type steps became forty.
/// Speak a transition. A haptic reaches a wrist and nothing else — the two
/// moments a paced session actually has to announce (rest is over, work
/// begins) were buzz-only, so a screen-reader user driving an interval workout
/// had no signal at all.
void say(BuildContext c, String what) =>
    SemanticsService.sendAnnouncement(View.of(c), what, TextDirection.ltr);

/// [ExcludeSemantics] because it is rebuilt every second for the length of a
/// workout: left in the tree it re-announces itself at 1 Hz, which makes a
/// screen reader unusable for exactly as long as the session lasts. The
/// elapsed time is on the shell's own label; the moments worth hearing are
/// announced explicitly (see [say]).
/// Large text shrinks it to fit: the number being logged is never cut to "…".
Widget bigNum(P p, String v, String unit) => ExcludeSemantics(
    child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(v, style: F.n48.copyWith(color: p.ink), maxLines: 1),
            if (unit.isNotEmpty) ...[
              const SizedBox(width: S.x2),
              Text(unit, style: F.t2.copyWith(color: p.ink3)),
            ],
          ],
        )));

/// Up to three supporting numbers. A stat with nothing behind it is omitted,
/// never rendered as a dash — and an entirely empty row is no row.
Widget statRow(P p, List<(String, String)> items) => items.isEmpty
    ? const SizedBox.shrink()
    : Row(
      children: [
        for (var i = 0; i < items.length; i++) ...[
          if (i > 0) Container(width: 1, height: 36, color: p.line),
          Expanded(
            child: Column(children: [
              Text(items[i].$1, style: F.n24.copyWith(color: p.ink)),
              const SizedBox(height: S.x1),
              Text(items[i].$2,
                  style: F.over.copyWith(color: p.ink3),
                  textAlign: TextAlign.center),
            ]),
          ),
        ],
      ],
      );

Widget counterButton(P p, IconData i, Color col, String label,
        VoidCallback onTap,
        {double size = 56}) =>
    Pressable(
      semanticLabel: label,
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: p.card2, shape: BoxShape.circle),
        child: Icon(i, size: size * .42, color: col),
      ),
    );

/// The live heart-rate block, or an honest absence.
class LiveHeart extends StatelessWidget {
  final LiveFeed feed;
  const LiveHeart(this.feed, {super.key});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    if (feed.hr == null) {
      // One card used to cover both, and it told a user whose band had
      // dropped mid-session to adjust the fit of a band that was not there.
      final card = feed.bandConnected
          ? StatusCard(
              l?.activityLiveNoHrYetTitle ?? 'No heart rate yet',
              l?.activityLiveNoHrYetBody ??
                  'Wear the band snug, a finger-width above the wrist bone.',
              icon: LucideIcons.heartPulse,
            )
          : StatusCard(
              l?.activityLiveNoHrTitle ?? 'No heart rate',
              l?.activityLiveNoHrBody ??
                  'The band is not connected.',
              icon: LucideIcons.heartPulse,
            );
      // The latched note outlives a gap in the heart rate, in the same slot
      // as below, so its folded state is not lost when the reading returns.
      return Column(children: [
        if (feed.warmupNudge) ...[
          const _WarmupNote(),
          const SizedBox(height: S.x3),
        ],
        card,
      ]);
    }
    final z = feed.zone;
    return Column(children: [
      if (feed.warmupNudge) ...[
        const _WarmupNote(),
        const SizedBox(height: S.x3),
      ],
      // A Wrap, not a Row: the beat, its unit and the zone pill fit one line
      // at a normal text size and overflowed the live screen by 64 px at an
      // accessibility one. Two lines is the honest answer; a clipped heart
      // rate on a screen the user is exercising in front of is not.
      Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: S.x2,
        runSpacing: S.x1,
        children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(LucideIcons.heart, size: 18, color: p.on(C.red)),
            const SizedBox(width: S.x2),
            Text('${feed.hr}', style: F.n24.copyWith(color: p.ink)),
            const SizedBox(width: S.x1),
            Text(l?.activityLiveBpmUnit ?? 'bpm',
                style: F.cap.copyWith(color: p.ink3)),
          ]),
          if (z != null)
            // The zone's OWN colour, the one the bar underneath paints it in. A
            // fixed green said "zone 5" and "zone 1" in the same breath.
            Pill(l?.activityLiveZoneLabel(z) ?? 'Zone $z',
                ZoneRows.pigment[(z - 1).clamp(0, 4)]),
        ],
      ),
      if (feed.zoneMinutes.length == 5) ...[
        const SizedBox(height: S.x4),
        ZoneRows(feed.zoneMinutes,
            lowerBpm: feed.zoneLowerBpm,
            title: l?.activityLiveTimeInZonesTitle ?? 'Time in zones'),
      ],
    ]);
  }

}

/// "You went straight to a hard effort." Open when it appears, folds itself
/// away after a few seconds, and a tap opens it again. It is never pinned.
class _WarmupNote extends StatefulWidget {
  /// Called in place of folding to one line, by a screen that has another
  /// place for it.
  final VoidCallback? onFold;
  const _WarmupNote({this.onFold});

  @override
  State<_WarmupNote> createState() => _WarmupNoteState();
}

class _WarmupNoteState extends State<_WarmupNote> {
  bool _open = true;
  Timer? _fold;

  @override
  void initState() {
    super.initState();
    _fold = Timer(kWarmupNoteFold, () {
      if (!mounted || MediaQuery.of(context).accessibleNavigation) return;
      final fold = widget.onFold;
      fold != null ? fold() : setState(() => _open = false);
    });
  }

  void _toggle() {
    final fold = widget.onFold;
    if (fold != null) return fold();
    setState(() => _open = !_open);
  }

  @override
  void dispose() {
    _fold?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final title = l?.activityLiveWarmupTitle ?? 'Heart rate jumped fast';
    return Semantics(
      expanded: _open,
      child: Surface(
      color: p.card2,
      pad: const EdgeInsets.all(S.x3),
      onTap: _toggle,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(LucideIcons.flame, size: 16, color: p.ink3),
          const SizedBox(width: S.x2),
          Expanded(child: Text(title, style: F.cap.copyWith(color: p.ink))),
          Icon(_open ? LucideIcons.chevronUp : LucideIcons.chevronDown,
              size: 16, color: p.ink3),
        ]),
        if (_open) ...[
          const SizedBox(height: S.x2),
          Text(
              l?.activityLiveWarmupBody ??
                  'You went from rest to a hard zone within minutes. '
                      'Ease off for a bit and let your heart rate settle.',
              style: F.cap.copyWith(color: p.ink3, height: 1.5)),
        ],
      ]),
    ));
  }
}

/// Why this session is being recorded without a route, and the one thing that
/// would fix it. The session keeps running either way — a missing map is not a
/// reason to stop a run — but it is named rather than left blank.
Widget? _routeIssueCard(
    BuildContext c, GpsPermissionStatus? issue, VoidCallback? onFix) {
  final l = AppLocalizations.of(c);
  return switch (issue) {
    null => null,
    // Title and action, no body. The body was cut as slop; the AFFORDANCE is
    // not slop — denied is the one branch a user can actually resolve from
    // here, and dropping the whole card left them with a missing map and no
    // way to fix it.
    GpsPermissionStatus.denied => StatusCard(
        l?.activityLiveNoRouteNotAllowedTitle ??
            'No route: location not allowed',
        '',
        fix: l?.activityLiveAllowLocation ?? 'Allow location',
        onFix: onFix,
        icon: LucideIcons.mapPin,
      ),
    GpsPermissionStatus.serviceOff => StatusCard(
        l?.activityLiveNoRouteOffTitle ?? 'No route: location is off',
        l?.activityLiveNoRouteOffBody ??
            'Turn on location to record your route.',
        fix: l?.activityLiveTurnOnLocation ?? 'Turn on location',
        onFix: onFix,
        icon: LucideIcons.mapPin,
      ),
    GpsPermissionStatus.deniedForever => StatusCard(
        l?.activityLiveNoRouteNotAllowedTitle ??
            'No route: location not allowed',
        l?.activityLiveDeniedForeverBody ??
            'Location is denied for this app, which only Settings can '
                'change.',
        fix: l?.activityLiveOpenSettings ?? 'Open Settings',
        onFix: onFix,
        icon: LucideIcons.mapPin,
      ),
    GpsPermissionStatus.approximate => StatusCard(
        l?.activityLiveNoRouteApproximateTitle ??
            'No route: precise location is off',
        '',
        fix: l?.activityLiveOpenSettings ?? 'Open Settings',
        onFix: onFix,
        icon: LucideIcons.mapPin,
      ),
    // `granted` cannot reach here: it is never stored as an issue.
    _ => StatusCard(
        l?.activityLiveNoRouteFailedTitle ?? 'No route: location failed',
        l?.activityLiveNoRouteFailedBody ??
            'Your phone could not get your location.',
        fix: l?.activityLiveTryAgain ?? 'Try again',
        onFix: onFix,
        icon: LucideIcons.mapPin,
      ),
  };
}

/// MET-derived calories for the elapsed time, or the feed's own figure when
/// the band produced one. Null when body weight is unknown — the whole point
/// of the MET formula is that it needs a mass.
int? _kcal(Activity a, LiveFeed feed, double? weightKg, int elapsed) =>
    feed.calories ?? a.kcal(weightKg, (elapsed / 60).round());

/// The distance/pace pair plus the common three-up, in the user's units.
///
/// PACE IS OMITTED, never dashed, when there isn't one yet: at the start of a
/// run a few metres of GPS jitter divided into real elapsed time reads as
/// something like 1000 min/km, which [UnitsController.formatPace] refuses by
/// returning null. A stat that has no value is not drawn.
List<Widget> _distanceStats(BuildContext ctx, P p, LiveFeed f, Activity a,
    double? weightKg, int elapsed, LiveSplitView sp) {
  final u = unitsOf(ctx);
  // A recorder with no accepted fix reads 0: not measured yet, so not drawn.
  final km = f.distanceKm == 0 && f.points.length < 2 ? null : f.distanceKm;
  final meters = km == null ? null : km * 1000;
  final value = meters == null
      ? null
      : (u == null ? meters / 1000 : u.distanceValue(meters));
  final unit = u?.distanceUnit ?? 'km';
  // [elapsed] leaves pauses out, so the metres under it must too: the tracker
  // keeps recording through a pause, the splits drop it.
  final moving = LiveDraft.current?.pauseSpansMs.isNotEmpty ?? false
      ? sp.completed.fold(sp.currentMeters, (m, s) => m + s.meters)
      : meters;
  final pacePerUnit = (meters == null || moving == null || moving <= 0)
      ? null
      : UnitsController.formatPace(
          elapsed / (u == null ? moving / 1000 : u.distanceValue(moving)));
  return [
    statRow(p, [
      if (value != null) (displayFixed(value, 2), unit),
      if (pacePerUnit != null) (pacePerUnit, '/$unit'),
      ..._commonStats(ctx, a, f, weightKg, elapsed),
    ].take(3).toList()),
  ];
}

/// The split unit in metres: the user's own km or mi.
double _unitMeters(BuildContext c) {
  final u = unitsOf(c);
  return u == null ? 1000 : 1000 / u.distanceValue(1000);
}

(RoutePoint, RoutePoint, int, double, List<(int, int)>)? _splitsKey;
LiveSplitView _splits = LiveSplitView.empty;

/// [liveSplits] walks the whole route, so it runs per fix, not per tick:
/// walking, standing and pausing leave most seconds without a new fix. Fixes
/// are only ever appended, so the ends and the count identify the list.
LiveSplitView _splitsOf(
    List<RoutePoint> pts, double unitMeters, List<(int, int)> pausedMs) {
  if (pts.length < 2) return LiveSplitView.empty;
  // A pause reaching past the last fix changes nothing by reaching further,
  // so the open one's moving end is cut there.
  final cut = pts.last.tsMs + 1;
  final spans = [for (final (a, b) in pausedMs) (a, math.min(b, cut))];
  final k = _splitsKey;
  if (k == null ||
      !identical(k.$1, pts.first) ||
      !identical(k.$2, pts.last) ||
      k.$3 != pts.length ||
      k.$4 != unitMeters ||
      !listEquals(k.$5, spans)) {
    _splitsKey = (pts.first, pts.last, pts.length, unitMeters, spans);
    _splits = liveSplits(pts, unitMeters: unitMeters, pausedMs: pausedMs);
  }
  return _splits;
}

/// Avg HR since the start and the pace of the split in progress. Each tile is
/// left out when there is nothing real to show, never a placeholder.
List<Widget> _liveTiles(BuildContext c, P p, LiveFeed f, LiveSplitView sp) {
  final l = AppLocalizations.of(c);
  final avg = f.avgHr;
  final pace = sp.paceSecPerUnit == null
      ? null
      : UnitsController.formatPace(sp.paceSecPerUnit!);
  final items = [
    if (avg != null)
      ('$avg', l?.activityLiveAvgHrLabel ?? 'avg bpm since start'),
    if (pace != null)
      (
        pace,
        l?.activityLiveSplitPaceLabel(_distanceUnit(c)) ??
            '/${_distanceUnit(c)} this split'
      ),
  ];
  // The gap goes with the row, so an empty row leaves no stray space.
  return items.isEmpty
      ? const []
      : [const SizedBox(height: S.x4), statRow(p, items)];
}

/// The last three whole splits and the one in progress.
List<Widget> _splitList(BuildContext c, P p, LiveSplitView sp) {
  if (sp.completed.isEmpty && sp.currentMeters <= 0) return const [];
  final l = AppLocalizations.of(c);
  final u = unitsOf(c);
  final unit = _distanceUnit(c);
  final all = sp.completed;
  final shown = all.length > 3 ? all.sublist(all.length - 3) : all;
  String sign(int d) => '${d < 0 ? '-' : '+'}${clock(d)}';
  final style = F.over.copyWith(color: p.ink3);
  final dist =
      '${displayFixed(u == null ? sp.currentMeters / 1000 : u.distanceValue(sp.currentMeters), 2)} $unit';
  return [
    const SizedBox(height: S.x4),
    Text(l?.activityLiveSplitsTitle ?? 'Splits', style: style),
    const SizedBox(height: S.x2),
    for (var i = all.length - shown.length; i < all.length; i++)
      Text(
          () {
            final s = all[i];
            final at = '${s.index} $unit', t = clock(s.durationSec);
            if (i == 0) return '$at · $t';
            final d = sign(s.durationSec - all[i - 1].durationSec);
            return '$at · $t · $d';
          }(),
          style: F.over.copyWith(color: p.ink)),
    if (sp.currentMeters > 0)
      Text(
          l?.activityLiveCurrentSplit(dist, clock(sp.currentSec)) ??
              'Current split: $dist in ${clock(sp.currentSec)}',
          style: style),
  ];
}

String _distanceUnit(BuildContext c) => unitsOf(c)?.distanceUnit ?? 'km';

/// Display text for a swim stroke — [key] stays the canonical English value
/// stored on the session (see [LiveSwim]'s `strokes` and [_baseResult]'s
/// `stroke:`); only what the user reads is translated.
String _strokeLabel(BuildContext c, String key) {
  final l = AppLocalizations.of(c);
  return switch (key) {
    'Free' => l?.activityLiveStrokeFree ?? 'Free',
    'Back' => l?.activityLiveStrokeBack ?? 'Back',
    'Breast' => l?.activityLiveStrokeBreast ?? 'Breast',
    'Fly' => l?.activityLiveStrokeFly ?? 'Fly',
    _ => key,
  };
}

/// Display text for a yoga pose — [key] stays the canonical English value
/// stored in [LiveFlow]'s `poses` and passed to [_baseResult]'s `poses:`.
String _poseLabel(BuildContext c, String key) {
  final l = AppLocalizations.of(c);
  return switch (key) {
    'Mountain' => l?.activityLivePoseMountain ?? 'Mountain',
    'Forward fold' => l?.activityLivePoseForwardFold ?? 'Forward fold',
    'Plank' => l?.activityLivePosePlank ?? 'Plank',
    'Warrior II' => l?.activityLivePoseWarriorTwo ?? 'Warrior II',
    'Triangle' => l?.activityLivePoseTriangle ?? 'Triangle',
    'Chair' => l?.activityLivePoseChair ?? 'Chair',
    'Pigeon' => l?.activityLivePosePigeon ?? 'Pigeon',
    'Bridge' => l?.activityLivePoseBridge ?? 'Bridge',
    "Child's pose" => l?.activityLivePoseChildsPose ?? "Child's pose",
    'Savasana' => l?.activityLivePoseSavasana ?? 'Savasana',
    _ => key,
  };
}

/// The three-up row every live screen ends with.
List<(String, String)> _commonStats(
    BuildContext c, Activity a, LiveFeed feed, double? weightKg, int elapsed) {
  final l = AppLocalizations.of(c);
  final kcal = _kcal(a, feed, weightKg, elapsed);
  return [
    if (kcal != null) ('$kcal', l?.activityLiveKcalEstUnit ?? 'kcal · est'),
    if (feed.strain != null && !VitalsOnlyMode.instance.on)
      (displayFixed(feed.strain!, 1), l?.activityLiveStrainUnit ?? 'strain'),
    if (feed.steps != null) ('${feed.steps}', l?.activityLiveStepsUnit ?? 'steps'),
  ];
}

ActivityResult _baseResult(
  Activity a,
  LiveFeed feed,
  double? weightKg,
  int elapsed,
  bool private, {
  StrengthLog strength = StrengthLog.empty,
  List<int> lapSecs = const [],
  int? poolLengthM,
  String? stroke,
  List<IntervalRound> rounds = const [],
  List<String> poses = const [],
  List<(int, int)> gameScore = const [],
}) =>
    ActivityResult(
      a,
      // When the session was really started. Derived from the elapsed clock
      // only without a draft (tests, previews) — and that derivation is wrong
      // for a paused session, which began earlier than `now - elapsed`.
      //
      // `Motion.tick * elapsed` rather than a literal: theme.dart is the only
      // file allowed to spell a Duration, and one second times N seconds is
      // exactly what this is.
      start: LiveDraft.current?.startedAt ??
          DateTime.now().subtract(Motion.tick * elapsed),
      duration: Motion.tick * elapsed,
      private: private,
      // What the setup screen was told, and the body weight it was told beside.
      loadKg: (LiveDraft.current?.data['load_kg'] as num?)?.toDouble(),
      bodyKg: keepsBodyWeight(a) ? weightKg : null,
      // The AVERAGE, from the per-minute curve. This used to be `feed.hr` —
      // the single instantaneous sample that happened to be on screen when
      // the user pressed stop, labelled "Avg HR" on the summary.
      avgHr: feed.avgHr,
      maxHr: feed.maxHr,
      calories: _kcal(a, feed, weightKg, elapsed),
      strain: feed.strain,
      hr: feed.hrCurve,
      zoneMinutes: feed.zoneMinutes,
      zoneSource: feed.zoneSource,
      zoneMaxHr: feed.zoneMaxHr,
      zoneLowerBpm: feed.zoneLowerBpm,
      // The same count the live screen has printed all session, carried onto
      // the summary it hands over to. Null stays null: `stopWorkout` only banks
      // `sessions.steps` when there is one, so an unmeasured session reads the
      // same before and after it is stored.
      steps: feed.steps,
      route: feed.route,
      // A recorder that never held a path measured no distance: absent, not 0.
      distanceKm: feed.points.length < 2 ? null : feed.distanceKm,
      strength: strength,
      lapSecs: lapSecs,
      poolLengthM: poolLengthM,
      stroke: stroke,
      rounds: rounds,
      poses: poses,
      gameScore: gameScore,
    );

// ══════════════ MEASURED — route, journey, power, basic ══════════════

class LiveMeasured extends StatelessWidget {
  final Activity a;
  final LiveFeedSource? feed;
  final double? weightKg;
  final bool private;
  final SessionFinish? onFinish;

  /// Ghost race: the session raced, how to load routes, and the band buzz.
  final String? ghostId;
  final GhostRouteLoader? ghostRoute;
  final Future<void> Function()? buzz;

  /// Interval plan when this session opted into intervals ("Add intervals" on a
  /// run/ride). All three present ⇒ the [IntervalOverlay] runs; any null ⇒ a
  /// plain measured session. [intervalBuzz] is the setup buzz switch (null on a
  /// resume reads the saved preference).
  final int? intervalWorkSec;
  final int? intervalRestSec;
  final int? intervalRounds;
  final bool? intervalBuzz;

  const LiveMeasured(this.a,
      {super.key,
      this.feed,
      this.weightKg,
      this.private = false,
      this.onFinish,
      this.ghostId,
      this.ghostRoute,
      this.buzz,
      this.intervalWorkSec,
      this.intervalRestSec,
      this.intervalRounds,
      this.intervalBuzz});

  /// A complete interval plan, or null when this is a plain measured session.
  (int, int, int)? get _intervalPlan =>
      (intervalWorkSec != null && intervalRestSec != null && intervalRounds != null)
          ? (intervalWorkSec!, intervalRestSec!, intervalRounds!)
          : null;

  @override
  Widget build(BuildContext c) {
    return LiveShell(
      a,
      private: private,
      weightKg: weightKg,
      onFinish: onFinish,
      summaryExtra: ghostId == null
          ? null
          : (saved, pausedMs) => saved.sessionId == null
              ? null
              : GhostSummary(
                  ghostId: ghostId!,
                  sessionId: saved.sessionId!,
                  loadRoute: ghostRoute,
                  pausedMs: pausedMs,
                  startMs: saved.start.millisecondsSinceEpoch),
      result: (elapsed) => _baseResult(
          a, feed?.call() ?? LiveFeed.none, weightKg, elapsed, private,
          // The overlay banks rounds into the draft; read them back so an
          // intervals-on run carries its rounds onto the summary like a HIIT
          // session does. Empty for a plain measured session.
          rounds: _intervalPlan == null
              ? const []
              : (IntervalEngine(
                      workSec: _intervalPlan!.$1,
                      restSec: _intervalPlan!.$2,
                      rounds: _intervalPlan!.$3)
                    ..restore(LiveDraft.current?.data['interval'],
                        elapsed: elapsed))
                  .finished),
      body: (ctx, elapsed) {
        final p = P.of(ctx);
        final l = AppLocalizations.of(ctx);
        final f = feed?.call() ?? LiveFeed.none;
        final plan = _intervalPlan;
        // Only with a real path to draw it on; otherwise the painted route.
        final showMap = liveMapOn && hasMappableRoute(f.vertices);
        final sp = _splitsOf(f.points, _unitMeters(ctx),
            LiveDraft.current?.pauseSpansMs ?? const []);
        return Column(children: [
          const SizedBox(height: S.x6),
          _spokenTime(
              l,
              elapsed,
              Column(children: [
                Text(l?.activityLiveDurationHeader ?? 'Duration',
                    style: F.over.copyWith(color: p.ink3)),
                const SizedBox(height: S.x3),
                bigNum(p, clock(elapsed), ''),
              ])),
          // Only once fixes are actually arriving. The catalogue's `gps` flag
          // says a route is WORTH recording, not that one is being recorded —
          // it claimed "GPS ACTIVE" with location denied.
          if (!f.gpsActive)
            if (_routeIssueCard(ctx, f.routeIssue, f.onFixRoute)
                case final card?) ...[
            const SizedBox(height: S.x4),
            card,
          ],
          if (plan != null) ...[
            const SizedBox(height: S.x5),
            IntervalOverlay(
                feed: feed,
                buzz: buzz,
                buzzOn: intervalBuzz,
                workSec: plan.$1,
                restSec: plan.$2,
                rounds: plan.$3),
          ],
          if (ghostId != null) ...[
            const SizedBox(height: S.x5),
            GhostLive(
                ghostId: ghostId!,
                loadRoute: ghostRoute,
                elapsedSec: elapsed,
                fix: f.position,
                buzz: buzz,
                buzzOn: Prefs.getBool(Prefs.ghostBuzz, true),
                keep: LiveDraft.current == null
                    ? null
                    : GhostKeep(
                        '$ghostId@${LiveDraft.current!.startedAt.millisecondsSinceEpoch}',
                        // This session only: a replaced or cleared draft ends
                        // the timer; a paused one keeps the race, idles.
                        ownDraftClock(LiveDraft.current!),
                        () => (feed?.call() ?? LiveFeed.none).position,
                        paused: () => LiveDraft.current?.pausedAt != null)),
          ],
          const SizedBox(height: S.x8),
          // The user's own unit system, not km hardcoded. `unitsOf` is null in
          // a golden, and the metric fallback there is what the store holds.
          ..._distanceStats(ctx, p, f, a, weightKg, elapsed, sp),
          const SizedBox(height: S.x8),
          LiveHeart(f),
          ..._liveTiles(ctx, p, f, sp),
          if (f.route.length > 1) ...[
            const SizedBox(height: S.x5),
            // The live GPS feed, not a load model.
            Fast(child: ChartFrame(
              title: l?.activityLiveRouteSoFarTitle ?? 'Route so far',
              unit: _distanceUnit(ctx),
              height: showMap || (liveMapOn && f.gpsActive) ? 240 : 150,
              footnote: f.distanceKm == null
                  ? (l?.activityLiveRouteFootnoteNoDistance ??
                      'Distance appears once GPS settles.')
                  : null,
              child: RepaintBoundary(child: ClipRRect(
                borderRadius: R.rLg,
                child: Container(
                  color: p.card2,
                  child: showMap
                      ? LiveRouteMap(vertices: f.vertices, current: f.position)
                      : CustomPaint(
                      size: Size.infinite,
                      painter: RouteMap(f.route,
                          slow: p.on(a.color),
                          fast: p.on(a.color),
                          pinStart: p.on(C.green),
                          // Dimmed while no fresh fix backs the dot: a stalled
                          // stream has no position, and the last fix is not
                          // "now". Never the finish pin on a live screen.
                          pinEnd: f.position != null ? p.on(C.red) : p.ink3,
                          pinInk: p.card,
                          live: true,
                          gaps: f.routeGaps)),
                ),
              )),
            )),
            ..._splitList(ctx, p, sp),
          ],
          if (private) ...[
            const SizedBox(height: S.x5),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(LucideIcons.lock, size: 12, color: p.ink3),
              const SizedBox(width: S.x1),
              Text(l?.activityLivePrivateSession ?? 'Private session',
                  style: F.over.copyWith(color: p.ink3)),
            ]),
          ],
        ]);
      },
    );
  }
}

// ══════════════ STRENGTH — everything here is typed ══════════════

class LiveStrength extends StatefulWidget {
  final Activity a;
  final LiveFeedSource? feed;
  final double? weightKg;
  final bool private;
  final Map<String, SetHistory> history;
  final SessionFinish? onFinish;

  /// Banks the log on every change. See [ActivityHost.onSets].
  final void Function(List<LoggedSet>)? onSets;

  /// See [ActivityHost.onPlan].
  final void Function(List<String>)? onPlan;

  /// See [ActivityHost.countReps].
  final void Function(String?, void Function(int)?)? countReps;

  const LiveStrength(this.a,
      {super.key,
      this.feed,
      this.weightKg,
      this.private = false,
      this.history = const {},
      this.onFinish,
      this.onSets,
      this.onPlan,
      this.countReps});

  @override
  State<LiveStrength> createState() => _LiveStrengthState();
}

class _LiveStrengthState extends State<LiveStrength> {
  /// The exercises this session has touched, in the order they were added.
  final plan = <String>[];
  int index = 0;

  /// The load on the pad. A bodyweight lift has its own, what is added to the
  /// body, so a dip never opens on the bench press's kilos, nor the bench on
  /// the dip belt's.
  double get kg => _added ? _addedKg : _barKg;
  set kg(double v) => _added ? _addedKg = v : _barKg = v;
  double _barKg = 40;
  double _addedKg = 0;
  bool get _added => plan.isNotEmpty && isAddedLoad(key);

  int reps = 8;

  /// Seconds, for an exercise that is a hold.
  int hold = 30;

  /// Null until the lifter picks one; a pre-selected default would be stored
  /// on every set as a self-report nobody gave.
  int? rpe;
  bool bodyweight = false;

  final logged = <LoggedSet>[];

  /// A listenable rather than a field behind `setState`, for the same reason
  /// [LiveShellState.clock] is one: the countdown ticks once a second for a
  /// minute and a half between sets, and putting it behind `setState` rebuilt
  /// this state, and with it the whole [LiveShell] — header, transport,
  /// footer, body — when the only thing that moved was the ring.
  ///
  /// `setState` still runs at the ZERO CROSSING, where the screen genuinely
  /// changes shape: the footer flips back to Log set and the body back to the
  /// entry pad.
  final restLeft = ValueNotifier<int>(0);

  Timer? _rest;

  /// When the rest ends (epoch ms), and how long it is in all (the ring's full
  /// turn). Wall time, mirrored into the draft: the countdown is read from it,
  /// so it stays true while the screen is minimised or the app is suspended.
  int? _restEnd;
  int _restTotal = kDefaultRestSec;

  /// When the running hold started (epoch ms), null when none is. Wall time and
  /// in the draft, for the same reasons as [_restEnd].
  int? _holdFrom;
  Timer? _holdTick;

  /// Its seconds so far, a listenable like [restLeft].
  final held = ValueNotifier<int>(0);

  @override
  void initState() {
    super.initState();
    _restore();
    _restoreRest();
    _seedFromHistory();
    _restoreHold();
    _tellPlan();
  }

  @override
  void dispose() {
    widget.countReps?.call(null, null);
    _rest?.cancel();
    restLeft.dispose();
    _holdTick?.cancel();
    held.dispose();
    _sets.dispose();
    super.dispose();
  }

  /// The draft this screen opened on.
  LiveDraft? _draft;

  /// A fresh count for the current exercise; drops any half-received set.
  void _armReps() =>
      widget.countReps?.call(plan.isEmpty ? null : key, _onCounted);

  /// A set the band counted is logged as it lands, at the load on screen. A
  /// wrong one is fixed by tapping the logged set.
  void _onCounted(int n) {
    final draft = LiveDraft.current;
    if (!mounted || draft == null || draft.pausedAt != null) return;
    reps = n.clamp(1, kMaxStrengthReps);
    logSet();
  }

  /// Plan and sets written before this screen was rebuilt — the session was
  /// minimised, or the process was killed and relaunched.
  void _restore() {
    final draft = _draft = LiveDraft.current;
    if (draft == null) return;
    final savedPlan = draft.data['exercise_plan'];
    if (savedPlan is List) {
      for (final value in savedPlan) {
        if (value is String && value.isNotEmpty && !plan.contains(value)) {
          plan.add(value);
        }
      }
    }
    for (final e in loggedSetsFromDraft(draft.data['sets'])) {
      logged.add(e);
      if (!plan.contains(e.exerciseKey)) plan.add(e.exerciseKey);
    }
    if (plan.isEmpty) return;
    final savedIndex = (draft.data['exercise_index'] as num?)?.toInt();
    if (savedIndex != null && savedIndex >= 0 && savedIndex < plan.length) {
      index = savedIndex;
    } else if (logged.isNotEmpty) {
      index = plan.indexOf(logged.last.exerciseKey);
    }
  }

  /// Write the log through — to the draft, so minimising cannot lose it, and
  /// to the app, which banks it against the open session row. Called on every
  /// change rather than at finish: `saveStrengthSets` replaces by sequence, so
  /// re-sending the whole log is the same rows every time.
  void _persist() {
    // Ended elsewhere while a set was being edited: finish writes the log, and
    // the draft and row now current are another session's.
    if (_draftGone) return;
    LiveDraft.current?.put('sets', loggedSetsToDraft(logged));
    _persistPlan();
    widget.onSets?.call(List.of(logged));
  }

  void _persistPlan() {
    LiveDraft.current?.put('exercise_plan', List<String>.of(plan));
    LiveDraft.current?.put('exercise_index', index);
    _tellPlan();
  }

  final _told = <String>{};
  void _tellPlan() {
    if (_told.containsAll(plan)) return;
    _told.addAll(plan);
    widget.onPlan?.call(List.of(plan));
  }

  /// Keeps the figure playing when the widgets around it change.
  final _figure = GlobalKey();
  final _sets = ScrollController();
  bool _warmupFolded = false;

  /// Bring the newest set into view.
  void _showNewestSet() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _sets.hasClients) {
          _sets.jumpTo(_sets.position.maxScrollExtent);
        }
      });

  String get key => plan[index];
  ExerciseDef? get def => exerciseByKey(key);
  List<LoggedSet> get setsHere =>
      [for (final s in logged) if (s.exerciseKey == key) s];
  StrengthLog get log => StrengthLog(logged);

  /// Open each exercise at its newest set of this session, else at what the
  /// user did last time. Nothing to go on → leave the stepper where it is
  /// rather than guessing a load, but take the mode from the exercise itself,
  /// so a first push-up after bench does not log the bench load. A bodyweight
  /// lift with nothing to go on has nothing added.
  void _seedFromHistory() {
    // Every exercise change comes through here.
    _armReps();
    _setHold(null);
    if (plan.isEmpty) return;
    final here = setsHere;
    final prev = here.isEmpty ? widget.history[key]?.previous : here.last;
    if (prev == null) {
      setState(() {
        bodyweight = def?.bodyweight ?? false;
        if (_added) kg = 0;
      });
      return;
    }
    setState(() {
      bodyweight = prev.loadKg == null;
      kg = prev.loadKg ?? (_added ? 0 : kg);
      // A plank from before holds has reps, and they are not seconds.
      if (prev.isHold) {
        hold = prev.holdSec!;
      } else {
        reps = prev.reps;
      }
    });
  }

  void logSet() {
    if (plan.isEmpty || LiveDraft.dropping) return;
    HapticFeedback.mediumImpact();
    final now = DateTime.now();
    // The rest ACTUALLY taken before this set, not the chosen one: that is
    // what the timer counted down, the gap is what happened.
    final prior = logged.isEmpty ? null : logged.last.at;
    setState(() {
      logged.add(LoggedSet(key, _isHold ? 0 : reps,
          holdSec: _isHold ? hold : null,
          loadKg: bodyweight ? null : kg,
          rpe: rpe,
          restSec: prior == null ? null : now.difference(prior).inSeconds,
          at: now));
      // A self-report belongs to the set it was given for.
      rpe = null;
    });
    _armReps();
    _showNewestSet();
    // The set first, then its rest: a rest never outlives a set that was lost.
    _persist();
    final rest = restSecFor(key);
    _setRest(_nowMs + rest * 1000, rest);
    if (liveCueAllowed()) unawaited(VoiceCues.say('rest'));
    _runRest();
  }

  bool get _isHold => def?.hold ?? false;

  int _heldNow() => _holdFrom == null
      ? 0
      : ((_nowMs - _holdFrom!) ~/ 1000).clamp(0, kMaxHoldSec);

  /// Ended elsewhere: the draft now current, if any, is another session's.
  bool get _draftGone =>
      _draft != null && !identical(LiveDraft.current, _draft);

  /// A pause took the running hold off the draft, or the session ended, maybe
  /// between two ticks.
  bool get _holdLost {
    final d = LiveDraft.current;
    return _draftGone || d != null && d.data['hold_from'] != _holdFrom;
  }

  void _setHold(int? from) {
    if (from == null && _holdFrom == null) return;
    _holdTick?.cancel();
    _holdFrom = from;
    held.value = _heldNow();
    if (!_draftGone) LiveDraft.current?.put('hold_from', from);
    if (from == null) return;
    _saveHoldEntry();
    _holdTick = Timer.periodic(Motion.tick, (_) {
      if (_holdLost) {
        setState(() => _setHold(null));
        return;
      }
      held.value = _heldNow();
    });
  }

  /// The load and effort the running hold will be logged with.
  void _saveHoldEntry() {
    if (_draftGone) return;
    LiveDraft.current?.put('hold_entry', [kg, bodyweight, rpe]);
  }

  /// A hold still running after the screen was away carries on. One past the
  /// longest there can be was left behind, not held.
  void _restoreHold() {
    final from = LiveDraft.current?.data['hold_from'];
    if (plan.isEmpty || from is! int || !_isHold) return;
    if (LiveDraft.current?.data['hold_entry']
        case [final num load, final bool bw, final int? effort]) {
      kg = load.toDouble();
      bodyweight = bw;
      rpe = effort;
    }
    _setHold(from);
    if (from > _nowMs || held.value >= kMaxHoldSec) _setHold(null);
  }

  void _startHold() {
    if (_draftGone) return;
    HapticFeedback.mediumImpact();
    setState(() => _setHold(_nowMs));
  }

  /// Logs what was held. A wrong time is fixed by tapping the logged set.
  void _stopHold() {
    final sec = _holdLost ? 0 : _heldNow();
    setState(() => _setHold(null));
    if (sec < 1) return; // a double tap, or paused
    hold = sec;
    logSet();
  }

  /// A rest noticed this long after it ended gets no cue: the moment has gone.
  static const _lateCueMs = 5000;

  static int get _nowMs => wall.clock.now().millisecondsSinceEpoch;

  void _setRest(int? end, int total) {
    _restEnd = end;
    _restTotal = total;
    restLeft.value = _restLeftNow();
    LiveDraft.current?.put('rest', end == null ? null : [end, total]);
  }

  /// Capped at the whole rest, so a phone clock set back while the screen was
  /// away cannot stretch it.
  int _restLeftNow() {
    final end = _restEnd;
    if (end == null) return 0;
    return ((end - _nowMs) / 1000).ceil().clamp(0, _restTotal);
  }

  void _clearRest() {
    _rest?.cancel();
    if (_restEnd != null) _setRest(null, _restTotal);
  }

  /// A rest that ran out while the screen was away is simply over: no cue for
  /// a moment that has already passed.
  void _restoreRest() {
    final saved = LiveDraft.current?.data['rest'];
    if (plan.isEmpty || saved is! List || saved.length != 2) return;
    final end = saved[0], total = saved[1];
    if (end is! int || total is! int || total <= 0) return;
    _restEnd = end;
    _restTotal = total;
    restLeft.value = _restLeftNow();
    if (restLeft.value > 0) {
      _runRest();
    } else {
      _clearRest();
    }
  }

  void _runRest() {
    _rest?.cancel();
    _rest = Timer.periodic(Motion.tick, (t) {
      if (!mounted) return;
      // Ended elsewhere while a dialog holds the screen open: the rest is over
      // with it, and says nothing.
      if (_draftGone) {
        t.cancel();
        return;
      }
      final left = _restLeftNow();
      if (left >= restLeft.value) {
        // A second went by and the rest did not get shorter: the phone clock
        // was set back. Carry on from what was showing.
        _setRest(_nowMs + (restLeft.value - 1) * 1000, _restTotal);
      } else {
        restLeft.value = left;
      }
      if (restLeft.value <= 0) {
        final late = _nowMs - (_restEnd ?? 0) > _lateCueMs;
        _clearRest();
        // The one tick the shell has to see — see [restLeft].
        setState(() {});
        // The app was suspended past the end.
        if (late) return;
        HapticFeedback.mediumImpact();
        // A buzz is not a message. The rest-over moment was reachable only by
        // feeling the watch, or by watching a number nobody was told to watch.
        say(context,
            AppLocalizations.of(context)?.activityLiveRestOverAnnounce ??
                'Rest over');
        // Silent while paused or finishing: the timer keeps counting, the
        // voice must not.
        if (liveCueAllowed()) {
          unawaited(VoiceCues.say('rest_over'));
        }
      }
    });
  }

  void goExercise(int i) {
    if (i < 0 || i >= plan.length) return;
    setState(() => index = i);
    _showNewestSet();
    _persistPlan();
    _seedFromHistory();
  }

  Future<void> addExercise() async {
    final picked = await showExercisePicker(
      context,
      mode: plan.isEmpty ? ExercisePickMode.choose : ExercisePickMode.add,
      selectedKeys: plan.toSet(),
      recentKeys: _recentKeys,
    );
    if (!mounted || picked == null) return;
    setState(() {
      if (!plan.contains(picked)) plan.add(picked);
      index = plan.indexOf(picked);
    });
    _persistPlan();
    _seedFromHistory();
  }

  /// Replace an empty slot; once it has sets, switch/add instead so logged
  /// sets keep their exercise.
  Future<void> changeExercise() async {
    if (plan.isEmpty) return addExercise();
    final oldIndex = index;
    final picked = await showExercisePicker(
      context,
      mode: ExercisePickMode.change,
      selectedKeys: plan.toSet(),
      recentKeys: _recentKeys,
    );
    if (!mounted || picked == null || picked == plan[oldIndex]) return;
    // Read now: the band can log a set while the picker is open.
    final mayReplace = setsHere.isEmpty;
    setState(() {
      final existing = plan.indexOf(picked);
      if (mayReplace) {
        if (existing < 0) {
          plan[oldIndex] = picked;
          index = oldIndex;
        } else {
          plan.removeAt(oldIndex);
          index = plan.indexOf(picked);
        }
      } else {
        if (existing < 0) plan.add(picked);
        index = plan.indexOf(picked);
      }
    });
    _persistPlan();
    _seedFromHistory();
  }

  List<String> get _recentKeys {
    final entries = widget.history.entries.toList()
      ..sort((a, b) {
        final aa = a.value.previous?.at.millisecondsSinceEpoch ?? 0;
        final bb = b.value.previous?.at.millisecondsSinceEpoch ?? 0;
        return bb.compareTo(aa);
      });
    return [for (final entry in entries) entry.key];
  }

  @override
  Widget build(BuildContext c) => LiveShell(
        widget.a,
        private: widget.private,
        weightKg: widget.weightKg,
        onFinish: widget.onFinish,
        result: (elapsed) {
          // Counting ends here: a set landing during the save would be in the
          // summary and not in the database.
          widget.countReps?.call(null, null);
          return _baseResult(widget.a,
              widget.feed?.call() ?? LiveFeed.none, widget.weightKg, elapsed,
              widget.private,
              strength: log);
        },
        frame: _frame,
      );

  LiveFeed get _feed => widget.feed?.call() ?? LiveFeed.none;

  String _name(BuildContext c) =>
      def?.labelFor(Localizations.localeOf(c).languageCode) ?? key;

  /// The figure's stage above, the numbers below it, the one main button under
  /// both. The stage takes the room that is left, and the page scrolls when a
  /// small phone or large text leaves none.
  Widget _frame(BuildContext c, LiveShellState shell) {
    final p = P.of(c);
    final empty = plan.isEmpty;
    return Column(children: [
      Expanded(
        child: CustomScrollView(slivers: [
          SliverFillRemaining(
            hasScrollBody: false,
            child: Column(children: [
              Expanded(child: _stage(c, p, shell)),
              if (!empty)
                ColoredBox(
                  color: p.bg,
                  child: IgnorePointer(
                    ignoring: shell.paused,
                    child: AnimatedOpacity(
                      opacity: shell.paused ? .35 : 1,
                      duration: motion(c, Motion.slow),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                            S.x4, S.x3, S.x4, 0),
                        child: _dock(c, p),
                      ),
                    ),
                  ),
                ),
            ]),
          ),
        ]),
      ),
      Padding(
        padding: EdgeInsets.fromLTRB(S.x4, S.x3, S.x4,
            math.max(S.x4, MediaQuery.paddingOf(c).bottom)),
        child: _bar(c, shell),
      ),
    ]);
  }

  // ── the stage ──

  Widget _stage(BuildContext c, P p, LiveShellState shell) {
    final l = AppLocalizations.of(c);
    final empty = plan.isEmpty;
    return ColoredBox(
      color: p.stage,
      child: Stack(fit: StackFit.passthrough, children: [
        // Full when the rest starts, empty when it is over.
        Positioned.fill(
          child: ValueListenableBuilder<int>(
            valueListenable: restLeft,
            builder: (_, left, _) => Align(
              alignment: Alignment.bottomCenter,
              child: AnimatedFractionallySizedBox(
                duration: motion(c, left == _restTotal ? Motion.slow : Motion.tick),
                heightFactor: left <= 0 ? 0 : math.min(1, left / _restTotal),
                widthFactor: 1,
                child: ColoredBox(color: p.stageRest),
              ),
            ),
          ),
        ),
        Padding(
          padding: EdgeInsets.only(top: MediaQuery.paddingOf(c).top),
          child: Column(children: [
            _head(c, p, shell),
            LiveTick((_, _) => _feed.warmupNudge && !_warmupFolded
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, 0),
                    child: _WarmupNote(
                        onFold: () => setState(() => _warmupFolded = true)),
                  )
                : const SizedBox.shrink()),
            if (!empty) _title(c, p, shell),
            Expanded(
              child: Stack(fit: StackFit.passthrough, children: [
                if (empty)
                  _empty(c, p, shell)
                else
                  Swipes(
                    onPrevious: () => goExercise(index - 1),
                    onNext: () => goExercise(index + 1),
                    child: _arena(c, p, shell),
                  ),
                if (shell.paused)
                  Positioned.fill(
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: S.x6, vertical: S.x3),
                        decoration:
                            BoxDecoration(color: p.bg, borderRadius: R.rLg),
                        child: Text(
                            LiveDraft.current?.pausedByAuto == true
                                ? (l?.activityLiveAutoPaused ?? 'Auto-paused')
                                : (l?.activityLivePaused ?? 'Paused'),
                            style: F.t1.copyWith(color: p.ink)),
                      ),
                    ),
                  ),
              ]),
            ),
          ]),
        ),
      ]),
    );
  }

  /// Minimise, the session clock with the totals under it, pause.
  Widget _head(BuildContext c, P p, LiveShellState shell) {
    final l = AppLocalizations.of(c);
    return Padding(
      padding: const EdgeInsets.fromLTRB(S.x1, S.x1, S.x3, 0),
      child: Row(children: [
        Pressable(
          semanticLabel: l?.activityLiveMinimiseLabel ?? 'Minimise',
          onTap: () => Navigator.maybePop(c),
          child: Icon(LucideIcons.chevronDown, size: 24, color: p.ink),
        ),
        const SizedBox(width: S.x1),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              if (plan.isNotEmpty) Flexible(child: _clock(p, F.t1)),
              if (widget.private) ...[
                const SizedBox(width: S.x2),
                Icon(LucideIcons.lock, size: 15, color: p.stageInk2),
              ],
            ]),
            if (logged.isNotEmpty)
              Text(_totals(c), style: F.cap.copyWith(color: p.stageInk2)),
          ]),
        ),
        const SizedBox(width: S.x3),
        Pressable(
          semanticLabel: shell.paused
              ? (l?.activityLiveResumeLabel ?? 'Resume')
              : (l?.activityLivePauseLabel ?? 'Pause'),
          onTap: shell.togglePause,
          child: Container(
            width: S.x12,
            height: S.x12,
            decoration: BoxDecoration(color: p.bg, shape: BoxShape.circle),
            child: Icon(shell.paused ? LucideIcons.play : LucideIcons.pause,
                size: 21, color: p.ink),
          ),
        ),
      ]),
    );
  }

  /// The painted text is [ExcludeSemantics]: a 1 Hz readout left in the tree
  /// re-announces itself every second. The spoken value moves once a minute.
  Widget _clock(P p, TextStyle style) => LiveTick((c, elapsed) {
        final l = AppLocalizations.of(c);
        return _DurationSem(
          elapsed: elapsed,
          label: l?.activityLiveDurationHeader ?? 'Duration',
          minutes: l?.activityLengthMinutes(elapsed ~/ 60) ??
              '${elapsed ~/ 60} min',
          child: ExcludeSemantics(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(_short(elapsed),
                  textScaler: _numberScale(c),
                  style: style.copyWith(
                      color: p.ink,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ),
          ),
        );
      });

  String _totals(BuildContext c) {
    final l = AppLocalizations.of(c);
    final u = unitsOf(c);
    final volume = log.volumeKg;
    final sets = log.setCount, reps = log.repCount;
    return [
      if (volume != null)
        '${grouped(u?.weightValue(volume) ?? volume)} '
            '${uiText(c, u?.weightUnit ?? 'kg')}'
      else if (logged.every((s) => s.loadKg == null))
        uiText(c, 'Bodyweight'),
      '$sets ${l?.activitySummarySetUnit(sets) ?? 'sets'}',
      if (reps > 0) l?.activityLiveRepsOnly(reps) ?? '$reps reps',
    ].join(' · ');
  }

  /// Which exercise this is, and the heart rate.
  Widget _title(BuildContext c, P p, LiveShellState shell) {
    final l = AppLocalizations.of(c);
    final name = _name(c);
    Widget step(IconData icon, String label, int to) => Pressable(
          semanticLabel: label,
          onTap: to < 0 || to >= plan.length ? null : () => goExercise(to),
          child: Icon(icon,
              size: 21,
              color: to < 0 || to >= plan.length
                  ? p.ink.withValues(alpha: .28)
                  : p.ink),
        );
    final exercise =
        Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Pressable(
        semanticLabel: l?.activityLiveChangeExercise ?? 'Change exercise',
        onTap: changeExercise,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Flexible(
            child: Text(name,
                textScaler: _numberScale(c),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: (name.length > 18 ? F.t2 : F.t1).copyWith(color: p.ink)),
          ),
          const SizedBox(width: S.x2),
          Icon(LucideIcons.chevronsUpDown, size: 18, color: p.stageInk2),
        ]),
      ),
      // The arrow lines up with the name, not its touch area.
      Transform.translate(
        offset: const Offset(-S.x3, 0),
        child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center, children: [
        step(LucideIcons.chevronLeft,
            l?.activityLivePreviousExercise ?? 'Previous exercise', index - 1),
        Text(
            l?.streakTiersOf(index + 1, plan.length) ??
                '${index + 1} of ${plan.length}',
            style: F.body.copyWith(color: p.stageInk2)),
        step(LucideIcons.chevronRight,
            l?.activityLiveNextExercise ?? 'Next exercise', index + 1),
        Pressable(
          semanticLabel: l?.activityLiveAddExerciseTitle ?? 'Add exercise',
          onTap: addExercise,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x3),
            // Its label says it in full.
            child: ExcludeSemantics(
                child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(LucideIcons.plus, size: 16, color: p.ink),
              const SizedBox(width: S.x1),
              Text(l?.nutritionAddAction ?? 'Add',
                  style: F.body
                      .copyWith(color: p.ink, fontWeight: FontWeight.w600)),
            ])),
          ),
        ),
      ])),
    ]);
    final heart = _heart(p, shell);
    return Padding(
      padding: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, 0),
      child: bigText(c)
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                exercise,
                Align(alignment: Alignment.centerLeft, child: heart),
              ])
          : Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: exercise),
              const SizedBox(width: S.x3),
              ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 132),
                  child: heart),
            ]),
    );
  }

  /// The heart rate and the time in each zone at a glance. All of it is one
  /// tap away.
  Widget _heart(P p, LiveShellState shell) => LiveTick((c, _) {
        final l = AppLocalizations.of(c);
        final feed = _feed;
        final hr = feed.hr, zone = feed.zone;
        final note = hr != null
            ? (zone == null ? null : l?.activityLiveZoneLabel(zone) ?? 'Zone $zone')
            : feed.bandConnected
                ? (l?.activityLiveNoHrYetTitle ?? 'No heart rate yet')
                : (l?.devicesNotConnected ?? 'Not connected');
        final end = bigText(c) ? CrossAxisAlignment.start : CrossAxisAlignment.end;
        final cols = ZoneRows.cols(p);
        return Pressable(
          onTap: () => _showHeart(c, shell),
          child: Column(crossAxisAlignment: end, children: [
            Row(mainAxisSize: MainAxisSize.min, children: [
              if (feed.warmupNudge && _warmupFolded) ...[
                Icon(LucideIcons.flame, size: 18, color: p.ink),
                const SizedBox(width: S.x1),
              ],
              Icon(hr == null ? LucideIcons.heartOff : LucideIcons.heart,
                  size: 20, color: p.ink),
              if (hr != null) ...[
                const SizedBox(width: S.x1),
                Text('$hr',
                    textScaler: _numberScale(c),
                    style: F.n34.copyWith(color: p.ink)),
              ],
            ]),
            if (note != null)
              Text(note,
                  textAlign: bigText(c) ? TextAlign.start : TextAlign.end,
                  style: F.cap.copyWith(color: p.stageInk2)),
            if (feed.zoneMinutes.length == 5 && feed.zoneMinutes.any((m) => m > 0))
              Padding(
                padding: const EdgeInsets.only(top: S.x1),
                child: SizedBox(
                  width: 84,
                  height: 5,
                  child: Row(children: [
                    for (var i = 0; i < 5; i++)
                      if (feed.zoneMinutes[i] > 0)
                        Expanded(
                          flex: math.max(1, (feed.zoneMinutes[i] * 60).round()),
                          child: Container(
                            margin: const EdgeInsets.only(right: 2),
                            decoration: BoxDecoration(
                                color: cols[i], borderRadius: R.rSm),
                          ),
                        ),
                  ]),
                ),
              ),
          ]),
        );
      });

  Future<void> _showHeart(BuildContext c, LiveShellState shell) => _liveSheet(
        c,
        (_) => ValueListenableBuilder<int>(
          valueListenable: shell.clock,
          builder: (_, _, _) => LiveHeart(_feed),
        ),
      );

  /// Nothing chosen yet: the clock and the heart rate already run.
  Widget _empty(BuildContext c, P p, LiveShellState shell) => Padding(
        padding: const EdgeInsets.all(S.x6),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _clock(p, F.n120),
            const SizedBox(height: S.x6),
            LiveTick((_, _) => LiveHeart(_feed)),
          ],
        ),
      );

  /// The figure moves while it is your turn and holds still while you rest.
  Widget _arena(BuildContext c, P p, LiveShellState shell) {
    final resting = restLeft.value > 0;
    // The big number: the rest counting down, or a hold counting up.
    final counting = resting || _holdFrom != null;
    final beside = bigText(c);
    final still = resting || shell.paused || !Motion.enabled(c);
    final figure = KeyedSubtree(
      key: _figure,
      child: MediaQuery(
        // Both the 3D figure and the drawing stand still for this.
        data: MediaQuery.of(c).copyWith(disableAnimations: still),
        child: LayoutBuilder(
          builder: (_, box) =>
              ExerciseFigure(key, color: p.stageInk2, height: box.maxHeight),
        ),
      ),
    );
    return Stack(fit: StackFit.passthrough, children: [
      // Its height when the page has none to spare.
      const SizedBox(height: 160, width: double.infinity),
      AnimatedPositioned(
        duration: motion(c, Motion.slow),
        left: S.x3,
        right: S.x3,
        // Clear of the countdown above it, or next to it with large text.
        top: counting && !beside ? 128 : S.x2,
        bottom: S.x3,
        child: Align(
          alignment: Alignment.centerRight,
          child: FractionallySizedBox(
            widthFactor: counting && beside ? .5 : 1,
            child: AnimatedOpacity(
              opacity: shell.paused ? .3 : 1,
              duration: motion(c, Motion.slow),
              child: figure,
            ),
          ),
        ),
      ),
      if (counting)
        Positioned.fill(
          left: S.x4,
          right: S.x4,
          child: Align(
            alignment: beside ? Alignment.centerLeft : Alignment.topCenter,
            child: FractionallySizedBox(
              widthFactor: beside ? .5 : 1,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                // Silent every second; the end of the rest is announced, and
                // a hold says its time when it is focused.
                child: ValueListenableBuilder<int>(
                  valueListenable: resting ? restLeft : held,
                  builder: (_, left, _) {
                    final number = ExcludeSemantics(
                      child: Text(_short(math.max(0, left)),
                          textScaler: TextScaler.noScaling,
                          style: F.n120.copyWith(color: p.ink)),
                    );
                    return resting
                        ? number
                        : _DurationSem(
                            elapsed: left,
                            label: AppLocalizations.of(c)
                                    ?.activityLiveHoldLabel ??
                                'HOLD',
                            minutes: '',
                            child: number);
                  },
                ),
              ),
            ),
          ),
        ),
    ]);
  }

  // ── the numbers ──

  Widget _dock(BuildContext c, P p) {
    final u = unitsOf(c);
    final rail = _rail(c, p, u);
    final pad = _SetPad(
      (
        kg: kg,
        bodyweight: bodyweight,
        reps: reps,
        hold: _isHold ? hold : null,
        rpe: rpe,
      ),
      onChanged: (e) => setState(() {
        kg = e.kg;
        bodyweight = e.bodyweight;
        reps = e.reps;
        hold = e.hold ?? hold;
        rpe = e.rpe;
        if (_holdFrom != null) _saveHoldEntry();
      }),
      step: def?.step ?? 2.5,
      added: _added,
      // A set just logged can still get its effort: tap it.
      showRpe: restLeft.value <= 0,
    );
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (!bigText(c)) ...[rail, const SizedBox(height: S.x3)],
      pad,
      if (restLeft.value <= 0) ...[const SizedBox(height: S.x3), _restRow(c, p)],
      if (bigText(c)) ...[const SizedBox(height: S.x5), rail],
    ]);
  }

  /// The rest that follows each set of this exercise, kept for next time.
  Widget _restRow(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    final label = l?.activityLiveRestWord ?? 'Rest';
    final sec = restSecFor(key);
    Widget button(int way) {
      final can = way < 0 ? sec > kMinRestSec : sec < kMaxRestSec;
      return Pressable(
        semanticLabel: way < 0
            ? (l?.activityLiveDecrease(label) ?? '$label down')
            : (l?.activityLiveIncrease(label) ?? '$label up'),
        onTap: () => setState(
            () => saveRestSec(key, restSecFor(key) + way * kRestStepSec)),
        child: Container(
          width: S.x16,
          height: 46,
          alignment: Alignment.center,
          decoration: BoxDecoration(color: p.card2, borderRadius: R.rMd),
          child: Icon(way < 0 ? LucideIcons.minus : LucideIcons.plus,
              size: 21, color: can ? p.ink : p.ink3),
        ),
      );
    }

    return Row(children: [
      Expanded(
        child: Wrap(spacing: S.x3, children: [
          Text(label,
              style:
                  F.body.copyWith(color: p.ink2, fontWeight: FontWeight.w600)),
          Text(_short(sec),
              style:
                  F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600)),
        ]),
      ),
      button(-1),
      const SizedBox(width: S.x2),
      button(1),
    ]);
  }

  /// What was done last time and at best, then the sets of this exercise.
  Widget _rail(BuildContext c, P p, UnitsController? u) {
    final l = AppLocalizations.of(c);
    final hist = widget.history[key];
    final sets = setsHere;
    final big = bigText(c);
    final known = hist?.previous != null || hist?.best != null;
    Widget ref(String label, LoggedSet s) => Text.rich(
          TextSpan(children: [
            TextSpan(text: '$label  '),
            TextSpan(
                text: _load(c, s, u),
                style: TextStyle(color: p.ink, fontWeight: FontWeight.w600)),
          ]),
          style: F.cap.copyWith(color: p.ink2),
        );
    final refs = Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (hist?.previous case final s?)
          ref(l?.activityLivePreviousLabel ?? 'Previous', s),
        if (hist?.best case final s?)
          ref(l?.activityLiveBestLabel ?? 'Best', s),
      ],
    );
    final chips = [
      for (var i = 0; i < sets.length; i++) _chip(c, p, u, sets[i], i + 1),
    ];
    if (big) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        refs,
        for (final chip in chips)
          Padding(
              padding: const EdgeInsets.only(top: S.x2),
              child: Align(alignment: Alignment.centerLeft, child: chip)),
      ]);
    }
    return ConstrainedBox(
      // Kept when empty, so the stage is the same size for every exercise.
      constraints: const BoxConstraints(minHeight: S.x12),
      child: Row(children: [
        refs,
        Expanded(
          // Sets scrolled past fade out next to the numbers before them.
          child: ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (r) => LinearGradient(
              colors: [p.ink.withValues(alpha: known ? 0 : 1), p.ink],
            ).createShader(Rect.fromLTWH(0, 0, S.x3, r.height)),
            child: SingleChildScrollView(
              controller: _sets,
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.only(left: known ? S.x3 : 0),
              child: Row(children: [
                for (final chip in chips)
                  Padding(
                      padding: const EdgeInsets.only(right: S.x2), child: chip),
              ]),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _chip(BuildContext c, P p, UnitsController? u, LoggedSet s, int n) {
    final l = AppLocalizations.of(c);
    final fresh = restLeft.value > 0 && identical(s, logged.last);
    return Pressable(
      onTap: () => _editLoggedSet(c, s, n),
      child: Container(
        constraints: const BoxConstraints(minHeight: S.x12),
        padding: const EdgeInsets.symmetric(horizontal: S.x3, vertical: S.x1),
        decoration: BoxDecoration(
            color: fresh ? p.wash(C.teal, strength: 2) : p.card2,
            borderRadius: R.rMd),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text('$n', style: F.cap.copyWith(color: p.ink2)),
          const SizedBox(width: S.x2),
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_load(c, s, u), style: F.head.copyWith(color: p.ink)),
                Text(
                  [
                    if (s.volume case final v?)
                      '${grouped(u?.weightValue(v) ?? v)} '
                          '${uiText(c, u?.weightUnit ?? 'kg')}'
                    else if (s.loadKg == null)
                      uiText(c, 'Bodyweight'),
                    if (s.rpe case final r?)
                      l?.activitySummaryRpeValue(r) ?? 'RPE $r',
                  ].join(' · '),
                  style: F.cap.copyWith(color: p.ink2),
                ),
              ],
            ),
          ),
          if (fresh) ...[
            const SizedBox(width: S.x2),
            Icon(LucideIcons.pencil, size: 15, color: p.ink),
          ],
        ]),
      ),
    );
  }

  String _load(BuildContext c, LoggedSet s, UnitsController? u) => s.isHold
      ? [
          if (s.loadKg != null)
            '${loadSign(s.exerciseKey)}${_loadText(s.loadKg!, u)}',
          holdText(c, s.holdSec!),
        ].join(' × ')
      : s.loadKg == null
          ? (AppLocalizations.of(c)?.activityLiveRepsOnly(s.reps) ??
              '${s.reps} reps')
          : '${loadSign(s.exerciseKey)}${_loadText(s.loadKg!, u)} × ${s.reps}';

  Future<void> _editLoggedSet(BuildContext c, LoggedSet target, int n) async {
    final title = '${_name(c)}, '
        '${AppLocalizations.of(c)?.activityLiveSetNumber(n) ?? 'Set $n'}';
    final step = def?.step ?? 2.5;
    final res = await _liveSheet<EditSetResult>(
      c,
      (_) => _EditSet(target, title: title, step: step),
    );
    if (!mounted || res == null) return;
    final idx = logged.indexOf(target);
    if (idx < 0) return;
    final latest = idx == logged.length - 1;
    setState(() {
      if (res.deleted) {
        logged.removeAt(idx);
        if (latest) _clearRest();
        return;
      }
      logged[idx] = target.copyWith(
        loadKg: res.loadKg,
        clearLoadKg: res.loadKg == null,
        reps: res.reps,
        holdSec: res.holdSec,
        rpe: res.rpe,
        clearRpe: res.rpe == null,
      );
      if (latest) {
        kg = res.loadKg ?? kg;
        bodyweight = res.loadKg == null;
        if (res.holdSec case final sec?) {
          hold = sec;
        } else {
          reps = res.reps;
        }
      }
    });
    _persist();
  }

  // ── the main button ──

  Widget _bar(BuildContext c, LiveShellState shell) {
    final l = AppLocalizations.of(c);
    Widget pair(Widget a, Widget b) => Row(children: [
          Expanded(child: a),
          const SizedBox(width: S.x3),
          Expanded(child: b),
        ]);
    if (shell.paused) {
      return pair(
        BigButton(l?.activityLiveFinishSessionLabel ?? 'Finish session',
            color: C.red,
            soft: true,
            height: S.x16,
            onTap: () => _confirmFinish(c, shell)),
        BigButton(l?.activityLiveResumeLabel ?? 'Resume',
            icon: LucideIcons.play,
            color: C.purple,
            height: S.x16,
            onTap: shell.togglePause),
      );
    }
    if (plan.isEmpty) {
      return BigButton(
          l?.activityExercisePickerChooseTitle ?? 'Choose exercise',
          color: C.purple, height: S.x16, onTap: addExercise);
    }
    if (restLeft.value > 0) {
      return pair(
        BigButton('+30 s',
            color: C.teal,
            soft: true,
            height: S.x16,
            // No `setState`: nothing changes shape, and the stage listens.
            onTap: () {
              final end = _restEnd;
              if (end == null) return;
              _setRest(end + 30 * 1000, _restTotal + 30);
            }),
        BigButton(l?.activityLiveSkipRest ?? 'Skip rest',
            color: C.teal,
            height: S.x16,
            onTap: () => setState(_clearRest)),
      );
    }
    if (_holdFrom != null) {
      return pair(
        BigButton(l?.actionCancel ?? 'Cancel',
            color: C.purple,
            soft: true,
            height: S.x16,
            onTap: () => setState(() => _setHold(null))),
        BigButton(l?.stopwatchStop ?? 'Stop',
            icon: LucideIcons.square,
            color: C.purple,
            height: S.x16,
            onTap: _stopHold),
      );
    }
    final n = setsHere.length + 1;
    final logIt = BigButton(l?.activityLiveLogSetNumber(n) ?? 'Log set $n',
        color: C.purple, soft: _isHold, height: S.x16, onTap: logSet);
    if (!_isHold) return logIt;
    return pair(
      logIt,
      BigButton(l?.stopwatchStart ?? 'Start',
          icon: LucideIcons.timer,
          color: C.purple,
          height: S.x16,
          onTap: _startHold),
    );
  }

  Future<void> _confirmFinish(BuildContext c, LiveShellState shell) async {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final totals = logged.isEmpty ? null : _totals(c);
    final yes = await _liveSheet<bool>(
      c,
      (s) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(_short(shell.elapsed), style: F.n48.copyWith(color: p.ink)),
        if (totals != null) ...[
          const SizedBox(height: S.x2),
          Text(totals, style: F.body.copyWith(color: p.ink2)),
        ],
        const SizedBox(height: S.x6),
        Row(children: [
          Expanded(
            child: BigButton(l?.actionCancel ?? 'Cancel',
                color: C.purple,
                soft: true,
                onTap: () => Navigator.of(s).pop(false)),
          ),
          const SizedBox(width: S.x3),
          Expanded(
            child: BigButton(
                l?.activityLiveFinishSessionLabel ?? 'Finish session',
                color: C.purple,
                onTap: () => Navigator.of(s).pop(true)),
          ),
        ]),
      ]),
    );
    if (yes == true && shell.mounted) await shell.finish();
  }
}

/// [kg] in the user's unit, to the half pound: 40 kg reads 88 lb, not 88.18.
String _loadText(double kg, UnitsController? u) => formatStrengthWeight(
    u?.isImperial == true ? u!.weightToKg('${roundLbHalf(u.weightValue(kg))}')! : kg, u);

/// "1:04", where the lists print "01:04": one digit less is one size larger.
String _short(int seconds) => clock(seconds).replaceFirst(RegExp('^0'), '');

/// The display numbers are large already; they grow a little with the text.
TextScaler _numberScale(BuildContext c) =>
    MediaQuery.textScalerOf(c).clamp(maxScaleFactor: 1.3);

Future<T?> _liveSheet<T>(BuildContext c, WidgetBuilder body) =>
    showModalBottomSheet<T>(
      context: c,
      isScrollControlled: true,
      useSafeArea: true,
      sheetAnimationStyle: sheetMotion(c),
      backgroundColor: P.of(c).bg,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl))),
      builder: (s) => SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(S.x4, S.x5, S.x4,
            S.x5 + MediaQuery.viewPaddingOf(s).bottom),
        child: body(s),
      ),
    );

/// A set being entered: [hold] seconds where that is set, else [reps].
typedef _Entry = ({
  double kg,
  bool bodyweight,
  int reps,
  int? hold,
  int? rpe,
});

/// Weight and reps (or seconds held), each with a step down and up, and the effort.
class _SetPad extends StatelessWidget {
  final _Entry entry;
  final ValueChanged<_Entry> onChanged;

  /// Of the exercise, in kg.
  final double step;

  /// The weight comes on top of the body: it starts from nothing, and nothing
  /// is bodyweight.
  final bool added;
  final bool showRpe;
  const _SetPad(this.entry,
      {required this.onChanged,
      required this.step,
      required this.added,
      this.showRpe = true});

  void _set({double? kg, bool? bodyweight, int? reps, int? hold}) =>
      onChanged((
        kg: kg ?? entry.kg,
        bodyweight: bodyweight ?? entry.bodyweight,
        reps: reps ?? entry.reps,
        hold: hold ?? entry.hold,
        rpe: entry.rpe,
      ));

  /// False at the limit, which is said once and ends a held press.
  bool _stepLoad(BuildContext c, UnitsController? u, int way) {
    // A lift with no step of its own (a leg raise) moves in 2.5 kg once it is
    // loaded; a zero step would leave the buttons dead.
    final own = step > 0 ? step : 2.5;
    final by = u?.loadStepKg(own) ?? own;
    if (entry.bodyweight) {
      if (added && way < 0) {
        _hint(c, strengthLoadRangeText(c, u));
        return false;
      }
      // Touching the weight means there is one.
      _set(
          kg: added && entry.kg == 0 ? stepStrengthLoad(0, by, u) : null,
          bodyweight: false);
      return false;
    }
    final next = stepStrengthLoad(entry.kg, way * by, u);
    if (way > 0 ? next <= entry.kg : next >= entry.kg) {
      _hint(c, strengthLoadRangeText(c, u));
      return false;
    }
    final none = added && next == 0;
    _set(kg: next, bodyweight: none);
    return !none;
  }

  bool _stepReps(BuildContext c, int way) {
    final next = (entry.reps + way).clamp(1, kMaxStrengthReps);
    if (next == entry.reps) {
      _hint(c, uiText(c, 'Must be 1–200 reps'));
      return false;
    }
    _set(reps: next);
    return true;
  }

  /// To the next multiple of five.
  bool _stepHold(BuildContext c, int now, int way) {
    final next = (way > 0 ? (now ~/ 5 + 1) * 5 : (now - 1) ~/ 5 * 5)
        .clamp(1, kMaxHoldSec);
    if (next == now) {
      _hint(c, holdRangeText(c));
      return false;
    }
    _set(hold: next);
    return true;
  }

  void _hint(BuildContext c, String msg) => ScaffoldMessenger.maybeOf(c)
    ?..clearSnackBars()
    ..showSnackBar(SnackBar(content: Text(msg)));

  Future<void> _typeWeight(BuildContext c, UnitsController? u) async {
    final now = _loadText(entry.kg, u);
    final typed = await _liveSheet<_Typed>(
      c,
      (s) => _NumberPad(
        initial: now,
        unit: uiText(s, u?.weightUnit ?? 'kg'),
        bodyweight: entry.bodyweight,
        check: (text) {
          if (text.isEmpty) return (value: null, error: uiText(s, 'Enter a value'));
          // Unchanged: keep the stored load, not its rounded print.
          final kg = text == now
              ? entry.kg
              : u != null
                  ? u.weightToKg(text)
                  : parseTypedNumber(text);
          if (kg == null) return (value: null, error: uiText(s, 'Invalid number'));
          return strengthLoadInRange(kg, u)
              ? (value: kg, error: null)
              : (value: null, error: strengthLoadRangeText(s, u));
        },
      ),
    );
    if (typed == null || !c.mounted) return;
    _set(
        kg: typed.value,
        bodyweight: typed.value == null || (added && typed.value == 0));
  }

  /// The reps, or the seconds of a hold.
  Future<void> _typeCount(BuildContext c) async {
    final hold = entry.hold;
    final typed = await _liveSheet<_Typed>(
      c,
      (s) => _NumberPad(
        initial: '${hold ?? entry.reps}',
        unit: hold != null
            ? holdUnit(s)
            : AppLocalizations.of(s)?.activityLiveRepsUnit ?? 'reps',
        check: (text) {
          final n = int.tryParse(text);
          final max = hold != null ? kMaxHoldSec : kMaxStrengthReps;
          return n == null || n < 1 || n > max
              ? (
                  value: null,
                  error: hold != null
                      ? holdRangeText(s)
                      : uiText(s, 'Must be 1–200 reps')
                )
              : (value: n.toDouble(), error: null);
        },
      ),
    );
    if (typed == null || !c.mounted) return;
    final n = typed.value!.round();
    hold != null ? _set(hold: n) : _set(reps: n);
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final u = unitsOf(c);
    final big = bigText(c);
    final weight = _column(
      c,
      p,
      label: l?.activityLiveWeightLabel ?? 'WEIGHT',
      value: entry.bodyweight
          ? (l?.activityLiveBwAbbrev ?? 'BW')
          : '${added ? '+' : ''}${_loadText(entry.kg, u)}',
      unit: entry.bodyweight ? '' : uiText(c, u?.weightUnit ?? 'kg'),
      onType: () => _typeWeight(c, u),
      onStep: (way) => _stepLoad(c, u, way),
    );
    final hold = entry.hold;
    final count = _column(
      c,
      p,
      label: hold != null
          ? (l?.activityLiveHoldLabel ?? 'HOLD')
          : (l?.activityLiveRepsLabel ?? 'REPS'),
      value: '${hold ?? entry.reps}',
      unit: hold != null
          ? holdUnit(c)
          : (l?.activityLiveRepsUnit ?? 'reps'),
      onType: () => _typeCount(c),
      onStep: (way) =>
          hold != null ? _stepHold(c, hold, way) : _stepReps(c, way),
    );
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (big) ...[weight, const SizedBox(height: S.x4), count]
      else
        Row(children: [
          Expanded(child: weight),
          const SizedBox(width: S.x3),
          Expanded(child: count),
        ]),
      if (showRpe) ...[const SizedBox(height: S.x3), _effort(c, p, l, big)],
    ]);
  }

  Widget _column(BuildContext c, P p,
      {required String label,
      required String value,
      required String unit,
      required VoidCallback onType,
      required bool Function(int way) onStep}) {
    final l = AppLocalizations.of(c);
    Widget button(int way) => Expanded(
          child: Pressable(
            semanticLabel: way < 0
                ? (l?.activityLiveDecrease(label) ?? '$label down')
                : (l?.activityLiveIncrease(label) ?? '$label up'),
            onTap: () {
              HapticFeedback.selectionClick();
              onStep(way);
            },
            onHold: () => onStep(way),
            child: Container(
              height: 54,
              width: double.infinity,
              decoration: BoxDecoration(
                color: p.card2,
                borderRadius: BorderRadius.horizontal(
                  left: Radius.circular(way < 0 ? R.lg : S.x1),
                  right: Radius.circular(way > 0 ? R.lg : S.x1),
                ),
              ),
              child: Icon(way < 0 ? LucideIcons.minus : LucideIcons.plus,
                  size: 26, color: p.ink),
            ),
          ),
        );
    return Column(children: [
      Pressable(
        semanticLabel: '$label $value $unit'.trim(),
        onTap: () {
          HapticFeedback.selectionClick();
          onType();
        },
        child: ExcludeSemantics(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(value,
                    textScaler: _numberScale(c),
                    style: F.n60.copyWith(color: p.ink)),
                if (unit.isNotEmpty) ...[
                  const SizedBox(width: S.x1),
                  Text(unit, style: F.head.copyWith(color: p.ink2)),
                ],
              ],
            ),
          ),
        ),
      ),
      const SizedBox(height: S.x1),
      Row(children: [button(-1), const SizedBox(width: 3), button(1)]),
    ]);
  }

  /// Optional: nothing is chosen for you, and a second tap clears it.
  Widget _effort(BuildContext c, P p, AppLocalizations? l, bool big) {
    // Just "RPE", in the words of the language.
    final word =
        (l?.activitySummaryRpeValue(6) ?? 'RPE 6').replaceFirst('6', '').trim();
    final label = Text(word,
        style: F.body.copyWith(color: p.ink2, fontWeight: FontWeight.w600));
    final row = Row(children: [
      if (!big) ...[label, const SizedBox(width: S.x3)],
      for (var v = 6; v <= 10; v++) ...[
        if (v > 6) const SizedBox(width: S.x2),
        Expanded(
          child: Semantics(
            selected: entry.rpe == v,
            child: Pressable(
              semanticLabel: l?.activitySummaryRpeValue(v) ?? 'RPE $v',
              onTap: () => onChanged((
                kg: entry.kg,
                bodyweight: entry.bodyweight,
                reps: entry.reps,
                hold: entry.hold,
                rpe: entry.rpe == v ? null : v,
              )),
              child: Container(
                height: 46,
                width: double.infinity,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                    color: entry.rpe == v ? p.fill(C.purple) : p.card2,
                    borderRadius: R.rMd),
                child: ExcludeSemantics(
                  child: Text('$v',
                      textScaler: _numberScale(c),
                      style: F.head.copyWith(
                          color: entry.rpe == v ? p.inkOnFill : p.ink)),
                ),
              ),
            ),
          ),
        ),
      ],
    ]);
    return big
        ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            label,
            const SizedBox(height: S.x2),
            row,
          ])
        : row;
  }
}

/// A null value is bodyweight.
typedef _Typed = ({double? value});

/// Large keys for a typed number, and bodyweight where there is a weight.
class _NumberPad extends StatefulWidget {
  final String initial, unit;

  /// Null when bodyweight is no answer here (reps).
  final bool? bodyweight;

  /// The value to accept, or what is wrong with the text.
  final ({double? value, String? error}) Function(String text) check;
  const _NumberPad(
      {required this.initial,
      required this.unit,
      required this.check,
      this.bodyweight});

  @override
  State<_NumberPad> createState() => _NumberPadState();
}

class _NumberPadState extends State<_NumberPad> {
  late String text = widget.initial;
  late bool bodyweight = widget.bodyweight ?? false;

  /// The first key replaces the number that was there.
  bool fresh = true;
  String? error;

  void _key(String k) => setState(() {
        HapticFeedback.selectionClick();
        error = null;
        if (bodyweight) {
          bodyweight = false;
          fresh = true;
        }
        if (fresh) text = '';
        fresh = false;
        if (k.isEmpty) {
          if (text.isNotEmpty) text = text.substring(0, text.length - 1);
        } else if (text.length < 7 && !(k == '.' && text.contains('.'))) {
          text += k;
        }
      });

  void _done() {
    if (bodyweight) return Navigator.of(context).pop((value: null));
    final (:value, error: wrong) = widget.check(text);
    if (value == null) return setState(() => error = wrong);
    Navigator.of(context).pop((value: value));
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    Widget mode(String label, bool on, bool value) => Expanded(
          child: Semantics(
            selected: on,
            child: Pressable(
              onTap: () => setState(() {
                bodyweight = value;
                error = null;
              }),
              child: Container(
                constraints: const BoxConstraints(minHeight: S.tap),
                width: double.infinity,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                    color: on ? p.ink : p.card2, borderRadius: R.rMd),
                child: Text(label,
                    style: F.body.copyWith(
                        color: on ? p.bg : p.ink,
                        fontWeight: FontWeight.w600)),
              ),
            ),
          ),
        );
    Widget key(String k) => Expanded(
          child: k == '.' && widget.bodyweight == null
              ? const SizedBox()
              : Pressable(
                  semanticLabel: k.isEmpty ? uiText(c, 'Delete') : k,
                  onTap: () => _key(k),
                  child: Container(
                    height: 58,
                    width: double.infinity,
                    alignment: Alignment.center,
                    decoration:
                        BoxDecoration(color: p.card2, borderRadius: R.rMd),
                    child: k.isEmpty
                        ? Icon(LucideIcons.delete, size: 24, color: p.ink)
                        : ExcludeSemantics(
                            child: Text(k,
                                textScaler: _numberScale(c),
                                style: F.n24.copyWith(color: p.ink))),
                  ),
                ),
        );
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (widget.bodyweight != null)
        Row(children: [
          mode(widget.unit, !bodyweight, false),
          const SizedBox(width: S.x2),
          mode(uiText(c, 'Bodyweight'), bodyweight, true),
        ]),
      const SizedBox(height: S.x4),
      Semantics(
        liveRegion: true,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                  bodyweight
                      ? (l?.activityLiveBwAbbrev ?? 'BW')
                      : text.isEmpty
                          ? '0'
                          : text,
                  textScaler: _numberScale(c),
                  style: F.n60.copyWith(
                      color: text.isEmpty && !bodyweight ? p.ink3 : p.ink)),
              if (!bodyweight) ...[
                const SizedBox(width: S.x2),
                Text(widget.unit, style: F.head.copyWith(color: p.ink2)),
              ],
            ],
          ),
        ),
      ),
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: S.x6),
        child: error == null
            ? null
            : Text(error!,
                textAlign: TextAlign.center,
                style: F.cap.copyWith(
                    color: p.on(C.red), fontWeight: FontWeight.w600)),
      ),
      for (final row in const [
        ['1', '2', '3'],
        ['4', '5', '6'],
        ['7', '8', '9'],
        ['.', '0', ''],
      ])
        Padding(
          padding: const EdgeInsets.only(bottom: S.x2),
          child: Row(children: [
            for (final (i, k) in row.indexed) ...[
              if (i > 0) const SizedBox(width: S.x2),
              key(k),
            ],
          ]),
        ),
      const SizedBox(height: S.x1),
      BigButton(l?.actionDone ?? 'Done', color: C.purple, onTap: _done),
    ]);
  }
}

/// A set already logged, on the same pad it was logged with.
class _EditSet extends StatefulWidget {
  final LoggedSet set;
  final String title;
  final double step;
  const _EditSet(this.set, {required this.title, required this.step});

  @override
  State<_EditSet> createState() => _EditSetState();
}

class _EditSetState extends State<_EditSet> {
  late final _added = isAddedLoad(widget.set.exerciseKey);
  late _Entry entry = (
    kg: widget.set.loadKg ?? (_added ? 0 : 40),
    bodyweight: widget.set.loadKg == null,
    reps: widget.set.reps,
    hold: widget.set.isHold ? widget.set.holdSec : null,
    rpe: widget.set.rpe,
  );

  @override
  Widget build(BuildContext c) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.title, style: F.t2.copyWith(color: P.of(c).ink)),
          const SizedBox(height: S.x4),
          _SetPad(entry,
              step: widget.step,
              added: _added,
              onChanged: (e) => setState(() => entry = e)),
          const SizedBox(height: S.x5),
          Row(children: [
            Expanded(
              child: BigButton(uiText(c, 'Delete'),
                  icon: LucideIcons.trash2,
                  color: C.red,
                  soft: true, onTap: () async {
                if (await confirmDeleteSet(c) && c.mounted) {
                  Navigator.of(c).pop(const EditSetResult.delete());
                }
              }),
            ),
            const SizedBox(width: S.x3),
            Expanded(
              child: BigButton(AppLocalizations.of(c)?.actionSave ?? 'Save',
                  color: C.purple,
                  onTap: () => Navigator.of(c).pop(EditSetResult(
                        loadKg: entry.bodyweight ? null : entry.kg,
                        reps: entry.reps,
                        holdSec: entry.hold,
                        rpe: entry.rpe,
                      ))),
            ),
          ]),
        ],
      );
}

// ══════════════ SWIMMING — laps are counted, not measured ══════════════

class LiveSwim extends StatefulWidget {
  final Activity a;
  final LiveFeedSource? feed;
  final double? weightKg;
  final bool private;
  final SessionFinish? onFinish;
  const LiveSwim(this.a,
      {super.key,
      this.feed,
      this.weightKg,
      this.private = false,
      this.onFinish});

  @override
  State<LiveSwim> createState() => _LiveSwimState();
}

class _LiveSwimState extends State<LiveSwim> {
  int poolLen = 25;
  int stroke = 0;
  final lapAt = <int>[]; // elapsed seconds at each lap
  // Same instance until the laps change, so the clock tick skips the rows.
  LapRows? _rows;
  static const strokes = ['Free', 'Back', 'Breast', 'Fly'];
  static const pools = [20, 25, 33, 50];

  /// One lap per tap. A separate counter beside the timestamps is how this
  /// screen and the summary came to report different distances for the same
  /// swim.
  int get laps => lapAt.length;

  /// Seconds per lap, from the taps. The FIRST lap is measured from the start
  /// of the session; taking only the gaps between taps produced one time
  /// fewer than there were laps, and the summary — which counts these — then
  /// reported every swim one lap and one pool length short.
  ///
  /// Real units: the relative bar heights are derived from these on the way to
  /// the painter, not stored instead of them.
  List<int> get lapSecs => [
        for (var i = 0; i < lapAt.length; i++)
          lapAt[i] - (i == 0 ? 0 : lapAt[i - 1]),
      ];

  @override
  void initState() {
    super.initState();
    // Laps are counted by hand — nothing can recount them. Restore whatever
    // was tapped before this screen was rebuilt.
    final d = LiveDraft.current;
    if (d == null) return;
    for (final e in (d.data['lap_at'] as List? ?? const [])) {
      if (e is num) lapAt.add(e.toInt());
    }
    poolLen = (d.data['pool'] as num?)?.toInt() ?? poolLen;
    stroke = (d.data['stroke'] as num?)?.toInt() ?? stroke;
  }

  void _persist() {
    final d = LiveDraft.current;
    if (d == null) return;
    d.put('lap_at', List<int>.of(lapAt));
    d.put('pool', poolLen);
    d.put('stroke', stroke);
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    return LiveShell(
      widget.a,
      subtitle: l?.activityLivePoolSubtitle(
              poolLen, _strokeLabel(c, strokes[stroke]).toUpperCase()) ??
          '${poolLen}M POOL · ${strokes[stroke].toUpperCase()}',
      private: widget.private,
      weightKg: widget.weightKg,
      onFinish: widget.onFinish,
      result: (elapsed) => _baseResult(widget.a,
          widget.feed?.call() ?? LiveFeed.none, widget.weightKg, elapsed,
          widget.private,
          lapSecs: lapSecs,
          poolLengthM: poolLen,
          stroke: strokes[stroke]),
      body: (ctx, elapsed) {
        final p = P.of(ctx);
        final l = AppLocalizations.of(ctx);
        final f = widget.feed?.call() ?? LiveFeed.none;
        return Column(children: [
          const SizedBox(height: S.x5),
          bigNum(p, '${laps * poolLen}', 'm'),
          const SizedBox(height: S.x2),
          Text(
              l?.activityLiveLapsCount(laps, _strokeLabel(ctx, strokes[stroke])) ??
                  '$laps ${laps == 1 ? 'lap' : 'laps'} · ${strokes[stroke]}',
              style: F.body.copyWith(color: p.ink3)),
          const SizedBox(height: S.x6),
          statRow(p, [
            (clock(elapsed), l?.activityLiveTimeUnit ?? 'time'),
            if (laps > 0)
              (clock(elapsed ~/ laps), l?.activityLivePerLapUnit ?? 'per lap'),
            ..._commonStats(ctx, widget.a, f, widget.weightKg, elapsed),
          ].take(3).toList()),
          const SizedBox(height: S.x8),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            counterButton(p, LucideIcons.minus, p.ink,
                l?.activityLiveOneLapFewer ?? 'One lap fewer', () {
              if (lapAt.isEmpty) return;
              setState(() {
                lapAt.removeLast();
                _rows = null;
              });
              _persist();
            }),
            const SizedBox(width: S.x6),
            Pressable(
              semanticLabel: l?.activityLiveAddALap ?? 'Add a lap',
              onTap: () {
                HapticFeedback.mediumImpact();
                setState(() {
                  lapAt.add(elapsed);
                  _rows = null;
                });
                _persist();
              },
              child: Container(
                width: 110,
                height: 110,
                decoration: BoxDecoration(
                    color: p.fill(C.blue), shape: BoxShape.circle),
                child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(LucideIcons.plus, size: 30, color: p.inkOnFill),
                      Text(l?.activityLiveLapButtonLabel ?? 'LAP',
                          style: F.over.copyWith(color: p.inkOnFill)),
                    ]),
              ),
            ),
            const SizedBox(width: S.x6),
            counterButton(p, LucideIcons.repeat2, p.ink,
                l?.activityLiveChangeStroke ?? 'Change stroke', () {
              setState(() => stroke = (stroke + 1) % strokes.length);
              _persist();
            }),
          ]),
          const SizedBox(height: S.x6),
          Wrap(
              alignment: WrapAlignment.center,
              children: [
                for (final len in pools) ...[
                  Semantics(
                    selected: poolLen == len,
                    inMutuallyExclusiveGroup: true,
                    child: Pressable(
                    semanticLabel:
                        l?.activityLiveMetrePoolLabel(len) ?? '$len metre pool',
                    // locked once a lap is in: it rescales every counted lap
                    onTap: laps > 0
                        ? null
                        : () {
                            if (laps > 0) return;
                            setState(() => poolLen = len);
                            _persist();
                          },
                    child: Container(
                      margin: const EdgeInsets.symmetric(horizontal: S.x1),
                      padding: const EdgeInsets.symmetric(
                          horizontal: S.x3, vertical: S.x2),
                      decoration: BoxDecoration(
                          color:
                              poolLen == len ? p.wash(C.blue) : p.card2,
                          border: poolLen == len
                              ? Border.all(color: p.on(C.blue))
                              : null,
                          borderRadius: R.rPill),
                      child: Text(
                        '$len ${uiText(context, 'm')}',
                          style: F.cap.copyWith(
                              color: poolLen == len
                                  ? p.on(C.blue)
                                  : p.ink2)),
                    ),
                  )),
                ],
              ]),
          const SizedBox(height: S.x5),
          Builder(builder: (_) {
            final secs = lapSecs;
            if (secs.isEmpty) return const SizedBox.shrink();
            final valid = [for (final t in secs) if (t > 0) t];
            final fastest =
                valid.isEmpty ? null : valid.reduce((x, y) => x < y ? x : y);
            return Column(
                crossAxisAlignment: CrossAxisAlignment.start, children: [
              Semantics(
                header: true,
                child: Text(l?.activityLiveLapsChartTitle ?? 'Laps',
                    style: F.cap.copyWith(
                        color: p.ink, fontWeight: FontWeight.w600)),
              ),
              const SizedBox(height: S.x3),
              _rows ??= LapRows(secs, C.blue),
              if (fastest != null) ...[
                const SizedBox(height: S.x3),
                Text(
                    l?.activityLiveLapsFootnote(clock(fastest)) ??
                        'Fastest ${clock(fastest)} · bar length is speed '
                            'against it.',
                    style: F.cap.copyWith(color: p.ink3)),
              ],
            ]);
          }),
          const SizedBox(height: S.x5),
          LiveHeart(f),
        ]);
      },
    );
  }
}

// ══════════════ FLOW — poses are stepped, breath is paced ══════════════

class LiveFlow extends StatefulWidget {
  final Activity a;
  final LiveFeedSource? feed;
  final double? weightKg;
  final bool private;
  final SessionFinish? onFinish;
  const LiveFlow(this.a,
      {super.key,
      this.feed,
      this.weightKg,
      this.private = false,
      this.onFinish});

  @override
  State<LiveFlow> createState() => _LiveFlowState();
}

class _LiveFlowState extends State<LiveFlow>
    with SingleTickerProviderStateMixin {
  static const poses = [
    'Mountain', 'Forward fold', 'Plank', 'Warrior II', 'Triangle',
    'Chair', 'Pigeon', 'Bridge', 'Child\'s pose', 'Savasana',
  ];

  int pose = 0;

  /// The furthest pose this session actually reached.
  ///
  /// The record used to be `poses.sublist(0, pose + 1)` off the LIVE index,
  /// so stepping back to hold Bridge again deleted the two poses after it from
  /// a session in which they were done — and going back to Mountain at the end
  /// recorded '1 poses'.
  int reached = 0;
  int hold = 30;
  Timer? _hold;

  /// The breath ring's phase. Owned here, not by the painter, and it only
  /// runs while the platform allows animation — the ring is a pacer, so with
  /// motion off it simply rests open instead of looping invisibly.
  late final AnimationController breath =
      AnimationController(vsync: this, duration: Motion.breath)
        ..addStatusListener((s) {
          if (!mounted) return;
          if (s == AnimationStatus.completed) breath.reverse();
          if (s == AnimationStatus.dismissed) breath.forward();
        });

  @override
  void initState() {
    super.initState();
    pose = (LiveDraft.current?.data['pose'] as num?)?.toInt() ?? 0;
    reached = (LiveDraft.current?.data['pose_max'] as num?)?.toInt() ?? pose;
    // No `setState`: this body follows the shell's clock, which already
    // rebuilds it once a second, so the wrapper only bought a second rebuild
    // of the same subtree at the same rate.
    //
    // WHICH IS WHY THE PAUSE CHECK IS HERE. A paused session stops advancing
    // `elapsedSec`, so the shell stops repainting — and a hold that kept
    // counting behind a frozen screen would sit there wrong and then jump on
    // resume. It is a pacer for a pose being held; a paused session is not
    // holding anything.
    _hold = Timer.periodic(Motion.tick, (_) {
      if (!mounted || LiveDraft.current?.pausedAt != null) return;
      hold = hold > 0 ? hold - 1 : 30;
    });
  }

  /// Where in the sequence the session is. The hold countdown is not saved —
  /// it is a pacer, and restarting it on resume is honest.
  void _go(int to) {
    setState(() {
      final next = to.clamp(0, poses.length - 1);
      if (next == pose) return;
      pose = next;
      if (pose > reached) reached = pose;
      hold = 30;
    });
    LiveDraft.current?.put('pose', pose);
    LiveDraft.current?.put('pose_max', reached);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Both directions. The gate used to guard only the START, so turning
    // reduced motion on mid-session left the ring looping anyway — and there is
    // no way to turn it back off from inside a yoga flow.
    final on = Motion.enabled(context);
    if (on && !breath.isAnimating) {
      breath.forward();
    } else if (!on && breath.isAnimating) {
      breath.stop();
    }
  }

  @override
  void dispose() {
    _hold?.cancel();
    breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    return LiveShell(
      widget.a,
      subtitle: l?.activityLivePoseOf(pose + 1, poses.length) ??
          'POSE ${pose + 1} OF ${poses.length}',
      private: widget.private,
      weightKg: widget.weightKg,
      onFinish: widget.onFinish,
      result: (elapsed) => _baseResult(widget.a,
          widget.feed?.call() ?? LiveFeed.none, widget.weightKg, elapsed,
          widget.private,
          // Never stepped through the sequence = no poses we know of, not
          // one 'Mountain' nobody did.
          poses: reached == 0 ? const [] : poses.sublist(0, reached + 1)),
      body: (ctx, elapsed) {
        final p = P.of(ctx);
        final l = AppLocalizations.of(ctx);
        final f = widget.feed?.call() ?? LiveFeed.none;
        return Column(children: [
          const SizedBox(height: S.x4),
          _spokenTime(l, elapsed, bigNum(p, clock(elapsed), '')),
          const SizedBox(height: S.x6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(S.x4),
            decoration: BoxDecoration(
                borderRadius: R.rXl, color: p.wash(C.teal)),
            child: Column(children: [
              Stack(alignment: Alignment.center, children: [
                RepaintBoundary(child: AnimatedBuilder(
                  animation: breath,
                  // Through `animate`, or reduced motion draws the pacer
                  // PERMANENTLY COLLAPSED: `forward()` never runs, the value
                  // stays 0, and `BreathRing` bottoms out at 55% of its radius.
                  // Reduced motion made the ring wrong, not still.
                  builder: (_, _) => CustomPaint(
                      size: const Size(170, 170),
                      painter: BreathRing(
                          animate(ctx, Curves.easeInOut.transform(breath.value)),
                          p.on(C.teal))),
                )),
                Icon(LucideIcons.personStanding,
                    size: 46, color: p.on(C.teal)),
              ]),
              // Under the ring: a pose's name is wider than its inside.
              Text(_poseLabel(ctx, poses[pose]),
                  textAlign: TextAlign.center,
                  style: F.t2.copyWith(color: p.ink)),
              const SizedBox(height: S.x1),
              Text(l?.activityLiveHoldTime(clock(hold)) ??
                  'Hold · ${clock(hold)}',
                  textAlign: TextAlign.center,
                  style: F.cap.copyWith(color: p.on(C.teal))),
            ]),
          ),
          const SizedBox(height: S.x4),
          Row(children: [
            Expanded(
              child: BigButton(l?.activityLivePreviousPose ?? 'Previous pose',
                  icon: LucideIcons.chevronLeft,
                  color: C.teal,
                  soft: true,
                  onTap: pose == 0 ? null : () => _go(pose - 1)),
            ),
            const SizedBox(width: S.x3),
            Expanded(
              child: BigButton(l?.activityLiveNextPose ?? 'Next pose',
                  icon: LucideIcons.chevronRight,
                  color: C.teal,
                  onTap: pose == poses.length - 1 ? null : () => _go(pose + 1)),
            ),
          ]),
          const SizedBox(height: S.x5),
          Row(
            children: List.generate(
                poses.length,
                (i) => Expanded(
                      child: Container(
                        margin: EdgeInsets.only(
                            right: i == poses.length - 1 ? 0 : 3),
                        height: 5,
                        decoration: BoxDecoration(
                            color: i <= pose ? p.on(C.teal) : p.track,
                            borderRadius: R.rPill),
                      ),
                    )),
          ),
          const SizedBox(height: S.x6),
          LiveHeart(f),
        ]);
      },
    );
  }
}

// ══════════════ MATCH — the score is the parameter ══════════════

class LiveMatch extends StatefulWidget {
  final Activity a;
  final LiveFeedSource? feed;
  final double? weightKg;
  final bool private;
  final SessionFinish? onFinish;
  const LiveMatch(this.a,
      {super.key,
      this.feed,
      this.weightKg,
      this.private = false,
      this.onFinish});

  @override
  State<LiveMatch> createState() => _LiveMatchState();
}

class _LiveMatchState extends State<LiveMatch> {
  int me = 0, them = 0;
  final sets = <(int, int)>[];

  @override
  void initState() {
    super.initState();
    // The score is typed, so it restores with the session. Stored flat —
    // [me, them, me, them, …] — because JSON has no tuples.
    final d = LiveDraft.current;
    if (d == null) return;
    final v = [
      for (final e in (d.data['score'] as List? ?? const []))
        if (e is num) e.toInt(),
    ];
    for (var i = 0; i + 1 < v.length; i += 2) {
      sets.add((v[i], v[i + 1]));
    }
    me = (d.data['me'] as num?)?.toInt() ?? 0;
    them = (d.data['them'] as num?)?.toInt() ?? 0;
  }

  /// Change the score and bank it in the same breath.
  void _score(VoidCallback change) {
    setState(change);
    _persist();
  }

  /// Every point and every closed set, the moment it is entered.
  void _persist() {
    final d = LiveDraft.current;
    if (d == null) return;
    d.put('score', [for (final s in sets) ...[s.$1, s.$2]]);
    d.put('me', me);
    d.put('them', them);
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    return LiveShell(
      widget.a,
      subtitle: l?.activityLiveMatchSetSubtitle(sets.length + 1) ??
          'SET ${sets.length + 1}',
      private: widget.private,
      weightKg: widget.weightKg,
      onFinish: widget.onFinish,
      result: (elapsed) => _baseResult(widget.a,
          widget.feed?.call() ?? LiveFeed.none, widget.weightKg, elapsed,
          widget.private,
          gameScore: [...sets, if (me > 0 || them > 0) (me, them)]),
      body: (ctx, elapsed) {
        final p = P.of(ctx);
        final l = AppLocalizations.of(ctx);
        final f = widget.feed?.call() ?? LiveFeed.none;
        return Column(children: [
          const SizedBox(height: S.x4),
          _spokenTime(l, elapsed, bigNum(p, clock(elapsed), '')),
          const SizedBox(height: S.x6),
          Row(children: [
            Expanded(
                child: _side(ctx, p, l?.activityLiveYouLabel ?? 'YOU', me,
                    p.on(widget.a.color),
                    () => _score(() => me++),
                    () => _score(() => me = (me - 1).clamp(0, 99)))),
            Container(width: 1, height: 120, color: p.line),
            Expanded(
                child: _side(ctx, p, l?.activityLiveOpponentLabel ?? 'OPPONENT',
                    them, p.ink2,
                    () => _score(() => them++),
                    () => _score(() => them = (them - 1).clamp(0, 99)))),
          ]),
          const SizedBox(height: S.x5),
          BigButton(l?.activityLiveEndSet ?? 'End set',
              color: widget.a.color,
              soft: true,
              // An empty board has no set in it.
              onTap: me == 0 && them == 0
                  ? null
                  : () => _score(() {
                        sets.add((me, them));
                        me = 0;
                        them = 0;
                      })),
          if (sets.isNotEmpty && me == 0 && them == 0) ...[
            const SizedBox(height: S.x3),
            BigButton(l?.activityLiveReopenSet ?? 'Reopen last set',
                icon: LucideIcons.undo2,
                color: widget.a.color,
                soft: true,
                onTap: () => _score(() {
                      final last = sets.removeLast();
                      me = last.$1;
                      them = last.$2;
                    })),
          ],
          const SizedBox(height: S.x5),
          if (sets.isNotEmpty) ...[
            Align(
                alignment: Alignment.centerLeft,
                child: Text(l?.activityLiveSetsListHeader ?? 'SETS',
                    style: F.over.copyWith(color: p.ink3))),
            const SizedBox(height: S.x3),
            Surface(
              pad: const EdgeInsets.symmetric(horizontal: S.x4),
              child: Column(children: [
                for (var i = 0; i < sets.length; i++) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: S.x3),
                    child: Row(children: [
                      Expanded(
                          child: Text(
                              l?.activityLiveSetNumber(i + 1) ?? 'Set ${i + 1}',
                              style: F.body.copyWith(color: p.ink3))),
                      Text('${sets[i].$1} — ${sets[i].$2}',
                          style: F.n17.copyWith(
                              color: sets[i].$1 > sets[i].$2
                                  ? p.on(widget.a.color)
                                  : p.ink3)),
                    ]),
                  ),
                  if (i < sets.length - 1) Divider(color: p.line, height: 1),
                ],
              ]),
            ),
            const SizedBox(height: S.x5),
          ],
          LiveHeart(f),
        ]);
      },
    );
  }

  Widget _side(BuildContext c, P p, String label, int v, Color col,
      VoidCallback up, VoidCallback down) {
    final l = AppLocalizations.of(c);
    return Column(children: [
        Text(label, style: F.over.copyWith(color: p.ink3)),
        const SizedBox(height: S.x3),
        Pressable(
          semanticLabel: l?.activityLivePointLabel(label) ?? '$label point',
          onTap: () {
            HapticFeedback.mediumImpact();
            up();
          },
          child: Text('$v', style: F.n48.copyWith(color: col)),
        ),
        const SizedBox(height: S.x3),
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          counterButton(p, LucideIcons.minus, p.ink2,
              l?.activityLiveDecrease(label) ?? '$label down', down,
              size: 40),
          const SizedBox(width: S.x3),
          counterButton(p, LucideIcons.plus, col,
              l?.activityLiveIncrease(label) ?? '$label up', up, size: 40),
        ]),
      ]);
  }
}

// ══════════════ INTERVAL — the rounds run themselves ══════════════

/// True when `liveFor` renders this activity as a [LiveMeasured] session — the
/// only archetypes that can host the [IntervalOverlay]. Mirrors the switch in
/// [liveFor] exactly, so "the setup screen offers intervals" and "the live
/// screen actually runs them" can never disagree (a toggle that does nothing is
/// the AGENTS.md §4.1 honesty trap). Interval sports run the full-screen
/// [LiveInterval], not the overlay, so they are excluded here.
bool intervalOverlayAvailable(Activity a) => switch (archOf(a)) {
      Arch.route || Arch.journey || Arch.basic => true,
      Arch.flow => thermalActivities.contains(a.name),
      _ => false, // strength, laps, match, interval
    };

/// The strength log as [LiveDraft.data] keeps it; [loggedSetsFromDraft] reads
/// it back.
List<Map<String, Object?>> loggedSetsToDraft(List<LoggedSet> sets) => [
      for (final s in sets)
        {
          'k': s.exerciseKey,
          'reps': s.reps,
          'kg': s.loadKg,
          'rpe': s.rpe,
          'rest': s.restSec,
          'hold': s.holdSec,
          'note': s.note,
          'at': s.at.millisecondsSinceEpoch,
        },
    ];

/// The strength log as the live screen wrote it to [LiveDraft.data].
List<LoggedSet> loggedSetsFromDraft(Object? saved) => [
      if (saved is List)
        for (final e in saved)
          if (e is Map && e['k'] is String)
            LoggedSet(
              e['k'] as String,
              (e['reps'] as num?)?.toInt() ?? 0,
              loadKg: (e['kg'] as num?)?.toDouble(),
              rpe: (e['rpe'] as num?)?.toInt(),
              restSec: (e['rest'] as num?)?.toInt(),
              holdSec: (e['hold'] as num?)?.toInt(),
              note: (e['note'] as String?) ?? '',
              at: DateTime.fromMillisecondsSinceEpoch(
                  (e['at'] as num?)?.toInt() ?? 0),
            ),
    ];

/// The work/rest state machine behind interval sessions, shared by the
/// full-screen [LiveInterval] and the [IntervalOverlay] that rides on a
/// measured/route session. ONE engine so a run's intervals and a dedicated
/// HIIT session can never drift (AGENTS.md §8: one source per concern).
class IntervalEngine {
  IntervalEngine(
      {required this.workSec, required this.restSec, required this.rounds});

  final int workSec;
  final int restSec;

  /// How many pips the row starts with, NOT a cap: nothing stops the timer at
  /// this round, so a session that keeps going simply grows the row.
  final int rounds;

  int round = 1;
  late int left = workSec;
  bool work = true;
  final done = <IntervalRound>[];

  /// Heart-rate samples taken during the CURRENT round, so each finished round
  /// carries a real mean rather than the reading on screen when it ended.
  final _roundHr = <int>[];

  /// The session second this engine has run up to. Trails the session clock
  /// when ticks were delayed, and a restore makes up the difference.
  int? _at;

  /// Restore mid-session state from the blob [toDraft] wrote (a resume or a
  /// relaunch after a kill). [elapsed] is the session clock now: the seconds
  /// that passed with no screen to tick them are run here, without cues.
  void restore(Object? saved, {int? elapsed}) {
    _at = elapsed;
    if (saved is! Map) return;
    round = (saved['round'] as num?)?.toInt() ?? round;
    work = saved['work'] != false;
    left = (saved['left'] as num?)?.toInt() ?? left;
    for (final h in (saved['hr'] as List?) ?? const []) {
      if (h is num) _roundHr.add(h.toInt());
    }
    done.addAll(roundsFromDraft(saved));
    final at = (saved['at'] as num?)?.toInt();
    if (at == null || elapsed == null) return;
    _at = at;
    for (var i = at; i < elapsed; i++) {
      tick(null);
    }
  }

  /// One second of the running clock. [hr] is this tick's reading, added to the
  /// round mean when positive. Returns true when the phase just flipped — the
  /// caller then buzzes, gives haptic feedback and announces the new phase.
  /// Callers MUST NOT tick while the session is paused.
  bool tick(int? hr) {
    final at = _at;
    if (at != null) _at = at + 1;
    if (hr != null && hr > 0) _roundHr.add(hr);
    // Flip on the tick that reaches zero: a 45 s phase is 45 ticks, not 45 plus
    // a second parked on 00:00.
    if (--left > 0) return false;
    if (work) {
      work = false;
      left = restSec;
    } else {
      done.add(IntervalRound(workSec, restSec, avgHr: _roundAvgHr));
      _roundHr.clear();
      work = true;
      left = workSec;
      // UNCAPPED. `done` is unconditional and the timer never stops at the
      // configured round count: [rounds] is the pip row's floor, not a limit.
      round++;
    }
    return true;
  }

  /// One timer callback: [tick], after any seconds up to [elapsed] (the session
  /// clock) that a suspended app never ticked. Those have no reading. Returns
  /// true when a phase flipped, once however many did.
  bool advance(int? hr, int? elapsed) {
    var flipped = false;
    if (elapsed != null) {
      while (_at != null && _at! + 1 < elapsed) {
        if (tick(null)) flipped = true;
      }
    }
    return tick(hr) || flipped;
  }

  int? get _roundAvgHr => _roundHr.isEmpty
      ? null
      : (_roundHr.reduce((x, y) => x + y) / _roundHr.length).round();

  /// The rounds of a session finished right now: [done], plus the current one
  /// when its work is over, with the rest taken so far.
  List<IntervalRound> get finished => [
        ...done,
        if (!work) IntervalRound(workSec, restSec - left, avgHr: _roundAvgHr),
      ];

  /// Pips to draw: at least [rounds], more once the session has done more.
  int get pips => round > rounds ? round : rounds;

  /// [elapsed] stamps an engine that was never restored.
  Map<String, Object?> toDraft({int? elapsed}) => {
        'at': ?(_at ?? elapsed),
        'round': round,
        'work': work,
        'left': left,
        'hr': _roundHr,
        'done': [
          for (final x in done) [x.workSec, x.restSec, x.avgHr]
        ],
      };

  /// The rounds banked so far, decoded from the draft blob. [restore] reads
  /// them back here.
  static List<IntervalRound> roundsFromDraft(Object? saved) {
    final out = <IntervalRound>[];
    if (saved is! Map) return out;
    for (final x in (saved['done'] as List?) ?? const []) {
      if (x is! List || x.length < 2) continue;
      out.add(IntervalRound((x[0] as num).toInt(), (x[1] as num).toInt(),
          avgHr: (x.length > 2 ? x[2] as num? : null)?.toInt()));
    }
    return out;
  }
}

/// A phase just flipped: buzz the band (best effort, never awaited), give
/// haptic feedback and announce the NEW phase. Shared by [LiveInterval] and
/// [IntervalOverlay] so the cue is identical on both. After the flip
/// [engine.work] is the phase just entered.
void _onFlip(IntervalEngine engine, BuildContext context,
    Future<void> Function()? buzz, bool? buzzOn) {
  HapticFeedback.mediumImpact();
  // The planned rounds are done; the timer keeps going.
  final planDone = engine.work && engine.round == engine.rounds + 1;
  // The phone is in a pocket mid-interval: the band is the cue that reaches you.
  if (buzz != null && (buzzOn ?? Prefs.getBool(Prefs.intervalBuzz, true))) {
    unawaited(buzz().catchError((_) {}));
    // A second buzz, far enough from the first to be felt as two.
    if (planDone) {
      final d = LiveDraft.current;
      unawaited(Future.delayed(Motion.secondBuzz, () async {
        // Paused, finishing or finished since: nothing left to signal.
        if (!identical(LiveDraft.current, d) ||
            d?.pausedAt != null ||
            LiveShellState._finishers > 0) {
          return;
        }
        await buzz();
      }).catchError((_) {}));
    }
  }
  // No "rest over" clip on that flip: it would say carry on.
  if (!planDone && liveCueAllowed()) {
    unawaited(VoiceCues.say(engine.work ? 'rest_over' : 'rest'));
  }
  final l = AppLocalizations.of(context);
  say(
      context,
      planDone
          ? (l?.activityLiveAllRoundsDone ?? 'All rounds done')
          : engine.work
              ? (l?.activityLiveWorkWord ?? 'Work')
              : (l?.activityLiveRestWord ?? 'Rest'));
}

String _roundLabel(AppLocalizations? l, IntervalEngine e) => e.round > e.rounds
    ? (l?.activityLiveRoundLabel(e.round) ?? 'ROUND ${e.round}')
    : (l?.activityLiveRoundOfLabel(e.round, e.rounds) ??
        'ROUND ${e.round} OF ${e.rounds}');

class LiveInterval extends StatefulWidget {
  final Activity a;
  final LiveFeedSource? feed;
  final double? weightKg;
  final bool private;
  final SessionFinish? onFinish;

  /// A buzz on the band at every phase change, when [Prefs.intervalBuzz] is on.
  final Future<void> Function()? buzz;

  /// Chosen on the setup screen (defaults match the old hardcoded values —
  /// nothing to migrate for a draft that predates this).
  final int workSec;
  final int restSec;
  final int rounds;

  /// This session's buzz switch, as chosen on setup. Null reads
  /// [Prefs.intervalBuzz], so the choice never depends on storage having saved.
  final bool? buzzOn;
  const LiveInterval(this.a,
      {super.key,
      this.feed,
      this.weightKg,
      this.private = false,
      this.onFinish,
      this.buzz,
      this.workSec = 45,
      this.restSec = 30,
      this.rounds = 8,
      this.buzzOn});

  @override
  State<LiveInterval> createState() => _LiveIntervalState();
}

class _LiveIntervalState extends State<LiveInterval> {
  // The round position lives on the draft with the session clock it was
  // written at, so a minimise is caught up on return. No cues while away.
  late final _engine = IntervalEngine(
      workSec: widget.workSec, restSec: widget.restSec, rounds: widget.rounds);
  Timer? _t;
  // Bumped per engine tick: only the body follows it, not the whole screen.
  final _ticked = ValueNotifier<int>(0);
  // The session these rounds belong to. It can end elsewhere while a dialog
  // holds the screen open, and the rounds end with it.
  final _host = LiveDraft.current;

  @override
  void initState() {
    super.initState();
    _engine.restore(_host?.data['interval'], elapsed: _host?.elapsedSec);
    _t = Timer.periodic(Motion.tick, (_) {
      if (!mounted) return;
      if (_host != null && !identical(LiveDraft.current, _host)) {
        _t?.cancel();
        return;
      }
      // PAUSE STOPS THE INTERVAL ENGINE. Without this the countdown kept
      // running while the session was paused: it buzzed and announced
      // "Work"/"Rest" at a phone in your pocket, advanced the round pips, and
      // BANKED IntervalRounds you never performed — so a five-minute pause
      // wrote four rounds of 45 s work into the summary while the elapsed
      // clock, which does subtract pauses, said the session was shorter than
      // the rounds it listed.
      //
      // The heart-rate sample is skipped too: readings taken while you stand
      // still would drag the round's mean down toward resting.
      if (LiveDraft.current?.pausedAt != null) return;
      final flipped =
          _engine.advance(widget.feed?.call().hr, _host?.elapsedSec);
      if (flipped) _onFlip(_engine, context, widget.buzz, widget.buzzOn);
      _ticked.value++;
      // Phase flips and every fifth second: a kill replays at most 4 s, and
      // the whole draft is not re-encoded and written on every tick.
      if (flipped || _engine.left % 5 == 0) {
        _persist();
      }
    });
  }

  void _persist() =>
      _host?.put('interval', _engine.toDraft(elapsed: _host.elapsedSec));

  @override
  void dispose() {
    _t?.cancel();
    _persist();
    _ticked.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    return LiveShell(
      widget.a,
      subtitle: l?.activityLiveIntervalSubtitle(widget.workSec, widget.restSec) ??
          '${widget.workSec} S WORK · ${widget.restSec} S REST',
      private: widget.private,
      weightKg: widget.weightKg,
      onFinish: widget.onFinish,
      result: (elapsed) => _baseResult(widget.a,
          widget.feed?.call() ?? LiveFeed.none, widget.weightKg, elapsed,
          widget.private,
          rounds: _engine.finished),
      body: (_, elapsed) => ValueListenableBuilder<int>(
          valueListenable: _ticked,
          builder: (ctx, _, _) {
        final p = P.of(ctx);
        final l = AppLocalizations.of(ctx);
        final f = widget.feed?.call() ?? LiveFeed.none;
        final work = _engine.work;
        final round = _engine.round;
        final left = _engine.left;
        final col = work ? C.red : C.teal;
        final pips = _engine.pips;
        return Column(children: [
          const SizedBox(height: S.x5),
          Text(_roundLabel(l, _engine),
              style: F.over.copyWith(color: p.ink3)),
          const SizedBox(height: S.x4),
          Text(clock(left), style: F.n48.copyWith(color: p.on(col))),
          const SizedBox(height: S.x2),
          Text(
              (work
                      ? (l?.activityLiveWorkWord ?? 'Work')
                      : (l?.activityLiveRestWord ?? 'Rest'))
                  .toUpperCase(),
              style: F.t2.copyWith(color: p.on(col), letterSpacing: 3)),
          const SizedBox(height: S.x5),
          ClipRRect(
            borderRadius: R.rPill,
            child: LinearProgressIndicator(
                value: left / (work ? widget.workSec : widget.restSec),
                minHeight: 10,
                backgroundColor: p.track,
                valueColor: AlwaysStoppedAnimation(p.on(col))),
          ),
          const SizedBox(height: S.x6),
          Surface(
            child: Row(children: [
              Text(l?.activityLiveNextLabel ?? 'NEXT',
                  style: F.over.copyWith(color: p.ink3)),
              const Spacer(),
              Text(
                  work
                      ? (l?.activityLiveNextRest(clock(widget.restSec)) ??
                          'Rest · ${clock(widget.restSec)}')
                      : (l?.activityLiveNextWork(clock(widget.workSec)) ??
                          'Work · ${clock(widget.workSec)}'),
                  style: F.body
                      .copyWith(color: p.ink, fontWeight: FontWeight.w600)),
            ]),
          ),
          const SizedBox(height: S.x5),
          Row(
            children: List.generate(
                pips,
                (i) => Expanded(
                      child: Container(
                        margin:
                            EdgeInsets.only(right: i == pips - 1 ? 0 : 4),
                        height: 6,
                        decoration: BoxDecoration(
                            color: i < round ? p.on(C.red) : p.track,
                            borderRadius: R.rPill),
                      ),
                    )),
          ),
          const SizedBox(height: S.x6),
          statRow(p, _commonStats(ctx, widget.a, f, widget.weightKg, elapsed)),
          const SizedBox(height: S.x6),
          LiveHeart(f),
        ]);
      }),
    );
  }
}

/// The interval engine running as an OVERLAY on a measured/route session —
/// what "Add intervals" turns on for a run or a ride. It runs the exact same
/// [IntervalEngine] (timer, phase flip, band buzz, round banking, draft
/// persistence) as the full-screen [LiveInterval], but renders a compact
/// work/rest card instead of taking over the screen, so the host keeps drawing
/// its duration, distance, route and HR. Rounds are persisted to the draft and
/// the host reads them back into its summary via [IntervalEngine.restore].
class IntervalOverlay extends StatefulWidget {
  final LiveFeedSource? feed;
  final Future<void> Function()? buzz;
  final bool? buzzOn;
  final int workSec;
  final int restSec;
  final int rounds;
  const IntervalOverlay(
      {super.key,
      this.feed,
      this.buzz,
      this.buzzOn,
      required this.workSec,
      required this.restSec,
      required this.rounds});

  @override
  State<IntervalOverlay> createState() => _IntervalOverlayState();
}

class _IntervalOverlayState extends State<IntervalOverlay> {
  late final _engine = IntervalEngine(
      workSec: widget.workSec, restSec: widget.restSec, rounds: widget.rounds);
  Timer? _t;
  // The session that owns this overlay. Null for a no-host preview, which
  // keeps ticking; a host that ends (wrist toggle, stop) takes the overlay's
  // countdown, haptics and band cues with it.
  final _host = LiveDraft.current;

  @override
  void initState() {
    super.initState();
    _engine.restore(_host?.data['interval'], elapsed: _host?.elapsedSec);
    // Written back at once: Finish reads the draft, and a paused overlay
    // never ticks to save the rounds it just caught up.
    _host?.put('interval', _engine.toDraft(elapsed: _host.elapsedSec));
    _t = Timer.periodic(Motion.tick, (_) {
      if (!mounted) return;
      if (_host != null && !identical(LiveDraft.current, _host)) {
        _t?.cancel();
        return;
      }
      // Pause stops the engine — same reason as LiveInterval: never bank or buzz
      // rounds the user never performed. The host's elapsed clock also pauses.
      if (LiveDraft.current?.pausedAt != null) return;
      final flipped =
          _engine.advance(widget.feed?.call().hr, _host?.elapsedSec);
      if (flipped) _onFlip(_engine, context, widget.buzz, widget.buzzOn);
      setState(() {});
      if (flipped || _engine.left % 5 == 0) {
        _host?.put('interval', _engine.toDraft(elapsed: _host.elapsedSec));
      }
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    _host?.put('interval', _engine.toDraft(elapsed: _host.elapsedSec));
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final work = _engine.work;
    final col = work ? C.red : C.teal;
    return Surface(
      child: Column(children: [
        Row(children: [
          Text(_roundLabel(l, _engine),
              style: F.over.copyWith(color: p.ink3)),
          const Spacer(),
          Text(
              (work
                      ? (l?.activityLiveWorkWord ?? 'Work')
                      : (l?.activityLiveRestWord ?? 'Rest'))
                  .toUpperCase(),
              style: F.over.copyWith(color: p.on(col), letterSpacing: 2)),
        ]),
        const SizedBox(height: S.x2),
        Text(clock(_engine.left), style: F.n24.copyWith(color: p.on(col))),
        const SizedBox(height: S.x3),
        ClipRRect(
          borderRadius: R.rPill,
          child: LinearProgressIndicator(
              value: _engine.left / (work ? widget.workSec : widget.restSec),
              minHeight: 8,
              backgroundColor: p.track,
              valueColor: AlwaysStoppedAnimation(p.on(col))),
        ),
      ]),
    );
  }
}

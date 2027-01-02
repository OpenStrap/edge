// Set the session up, then start it.
//
// One screen, and only the decisions this activity can honour: the GPS row is
// not offered to an indoor bike. The privacy toggle is offered to everything
// and defaults on for the entries that carry `private` — same posture Apple
// Health takes, and the copy says exactly what it does.
//
// THERE IS NO GOAL PICKER. There used to be — Open / Time / Distance /
// Calories, with a minutes stepper under Time — and not one of the four
// reached the session: `LiveDraft` has no goal field, no live screen mentions
// a target, and nothing alerts when one is met. Its only real effect was that
// the calorie line quoted '45 min', a duration the user had not chosen and
// could not see anywhere else on the screen. A control that changes nothing is
// not a simpler control, it is a promise. The estimate is a RATE now, on the
// same thirty-minute basis the picker's rows use, so the two screens compare.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../../state/prefs.dart';
import '../grammar.dart';
import '../screens/home_screen.dart' show unitsOf;
import '../theme.dart';
import 'catalogue.dart';
import 'exercise_icon.dart';
import 'favorites.dart';
import 'ghost.dart';
import 'live.dart';
import 'routine_sheet.dart';
import 'routines.dart';
import 'summary.dart'
    show Arch, archOf, carriedWeightStepper, stepStrengthLoad;

/// The window the calorie estimate is quoted over — the same one
/// [ActivityRow] uses in the picker, so a row and this screen agree.
const _estimateMin = 30;

class ActivitySetup extends StatefulWidget {
  final Activity a;
  final double? weightKg;

  /// The app behind the screen — the feed, the session lifecycle, the band's
  /// real connection state and the user's own lifting history.
  final ActivityHost host;

  const ActivitySetup(
    this.a, {
    super.key,
    this.weightKg,
    this.host = ActivityHost.none,
  });

  @override
  State<ActivitySetup> createState() => _ActivitySetupState();
}

/// The plans people actually run, as (work s, rest s, rounds).
const kIntervalPresets = <(int, int, int)>[
  (20, 10, 8), // the 4-minute classic
  (30, 30, 10),
  (60, 60, 10),
  (240, 180, 4), // four long efforts
];

/// A stored "work,rest,rounds", or null for anything the steppers could not
/// have produced (so a corrupt or hand-edited value never opens a 0 s phase).
(int, int, int)? parseIntervalPlan(String s) {
  final p = s.split(',').map(int.tryParse).toList();
  if (p.length != 3 || p.contains(null)) return null;
  final (w, r, n) = (p[0]!, p[1]!, p[2]!);
  return w >= 5 && w <= 999 && r >= 5 && r <= 999 && n >= 1 && n <= 99
      ? (w, r, n)
      : null;
}

class _ActivitySetupState extends State<ActivitySetup> {
  late bool private = widget.a.private;

  /// Whether this session runs as work/rest intervals. On by default for a
  /// sport that IS intervals (HIIT, Jump rope); opt-in for anything else, so
  /// you can overlay rounds on a run or a ride without it being its own sport
  /// (requested). Everything below reads this flag, not the track.
  late bool _interval = widget.a.track == Track.interval;

  // Interval config — read whenever [_interval] is on, whatever the track.
  // Defaults match the old
  // hardcoded 45/30/8 CrossFit assumption, which every interval activity
  // (Jump rope, Kettlebell, HIIT, Circuit training too) used to be stuck
  // with regardless of what it actually was.
  int _workSec = 45;
  int _restSec = 30;
  int _rounds = 8;

  /// The past run to race, when the user picked one (route activities only).
  GhostCandidate? _ghost;
  bool _ghostBuzz = Prefs.getBool(Prefs.ghostBuzz, true);

  /// Only a measured, routed activity can race a ghost, and only when the
  /// host can read old routes.
  bool get _canGhost =>
      widget.a.gps &&
      (archOf(widget.a) == Arch.route || archOf(widget.a) == Arch.journey) &&
      widget.host.ghostCandidates != null;

  Future<void> _pickGhost() async {
    final load = widget.host.ghostCandidates;
    if (load == null) return;
    final r = await pickGhost(context,
        typeKey: widget.a.typeKey, load: load, selectedId: _ghost?.id);
    if (r != null && mounted) setState(() => _ghost = r.picked);
  }

  /// The weight carried, in kg — only read for [loadCarried] activities. Opens
  /// on the last one used; zero is "not entered" and is never stored.
  double _packKg =
      double.tryParse(Prefs.getString(Prefs.loadCarriedLast, '')) ?? 0;

  /// Buzz the band at every work/rest change (see [Prefs.intervalBuzz]).
  bool _buzz = Prefs.getBool(Prefs.intervalBuzz, true);

  static bool _canFavoriteFor(ActivitySetup w) =>
      w.host.onStart != null && activityByName(w.a.typeKey) != null;

  bool get _canFavorite => _canFavoriteFor(widget);

  void _onFavorites() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    if (_canFavorite) {
      FavoriteActivities.instance.addListener(_onFavorites);
    }
    // Open where the last interval session left off.
    final last = parseIntervalPlan(Prefs.getString(Prefs.intervalLast, ''));
    if (last != null) {
      _workSec = last.$1;
      _restSec = last.$2;
      _rounds = last.$3;
    }
  }

  @override
  void didUpdateWidget(ActivitySetup oldWidget) {
    super.didUpdateWidget(oldWidget);
    final was = _canFavoriteFor(oldWidget);
    final now = _canFavorite;
    if (was != now) {
      if (now) {
        FavoriteActivities.instance.addListener(_onFavorites);
      } else {
        FavoriteActivities.instance.removeListener(_onFavorites);
      }
    }
  }

  @override
  void dispose() {
    if (_canFavorite) {
      FavoriteActivities.instance.removeListener(_onFavorites);
    }
    super.dispose();
  }

  bool _starting = false;
  bool _refused = false;
  bool _resuming = false;

  late List<Routine> _routines =
      archOf(widget.a) == Arch.strength ? loadRoutines() : const [];

  /// The routine Start will open on. Null is a free session, the default.
  int? _picked;

  Future<void> _editRoutine(int i) =>
      showRoutineSheet(context, _routines[i], save: (r) async {
        final next = [..._routines]..replaceRange(i, i + 1, [
            if (r.keys.isNotEmpty) r,
          ]);
        if (!await storeRoutines(next)) return false;
        if (mounted) {
          setState(() {
            _routines = next;
            if (r.keys.isEmpty) _picked = null;
          });
        }
        return true;
      });

  /// Open the session in the app FIRST, then the screen. The screen used to
  /// be pushed on its own, so a "live" workout ran its own clock while the
  /// app recorded nothing and `sessions` gained no row.
  Future<void> _start() async {
    if (_starting) return;
    final routine = _picked == null ? null : _routines[_picked!];
    setState(() => _starting = true);
    final start = widget.host.onStart;
    bool ok;
    try {
      ok = start == null || await start(widget.a);
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    setState(() {
      _starting = false;
      _refused = !ok;
    });
    if (!ok) return;
    final interval = _interval;
    if (interval) {
      Prefs.setString(Prefs.intervalLast, '$_workSec,$_restSec,$_rounds');
    }
    // The draft opens with the session, not with the screen: everything the
    // user types from here belongs to the session, and has to survive the
    // screen being minimised or the process being killed.
    if (start != null) {
      LiveDraft.begin(widget.a,
          private: private,
          weightKg: widget.weightKg,
          workSec: interval ? _workSec : null,
          restSec: interval ? _restSec : null,
          rounds: interval ? _rounds : null);
      if (_ghost != null) LiveDraft.current?.put('ghost_id', _ghost!.id);
      // A ruck started on the dash keeps the weight remembered from the last
      // one that had a pack.
      if (loadCarried.contains(widget.a.name) && _packKg > 0) {
        Prefs.setString(Prefs.loadCarriedLast, '$_packKg');
        LiveDraft.current?.put('load_kg', _packKg);
      }
      if (routine != null) {
        LiveDraft.current?.put('exercise_plan', routine.keys);
      }
    }
    await Navigator.of(context).pushReplacement(MaterialPageRoute(
      // Passed straight through too, not just via the draft above: a caller
      // with no `host.onStart` (the design gallery preview) skips the draft
      // entirely, and without this the interval picked here would be
      // silently discarded in favour of 45/30/8.
      builder: (_) => liveFor(widget.a,
          private: private,
          weightKg: widget.weightKg,
          host: widget.host,
          intervalWorkSec: interval ? _workSec : null,
          intervalRestSec: interval ? _restSec : null,
          intervalRounds: interval ? _rounds : null,
          intervalBuzz: interval ? _buzz : null,
          ghostId: _ghost?.id),
    ));
  }

  /// Back into the session that is already running. The refusal used to be a
  /// dead end: "finish that one first", with no way to reach the one screen
  /// that can finish it.
  ///
  /// A session started by the band gesture or restored after a crash has no
  /// draft, so the running type is the fallback. A type with no screen here
  /// goes back to the shell, whose live bar can finish it.
  Future<void> _resume() async {
    if (_resuming) return;
    final d = LiveDraft.current;
    final a = activityByName(d?.activityKey ?? widget.host.runningType?.call());
    if (a == null) {
      Navigator.of(context).popUntil((r) => r.isFirst);
      return;
    }
    final draft =
        LiveDraft.currentOrOpen(a, widget.host.runningStart?.call());
    final prepare = widget.host.prepareResume;
    if (prepare != null) {
      _resuming = true;
      try {
        await prepare(draft);
      } catch (_) {
        // Not opened on an empty log: its next write would replace the sets.
        if (mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
              content: Text(AppLocalizations.of(context)?.activityLoadFailed ??
                  'Could not load activities. Try again.')));
        }
        return;
      } finally {
        _resuming = false;
      }
      // Ended while its sets loaded: nothing left to open.
      if (!mounted || !identical(LiveDraft.current, draft)) return;
    }
    await Navigator.of(context).pushReplacement(MaterialPageRoute(
      builder: (_) => liveFor(a,
          private: draft?.private,
          weightKg: draft?.weightKg,
          host: widget.host),
    ));
  }

  bool get _running =>
      LiveDraft.current != null || widget.host.runningType?.call() != null;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final a = widget.a;
    final est = a.kcal(widget.weightKg, _estimateMin);
    final units = unitsOf(c);

    final canFavorite = _canFavorite;
    final isFav = canFavorite && FavoriteActivities.instance.isFavorite(a);

    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: LayoutBuilder(builder: (c, box) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: NavBar(
                a.displayName(c),
                trailing: canFavorite
                    ? FavoriteStarButton(
                        activity: a,
                        favorite: isFav,
                        onTap: () => FavoriteActivities.instance.toggle(a),
                      )
                    : null,
              ),
            ),
            Expanded(
              child: ListView(
                // Short list: build all of it, so the Start button exists for
                // the guide's anchor even when a long label or large text
                // pushes it below the fold.
                cacheExtent: 2000,
                padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
                children: [
                  Center(
                    child: Column(
                      children: [
                    Container(
                      width: 84,
                      height: 84,
                      decoration: BoxDecoration(
                          color: p.wash(a.color), shape: BoxShape.circle),
                      child: Icon(a.icon, size: 38, color: p.on(a.color)),
                    ),
                        const SizedBox(height: S.x4),
                        Text(
                          a.displayName(c),
                          style: F.t2.copyWith(color: p.ink),
                        ),
                        const SizedBox(height: S.x1),
                    Text(_trackLabel(a.track, l),
                        textAlign: TextAlign.center,
                        style: F.cap.copyWith(color: p.ink3)),
                  ]),
                ),
                const SizedBox(height: S.x8),
                Surface(
                  pad: const EdgeInsets.symmetric(horizontal: S.x4),
                  child: Column(children: [
                    if (a.gps) ...[
                      // No tick. Nothing here has asked for location yet, and
                      // an unconditional green check claimed a fix that a
                      // permission dialog had not even been shown for.
                      _row(
                          p,
                          LucideIcons.mapPin,
                          l?.activitySetupRouteLabel ?? 'Route',
                          l?.activitySetupRouteDetail ??
                              'Recorded when location is available',
                          null),
                      Divider(color: p.line, height: 1),
                    ],
                    if (_canGhost) ...[
                      Pressable(
                        semanticLabel: _ghost == null
                            ? (l?.ghostRaceRowTitle ?? 'Race a ghost')
                            : (l?.ghostRaceRowChosen(
                                    ghostCandidateLabel(c, _ghost!)) ??
                                'Ghost: ${ghostCandidateLabel(c, _ghost!)}'),
                        onTap: _pickGhost,
                        child: _row(
                            p,
                            LucideIcons.ghost,
                            l?.ghostRaceRowTitle ?? 'Race a ghost',
                            _ghost == null
                                ? (l?.ghostRaceRowDetail ??
                                    'Race a past run on the same route')
                                : (l?.ghostRaceRowChosen(
                                        ghostCandidateLabel(c, _ghost!)) ??
                                    'Ghost: ${ghostCandidateLabel(c, _ghost!)}'),
                            _ghost == null ? null : true),
                      ),
                      if (_ghost != null)
                        _toggle(
                            p,
                            LucideIcons.watch,
                            l?.ghostBuzzLabel ?? 'Buzz when the lead changes',
                            l?.ghostBuzzDetail ??
                                'Your band, only when you pull clearly ahead '
                                    'or fall behind',
                            _ghostBuzz,
                            () => setState(() {
                                  _ghostBuzz = !_ghostBuzz;
                                  Prefs.setBool(Prefs.ghostBuzz, _ghostBuzz);
                                }),
                            l),
                      Divider(color: p.line, height: 1),
                    ],
                    ListenableBuilder(
                      listenable:
                          widget.host.connection ?? Listenable.merge(const []),
                      builder: (_, _) {
                        final on = widget.host.connectedNow?.call() ??
                            widget.host.bandConnected;
                        return _row(
                            p,
                            LucideIcons.heartPulse,
                            l?.activitySetupHeartRateLabel ?? 'Heart rate',
                            on
                                ? (l?.activitySetupBandConnected ??
                                    'Band connected')
                                : widget.host.bandPaired
                                    ? (l?.activitySetupNoBandConnected ??
                                        'No band connected')
                                    : (l?.activitySetupNoLiveHr ??
                                        'No live heart rate'),
                            on);
                      },
                    ),
                    Divider(color: p.line, height: 1),
                    _toggle(
                        p,
                        LucideIcons.lock,
                        l?.activitySetupPrivateLabel ?? 'Private session',
                        l?.activitySetupPrivateDetail ??
                            'Hidden from summaries and exports',
                        private,
                        () => setState(() => private = !private),
                        l),
                  ]),
                ),
                if (loadCarried.contains(a.name)) ...[
                  const SizedBox(height: S.x4),
                  Surface(
                    pad: const EdgeInsets.symmetric(horizontal: S.x4),
                    child: carriedWeightStepper(
                        p,
                        l,
                        _packKg,
                        units,
                        (d) => setState(() =>
                            _packKg = stepStrengthLoad(_packKg, d, units))),
                  ),
                ],
                if (_routines.isNotEmpty) ...[
                  const SizedBox(height: S.x4),
                  _routineCard(c, p, l),
                ],
                // A measured/route sport (a run, a ride) can be run as
                // intervals — opt in here, and the work/rest/rounds config
                // below appears. Only where liveFor hosts the overlay: a toggle
                // on strength/laps/match would do nothing (AGENTS.md §4.1).
                // Interval sports skip the toggle: for them it is always on and
                // the config shows straight away.
                if (intervalOverlayAvailable(a)) ...[
                  const SizedBox(height: S.x4),
                  Surface(
                    pad: const EdgeInsets.symmetric(horizontal: S.x4),
                    child: _toggle(
                        p,
                        LucideIcons.timer,
                        l?.activitySetupAddIntervalsLabel ?? 'Add intervals',
                        l?.activitySetupAddIntervalsDetail ??
                            'Run this as timed work and rest rounds',
                        _interval,
                        () => setState(() => _interval = !_interval),
                        l),
                  ),
                ],
                if (_interval) ...[
                  const SizedBox(height: S.x4),
                  Surface(
                    pad: const EdgeInsets.symmetric(
                        horizontal: S.x4, vertical: S.x2),
                    child: Column(children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: S.x3),
                        child: Wrap(spacing: S.x2, runSpacing: S.x2, children: [
                          for (final (w, r, n) in kIntervalPresets)
                            _preset(
                                p,
                                '${w}s / ${r}s × $n',
                                _workSec == w && _restSec == r && _rounds == n,
                                () => setState(() {
                                      _workSec = w;
                                      _restSec = r;
                                      _rounds = n;
                                    })),
                        ]),
                      ),
                      Divider(color: p.line, height: 1),
                      _stepper(
                          p,
                          l,
                          l?.activitySetupWorkLabel ?? 'Work',
                          '${_workSec}s',
                          () => setState(
                              () => _workSec = (_workSec - 5).clamp(5, 999)),
                          () => setState(
                              () => _workSec = (_workSec + 5).clamp(5, 999))),
                      Divider(color: p.line, height: 1),
                      _stepper(
                          p,
                          l,
                          l?.activitySetupRestLabel ?? 'Rest',
                          '${_restSec}s',
                          () => setState(
                              () => _restSec = (_restSec - 5).clamp(5, 999)),
                          () => setState(
                              () => _restSec = (_restSec + 5).clamp(5, 999))),
                      Divider(color: p.line, height: 1),
                      _stepper(
                          p,
                          l,
                          l?.activitySetupRoundsLabel ?? 'Rounds',
                          '$_rounds',
                          () => setState(
                              () => _rounds = (_rounds - 1).clamp(1, 99)),
                          () => setState(
                              () => _rounds = (_rounds + 1).clamp(1, 99))),
                      Divider(color: p.line, height: 1),
                      _toggle(
                          p,
                          LucideIcons.watch,
                          l?.activitySetupBandBuzzLabel ?? 'Buzz my band',
                          l?.activitySetupBandBuzzDetail ??
                              'At every work and rest change',
                          _buzz,
                          () => setState(() {
                                _buzz = !_buzz;
                                Prefs.setBool(Prefs.intervalBuzz, _buzz);
                              }),
                          l),
                    ]),
                  ),
                ],
                const SizedBox(height: S.x4),
                Surface(
                  elevation: 0,
                  color: p.card2,
                  child: Row(children: [
                    Expanded(
                      child: Text(
                          a.met == null
                              ? (l?.activitySetupNoMetEstimate ??
                                  'No estimate up front. Calories come from heart rate once your profile and heart-rate range are known.')
                              : est == null
                                  ? (l?.activitySetupCaloriesNeedWeight ??
                                      'Calories need your weight.')
                                  : (l?.activitySetupCalorieEstimateWeight(
                                          est, _estimateMin) ??
                                      'About $est kcal per $_estimateMin min for your weight'),
                          style: F.cap.copyWith(color: p.ink3, height: 1.5)),
                    ),
                  ]),
                ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, S.x4),
              // Bounded, and scrolled from the bottom: at large text the card
              // must not push Start off the screen.
              child: ConstrainedBox(
                constraints: BoxConstraints(
                    maxHeight: box.maxHeight * 0.6),
                child: SingleChildScrollView(
                  reverse: true,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                // Beside the button that was refused: at the end of the list
                // it sat below the fold, and Start looked like it did nothing.
                if (_refused) ...[
                  StatusCard(
                    l?.activitySetupSessionRunningTitle ??
                        'A session is already running',
                    l?.activitySetupSessionRunningBody ??
                        'Only one can be live at a time.',
                    fix: _running
                        ? (l?.activitySetupOpenRunningSession ??
                            'Open the running session')
                        : '',
                    onFix: _running ? _resume : null,
                    icon: LucideIcons.circleAlert,
                  ),
                  const SizedBox(height: S.x3),
                ],
                BigButton(_startLabel(l),
                    icon: LucideIcons.play,
                    color: a.color,
                    onTap: _starting ? null : _start),
                  ]),
                ),
              ),
            ),
          ],
        )),
      ),
    );
  }

  /// What this session will actually produce. Distance and pace are promised
  /// only where a route can be recorded — a treadmill was being sold "distance
  /// and pace" that nothing in this app can measure indoors.
  String _trackLabel(Track t, AppLocalizations? l) => switch (t) {
        Track.sets =>
          l?.activitySetupTrackSets ?? 'Sets, reps and load — logged by you',
        Track.distance when widget.a.gps =>
          l?.activitySetupTrackDistanceGps ?? 'Distance, pace and heart rate',
        Track.distance || Track.duration =>
          l?.activitySetupTrackTime ?? 'Time and heart rate',
        Track.interval =>
          l?.activitySetupTrackInterval ?? 'Rounds and heart rate',
        Track.stillness =>
          l?.activitySetupTrackStillness ?? 'Time, breathing and heart rate',
      };

  /// [on] null means "not known yet" — no glyph at all, rather than a tick
  /// or a cross, both of which are claims.
  Widget _row(P p, IconData i, String n, String s, bool? on) => Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x3),
        child: Row(children: [
          Icon(i, size: 17, color: p.ink2),
          const SizedBox(width: S.x3),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(n, style: F.body.copyWith(color: p.ink)),
                  Text(s, style: F.over.copyWith(color: p.ink3)),
                ]),
          ),
          if (on != null)
            Icon(on ? LucideIcons.circleCheck : LucideIcons.circleSlash,
                size: 20, color: on ? p.on(C.green) : p.line),
        ]),
      );

  String _startLabel(AppLocalizations? l) {
    final r = _picked == null ? null : _routines[_picked!];
    if (r == null) return l?.activitySetupStart ?? 'Start';
    return r.name.isEmpty
        ? (l?.activityRoutineStart ?? 'Start this routine')
        : (l?.activityRoutineStartNamed(r.name) ?? 'Start ${r.name}');
  }

  Widget _routineCard(BuildContext c, P p, AppLocalizations? l) {
    final picked = _picked;
    return Surface(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(l?.activityRoutineHeader ?? 'ROUTINE',
            style: F.over.copyWith(color: p.ink3)),
        const SizedBox(height: S.x3),
        Wrap(spacing: S.x2, runSpacing: S.x2, children: [
          _routinePill(p, l?.activityRoutineNone ?? 'None', null),
          for (final (i, r) in _routines.indexed)
            _routinePill(p, routineLabel(c, r), i),
        ]),
        if (picked != null) ...[
          const SizedBox(height: S.x3),
          for (final k in _routines[picked].keys)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: S.x2),
              child: Row(children: [
                ExerciseIcon(k, color: p.on(C.purple), size: 24),
                const SizedBox(width: S.x3),
                Expanded(
                    child: Text(exerciseLabel(c, k),
                        style: F.body.copyWith(color: p.ink))),
              ]),
            ),
          Pressable(
            onTap: () => _editRoutine(picked),
            child: Row(children: [
              Icon(LucideIcons.pencil, size: 13, color: p.on(C.purple)),
              const SizedBox(width: S.x1),
              Flexible(
                child: Text(l?.activityRoutineEdit ?? 'Edit routine',
                    style: F.cap.copyWith(
                        color: p.on(C.purple), fontWeight: FontWeight.w600)),
              ),
            ]),
          ),
        ],
      ]),
    );
  }

  Widget _routinePill(P p, String label, int? i) {
    final on = _picked == i;
    return Semantics(
      selected: on,
      child: Pressable(
        semanticLabel: label,
        onTap: () => setState(() => _picked = i),
        child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(
              horizontal: S.x4, vertical: S.x2),
          decoration: BoxDecoration(
              color: on ? p.fill(C.purple) : p.card2, borderRadius: R.rPill),
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: F.cap.copyWith(color: on ? p.inkOnFill : p.ink)),
          ),
        ),
      ),
    );
  }

  Widget _preset(P p, String label, bool on, VoidCallback onTap) => Semantics(
      selected: on,
      inMutuallyExclusiveGroup: true,
      child: Pressable(
        semanticLabel: label,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: S.x3),
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: on ? p.fill(C.green) : p.card2, borderRadius: R.rPill),
          child: Text(label,
              style: F.cap.copyWith(color: on ? p.inkOnFill : p.ink)),
        ),
      ));

  Widget _stepper(P p, AppLocalizations? l, String label, String value,
          VoidCallback down, VoidCallback up) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x3),
        child: Row(children: [
          Expanded(child: Text(label, style: F.body.copyWith(color: p.ink))),
          counterButton(p, LucideIcons.minus, p.ink2,
              l?.activityLiveDecrease(label) ?? '$label down', down,
              size: 32),
          ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 56),
              child: Text(value,
                  textAlign: TextAlign.center,
                  style: F.body.copyWith(color: p.ink))),
          counterButton(p, LucideIcons.plus, p.ink,
              l?.activityLiveIncrease(label) ?? '$label up', up,
              size: 32),
        ]),
      );

  Widget _toggle(P p, IconData i, String n, String s, bool on,
          VoidCallback onTap, AppLocalizations? l) =>
      Semantics(
        toggled: on,
        enabled: true, // iOS dims a switch that leaves this out
        child: Pressable(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: S.x3),
          child: Row(children: [
            Icon(i, size: 17, color: p.ink2),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(n, style: F.body.copyWith(color: p.ink)),
                    Text(s, style: F.over.copyWith(color: p.ink3)),
                  ]),
            ),
            AnimatedContainer(
              duration: motion(context, Motion.base),
              width: 44,
              height: 26,
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                  color: on ? p.fill(C.green) : p.track,
                  borderRadius: R.rPill),
              child: AnimatedAlign(
                duration: motion(context, Motion.base),
                alignment:
                    on ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                      color: p.inkOnFill, shape: BoxShape.circle),
                ),
              ),
            ),
          ]),
        ),
      ));
}

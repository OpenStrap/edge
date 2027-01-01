// The live-workout controller, moved out of AppState with no behaviour
// change. It owns the active workout and its lifecycle: start / stop / delete,
// the 1 Hz tick that bills heart rate into the session's tallies, the 30 s
// tally snapshot and the cold-start reconcile that resumes or finalizes an
// orphaned live row, the GPS route recorder, the Live Activity pushes, the
// display-wake hold and the compute hold the derive scheduler takes for the
// session, the zone-crossing alert state, the Health export of a finished
// session, and the live-workout step state the pedometer feeds.
// [LiveWorkoutState] lives here too; app_state.dart re-exports it.
//
// The live pedometer stays in AppState (it also feeds coverage, the stillness
// nudge and the posture check). The boundary is this: the per-workout step
// state (`_workoutRawBase`, `_workoutSawSamples`, `_workoutMinuteSteps`) is
// owned here, because start / stop / reconcile are what set and clear it, and
// the pedometer reaches it through three narrow calls ([noteWorkoutSample],
// [addWorkoutMinuteSteps], [rebaseWorkoutSteps]). The connection-lifetime raw
// total the base is read against arrives as the [liveRaw] callback.
//
// It does not own the pedometer, the resting-HR anchors, the BLE engine, the
// derive scheduler, the repository or the Health exporter; they arrive as
// callbacks (the zone-crossing buzz is the `buzz` callback). It holds no
// reference to AppState. Platform services (Live Activity, ScreenWake, the HRS
// / PMD links, GPS, the database) are static and called directly, as before.
//
// AppState.dispose cancels the tick timer through [dispose] and nothing else:
// it does not finalize a live workout, release the display hold, end the Live
// Activity or stop the route recorder. That is today's behaviour, pinned by the
// controller tests.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:openstrap_analytics/onehz.dart' as ana;

import '../ble/hrs_link.dart';
import '../ble/live_cadence.dart';
import '../ble/polar_pmd_link.dart';
import '../compute/hr_max.dart';
import '../compute/inputs/canonical.dart' show kStrapTailSec;
import '../compute/manual_session.dart'
    show kMinManualWorkoutSec, strainFromPerMinuteHr;
import '../compute/profile.dart';
import '../compute/quiet_level.dart';
import '../data/day_label.dart';
import '../data/db.dart';
import '../data/local_repository.dart';
import '../gps/gps_source.dart';
import '../gps/live_splits.dart' show touchingPause;
import '../gps/route_math.dart' show totalDistanceMeters;
import '../gps/route_models.dart';
import '../gps/route_tracker.dart';
import '../gps/route_types.dart';
import '../gps/screen_wake.dart';
import '../health/health_export.dart';
import '../live/live_activity.dart';
import '../notify/notification_center.dart';
import '../notify/notification_event.dart';
import '../notify/tap_router.dart';
import '../sync/edge_tracking.dart';
import '../sync/reset_gate.dart';
import '../widget/widget_service.dart';
import '../ui2/activity/catalogue.dart'
    show Activity, activityByName, keepsBodyWeight, loadCarried, wholeBodyLifts;
import '../ui2/activity/live.dart' show LiveDraft, loggedSetsFromDraft;
import '../ui2/activity/summary.dart' show LoggedSet, strengthSetsToRows;
import 'auto_pause_policy.dart';
import 'recovery_stall.dart';
import 'warmup_watch.dart';
import 'workout_idle.dart';
import 'zone_alert.dart';

class WorkoutController {
  WorkoutController({
    required Map<String, dynamic>? Function() user,
    required String? Function() linkDeviceFamily,
    required Future<void> Function() clearRadioFallbackAndReconcile,
    required void Function() nudgeLive,
    required void Function() retainHrHold,
    required void Function() releaseHrHold,
    required void Function(bool active) setWorkoutActive,
    required void Function() notify,
    required void Function(String line) log,
    required int? Function() liveHr,
    required int? Function() liveHrFresh,
    required int Function() liveRaw,
    required bool Function() zoneAlertEnabled,
    bool Function() autoPause = _never,
    required int Function() zoneAlertTargetZone,
    required Future<void> Function() refreshNightlyRhr,
    required int Function() restingHr,
    required double? Function() liveRestingHr,
    required double? Function() observedCeilingBpm,
    required List<double> Function() rhr28,
    required void Function() bumpInsights,
    required Future<void> Function() forceResync,
    required Future<void> Function({
      required int startSec,
      required int endSec,
    }) dismissSupersededSuggestions,
    required bool Function() healthSyncEnabled,
    required Future<bool> Function(Map<String, Object?> session) exportToHealth,
    required Future<void> Function() buzz,
    required LocalRepository? Function() repo,
    required bool Function() hostDisposed,
    required bool Function() needsKeepAlive,
    String? Function()? liveSensor,
    void Function()? requestHeavyDerive,
  })  : _user = user,
        _liveSensor = liveSensor ?? _noSensor,
        _linkDeviceFamily = linkDeviceFamily,
        _clearRadioFallbackAndReconcile = clearRadioFallbackAndReconcile,
        _nudgeLive = nudgeLive,
        _retainHrHold = retainHrHold,
        _releaseHrHold = releaseHrHold,
        _setWorkoutActive = setWorkoutActive,
        _notify = notify,
        _log = log,
        _liveHr = liveHr,
        _liveHrFresh = liveHrFresh,
        _liveRaw = liveRaw,
        _zoneAlertEnabled = zoneAlertEnabled,
        _autoPause = autoPause,
        _zoneAlertTargetZone = zoneAlertTargetZone,
        _refreshNightlyRhr = refreshNightlyRhr,
        _restingHr = restingHr,
        _liveRestingHr = liveRestingHr,
        _observedCeilingBpm = observedCeilingBpm,
        _rhr28 = rhr28,
        _bumpInsights = bumpInsights,
        _forceResync = forceResync,
        _dismissSupersededSuggestions = dismissSupersededSuggestions,
        _healthSyncEnabled = healthSyncEnabled,
        _exportToHealth = exportToHealth,
        _buzz = buzz,
        _repo = repo,
        _hostDisposed = hostDisposed,
        _needsKeepAlive = needsKeepAlive {
    onStrapTailBanked = requestHeavyDerive ?? () {};
  }

  final Map<String, dynamic>? Function() _user;
  final String? Function() _linkDeviceFamily;
  final Future<void> Function() _clearRadioFallbackAndReconcile;
  final void Function() _nudgeLive;
  final void Function() _retainHrHold;
  final void Function() _releaseHrHold;

  // The derive scheduler's compute hold for the session (see
  // DeriveScheduler.setWorkoutActive).
  final void Function(bool active) _setWorkoutActive;
  final void Function() _notify;
  final void Function(String line) _log;

  // The live heart rate, freshness-gated by the host ([AppState.liveHr]).
  final int? Function() _liveHr;
  final int? Function() _liveHrFresh;

  // The pedometer's connection-lifetime raw step total.
  final int Function() _liveRaw;
  final bool Function() _zoneAlertEnabled;
  final bool Function() _autoPause;
  static bool _never() => false;
  final int Function() _zoneAlertTargetZone;

  // The resting-HR anchors stay with the host (init reads them too): the
  // refresh, the display fallback, the scoring anchor, and the two TS-03
  // zone anchors.
  final Future<void> Function() _refreshNightlyRhr;
  final int Function() _restingHr;
  final double? Function() _liveRestingHr;
  final double? Function() _observedCeilingBpm;
  final List<double> Function() _rhr28;
  final void Function() _bumpInsights;
  final Future<void> Function() _forceResync;
  final Future<void> Function({required int startSec, required int endSec})
      _dismissSupersededSuggestions;
  final bool Function() _healthSyncEnabled;
  final Future<bool> Function(Map<String, Object?> session) _exportToHealth;
  final Future<void> Function() _buzz;
  final LocalRepository? Function() _repo;
  final bool Function() _hostDisposed;

  // Whether anything still needs the Android foreground service (see
  // [AppState.needsKeepAlive]).
  final bool Function() _needsKeepAlive;

  // The workout sensor (adapter id) the live heart rate is coming from right
  // now, or null when it is the band's or nothing's.
  final String? Function() _liveSensor;
  static String? _noSensor() => null;

  /// The workout sensor (adapter id) whose live reading a tick of the active
  /// workout scored, if one did. Stamped on the session at stop so rule R6
  /// serves its score empty once that sensor's flag is off.
  String? _workoutSensor;

  // Per-minute RAW step counts for the ACTIVE workout only, for
  // [sessionCadenceSpm]. Bounded at 12 h of minutes; a session longer than that
  // has enough gait-like minutes for the median already.
  final List<int> _workoutMinuteSteps = [];

  // Snapshot of the RAW session total at the moment a manual workout started, so
  // the live-session screen shows steps FOR THIS WORKOUT (not since connection).
  int? _workoutRawBase;

  /// The raw total when the open pause began, null while running. Steps past
  /// it are not the workout's: the resume moves [_workoutRawBase] over them.
  // ponytail: seen by the 1 Hz tick, so a pause edge is up to a second off.
  int? _pausedRaw;

  /// The debounced HR-zone-crossing watch for the active session, or null
  /// when [zoneAlertEnabled] was off at start (or the session has none —
  /// same "session-scoped, reset on both teardown paths" shape as
  /// [_workoutRawBase] above, rather than living on [LiveWorkoutState] itself,
  /// so arming it needs no change to that class's constructor.
  ZoneCrossingAlert? _zoneAlert;

  /// Speed-driven auto-pause for this session; built on the first tick that
  /// finds the pref on and a GPS foot or ride activity, dropped with the
  /// session in [_resetWorkoutStepState].
  AutoPausePolicy? _autoPausePolicy;

  /// Whether ANY gait-capable accel sample has reached us since the active
  /// workout began, so [workoutStepsMeasured] can tell "did not move" apart
  /// from "the band never sent anything to count".
  ///
  /// Deliberately a latch and NOT a comparison against `_liveSamples`:
  /// `_resetLivePedometer()` zeroes that counter on every (re)connect, and it
  /// runs mid-workout. A counter comparison therefore went permanently
  /// "unmeasured" after the first reconnect — steps stuck on a dash for the
  /// rest of the workout and `stopWorkout` banking none — which is the same
  /// trap `_resetLivePedometer` already sidesteps for `_workoutRawBase` by
  /// rebasing it negative rather than dropping it.
  bool _workoutSawSamples = false;

  /// Phone-clock time of the last gait accel frame for the active workout.
  /// Unlike `_liveLastIngestMs` it survives `_resetLivePedometer()`, so a
  /// reconnect gap is still seen as a gap.
  int? _workoutLastGaitMs;

  /// The workout's accel stream went quiet for longer than
  /// [_kWorkoutImuGapMs] at some point (screen locked, link dropped, process
  /// relaunched). The count then covers only part of the session and is not
  /// its total — see [workoutStepsMeasured].
  bool _workoutStepsGap = false;

  /// Far above the frame cadence (1-10 frames/s) and above a brief glance at
  /// the lock screen; anything longer is time the pedometer did not see.
  static const int _kWorkoutImuGapMs = 30000;

  // ── live session coach ───────────────────────────────────────────────────────
  LiveWorkoutState? activeWorkout;

  /// FILL A GAP on [w] with the personal quiet-waking level for ITS OWN local
  /// start day — the level the saved session is re-scored on, so the gauge
  /// and the stored number agree, even for a session resumed after midnight.
  /// Read fresh every time, never cached: a level read earlier can predate the
  /// derive that wrote yesterday's `quiet_hrr`, or belong to another day. Same
  /// rule as the resting HR: never move a level a running session was already
  /// scored on. Absent below three measured days; the gauge then shows "—".
  Future<void> fillLiveQuietLevel(LiveWorkoutState w) async {
    if (w.quietHrr != null) return;
    // The family pinned at start, like stopWorkout: a dropped link must not
    // price the gauge on a different family than the saved session.
    final id = w.workoutId;
    final family = _linkDeviceFamily() ??
        (id == null
            ? null
            : (await LocalDb.session(id))?['device_family'] as String?);
    final lvl =
        (await personalQuietLevelBefore(dayLabelOf(w.startTime),
                deviceFamily: family))
            .value;
    if (lvl == null || w.quietHrr != null || !identical(activeWorkout, w)) {
      return;
    }
    w.quietHrr = lvl.hrr;
    w.quietSettled = lvl.settled;
    // Now, not at the next sample: a resumed session's restored series was
    // scored before the level landed.
    w._scoreStrain();
    _notify();
  }

  Timer? _workoutTimer;
  bool get isTicking => _workoutTimer != null;

  // One App-Group read of the Live Activity's Finish flag at a time; the tick
  // runs at 1 Hz and a read can outlast a second.
  bool _finishFlagPollInFlight = false;

  // The relaunch reconcile, while it runs. See [maybeFinishFromLiveActivity].
  Future<void>? _reconciling;

  /// Set by the app before start-up kicks the reconcile, cleared once it has
  /// run. A resume can land before start-up reaches the reconcile at all, when
  /// [_reconciling] is still null and there is nothing to wait for. Stays set
  /// when the reconcile put an unsaved Finish tap back for the next one.
  bool reconcilePending = false;

  // GPS route tracking for the active run/ride/walk (on-device only). Null when
  // no session is live or the type isn't route-eligible / permission denied.
  RouteTracker? _routeTracker;
  RouteTracker? get routeTracker => _routeTracker;
  // A hike is a walk that goes somewhere, so it records a route like one.
  // Ski and snowboard are deliberately NOT here despite being outdoors: the
  // route screen's hero numbers are distance and pace, and pace down a
  // lift-served descent is not the same claim as pace on a walk — it would
  // read as a performance figure while measuring gravity.

  DateTime _lastLaPush = DateTime.fromMillisecondsSinceEpoch(0);

  /// The lock screen was last told the session is paused. Null after a
  /// relaunch: what it shows is unknown, so the next tick tells it either way.
  bool? _laPaused = false;

  /// Last time this session's tallies were snapshotted to
  /// `live_workout_tally` — see [_persistLiveWorkoutTally]. Throttled the same
  /// way [_lastLaPush] is; a snapshot every tick would be a write per second
  /// for the whole workout for no benefit over one every 30s.
  DateTime _lastTallyPersist = DateTime.fromMillisecondsSinceEpoch(0);

  /// The most recently DISPATCHED (possibly still in-flight) tally save.
  /// stopWorkout/_cancelActiveWorkoutTeardown await this before deleting the
  /// row: a save dispatched by one tick and a delete issued moments later by
  /// a stop/cancel race independently, and without this a save that was
  /// still in flight when the delete ran could land AFTER it and resurrect a
  /// row for a workout that has already finished — leaking a stale tally
  /// onto a future session that reuses the id (CodeRabbit/Sourcery-flagged).
  Future<void>? _pendingTallyPersist;

  // `_maxHr` (220 − age, silently substituting age 30 → a flat 190 for every
  // user who skipped the field) and the public `maxHr` that wrapped it are
  // GONE (TS-03a). The live session now carries its own ceiling, resolved once
  // at start from the athlete's age AND the strap that is measuring it
  // ([LiveWorkoutState.hrMax]) — the same `estimatedMaxHr` the day pipeline and
  // the session re-score band on, so the live gauge, the persisted `zone_min`
  // and the detail screen's recomputed `zone_bands` can no longer disagree.
  // `maxHr` had no readers left at all; its doc still claimed the route map
  // used it, and the route map takes its ceiling from the session.

  /// Why route tracking is NOT running for the current route-eligible workout
  /// (null = no issue / tracking active). Drives the live screen's "Location
  /// off" affordance instead of silently skipping the map.
  GpsPermissionStatus? routeLocationIssue;

  /// HR → zone 0..5, through THE app's zone set ([trainingZones]).
  ///
  /// The set is the LIVE SESSION's, not the profile's: it is fixed at start
  /// from the age, the strap actually measuring, the observed ceiling and the
  /// measured resting HR. 0 is the honest answer when there is no set at all
  /// (no age, or an uncalibrated/unstamped band) — which lands every second in
  /// Z0 and persists an empty `zone_min`, rather than banding the whole workout
  /// against a stranger's 190 bpm.
  int _zoneFor(int hr) {
    final set = activeWorkout?.zoneSet;
    if (hr <= 0 || set == null) return 0;
    return set.zoneNumber(hr.toDouble());
  }

  /// The zone the live session is in right now, 1..5, or null at rest / with
  /// no session. Exposed so the live screens read the ONE zone table instead
  /// of keeping a second copy of the thresholds — which is how two screens
  /// end up disagreeing about the same heartbeat.
  int? get liveZone {
    final z = _zoneFor(activeWorkout?.currentHr ?? 0);
    return z == 0 ? null : z;
  }

  /// Distance the live route recorder has measured, km. Null when no route is
  /// being recorded — which is not the same as zero. Metres covered while
  /// paused are left out, as the steps and the clock leave them out.
  double? get liveDistanceKm {
    final rt = _routeTracker;
    if (rt == null) return null;
    final spans = LiveDraft.current?.pauseSpansMs ?? const [];
    // ponytail: walks the whole route per read once there is a pause; cache
    // per fix if a long ride shows it.
    return (spans.isEmpty
            ? rt.distanceMeters.value
            : totalDistanceMeters(rt.points,
                breakBefore: touchingPause(rt.points, spans))) /
        1000;
  }

  /// Whether a route recorder is actually running and taking fixes — as
  /// opposed to the activity merely being one that deserves a route.
  bool get routeTracking => _routeTracker?.isRunning ?? false;

  /// Steps for the active workout, or NULL when nothing gait-capable was ever
  /// measured for it (issue #183).
  ///
  /// The live count needs the band's 100 Hz accel stream. That stream is
  /// routinely absent even during a perfectly good workout: the sticky
  /// standard-HR fallback suppresses it, the background downgrade turns it off,
  /// and a pocketed phone can drop it entirely — while GPS distance and the
  /// 1 Hz HR keep flowing. Reporting `0` in that state is a fabricated
  /// measurement, and it is what the issue screenshotted: a mile walked, HR and
  /// distance both right, "0 STEPS" beside them.
  int? get workoutStepsMeasured =>
      _workoutStepsMeasuredAt(DateTime.now().millisecondsSinceEpoch);

  /// [workoutStepsMeasured] with coverage judged as of [nowMs], so
  /// [stopWorkout] can judge it at the moment of stop rather than after the
  /// route/sensor teardown it awaits.
  int? _workoutStepsMeasuredAt(int nowMs) {
    if (activeWorkout == null || _workoutRawBase == null) return null;
    // Nothing gait-capable has arrived for this workout — unmeasured, as
    // opposed to zero steps having been measured.
    if (!_workoutSawSamples) return null;
    // Partial coverage is not a total: backgrounding a gait workout turns the
    // IMU off (see [_liveOwners]) while HR and GPS keep going, so 2 counted
    // minutes of a 40-minute walk would otherwise bank as the walk's steps.
    final last = _workoutLastGaitMs;
    if (_workoutStepsGap ||
        (last != null &&
            nowMs - last > _kWorkoutImuGapMs)) {
      return null;
    }
    final raw = (_pausedRaw ?? _liveRaw()) - _workoutRawBase!;
    return raw > 0 ? (raw * ana.StepParams.gain).round() : 0;
  }

  /// Measured walking cadence, or null when this session had too few gait-like
  /// minutes to have one — most indoor sessions. Never 0.
  int? _measuredCadence() =>
      _workoutSawSamples ? sessionCadenceSpm(_workoutMinuteSteps) : null;

  /// A gait-capable accel sample reached the pedometer while a workout is
  /// active (see [_workoutSawSamples]).
  void noteWorkoutSample(int ingestMs) {
    final w = activeWorkout;
    if (w == null) return;
    // Survives `_resetLivePedometer()` — see [_workoutSawSamples].
    _workoutSawSamples = true;
    // The first frame is measured against the start, so a stream that
    // only came up minutes in is a gap too, not full coverage.
    final last = _workoutLastGaitMs ?? w.startTime.millisecondsSinceEpoch;
    if (ingestMs - last > _kWorkoutImuGapMs) {
      _workoutStepsGap = true;
    }
    _workoutLastGaitMs = ingestMs;
  }

  /// A completed 60 s pedometer chunk's step count, banked for the session's
  /// cadence. Workout-scoped: dropped when no workout is active.
  void addWorkoutMinuteSteps(int minuteSteps) {
    if (activeWorkout != null &&
        _pausedRaw == null &&
        _workoutMinuteSteps.length < 720) {
      _workoutMinuteSteps.add(minuteSteps);
    }
  }

  /// The pedometer's raw counter is about to be zeroed (a fresh connected
  /// session). If a workout is active, `_workoutRawBase` was snapshotted from a
  /// *previous* (now-stale) raw total — left untouched, [workoutStepsMeasured]
  /// would compute a negative delta on the next BLE disconnect/reconnect blip,
  /// clamp to 0, and visibly reset the walk's step count instead of counting
  /// monotonically. Rebase it here so the already-accrued workout steps carry
  /// through the reset. Call BEFORE the counter is zeroed.
  void rebaseWorkoutSteps() {
    if (activeWorkout != null && _workoutRawBase != null) {
      final accruedRaw = (_pausedRaw ?? _liveRaw()) - _workoutRawBase!;
      _workoutRawBase = accruedRaw > 0 ? -accruedRaw : 0;
      if (_pausedRaw != null) _pausedRaw = 0;
    }
  }

  /// Clears the active workout's step-tracking state. Start sites then set
  /// [_workoutRawBase] (and, on a resume, [_workoutStepsGap]).
  void _resetWorkoutStepState() {
    _autoPausePolicy = null;
    _workoutSensor = null;
    _workoutRawBase = null;
    _pausedRaw = null;
    _workoutSawSamples = false;
    _workoutLastGaitMs = null;
    _workoutStepsGap = false;
    _workoutMinuteSteps.clear();
  }

  /// A fresh live session pinned to the profile, strap and zone set in force
  /// now. Shared by [startWorkout] and the relaunch resume so the two cannot
  /// drift: a field one of them lacked left a resumed session with a null
  /// `hrMax` (the idle watch then counted ANY positive reading as active) and a
  /// null `zoneSet` (`_zoneFor` returned 0 for every reading, so the
  /// Time-in-Zones bar and the zone-crossing alert tracked nothing).
  LiveWorkoutState _newLiveSession({
    required DateTime startTime,
    required double targetKcal,
    required String workoutId,
    required String type,
    bool resumed = false,
  }) {
    return LiveWorkoutState(
      resumed: resumed,
      startTime: startTime,
      targetKcal: targetKcal,
      workoutId: workoutId,
      type: type,
      age: (_user()?['age'] as num?)?.round(),
      // Score against the profile the session is performed under.
      profile: Profile.fromMap(_user()),
      // ...and against the strap performing it. Pinned at start for the same
      // reason the profile is: the link can drop mid-session, and a workout
      // that silently changed zone ceilings halfway through is worse than one
      // scored end-to-end on the band it began on. Null when nothing is
      // linked — unknown provenance, which refuses rather than assuming gen4.
      hrMax: estimatedMaxHr(
        (_user()?['age'] as num?),
        _linkDeviceFamily(),
        entered: enteredMaxHrFromProfile(_user()),
      ),
      // TS-04 — zones are banded on the MEASURED pair when both exist. The
      // anchors are read on the same refresh that loads the nightly resting HR
      // (see [_refreshNightlyRhr]); an anchor that has not landed yet simply
      // yields the age-estimate set, which is what this session would have got
      // before TS-03 anyway.
      zoneSet: trainingZones(
        age: (_user()?['age'] as num?),
        deviceFamily: _linkDeviceFamily(),
        observedCeilingBpm: _observedCeilingBpm(),
        restingHrHistory: _rhr28(),
        manualZoneLowerBpm: manualZoneBoundsFromProfile(_user()),
        enteredMaxHr: enteredMaxHrFromProfile(_user()),
      ),
      restingHr: _liveRestingHr(),
      // No quiet level yet: the refresh reads it fresh for this session's OWN
      // start day (after a relaunch past midnight that is not today) and fills
      // the gap within the first samples.
    );
  }

  void startWorkout({
    double targetKcal = 300,
    String? workoutId,
    String type = 'other',
  }) {
    if (activeWorkout != null) return;
    reconcilePending = false; // this session's Finish must be read
    // A new session owns no draft yet. One left in Prefs belongs to a session
    // that ended without clearing it (finalized as stale on relaunch), and its
    // pause would hold this session's clock. Setup opens the fresh one after.
    LiveDraft.clear();
    _stopRecoveryWatch(clearCard: true);
    final start = DateTime.now();
    final id = workoutId ?? 'w${start.millisecondsSinceEpoch}';
    _resetWorkoutStepState();
    _workoutRawBase = _liveRaw();
    _zoneAlert = _zoneAlertEnabled()
        ? ZoneCrossingAlert(targetZone: _zoneAlertTargetZone())
        : null;
    // A first night may have been derived since init. This read finishes
    // after the session below is constructed, so it back-fills the anchor on
    // `activeWorkout` when it lands rather than blocking the start.
    unawaited(_refreshNightlyRhr());
    // Hold heavy derivation for the session — an isolate spawn mid-ride
    // competes with GPS, the live map and the BLE drain (see
    // DeriveScheduler.setWorkoutActive).
    _setWorkoutActive(true);
    // Hold the display for EVERY live session, not just route-eligible ones.
    // Arming this from _maybeStartRouteTracking meant an indoor workout, a
    // location-denied run, and a resumed non-route session all watched the
    // screen sleep mid-set. Released unconditionally on both teardown paths.
    ScreenWake.hold('workout');
    activeWorkout = _newLiveSession(
      startTime: start,
      targetKcal: targetKcal,
      workoutId: id,
      type: type,
    );
    // The workout is now an owner (HR; plus IMU for a foreground gait type —
    // the live step count rides the 100 Hz stream). AFTER the assignment: the
    // engine reads the owner set synchronously on entry. A deliberate workout
    // start is an explicit user action, so it also clears the sticky
    // marginal-radio fallback that silently suppressed the IMU flood for the
    // rest of the process lifetime; the detectors re-trip if it can't hold.
    // Unconditionally: a workout may be started offline, and a fallback left
    // set would mask its IMU owner for the whole session once the band
    // reconnects. The reconcile is a no-op with no link.
    unawaited(_clearRadioFallbackAndReconcile());
    // Persist the live session (INSERT OR REPLACE — idempotent if repo already
    // inserted this id). Final stats are written on stop.
    unawaited(
      LocalDb.putSession({
        'id': id,
        'start_ts': start.millisecondsSinceEpoch ~/ 1000,
        'end_ts': null,
        'type': type,
        'status': 'live',
        'source': 'manual',
        // Which strap is measuring this workout, if one is linked right now.
        // Null when nothing is connected — unknown provenance, not gen4.
        'device_family': _linkDeviceFamily(),
        'created_at': start.millisecondsSinceEpoch,
      }),
    );
    // Never leak a previous periodic tick by overwriting the reference.
    _workoutTimer?.cancel();
    _workoutTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _tickWorkout(),
    );
    _notify();
    _log('Live session started. Goal: ${targetKcal.round()} kcal');
    // Light up the lock screen / Dynamic Island (iOS).
    LiveActivity.start(
      startedAt: start,
      targetKcal: targetKcal.round(),
      // 0 = no ceiling, same convention `_zoneFor` uses. The widget declares
      // the field and draws nothing with it (`zone` is computed here), so this
      // is a passthrough, not a number anyone reads.
      maxHr: activeWorkout?.hrMax?.round() ?? 0,
      rhr: _restingHr(),
    );
    _lastLaPush = DateTime.fromMillisecondsSinceEpoch(0);
    _laPaused = false;
    // GPS route: only for run/ride/walk, and only if the user grants location.
    unawaited(_maybeStartRouteTracking(id, type));
    // A paired heart-rate sensor is armed by a workout and only by a workout —
    // the same rule GPS follows. No-op when nothing is paired. A sensor still
    // recording the last workout's recovery tail stays armed into this one.
    _cancelStrapTail();
    _sensorArms++;
    _armSensors();
  }

  /// Bumped each time a workout arms the sensors, so a tail whose timer had
  /// already fired cannot disarm the next workout's links between its awaits.
  int _sensorArms = 0;

  /// When the sensors were last asked to connect.
  DateTime _sensorArmAt = DateTime.now();

  /// Connects each paired workout sensor that is not connected already; one
  /// that is, or that is connecting, is left alone.
  void _armSensors() {
    _sensorArmAt = DateTime.now();
    unawaited(HrsLink.instance.arm());
    unawaited(PolarPmdLink.instance.arm());
  }

  /// Runs while the workout sensors stay armed past a workout's stop.
  Timer? _strapTail;

  /// The stopped workout whose tail [_strapTail] is recording.
  String? _strapTailWorkoutId;

  /// Whether the sensors are still recording a stopped workout's tail.
  bool get strapTailRunning => _strapTail?.isActive ?? false;

  void _cancelStrapTail() {
    _strapTail?.cancel();
    _strapTail = null;
  }

  /// A stopped workout's sensors bank what they have now and stay armed
  /// [kStrapTailSec] longer: heart-rate recovery is read off the minutes
  /// after the end ([kStrapTailSec]), which a strap disarmed at the stop
  /// never records. Then they disarm.
  ///
  /// Once the tail is banked the day is derived again ([onStrapTailBanked]):
  /// the stop's own derive ran before the tail existed, so its heart-rate
  /// recovery abstained.
  ///
  /// ponytail: an in-memory timer; a process killed (or an OS-suspended app)
  /// inside the tail leaves the link to the OS teardown and the tail shorter.
  Future<void> _startStrapTail(String? workoutId) async {
    // AWAITED: the finish screen reads the session back next.
    await HrsLink.instance.flush();
    await PolarPmdLink.instance.flush();
    _cancelStrapTail();
    _strapTailWorkoutId = workoutId;
    final arms = _sensorArms;
    _strapTail = Timer(strapTailFor, () async {
      _strapTail = null;
      if (arms != _sensorArms) return;
      await HrsLink.instance.disarm();
      if (arms != _sensorArms) return;
      await PolarPmdLink.instance.disarm();
      if (!_hostDisposed()) onStrapTailBanked();
      _releaseKeepAlive();
    });
  }

  /// Android: the foreground service a workout brought up goes with it when
  /// nothing else needs it. After the sensors' tail, which it keeps running.
  /// [routeEnded] drops the location type when the service stays. One call or
  /// the other, never both: Android kills the app when a service is stopped
  /// with a foreground start still pending.
  void _releaseKeepAlive({bool routeEnded = false}) {
    if (_hostDisposed()) return;
    if (!_needsKeepAlive()) {
      unawaited(EdgeTracking.stop(routeEnded: true));
    } else if (routeEnded && _routeTracker == null) {
      EdgeTracking.start(location: false);
    }
  }

  /// How long a stopped workout's sensors stay armed; a test shortens it.
  Duration strapTailFor = const Duration(seconds: kStrapTailSec);

  /// Asks for the derive that reads a banked tail.
  late void Function() onStrapTailBanked;

  Future<void> _disarmSensors() async {
    _cancelStrapTail();
    // Both are attempted: one failing must not leave the other armed.
    Object? first;
    try {
      await HrsLink.instance.disarm();
    } catch (e) {
      first = e;
    }
    try {
      await PolarPmdLink.instance.disarm();
    } catch (e) {
      first ??= e;
    }
    _releaseKeepAlive();
    if (first != null) throw first;
  }

  /// Start recording the route if the type is eligible and location permission
  /// is granted. Denial is surfaced (routeLocationIssue) — the workout still
  /// runs without a map, but the user is told why and how to fix it.
  Future<void> _maybeStartRouteTracking(String id, String type) async {
    // Lowercased for the same reason every other type lookup is: the stored
    // `type` column is free-form text and older rows carry mixed case.
    if (!typeRecordsRoute(type)) return;
    if (_routeTracker != null) return;
    routeLocationIssue = null;
    var perm = GpsPermissionStatus.error;
    try {
      perm = await GpsSource.ensurePermission();
    } catch (_) {
      perm = GpsPermissionStatus.error;
    }
    // The permission round-trip can outlive the whole AppState (a resumed
    // workout kicks this off unawaited during startup), so re-check both.
    if (_hostDisposed()) return;
    // The session may have ended while we awaited the permission dialog.
    if (activeWorkout?.workoutId != id) return;
    if (perm != GpsPermissionStatus.granted) {
      routeLocationIssue = perm;
      _log('Route tracking unavailable: ${perm.name}.');
      _notify();
      return;
    }
    // A route recorded before a "delete everything" is never written after
    // it: the tracker's last flush can run inside a stop the reset raced, and
    // GPS points with no session row are the worst thing to leave behind.
    final resetGen = ResetGate.generation;
    // A resumed session already has route rows under this id. Seed the
    // tracker from them, or its seq restarts at 0 and the REPLACE insert
    // overwrites the start of the stored route.
    final List<RoutePoint> stored;
    try {
      stored = [
        for (final r in await LocalDb.routePoints(id)) RoutePoint.fromRow(r),
      ];
    } catch (e) {
      _log('Route tracking unavailable: could not read stored route ($e).');
      routeLocationIssue = GpsPermissionStatus.error;
      _notify();
      return;
    }
    if (_hostDisposed()) return;
    if (activeWorkout?.workoutId != id || _routeTracker != null) return;
    // A stop or delete that began during the awaits above has already taken
    // the tracker down (both cancel the tick first, while activeWorkout is
    // still set); starting one now would leave GPS running after the session.
    if (_workoutTimer == null) return;
    final tracker = RouteTracker(
      sink: (batch) async {
        if (ResetGate.changedSince(resetGen)) {
          throw StateError('data reset in progress');
        }
        await LocalDb.appendRoutePoints(
          id,
          [for (final p in batch) p.toRow(id)],
        );
      },
      zoneNow: () => _zoneFor(activeWorkout?.currentHr ?? 0),
      notBeforeMs: activeWorkout?.startTime.millisecondsSinceEpoch,
    );
    tracker.resumeFrom(stored);
    _routeTracker = tracker;
    // Location switched off (or the permission pulled) mid-session.
    tracker.error.addListener(() {
      if (_hostDisposed() || !identical(_routeTracker, tracker)) return;
      final e = tracker.error.value;
      routeLocationIssue = e == null ? null : GpsSource.issueOf(e);
      _notify();
    });
    try {
      // Turning auto-pause on mid-workout takes effect from the next one.
      tracker.start(GpsSource.stream(standstillFixes: _autoPause()));
    } catch (_) {
      _routeTracker = null;
      routeLocationIssue = GpsPermissionStatus.error;
      _notify();
      return;
    }
    // Android: retype the already-running FGS to connectedDevice|location so
    // the OS keeps delivering fixes while a route session is live.
    EdgeTracking.start(location: true);
    _notify();
    _log('Route tracking started for $type.');
  }

  /// Re-attempt route tracking after the user fixed permissions (returns from
  /// Settings) or a recorder's stream errored. No-op while one records fine.
  Future<void> retryRouteTracking() async {
    final w = activeWorkout;
    if (w == null || w.workoutId == null) return;
    final rt = _routeTracker;
    if (rt != null) {
      if (rt.error.value == null) return;
      final perm = await GpsSource.ensurePermission();
      if (_hostDisposed() ||
          !identical(_routeTracker, rt) ||
          rt.error.value == null) {
        return;
      }
      if (perm != GpsPermissionStatus.granted) {
        routeLocationIssue = perm;
        _notify();
        return;
      }
      await rt.restart(() => GpsSource.stream(standstillFixes: _autoPause()));
      return;
    }
    await _maybeStartRouteTracking(w.workoutId!, w.type);
  }

  /// App resume: location may have just been turned on in Settings, which is
  /// where the live screen sends the user. Only after a named refusal: a start
  /// still waiting on its permission dialog has none, and must not get a twin.
  Future<void> retryRouteAfterSettings() async {
    if (routeLocationIssue == null) return;
    // A recorder that errored is still there and needs its stream back.
    final rt = _routeTracker;
    if (rt != null && rt.error.value == null) return;
    if (!await GpsSource.isAllowed()) return;
    if (_hostDisposed() || routeLocationIssue == null) return;
    await retryRouteTracking();
  }

  /// If the Live Activity's Finish button was tapped (App Intent set the flag),
  /// stop the workout here too. Called on app resume and polled from the 1 Hz
  /// workout tick.
  Future<void> maybeFinishFromLiveActivity() async {
    // On a cold relaunch the first resume lands while the reconcile is still
    // reading the live row back. Consuming then saw no workout, spent the tap,
    // and the rehydrated session ran on with nothing left to end it.
    final reconciling = _reconciling;
    if (reconciling != null) await reconciling;
    // Not reconciled yet: leave the flag latched. The rehydrated session's own
    // tick, or the next resume, consumes it.
    if (reconcilePending) return;
    // Consume FIRST. `&&` short-circuited the consume away whenever no session
    // was live, so a Finish tapped on a Live Activity that outlived the app
    // stayed latched on disk — and then ended the NEXT workout, days later, on
    // the first resume that happened to have one running.
    final asked = await WidgetService.consumeEndSessionFlag();
    final w = activeWorkout;
    if (asked == null || w == null) return;
    // A tap from before this session began was for an earlier one.
    final at = asked.at;
    if (at != null && at.isBefore(w.startTime)) return;
    try {
      await stopWorkout(endedAt: at);
    } catch (_) {
      // The consume already cleared the tap. A stop that failed keeps the
      // session live, so put the tap back for the next resume to retry.
      if (activeWorkout != null) await WidgetService.relatchEndSessionFlag();
      rethrow;
    }
  }

  /// Reconcile any session row still `status='live'` left over from a
  /// previous run — `stopWorkout()`'s finalize write never happened, almost
  /// certainly because the app was killed/crashed mid-workout. `activeWorkout`
  /// was PURELY in-memory and nothing ever restored it from this row, so after
  /// a restart the mini-player banner / live session screen (and their only
  /// "finish" control) became unreachable — the workout's sole remaining
  /// action was the detail screen's unconditional delete button ("can't stop
  /// workout, only delete"). Called once from [_init].
  ///
  /// - Recent (started, or last ticked, <= [_kMaxLiveWorkoutAgeMs] ago):
  ///   genuinely resumable —
  ///   rehydrate `activeWorkout` so the normal "hold to finish" flow works
  ///   again. Live per-second tallies (calories, strain, zone minutes) can't
  ///   be reconstructed from a single DB row, so they restart from zero going
  ///   forward rather than being fabricated — honest, not perfect, but no
  ///   worse than the row being permanently un-finishable otherwise.
  /// - Stale (older than the ceiling), or a malformed/second stray row:
  ///   almost certainly not something the user is still "in" — silently
  ///   finalize it (status: 'done') instead of resurfacing a days-old "still
  ///   live" banner. duration_min/calories are left unset rather than guessed
  ///   (we don't know the real end time or effort).
  static const int _kMaxLiveWorkoutAgeMs = 6 * 60 * 60 * 1000; // 6h
  Future<void> reconcileOrphanedLiveWorkout() {
    final f = _reconcileOrphanedLiveWorkout();
    _reconciling = f;
    return f.whenComplete(() {
      if (identical(_reconciling, f)) _reconciling = null;
    });
  }

  Future<void> _reconcileOrphanedLiveWorkout() async {
    var tapUnsaved = false;
    try {
      // Called unawaited from _init(); a concurrent startWorkout() could in
      // principle already be running by the time this DB round-trip resolves
      // (CodeRabbit flagged the race). Bail rather than clobber a real,
      // just-started activeWorkout and leak its timer.
      if (activeWorkout != null) return;
      final rows = await LocalDb.liveSessions();
      // RE-CHECK AFTER THE AWAIT. This is kicked unawaited from _init(), one
      // line before `initialized = true` makes the shell interactive — so the
      // user can tap "Start workout" INSIDE this DB round-trip. The pre-await
      // guard alone let us then overwrite a genuinely live `activeWorkout` with
      // the stale row AND assign a second `_workoutTimer` over the live one:
      // the first timer became unreachable, was never cancelled, and kept
      // running _tickWorkout at 2 Hz for the rest of the session — double
      // counting calories/strain/zone-seconds against a workout the user never
      // started.
      if (activeWorkout != null) return;
      if (rows.isEmpty) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      var resumed = false;
      DateTime? tap;
      for (final row in rows) {
        final startSec = (row['start_ts'] as num?)?.toInt();
        final ageMs = startSec == null ? null : nowMs - startSec * 1000;
        var recent =
            ageMs != null && ageMs >= 0 && ageMs <= _kMaxLiveWorkoutAgeMs;
        // A long hike or ride: started past the ceiling, but its last snapshot
        // says it was still going. Best-effort, an unreadable one is not.
        if (!resumed &&
            ageMs != null &&
            ageMs > _kMaxLiveWorkoutAgeMs &&
            row['end_ts'] == null) {
          try {
            final tick = (await LocalDb.liveWorkoutTally(
                row['id'] as String? ?? ''))?['updated_ts'];
            final quietMs = tick is num ? nowMs - tick.toInt() : -1;
            recent = quietMs >= 0 && quietMs <= _kMaxLiveWorkoutAgeMs;
          } catch (_) {}
          // The read is one more wait a new session can start in.
          if (activeWorkout != null) return;
        }
        if (!resumed && recent) {
          resumed = true;
          final startMs = startSec! * 1000;
          final id = row['id'] as String? ?? 'w$startMs';
          activeWorkout = _newLiveSession(
            startTime: DateTime.fromMillisecondsSinceEpoch(startMs),
            targetKcal: 300,
            workoutId: id,
            type: (row['type'] as String?) ?? 'other',
            resumed: true,
          );
          // Restore the per-second tallies a PREVIOUS process snapshotted
          // before it was killed — without this, strain/calories/zone
          // minutes silently restarted from zero on every resumed session
          // (the reported bug). Best-effort: a missing/corrupt row just
          // means the tallies genuinely start from zero, same as before.
          try {
            final tally = await LocalDb.liveWorkoutTally(id);
            if (tally != null) {
              final minuteHr = (jsonDecode(tally['per_minute_hr'] as String)
                      as List)
                  .map((v) => (v as num?)?.toDouble())
                  .toList();
              final zoneSecondsIn = (jsonDecode(
                tally['zone_seconds'] as String,
              ) as List)
                  .map((v) => (v as num).toDouble())
                  .toList();
              final secondsByBpm = (jsonDecode(
                tally['seconds_by_bpm'] as String,
              ) as Map)
                  .map(
                    (k, v) =>
                        MapEntry(int.parse(k as String), (v as num).toDouble()),
                  );
              activeWorkout!.restoreTally(
                minuteHr: minuteHr,
                zoneSecondsIn: zoneSecondsIn,
                secondsByBpm: secondsByBpm,
                maxHrSeenIn: (tally['max_hr_seen'] as num?)?.toInt() ?? 0,
              );
              _log('[workout] restored live tallies from before the relaunch (id=$id).');
            }
          } catch (e) {
            _log('[workout] could not restore live tally for $id: $e — tallies resume from zero.');
          }
          // Without this, `workoutStepsMeasured` (gated on _workoutRawBase
          // != null) stays null for the rest of this resumed session, and
          // stopWorkout()
          // would persist 0 steps even once real pedometer data resumes
          // flowing — CodeRabbit caught this. Mirrors startWorkout()'s own
          // snapshot: steps count from zero going forward, same as
          // calories/strain/zone-minutes already (honestly) do here.
          _resetWorkoutStepState();
          _workoutRawBase = _liveRaw();
          // The steps before the relaunch are gone, so a count from here
          // would be only part of the session: it stays unmeasured rather
          // than banking as the total (see [_workoutStepsGap]).
          _workoutStepsGap = true;
          _zoneAlert = _zoneAlertEnabled()
              ? ZoneCrossingAlert(targetZone: _zoneAlertTargetZone())
              : null;
    // A first night may have been derived since init. This read finishes
    // after the session below is constructed, so it back-fills the anchor on
    // `activeWorkout` when it lands rather than blocking the start.
    unawaited(_refreshNightlyRhr());
          // Never overwrite a live timer reference without cancelling it.
          _workoutTimer?.cancel();
          _workoutTimer = Timer.periodic(
            const Duration(seconds: 1),
            (_) => _tickWorkout(),
          );
          _log('[workout] resumed a live session still running after restart (id=$id).');
          // Re-arm GPS for the REST of the session. Without this a resumed
          // workout recorded no further route at all: the timer/calories/strain
          // all came back, the map silently never did, and the athlete only
          // found out at the finish screen. `_maybeStartRouteTracking` is a
          // no-op for non-route types and re-appends to the SAME workout_route
          // rows (`id` is unchanged), so the pre-restart part of the route is
          // kept and the gap shows honestly as a segment break.
          unawaited(_maybeStartRouteTracking(id, activeWorkout!.type));
          _sensorArms++;
          _armSensors();
          _setWorkoutActive(true);
          ScreenWake.enable();
          LiveActivity.resume();
          _laPaused = null;
          _nudgeLive(); // a resumed workout owns its streams too
        } else {
          // A stale live row has no end_ts (it was never stopped). We don't
          // know when the workout actually ended (edge#277), so this is NEVER
          // exported to Health: [end_ts] here is fabricated, so a
          // [start,end_ts] Health workout sample would report a bogus
          // duration as real data.
          // `end_ts_fabricated` records that so `_writeOneWorkout` can skip it
          // on every later periodic export pass too, not just this call site —
          // without the flag the row looks like any other finished workout and
          // gets exported on the next drain/derive cycle regardless.
          //
          // The stamp is the LAST TALLY SNAPSHOT (written every 30 s while the
          // session ticked), not reconcile-time: a run killed at 18:40 and
          // reopened at 07:30 would otherwise span the whole night, and the
          // substrate re-score bills that night's HR as workout calories,
          // strain and zone minutes, and the suggestion sweep retires every
          // auto-detected workout inside it. No snapshot means it never
          // ticked, so there is no evidence it ran past its start.
          final nowSec = nowMs ~/ 1000;
          final startTs = (row['start_ts'] as num?)?.toInt() ?? nowSec;
          final hadRealEnd = row['end_ts'] != null;
          // Best-effort: a failed or malformed snapshot read falls back to
          // startTs rather than leaving this (and later) stale rows unfinalized.
          var lastTickSec = startTs;
          if (!hadRealEnd) {
            try {
              final updatedTs = (await LocalDb.liveWorkoutTally(
                row['id'] as String? ?? '',
              ))?['updated_ts'];
              if (updatedTs is num) lastTickSec = updatedTs.toInt() ~/ 1000;
            } catch (_) {}
          }
          // A Finish tapped on the lock screen after the process died is the
          // real end. Rows come newest first, so the newest one that began
          // before the tap takes it. Only for a row past the ceiling with no
          // session live: one that is resumed, or was just started, still
          // needs the flag ([maybeFinishFromLiveActivity]).
          DateTime? tapped;
          if (!hadRealEnd &&
              activeWorkout == null &&
              ageMs != null &&
              ageMs > _kMaxLiveWorkoutAgeMs) {
            tap ??= (await WidgetService.consumeEndSessionFlag())?.at;
            final ms = tap?.millisecondsSinceEpoch;
            if (ms != null && ms >= startTs * 1000 && ms <= nowMs) {
              tapped = tap;
              tap = null;
            }
          }
          final finalEndTs = (row['end_ts'] as int?) ??
              (tapped != null
                  ? tapped.millisecondsSinceEpoch ~/ 1000
                  : math.max(startTs, math.min(lastTickSec, nowSec)));
          // The draft outlives the process: when it is this row's own it
          // fills what the row lacks. A weight corrected on the row while the
          // session was live is newer than the draft, so the row's stays.
          final carried =
              _carriedFromDraft(row['type'] as String?, startTs * 1000);
          final activity = activityByName(row['type'] as String?);
          final draft =
              activity == null ? null : _draftFor(activity, startTs * 1000);
          final endAt = DateTime.fromMillisecondsSinceEpoch(finalEndTs * 1000);
          final pausesJson = _pausesJson(draft, tapped ?? endAt);
          final done = <String, Object?>{
            ...row,
            if (tapped != null || pausesJson != null)
              'duration_min': _clockSince(
                DateTime.fromMillisecondsSinceEpoch(startTs * 1000),
                tapped ?? endAt,
                draft,
              ).inMinutes,
            'pauses_json': ?pausesJson,
            if (carried != null && row['load_kg'] == null)
              'load_kg': carried.loadKg,
            if (carried != null && row['body_kg'] == null)
              'body_kg': carried.bodyKg,
            'private':
                _privateFlag(row['type'] as String?, startTs * 1000, row),
            'status': 'done',
            'end_ts': finalEndTs,
            'end_ts_fabricated': hadRealEnd
                ? (row['end_ts_fabricated'] ?? 0)
                : (tapped != null ? 0 : 1),
          };
          try {
            await LocalDb.putSession(done);
          } catch (_) {
            // The consume already cleared the tap, and the row is still live:
            // put it back for the next reconcile, even one this row did not
            // take, since an older row may.
            if (tapped != null || tap != null) {
              tapUnsaved = true;
              await WidgetService.relatchEndSessionFlag();
            }
            rethrow;
          }
          if (tapped != null && _healthSyncEnabled()) {
            unawaited(_exportToHealth(done));
          }
          // Never resumed, so its tally snapshot (if any) is now orphaned.
          unawaited(LocalDb.deleteLiveWorkoutTally(row['id'] as String? ?? ''));
          await _dismissSupersededSuggestions(
            startSec: startTs,
            endSec: finalEndTs,
          );
          _log('[workout] finalized a stale live-session row from a previous run (id=${row['id']}).');
        }
      }
      if (resumed) {
        _notify();
      } else if (activeWorkout == null) {
        // Only stale rows: their lock-screen activity still counts up.
        LiveActivity.end();
      }
    } catch (e) {
      _log('[workout] reconcile orphaned live session failed: $e');
    } finally {
      // A resume with no session would spend the tap put back above. A session
      // started meanwhile needs the flag for its own Finish.
      reconcilePending = tapUnsaved && activeWorkout == null;
    }
  }

  /// The stop in progress, handed to every caller that arrives before it
  /// settles. A stop can be started from the Live Activity on resume, the live
  /// screen's Finish, the mini-bar and the band double-tap, and it spends
  /// seconds in sensor and GPS flushes before it clears [activeWorkout]. A
  /// second stop that got past the entry check while the first was parked in
  /// those flushes wrote the session twice, cancelled the first stop's
  /// recovery tail, and, when the first finished under it, hit a null
  /// `activeWorkout` — so a workout that was saved was reported as unsaved.
  /// The stop in progress for each session. A second session can start while
  /// a dropped one is still clearing up, and its stop is its own: never
  /// answered by, or queued behind, the first's.
  final Expando<Future<void>> _stopOf = Expando<Future<void>>();

  /// The latest stop still running, for a caller that asks after its session
  /// has already gone.
  Future<void>? _lastStop;

  /// The stop time a session's stop captured. While it is set that session's
  /// clock, pause state and tallies hold: a stop can wait on the set read, and
  /// what accrues in that wait would be saved beside the earlier end time.
  final Expando<DateTime> _stopBoundary = Expando<DateTime>();

  /// What a session's last stop read. A retry of a failed stop for the same
  /// moment reuses its counts: steps since then are not the session's.
  final Expando<_StopSnapshot> _lastSnap = Expando<_StopSnapshot>();

  /// A stop has taken its end time and not failed: nothing after it counts.
  bool get stopping {
    final w = activeWorkout;
    return w != null && _stopBoundary[w] != null;
  }

  /// The last session a stop dropped as too short (B7), so Finish can tell a
  /// drop from a save without reading the row back.
  String? droppedSessionId;

  /// The last few sessions a stop dropped, so a Finish still finds its own
  /// drop when a second session was dropped before it read the answer.
  final List<String> _droppedIds = [];
  bool wasDropped(String id) => _droppedIds.contains(id);

  /// [endedAt] is when the user ended it, for a stop only read later.
  Future<void> stopWorkout({DateTime? endedAt}) {
    final w = activeWorkout;
    // No session left: whatever stop is still clearing up is the answer.
    if (w == null) return _lastStop ?? Future<void>.value();
    final inFlight = _stopOf[w];
    if (inFlight != null) return inFlight;
    final stop = _stopOrDrop(w, endedAt);
    _stopOf[w] = stop;
    _lastStop = stop;
    // Cleared on failure too: a failed write keeps the session live, and the
    // retry has to run a fresh stop rather than replay the error.
    return stop.whenComplete(() {
      if (identical(_stopOf[w], stop)) {
        _stopOf[w] = null;
        // A failed stop keeps the session live: its tallies run again.
        _stopBoundary[w] = null;
      }
      if (identical(_lastStop, stop)) _lastStop = null;
      LiveDraft.dropping = false;
    });
  }

  /// B7: a session under [kMinManualWorkoutSec] of session time with nothing
  /// typed in it is a mis-tap, the floor a past workout is already held to.
  /// It ends the way a deleted live one does, torn down with nothing written,
  /// and the `status='live'` row from start goes too: the relaunch reconcile
  /// would otherwise resume it, or finalize it into the "00:00 · 0.0 strain"
  /// row History showed.
  Future<void> _stopOrDrop(LiveWorkoutState w, DateTime? endedAt) async {
    final id = w.workoutId;
    // The stop time is taken before any await: the set read below can wait
    // behind other database work, and that wait is not session time.
    final asked = DateTime.now();
    final now =
        endedAt != null && endedAt.isBefore(asked) ? endedAt : asked;
    _stopBoundary[w] = now;
    // Everything the stop reads is read now, before any wait: the pause-
    // adjusted clock (a Pause tapped during the wait would read back as a
    // negative open pause), the step count (the computed one, not the raw
    // total, which a reconnect can rebase) and the heart rate the recovery
    // check compares against.
    final last = _lastSnap[w];
    final failed = last != null && last.at == now ? last : null;
    final snap = _StopSnapshot(
      at: now,
      elapsed: _sessionClock(w, now),
      pausesJson: _pausesJson(LiveDraft.current, now),
      steps: failed != null
          ? failed.steps
          : _workoutStepsMeasuredAt(now.millisecondsSinceEpoch),
      cadence: failed != null ? failed.cadence : _measuredCadence(),
      // The reading now says nothing about a stop tapped a while ago.
      hr: asked.difference(now).inSeconds < 5 ? _liveHrFresh() : null,
    );
    _lastSnap[w] = snap;
    // A typed set is the one thing in a session no sensor can reproduce, so
    // its session is kept, and so is one whose sets could not be read. The
    // draft counts too: a failed set bank leaves a set there and not in the
    // table.
    if (id == null ||
        snap.elapsed.inSeconds >= kMinManualWorkoutSec ||
        _draftHasSets()) {
      return _stopWorkoutOnce(snap);
    }
    final typed = await LocalDb.strengthSets(
      id,
    ).then((s) => s.isNotEmpty, onError: (_) => true);
    // A reset or a delete ended it during the read, and a new session may
    // have started: this stop is not that session's.
    if (!identical(activeWorkout, w)) return;
    // A set typed while the read waited is in the draft, not yet in the
    // table: it counts too.
    if (typed || _draftHasSets()) return _stopWorkoutOnce(snap);
    // From here a new set would be deleted with the session: the log refuses
    // them until the stop settles (cleared with the stop, kept or dropped).
    LiveDraft.dropping = true;
    // Deleted while the session is still live, so a failed delete is a
    // failed stop: the session keeps running and a retry runs a fresh stop,
    // as after a failed save. A kill after it leaves no row to resume.
    try {
      await LocalDb.deleteSession(id);
    } catch (e) {
      _log('[workout] could not remove session $id: $e — keeping it live');
      rethrow;
    }
    if (!identical(activeWorkout, w)) return;
    droppedSessionId = id;
    _droppedIds.add(id);
    if (_droppedIds.length > 8) _droppedIds.removeAt(0);
    await _cancelActiveWorkoutTeardown();
    // The session is gone and its draft with it: a session that starts during
    // the clean-up below is not under this drop's gate.
    LiveDraft.dropping = false;
    // Again after the teardown, which flushes the route tail under this id.
    try {
      await LocalDb.deleteSession(id);
    } catch (e) {
      _log('[workout] could not clear the route tail of session $id: $e');
    }
    _notify();
    _log('Live session under a minute. Not saved.');
  }

  bool _draftHasSets() {
    final sets = LiveDraft.current?.data['sets'];
    return sets is List && sets.isNotEmpty;
  }

  /// The live draft, when it is the one setup opened for the session of [a]
  /// that started at [startMs].
  LiveDraft? _draftFor(Activity a, int startMs) {
    final d = LiveDraft.current;
    if (d == null || d.activityKey != a.typeKey) return null;
    final lag = d.startedAt.millisecondsSinceEpoch - startMs;
    return lag < 0 || lag > 60000 ? null : d;
  }

  /// The sets typed into this session's draft. Empty without one.
  List<LoggedSet> _draftSetsFor(String? type, int startMs) {
    final a = activityByName(type);
    final d = a == null ? null : _draftFor(a, startMs);
    return d == null ? const [] : loggedSetsFromDraft(d.data['sets']);
  }

  /// The private flag a finished row is written with: the row's own, else
  /// setup's toggle on the draft, else the activity's default. In the one
  /// writer so no way of ending a session can drop it, or export it first.
  int _privateFlag(String? type, int startMs, Map<String, dynamic>? row) {
    if (row?['private'] == 1) return 1;
    final a = activityByName(type);
    if (a == null) return 0;
    return (_draftFor(a, startMs)?.private ?? a.private) ? 1 : 0;
  }

  /// The pack weight and body weight the setup screen put on the live draft,
  /// when that draft is for the session of [type] that started at [startMs];
  /// null otherwise (an activity that keeps neither, no draft, or a draft for
  /// something else). [startWorkout] clears the draft and setup opens the
  /// session's own right after, so a matching one began within moments of the
  /// session: the minute allowed is slack, and a leftover from another
  /// session, which began earlier or much later, is not taken for this one.
  ({double? loadKg, double? bodyKg})? _carriedFromDraft(
      String? type, int startMs) {
    final a = activityByName(type);
    if (a == null || !keepsBodyWeight(a)) return null;
    final d = _draftFor(a, startMs);
    if (d == null) return null;
    // A strength session without a pull-up or dip has no use for it.
    if (!loadCarried.contains(a.name) &&
        !loggedSetsFromDraft(d.data['sets'])
            .any((s) => wholeBodyLifts.contains(s.exerciseKey))) {
      return null;
    }
    final kg = (d.data['load_kg'] as num?)?.toDouble();
    return (loadKg: kg != null && kg > 0 ? kg : null, bodyKg: d.weightKg);
  }

  /// A stop that could not save keeps the session live, so the teardown it
  /// already did is undone: otherwise the banner reads live while nothing
  /// ticks, the route is dead, and the retry stamps an end that includes the
  /// dead gap.
  void _resumeAfterFailedStop(LiveWorkoutState w) {
    if (!identical(activeWorkout, w)) return;
    // The stop armed the recovery tail; the session is live again, so the
    // tail must not disarm the sensors mid-workout.
    _cancelStrapTail();
    _workoutTimer?.cancel();
    _workoutTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _tickWorkout(),
    );
    _setWorkoutActive(true);
    ScreenWake.enable();
    final id = w.workoutId;
    if (id != null) unawaited(_maybeStartRouteTracking(id, w.type));
  }

  Future<void> _stopWorkoutOnce(_StopSnapshot snap) async {
    final w = activeWorkout;
    if (w == null) return;
    // "Delete everything" can run while the teardown below is awaiting:
    // [discardForReset] then drops this session, and a stop that carried on
    // would either crash on the nulled session or save it into the wiped
    // store. Checked after every await that a reset can land behind.
    final resetGen = ResetGate.generation;
    bool discarded() =>
        !identical(activeWorkout, w) || ResetGate.changedSince(resetGen);
    // Step coverage is judged at the moment of stop: the teardown awaited
    // below can take long enough to look like an accel gap that never happened.
    final stopMs = snap.at.millisecondsSinceEpoch;
    // Read before the teardown awaits below: the recovery check compares the
    // heart rate a minute later against this one.
    final hrAtStop = snap.hr;
    // The step count too, before the flushes: steps taken while they wait are
    // not this session's. The computed count, not the raw total, which a
    // reconnect can rebase underneath a captured one. Nullable: an unmeasured
    // workout must leave the column unset rather than bank a zero that reads
    // as "you took no steps".
    final wSteps = snap.steps;
    _workoutTimer?.cancel();
    _workoutTimer = null;
    // Stop GPS route recording and AWAIT the buffered-tail flush before the
    // finish screen loads the route — an unawaited stop raced the navigation
    // and the finish/detail map missed the last batch of fixes.
    final rt = _routeTracker;
    _routeTracker = null;
    routeLocationIssue = null;
    if (rt != null) {
      try {
        final unsaved = await rt.stop();
        if (unsaved > 0) {
          _log('[workout] route tail incomplete: $unsaved GPS point(s) '
              'could not be saved.');
        }
      } catch (_) {}
      // Android: drop the FGS back to connectedDevice-only now the route ended.
      EdgeTracking.start(location: false);
    }
    if (discarded()) return;
    // Release the display unconditionally — not inside the `rt != null` branch.
    // A session that never got a tracker (permission denied) still armed
    // nothing, but a session whose tracker was already cleared by another path
    // would otherwise leave the screen pinned awake until the app is killed.
    // AWAITED, like the route tail: an unflushed sensor races the finish screen
    // and the last buffered batch of sensor beats never reaches the database.
    // The sensors stay armed for the recovery tail ([_startStrapTail]).
    await _startStrapTail(w.workoutId);
    if (discarded()) {
      // A reset's disarm already ran; the tail just armed must not outlive it.
      if (ResetGate.changedSince(resetGen)) await _disarmSensors();
      return;
    }
    ScreenWake.releaseOwner('workout');
    _setWorkoutActive(false);
    // Off the clock, not the last tick: a session finished while still paused
    // after a relaunch has never ticked, and its elapsed is still zero.
    w.elapsed = snap.elapsed;
    // Nullable for the same reason `steps` below is: an unanchored profile
    // means this session was never costed, and a 0 in the column reads as
    // "burned nothing" rather than "not measured".
    final finalKcal = w.caloriesOrNull;
    final wCadence = snap.cadence;
    // Persist the finalized session before clearing the live state. zone_min =
    // the per-zone seconds the 1 Hz tick accumulated (Z1..Z5, minutes).
    final id = w.workoutId ?? 'w${w.startTime.millisecondsSinceEpoch}';
    final zoneMin = w.zoneMinutes();
    // The user's stop, not after the awaited flushes above: the minutes
    // after it are the recovery tail, not the workout.
    final endTs = stopMs ~/ 1000;
    // Which strap measured this workout. `putSession` is INSERT OR REPLACE, so
    // an omitted key would blank the stamp startWorkout banked — keep that one
    // when the link has since dropped rather than downgrading a real answer to
    // "unknown".
    // A failed read is a failed stop, the same as a failed write below: the
    // session stays live for a retry, so nothing is written from a row that
    // could not be read.
    final Map<String, dynamic>? existing;
    try {
      existing = await LocalDb.session(id);
    } catch (e) {
      // A reset that wiped the store under this read is not a failed save.
      if (discarded()) return;
      _log('[workout] could not save session $id: $e — keeping it live');
      _resumeAfterFailedStop(w);
      _notify();
      rethrow;
    }
    final bandFamily =
        _linkDeviceFamily() ?? (existing?['device_family'] as String?);
    // The pack weight is carried in this row for the same reason: whichever
    // way the session ended (the live screen, the Live Activity, a band
    // double-tap, the mini-bar), this is the one writer, so none of them can
    // drop it. The row's own values stay: a weight corrected on the row while
    // the session was live is newer than the draft, and a retried stop never
    // blanks them. The draft fills what the row lacks.
    final carried =
        _carriedFromDraft(w.type, w.startTime.millisecondsSinceEpoch);
    final loadKg = existing?['load_kg'] ?? carried?.loadKg;
    final bodyKg = existing?['body_kg'] ?? carried?.bodyKg;
    if (discarded()) return;
    final sessionRow = {
      'id': id,
      'start_ts': w.startTime.millisecondsSinceEpoch ~/ 1000,
      'end_ts': endTs,
      'type': w.type,
      'status': 'done',
      'calories': finalKcal,
      'strain': w.strain,
      'max_hr': w.maxHrSeen > 0 ? w.maxHrSeen : null,
      'duration_min': w.elapsed.inMinutes,
      'pauses_json': snap.pausesJson,
      'zone_min_json': jsonEncode(
        zoneMin.any((v) => v > 0) ? zoneMin : const <num>[],
      ),
      if (wSteps != null && wSteps > 0) 'steps': wSteps,
      'cadence_spm': ?wCadence,
      'source': 'manual',
      'device_family': bandFamily,
      'load_kg': loadKg,
      'body_kg': bodyKg,
      'private':
          _privateFlag(w.type, w.startTime.millisecondsSinceEpoch, existing),
      // entered_distance_m is left out on purpose: putSession keeps the stored
      // one atomically, so a distance saved mid-stop is not overwritten.
      'created_at': w.startTime.millisecondsSinceEpoch,
    };
    // AWAITED, and the live state is not cleared until it lands. This was
    // fire-and-forget with `activeWorkout = null` on the next line: the
    // in-memory session is the ONLY other copy, so a failed write silently
    // destroyed the whole workout while the summary screen rendered it in full.
    // On a throw the session stays live — every teardown above is idempotent,
    // so calling stopWorkout() again is a clean retry — and the exception
    // propagates instead of being reported as a finished, saved session.
    try {
      // Before the draft is cleared below: a set whose own write failed is
      // only there, and not every stop goes through Finish.
      final sets =
          _draftSetsFor(w.type, w.startTime.millisecondsSinceEpoch);
      if (sets.isNotEmpty) {
        await LocalDb.replaceStrengthSets(id, strengthSetsToRows(sets));
        if (discarded()) return;
      }
      await LocalDb.putSession(sessionRow);
      final sensor = _workoutSensor;
      if (sensor != null) await LocalDb.stampSessionSensor(id, sensor);
      // The session is durable — tell the screens that read sessions. Without
      // this the Workout tab, which loads once and caches, showed no trace of
      // the workout you had just finished in History, "This week", "Tracked"
      // or the weekly load until the app was restarted.
      _bumpInsights();
      // The session is durable now; its scratch tally snapshot (if any) is
      // no longer needed and would otherwise be restored onto a FUTURE
      // workout that happens to reuse this id. AWAIT any save the last tick
      // already dispatched before deleting — otherwise that save can land
      // AFTER this delete and resurrect the row (Sourcery-flagged race).
      await _awaitPendingTallyPersist();
      unawaited(LocalDb.deleteLiveWorkoutTally(id));
      // Retire any auto-detected suggestion this live session covers, so it
      // doesn't keep asking "did you work out?" about a workout already saved.
      await _dismissSupersededSuggestions(
        startSec: sessionRow['start_ts'] as int,
        endSec: endTs,
      );
    } catch (e) {
      _log('[workout] could not save session $id: $e — keeping it live');
      _resumeAfterFailedStop(w);
      _notify();
      rethrow;
    }
    // Session-triggered Health export (issue #130) — don't wait for the next
    // day_result/derive pass (which may not run at all if the band isn't
    // connected right now); write this workout to Apple Health/Health Connect
    // immediately. Best-effort, never throws, no-ops if sync is off.
    // A reset that started while the save was landing has already discarded
    // this session; exporting or re-syncing it would carry it past the wipe.
    if (ResetGate.changedSince(resetGen)) return;
    if (_healthSyncEnabled()) {
      unawaited(_exportToHealth(sessionRow));
    }
    activeWorkout = null;
    // The draft (and its pause) belongs to this session. Ended from the Live
    // Activity or a double-tap, a paused draft used to outlive it and freeze
    // the next session's tick.
    // Its clock stops at the stop: a live screen still open on it builds the
    // summary from that clock, and a lock-screen Finish can be hours old.
    final draft = LiveDraft.current;
    final stoppedAt = DateTime.fromMillisecondsSinceEpoch(stopMs);
    if (draft != null && (draft.pausedAt?.isAfter(stoppedAt) ?? true)) {
      draft.pausedAt = stoppedAt;
    }
    LiveDraft.clear();
    _resetWorkoutStepState();
    _zoneAlert = null;
    _startRecoveryWatch(
        peak: w.maxHrSeen,
        atStop: hrAtStop,
        stoppedAt: DateTime.fromMillisecondsSinceEpoch(stopMs));
    _notify();
    _log(
      finalKcal == null
          ? 'Live session ended. No calorie anchors in the profile.'
          : 'Live session ended. Burned $finalKcal kcal.',
    );
    LiveActivity.end();
    // The workout's ownership ends: a workout stopped while backgrounded used
    // to leave FULL live armed with no consumer, and the keep-alive then
    // re-armed the 100 Hz flood every 30 s until the next lifecycle transition.
    _nudgeLive();
    // A workout often rides the live feed; if the connection blipped during it, the
    // band may hold that window in flash. Pull it now over the live connection so the
    // just-finished session isn't left with a gap.
    unawaited(_forceResync());
  }

  /// Tears down the in-memory live-workout state (timer, GPS route tracker,
  /// Live Activity) WITHOUT persisting anything — unlike a [stopWorkout] that
  /// keeps the session, which finalizes and writes it. Used by [deleteWorkout]
  /// below when the row being deleted happens to be the one currently live:
  /// just nulling `activeWorkout` left the timer still ticking, the route
  /// tracker still appending GPS points, and the Live Activity still showing,
  /// all against a workout id that no longer has a backing DB row.
  Future<void> _cancelActiveWorkoutTeardown() async {
    // The session this teardown is for. A second teardown (a delete) or a new
    // session can land during the awaits below; what is cleared after them is
    // only ever this session's.
    final owner = activeWorkout;
    final tallyId = owner?.workoutId;
    _workoutTimer?.cancel();
    _workoutTimer = null;
    // AWAIT any save the last tick already dispatched before deleting — see
    // the matching comment in stopWorkout.
    await _awaitPendingTallyPersist();
    if (tallyId != null) unawaited(LocalDb.deleteLiveWorkoutTally(tallyId));
    final rt = _routeTracker;
    _routeTracker = null;
    routeLocationIssue = null;
    if (rt != null) {
      try {
        final unsaved = await rt.stop();
        if (unsaved > 0) {
          _log('[workout] route tail incomplete: $unsaved GPS point(s) '
              'could not be saved.');
        }
      } catch (_) {}
    }
    // AWAITED, like the route tail: an unawaited disarm races the finish screen
    // and the last buffered batch of sensor beats never reaches the database.
    // A discarded workout has no recovery tail to record. A disarm that fails
    // is logged: the in-memory session below still has to be released.
    try {
      await _disarmSensors();
    } catch (e) {
      _log('[workout] sensor disarm failed during teardown: $e');
    }
    // Another teardown already cleared it, or a new session is running now:
    // neither is this one's to clear.
    if (!identical(activeWorkout, owner)) {
      _releaseKeepAlive(routeEnded: rt != null);
      return;
    }
    ScreenWake.releaseOwner('workout');
    _setWorkoutActive(false);
    activeWorkout = null;
    LiveDraft.clear();
    _releaseKeepAlive(routeEnded: rt != null);
    _nudgeLive(); // the workout's stream ownership ends with it
    _resetWorkoutStepState();
    _zoneAlert = null;
    LiveActivity.end();
  }

  /// "Delete everything": end a live workout without saving it and disarm
  /// the workout sensors, including a stopped workout's recovery tail. An
  /// armed strap otherwise keeps banking beats into the database the reset
  /// is emptying, and the primary band's unpair does not reach it.
  Future<void> discardForReset() async {
    _stopRecoveryWatch(clearCard: true);
    _notify();
    if (activeWorkout != null) {
      await _cancelActiveWorkoutTeardown();
    } else {
      await _disarmSensors();
    }
  }

  /// Delete a stored workout session and, if it happens to be the one
  /// currently tracked as "live", fully tear down that live state too (see
  /// [_cancelActiveWorkoutTeardown]). Previously the UI called
  /// `repo.deleteWorkout(id)` directly — that only removed the DB row, so
  /// deleting a session right after finishing it (before this in-memory
  /// state was independently cleared) could leave the app still showing
  /// "Run live" until a manual refresh/restart; and deleting a workout that
  /// was GENUINELY still live would have left its timer/route tracker/Live
  /// Activity running against a deleted id.
  ///
  /// Teardown runs BEFORE the delete: stopping the route tracker flushes its
  /// tail under this id, which would otherwise land after the delete.
  Future<void> deleteWorkout(String id) async {
    final live = activeWorkout?.workoutId == id;
    if (live) await _cancelActiveWorkoutTeardown();
    // A deleted workout's recovery tail is recorded for nothing.
    if (strapTailRunning && _strapTailWorkoutId == id) await _disarmSensors();
    // The live session is already gone either way: a failed delete leaves its
    // row `status='live'`, which the relaunch reconcile finalizes. The UI still
    // has to hear that nothing is live any more.
    try {
      await _repo()?.deleteWorkout(id);
    } finally {
      if (live) _notify();
    }
  }

  /// Session-triggered Health export for one just-finished workout (issue
  /// #130) — for callers outside this class that write a `sessions` row
  /// directly rather than going through [stopWorkout]. See
  /// [HealthExporter.exportWorkout] for why this can't just wait for the next
  /// day export. Best-effort, never throws.
  ///
  /// This used to take the row, and its only two call sites went out with the
  /// old `lib/ui/workouts` — leaving it callerless while `logManualWorkout`
  /// paths (the coach, the log-workout sheet) exported nothing at all. Those
  /// callers hold the `workout_id` the repo hands back, not the row, and most
  /// of them have no AppState to reach for either, so the seam that matters is
  /// [HealthExporter.exportWorkoutId] and this just forwards to it.
  Future<bool> exportWorkoutToHealth(String? sessionId) =>
      HealthExporter.exportWorkoutId(sessionId);

  /// The idle nudge's body. localizedNotificationText parses this exact
  /// wording back to translate it, so the two change together.
  static String idleNudgeBody(int minutes) =>
      'Nothing above resting effort has been recorded for $minutes minutes. '
      'If the session is over, finish it from the Workout tab.';

  /// Ask about a session that has gone quiet — the [WorkoutIdleWatch] ask.
  ///
  /// Once per session EVER, belt and braces: the watch stops on
  /// [WorkoutIdleWatch.confirmFired], and the dedupeKey is claimed
  /// persistently by FiredKeyStore, so even a session resumed after a crash
  /// (same id) cannot re-fire. `confirmFired` only on a real present — a drop
  /// (quiet hours, muted reminders) releases the key and leaves the watch's
  /// retry loop running, which is what turns an overnight ask into the
  /// morning nudge instead of a loss.
  Future<void> _nudgeIdleWorkout(LiveWorkoutState w) async {
    try {
      final id = w.workoutId ?? 'w${w.startTime.millisecondsSinceEpoch}';
      final fired = await NotificationCenter.instance.emit(
        NotificationEvent(
          dedupeKey: '$id:workout_idle',
          category: NotifCategory.reminders,
          // NORMAL: the prompt sanction in classOf requires it, same as the
          // movement and detected-workout prompts.
          priority: NotifPriority.normal,
          title: 'Still working out?',
          body: idleNudgeBody(w.idleWatch.nudgeAfter.inMinutes),
          date: todayLabel(),
          route: kRouteWorkoutIdle,
        ),
      );
      if (fired) {
        w.idleWatch.confirmFired();
        _log('[workout] idle nudge fired for $id');
      }
    } catch (e) {
      _log('[workout] idle nudge skipped: $e');
    }
  }

  /// Wall time since start minus every pause, the in-progress one included —
  /// the same clock the live screen's draft shows.
  Duration _sessionClock(LiveWorkoutState w, DateTime now) =>
      _clockSince(w.startTime, now, LiveDraft.current);

  /// The pauses of [d] up to [end], as `sessions.pauses_json` keeps them. Null
  /// without one.
  static String? _pausesJson(LiveDraft? d, DateTime end) {
    final endMs = end.millisecondsSinceEpoch;
    final spans = [
      for (final (a, b) in d?.pauseSpansMs ?? const <(int, int)>[])
        if (a < endMs) [a, math.min(b, endMs)],
    ];
    return spans.isEmpty ? null : jsonEncode(spans);
  }

  /// [_sessionClock] for a session that is not live, with its own draft.
  Duration _clockSince(DateTime start, DateTime now, LiveDraft? d) {
    // A pause that began after [now] (a stop tapped earlier) takes nothing off.
    final inPause = d?.pausedAt == null
        ? 0
        : math.max(0, now.difference(d!.pausedAt!).inSeconds);
    final v = now.difference(start) -
        Duration(seconds: (d?.pausedSec ?? 0) + inPause);
    return v.isNegative ? Duration.zero : v;
  }

  // Shorter than the policy's 8 s stop hold and the tracker's 15 s stall flag:
  // a speed older than this is dropped, so a GPS dropout cannot finish a hold.
  static const _autoPauseSpeedMaxAge = Duration(seconds: 5);

  /// Pauses at a standstill and resumes on movement, through the same draft
  /// call the button uses. GPS speed only: no tracker, no fix, a stalled
  /// stream or an unknown activity means no decision.
  void _autoPauseTick(LiveWorkoutState w, DateTime now) {
    final d = LiveDraft.current;
    final rt = _routeTracker;
    // Standing still through a rest is part of an interval plan, and a pause
    // would freeze its countdown.
    final intervals =
        d?.workSec != null && d?.restSec != null && d?.rounds != null;
    if (!_autoPause() || intervals) {
      // Switched off mid-session: drop the stop/resume holds and give back a
      // pause the policy owns, so neither outlives the setting.
      _autoPausePolicy = null;
      if (d != null && d.pausedByAuto) d.setPaused(false);
      return;
    }
    if (d == null || rt == null) return;
    var policy = _autoPausePolicy;
    if (policy == null) {
      final a = activityByName(w.type);
      final speeds = a == null || !a.gps
          ? null
          : a.gait
              ? AutoPauseSpeeds.foot
              : (a.name == 'Cycling' || a.name == 'Mountain biking')
                  ? AutoPauseSpeeds.ride
                  : null;
      if (speeds == null) return;
      policy = _autoPausePolicy = AutoPausePolicy(speeds);
    }
    final paused = d.pausedAt != null;
    final act = policy.onTick(now,
        speedMps: rt.speedWithin(_autoPauseSpeedMaxAge),
        pausedByUs: d.pausedByAuto,
        pausedByUser: paused && !d.pausedByAuto);
    if (act == AutoPauseAction.pause) {
      d.setPaused(true, auto: true);
    } else if (act == AutoPauseAction.resume) {
      d.setPaused(false);
    }
  }

  /// [hr] null draws no reading (the widget blanks 0).
  void _pushLiveActivity(LiveWorkoutState w, int? hr, DateTime now,
      {bool paused = false}) {
    LiveActivity.update(
      hr: hr ?? 0,
      zone: hr == null ? 0 : _zoneFor(hr),
      // Absent stays absent. These used to be coerced to 0, so a new user
      // with no profile anchors (the case where both correctly abstain and
      // the in-app gauge shows no figure) got a confident "0 kcal" pushed to
      // the lock screen for the whole session. Unmeasured is not zero.
      strain: w.strain,
      calories: w.caloriesOrNull,
      maxHr: w.hrMax?.round() ?? 0, // 0 = no ceiling; the widget ignores it
      rhr: _restingHr(),
      // Pauses removed, so the lock screen shows the live screen's clock.
      clockStart: now.subtract(w.elapsed),
      pausedSec: paused ? w.elapsed.inSeconds : null,
    );
  }

  void _tickWorkout() {
    final w = activeWorkout;
    if (w == null) return;

    // The lock-screen Finish button runs in the widget extension and does not
    // bring the app forward. Checked only on resume, the session kept its
    // timer, streams and GPS running until the app was next opened, and
    // stopWorkout then stamped that later moment as the end: a run finished at
    // 18:30 and opened at 22:00 banked three and a half hours. Checked before
    // the pause return, since a paused session can be finished there too.
    if (!_finishFlagPollInFlight) {
      _finishFlagPollInFlight = true;
      unawaited(
        maybeFinishFromLiveActivity()
            .catchError(
              (Object e) => _log('[workout] lock-screen finish failed: $e'),
            )
            .whenComplete(() => _finishFlagPollInFlight = false),
      );
    }

    // Pause is held by the live screen's draft. While paused the clock and
    // every tally (zones, strain, calories, the idle watch) hold too, so the
    // saved duration_min and the history row match the summary's clock.
    // The clock is set BEFORE the pause return: a session that comes back
    // paused after a relaunch starts at elapsed 0 and would otherwise keep it.
    // A stop holds the clock, the pause state and the tallies at the time it
    // captured: a pause that starts after it would be read back as a negative
    // open pause, and what accrues in the wait is saved past the end time.
    if (_stopBoundary[w] != null) return;
    final now = DateTime.now();
    // A sensor that dropped, or was still asleep at the start, is tried again
    // for as long as the session is live, paused or not. Not a new arming
    // ([_sensorArms]): the stop's recovery tail still disarms it.
    // ponytail: a paired sensor left at home costs a 12 s connect attempt
    // every 30 s; back off if battery use shows it.
    if (now.difference(_sensorArmAt).inSeconds.abs() >= 30) _armSensors();
    w.elapsed = _sessionClock(w, now);
    _autoPauseTick(w, now);
    final pausedAt = LiveDraft.current?.pausedAt;
    if (pausedAt != null) {
      _pausedRaw ??= _liveRaw();
      // The quiet stretch restarts at the pause and again at resume, but a
      // pause left running is still a forgotten session: it gets asked about.
      if (w.idleWatch.onPausedTick(now, pausedAt)) {
        unawaited(_nudgeIdleWorkout(w));
      }
      // Once per pause: the lock-screen clock holds with the app's.
      // Not before the activity is up, or the one push would be dropped.
      if (_laPaused != true && LiveActivity.isActive) {
        _laPaused = true;
        _pushLiveActivity(w, null, now, paused: true);
      }
      return;
    }
    final pausedRaw = _pausedRaw;
    if (pausedRaw != null) {
      final base = _workoutRawBase;
      if (base != null) _workoutRawBase = base + _liveRaw() - pausedRaw;
      _pausedRaw = null;
    }
    // [liveHr], not `device.liveHr`: a reading that is stale or arriving from a
    // band that has dropped is NOT a measurement of this second, and billing it
    // into the peak, the per-zone seconds and (through accrueHr) strain and
    // calories is how a session that ended at the trailhead came back reading
    // like an hour of zone 3. Absent stays absent — the tick simply skips.
    final hr = _liveHr();
    w.currentHr = hr;
    if (hr != null) {
      // Smooth at accrual (issue #127): a raw `> maxHrSeen` would let a 1–2 s
      // PPG spike define the session max. accrueHr feeds the rolling-median peak.
      w.accrueHr(hr);
      // Per-zone time: one tick ≈ one second in the current zone (persisted as
      // zone_min at stop — this is what feeds the Time-in-Zones bar).
      if (hr > 0) w.zoneSeconds[_zoneFor(hr)] += 1;
      final sensor = _liveSensor();
      if (sensor != null && sensor != _workoutSensor) {
        _workoutSensor = sensor;
        // Stamped as it latches, not only at stop: a workout resumed after a
        // relaunch (its latch gone) or finalized by the relaunch reconcile
        // keeps it, and rule R6 still serves its restored tally empty.
        final id = w.workoutId;
        if (id != null) {
          unawaited(LocalDb.stampSessionSensor(id, sensor).catchError((_) {}));
        }
      }
    }

    // HR-zone-crossing haptic (opt-in, see [zoneAlertEnabled]). Skipped
    // entirely on a null [hr] — same "absent stays absent" rule the peak and
    // zone-seconds tally above follow — rather than feeding it as zone 0: a
    // few-second link blip would otherwise read as "left the target zone"
    // and buzz twice for a connection hiccup that was never a real crossing.
    final alert = _zoneAlert;
    if (alert != null && hr != null && alert.onTick(DateTime.now(), _zoneFor(hr))) {
      unawaited(_buzz());
    }

    final zones = w.zoneSet?.zones;
    if (!w.warmupNudge &&
        w.warmupWatch.onTick(now,
            hr: hr,
            zone4Lower: zones != null && zones.length > 3 ? zones[3].lower : null,
            restingHr: w.restingHr)) {
      w.warmupNudge = true;
      unawaited(_buzz());
    }

    // Forgotten-session watch: judged against the calorie gate (null when
    // the anchors cannot define one — then only absence counts, see
    // WorkoutIdleWatch), capped at the zone-1 floor (issue #466): the calorie
    // gate is 40 % HRR, moderate intensity, so a steady 92 bpm session the
    // live bar shows as ZONE 1 was being told "nothing above resting effort".
    // Quiet means below BOTH lines — billed as rest AND shown as rest. The
    // ask is a notification, once per session; the session itself is never
    // touched — there is deliberately no auto-stop.
    //
    // The cap never goes below a quarter of the way from resting HR to the
    // calorie gate (~10 % HRR). Resting HR here is the night's LOWEST 30-min
    // mean, so sleeping HR sits a few bpm above it: a zone-1 edge at or just
    // above it (manual bounds only need >= 30 bpm) would make a session left
    // open overnight read active forever, and the nudge would never go out.
    // A wider floor (halfway) overshot a real 50 %-HRmax zone-1 edge once RHR
    // passes ~0.375 HRmax, nudging sessions the bar shows as ZONE 1.
    final wRhr = w.restingHr;
    final wMax = w.hrMax;
    final calGate = (wRhr != null && wMax != null)
        ? ana.Calories.activeGateHr(wMax, wRhr)
        : null;
    final z1Floor = w.zoneSet?.zones.first.lower;
    final idleGate = (calGate == null || z1Floor == null)
        ? calGate
        : math.max(math.min(calGate, z1Floor), wRhr! + (calGate - wRhr) / 4);
    if (w.idleWatch.onTick(DateTime.now(), hr: hr, gate: idleGate)) {
      unawaited(_nudgeIdleWorkout(w));
    }

    // Neither strain NOR calories is accrued here. `accrueHr` (called above)
    // recomputes both from the session's per-minute HR through the one shared
    // path each has — Banister -> log-squash for strain, and the published
    // Keytel/Harris-Benedict rates behind `Calories.estimateBoutCalories` for
    // kcal. So the live gauge, a manually logged session and the day's own
    // figures all mean the same thing.
    //
    // Calories used to be billed HERE, per second, from an inline copy of
    // Keytel with no activity gate and no resting floor. That copy charged the
    // full active rate at any heart rate the band reported, so the number on
    // the gauge did not survive the re-score of its own stream.
    // Push to the Live Activity at most ~every 4s (ActivityKit throttles; saves battery).
    // Skipped entirely while HR is absent: the widget's channel takes a
    // non-null int, so the only way to push "no reading" today would be to send
    // 0 bpm, which is a fabricated measurement on the lock screen. The last
    // frame is held instead; the native bridge stamps each push with a stale
    // date about a minute out, and the widget blanks HR and zone once it passes.
    // A resume goes out at once, reading or not, to start the clock again.
    if (_laPaused != false ||
        (hr != null && DateTime.now().difference(_lastLaPush).inSeconds >= 4)) {
      _laPaused = false;
      _lastLaPush = DateTime.now();
      _pushLiveActivity(w, hr, now);
    }
    // Snapshot the tallies so a hard-kill relaunch mid-workout can resume
    // near where it left off instead of zeroing strain/calories/zone minutes
    // — see reconcileOrphanedLiveWorkout and _persistLiveWorkoutTally.
    if (DateTime.now().difference(_lastTallyPersist).inSeconds >= 30) {
      _lastTallyPersist = DateTime.now();
      _pendingTallyPersist = _persistLiveWorkoutTally(w);
    }
    _notify();
  }

  /// Waits out a save [_tickWorkout] already dispatched, if one is still in
  /// flight, so a caller about to DELETE the tally row (stop/cancel) never
  /// races a pending write — see [_pendingTallyPersist]'s doc. A no-op when
  /// nothing is pending; swallows a save failure, which the delete that
  /// follows renders moot either way.
  Future<void> _awaitPendingTallyPersist() async {
    final pending = _pendingTallyPersist;
    _pendingTallyPersist = null;
    if (pending == null) return;
    try {
      await pending;
    } catch (_) {
      /* the row is about to be deleted regardless */
    }
  }

  /// Best-effort snapshot of [w]'s per-second tallies to `live_workout_tally`.
  /// Never throws into the tick loop — a failed write just means the next
  /// periodic tick tries again.
  Future<void> _persistLiveWorkoutTally(LiveWorkoutState w) async {
    final id = w.workoutId;
    if (id == null) return;
    try {
      await LocalDb.saveLiveWorkoutTally({
        'workout_id': id,
        'updated_ts': DateTime.now().millisecondsSinceEpoch,
        // COMPLETED minutes only (`_perMinute`, not `perMinuteHrDense()`):
        // the dense getter folds in the minute still in progress, and
        // restoring that as if it were a finished 60s minute would let a
        // partial pre-kill minute outweigh a real one once strain
        // recomputes off it (Sourcery-flagged).
        'per_minute_hr': jsonEncode(w._perMinute),
        'zone_seconds': jsonEncode(w.zoneSeconds),
        'seconds_by_bpm': jsonEncode(
          w._secondsByBpm.map((k, v) => MapEntry(k.toString(), v)),
        ),
        'max_hr_seen': w.maxHrSeen,
      });
    } catch (_) {
      /* best effort — next tick retries */
    }
  }


  // Test seams. They carry no @visibleForTesting here because AppState's own
  // delegates (which keep the annotation) forward to them; only tests and those
  // delegates may use them.

  /// Run one 1 Hz tick without the timer.
  void debugTickWorkout() => _tickWorkout();

  /// Make the last sensor connect attempt [ago] old.
  void debugAgeSensorArm(Duration ago) =>
      _sensorArmAt = DateTime.now().subtract(ago);

  /// Arm the 1 Hz tick timer so a test can prove [dispose] cancels it.
  void debugArmTimer() {
    _workoutTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {});
  }

  /// Cancel the tick timer. Nothing else is torn down — see the file header.
  /// How long Home keeps the "heart rate is slow to settle" card up.
  static const _stallCardFor = Duration(minutes: 10);

  Timer? _stallTimer;
  bool _hrHeld = false;
  Timer? _stallCardTimer;
  DateTime? _stallUntil;

  /// Whether Home should show the recovery-stall card right now.
  bool get recoveryStallActive {
    final u = _stallUntil;
    return u != null && DateTime.now().isBefore(u);
  }

  /// Watches the heart rate for three minutes after a stop. In memory only: a
  /// process killed inside the window just skips the check.
  void _startRecoveryWatch({
    required int peak,
    required int? atStop,
    required DateTime stoppedAt,
  }) {
    _stopRecoveryWatch(clearCard: true);
    // A dispose that ran during the save must not leave a new timer behind.
    if (_hostDisposed()) return;
    final watch =
        RecoveryStallWatch(stoppedAt: stoppedAt, peak: peak, atStop: atStop);
    // An easy session is never judged, so it never gets a timer either.
    if (peak < watch.minPeak) return;
    _retainHrHold();
    _hrHeld = true;
    _stallTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final now = DateTime.now();
      if (watch.onTick(now, _liveHrFresh())) {
        _stallUntil = now.add(_stallCardFor);
        _stallCardTimer = Timer(_stallCardFor, () {
          _stallUntil = null;
          _notify();
        });
        unawaited(_buzz());
        _notify();
      }
      // A stream that stays absent is given up on after six minutes.
      if (watch.done || now.difference(stoppedAt) > const Duration(minutes: 6)) {
        _stopRecoveryWatch();
      }
    });
  }

  void _stopRecoveryWatch({bool clearCard = false}) {
    _stallTimer?.cancel();
    _stallTimer = null;
    if (_hrHeld) {
      _hrHeld = false;
      _releaseHrHold();
    }
    if (clearCard) {
      _stallCardTimer?.cancel();
      _stallCardTimer = null;
      _stallUntil = null;
    }
  }

  void dispose() {
    _workoutTimer?.cancel();
    _workoutTimer = null;
    _stopRecoveryWatch(clearCard: true);
    if (strapTailRunning) unawaited(_disarmSensors());
  }
}

/// Active workout tracking (in-memory only).
class LiveWorkoutState {
  final DateTime startTime;
  final double targetKcal;
  final String? workoutId; // local session id (for the breakdown on finish)
  final String type; // exercise type label
  Duration elapsed = Duration.zero;

  /// Live kcal for the bout so far. Zero here is ambiguous on its own — read
  /// [caloriesOrNull] anywhere a user can see it.
  ///
  /// RECOMPUTED from the retained per-minute series on every sample, not
  /// accrued. Same reason [strain] is: [restingHr] is loaded asynchronously and
  /// can land after the session starts, and it sets the gate that decides
  /// whether a minute is billed at the active or the resting rate. An
  /// incremental tally could only ever have corrected the seconds after the
  /// anchor arrived, leaving the earlier ones scored against a guess.
  double calories = 0.0;

  /// Whether the calorie estimate has run even once this session.
  ///
  /// Separate from [Profile.hasCalorieAnchors] because "can we score this" and
  /// "did we score this" are different questions and both have a zero-shaped
  /// answer. A complete profile whose band never delivered a heart rate — the
  /// link dropped, the strap was off — accrues nothing, and reporting that as
  /// 0 kcal claims a measurement that was never taken. Strain already reports
  /// that case as absent; this makes calories agree.
  bool _caloriesScored = false;

  /// Live kcal, or null when this session cannot be costed at all — the
  /// profile lacks the anchors Keytel needs, no resting HR has arrived to set
  /// the bout gate, or no heart rate ever landed. Absent beats fabricated, and
  /// absent also beats a confident zero.
  int? get caloriesOrNull => _caloriesScored ? calories.round() : null;

  /// Re-cost the bout so far. The only writer of [calories].
  ///
  /// Uses the SAME published rates, coefficients and activity gate as
  /// `Calories.estimateBoutCalories`, which is what the substrate re-score and
  /// every manually logged session run on — so the figure on the live gauge
  /// survives its own re-score. It used to bill the raw Keytel active rate for
  /// every second the band reported a heart rate, with no gate and no resting
  /// floor, which roughly doubled the cost of warm-up, rest between sets and
  /// cool-down against what the re-score would later say about the same stream.
  ///
  /// PER SAMPLE, not per minute. [_secondsByBpm] holds how many seconds the
  /// bout spent at each whole-bpm value, so this reproduces
  /// `estimateBoutCalories`'s sample-by-sample billing exactly while staying
  /// O(distinct bpm) in memory instead of retaining every raw sample.
  ///
  /// It scored per MINUTE, off the mean of each minute, and that lost the two
  /// things the re-score gets right:
  ///
  ///   * The gate is per sample there and was per minute-mean here. A minute
  ///     that straddles the gate — 30 s at 93 and 30 s at 94 against a 93.76
  ///     gate — billed as a whole resting minute (1.19 kcal) where the
  ///     re-score bills half of it active (3.63). About 146 kcal adrift over a
  ///     zone-2 hour, in a stream that never looks unusual.
  ///   * The seconds were wrong. A completed minute billed a flat 60 s no
  ///     matter how few samples backed it, and the minute in progress billed
  ///     `_minuteCount`, a SAMPLE count used as a second count — 12 s instead
  ///     of 60 at a 5 s notify rate.
  void _scoreCalories() {
    final rhr = restingHr;
    // Local copy: a public final field does not type-promote across the guard.
    final maxHr = hrMax;
    // The re-score refuses to invent a 220/60 anchor pair, so neither does
    // this. A resting HR landing later re-scores the whole bout.
    // No height, no figure: it moves the resting floor, and the re-score
    // abstains without it rather than billing a stand-in body.
    if (!profile.hasCalorieAnchors ||
        profile.heightCm == null ||
        rhr == null ||
        maxHr == null) {
      _caloriesScored = false;
      calories = 0.0;
      return;
    }
    // THE gate, from the one place that defines it. This used to be the
    // arithmetic inlined below, which is the third copy of it — and
    // `Calories`' own docstring says a second copy is how the day and the bout
    // came to disagree in the first place. It also got none of the anchor
    // validation: a non-finite resting HR makes the gate NaN, every
    // `bpm < gate` is then false, and EVERY sample bills at the active rate.
    // Null means the anchors cannot define a gate, and the live gauge abstains
    // exactly as the re-score does.
    final gate = ana.Calories.activeGateHr(maxHr, rhr);
    if (gate == null) {
      _caloriesScored = false;
      calories = 0.0;
      return;
    }
    if (_secondsByBpm.isEmpty && _lastSampleHr == null) {
      _caloriesScored = false;
      calories = 0.0;
      return;
    }

    final age = profile.ageYears!.toDouble();
    final weightKg = profile.weightKg!;
    final coeffs = ana.Calories.resolveCoeffs(workoutSex(profile.sex));
    // Height is not a Keytel term; it only moves the Harris-Benedict resting
    // floor. Required above, same as `computeManualSessionStats`.
    final heightCm = profile.heightCm!;
    final restingRate =
        ana.Calories.restingKcalPerS(coeffs, weightKg, heightCm, age);

    var kcal = 0.0;
    void bill(int bpm, double seconds) {
      final rate = bpm < gate
          ? restingRate
          : ana.Calories.activeKcalPerS(
              coeffs,
              bpm.toDouble(),
              maxHr,
              weightKg,
              age,
            );
      kcal += rate * seconds;
    }

    _secondsByBpm.forEach(bill);
    // The newest sample has no successor yet, so its own duration is unknown.
    // `estimateBoutCalories` gives the final sample one representative second;
    // matching that is what keeps the gauge and the re-score equal at every
    // instant rather than only at the end.
    final trailing = _lastSampleHr;
    if (trailing != null) bill(trailing, 1.0);

    calories = kcal;
    _caloriesScored = true;
  }

  /// Headline 0–21 strain, or null when the profile lacks an anchor the
  /// Banister formula needs. Recomputed on every HR sample by [accrueHr] — it
  /// is NOT accrued incrementally any more. The old `strain += %HRR * 0.01`
  /// per second was uncited and uncapped: it read 25.33 where the canonical
  /// method reads 11.62 for the same hour, and passed the top of its own 0–21
  /// scale after ~50 minutes of hard work, which the gauge silently clamped.
  double? strain;

  /// The live heart rate this session is currently being scored against, or
  /// null when the band is not delivering one (dropped, or stalled — see
  /// [AppState.liveHr]). Null, not 0: a session with no reading is unmeasured,
  /// not resting, and `_zoneFor(0)` is a real answer to a question nobody asked.
  int? currentHr;
  int maxHrSeen = 0; // spike-suppressed peak live HR this session (issue #127)

  /// Rolling-median accumulator behind [maxHrSeen] — smooths the live 1 Hz HR
  /// at accrual so a transient PPG motion spike can't set the session max (or
  /// fire a spurious "new max!"). Same window + reject as the on-read recompute.
  final RollingMaxHr _hrPeak;

  /// Seconds spent in each HR zone (index 0..5 = Z0 rest .. Z5 max), tallied at
  /// 1 Hz by _tickWorkout. Z1..Z5 are persisted as `zone_min` on stop.
  final List<double> zoneSeconds = List<double>.filled(6, 0);

  /// The persisted `zone_min` payload: minutes in Z1..Z5 (index 0 = Z1 — the
  /// 5-element shape the Time-in-Zones bar parses). Z0 (rest) is excluded.
  List<double> zoneMinutes() => [
        for (var z = 1; z <= 5; z++)
          double.parse((zoneSeconds[z] / 60.0).toStringAsFixed(2)),
      ];

  /// Anchors for the live strain score. Held on the session because a workout
  /// must be scored against the profile it was performed under, not whatever
  /// the profile happens to say when the session ends.
  final Profile profile;

  /// THE HR ceiling for this session — `estimatedMaxHr(age, family)`, resolved
  /// once at start from the athlete's age and the strap measuring the window.
  /// Null when either is missing, and then strain, calories and the zone split
  /// all abstain: there is no ceiling to be a percentage of.
  ///
  /// This is the STRAIN/CALORIE anchor only. The zone split reads [zoneSet],
  /// which may be banded on a MEASURED ceiling while this stays the age
  /// estimate — see the comment there.
  final double? hrMax;

  /// THE zone set this session's per-second split is binned with (TS-04),
  /// resolved once at start from `trainingZones` — the same function the day
  /// pipeline and the detail screen's `zone_bands` use, so the live gauge, the
  /// persisted `zone_min` and the recomputed bands cannot disagree about one
  /// heartbeat.
  ///
  /// Deliberately NOT derived from [hrMax]. Once the band has observed a
  /// ceiling, zones move onto it and onto the measured resting HR; strain does
  /// not, because moving it would rewrite every strain score ever shown. Two
  /// anchors, named, beats one anchor quietly used for both.
  final ana.HeartRateZoneSet? zoneSet;

  /// Resting-HR anchor for the strain score. NOT final: the measured nightly
  /// value is loaded asynchronously, so a session can begin before it lands.
  /// [AppState._refreshNightlyRhr] back-fills it here when it arrives, and the
  /// next HR sample re-scores through it — otherwise the session would be
  /// stuck unscored for its whole duration over a read that finished a
  /// fraction of a second after it started.
  double? restingHr;

  /// This user's quiet-waking level the strain score is priced above
  /// (`personalQuietLevelBefore`). Mutable for the same reason as
  /// [restingHr]: [AppState._refreshNightlyRhr] fills it when the read lands,
  /// and only fills a gap. Null keeps strain absent.
  double? quietHrr;

  /// Whether [quietHrr] rests on a settled week of days; only the confidence
  /// moves with it, never the number.
  bool quietSettled;

  /// Per-minute mean HR, the unit Banister TRIMP weights. Live HR arrives at
  /// 1 Hz, so it is folded into the current minute here rather than kept as
  /// thousands of raw samples.
  /// DENSE — index IS the session minute, `null` where no sample arrived.
  ///
  /// This used to be a plain `List<double>` that only grew when a minute had
  /// samples, so a band dropout from minute 10 to 20 produced a 30-entry list
  /// for a 40-minute session. The summary drawn the moment you press stop maps
  /// index to x, so it joined minute 9 straight to minute 21 and drew every
  /// later reading ten minutes early — while the SAME session reopened from
  /// History was dense (`_denseMinutes`) and showed the gap correctly.
  final List<double?> _perMinute = [];
  int _minuteBucket = -1;
  double _minuteSum = 0;
  int _minuteCount = 0;

  /// Per-minute means INCLUDING the minute still in progress, so the live
  /// gauge moves within the first minute instead of sitting at zero for 60 s.
  /// Dense: one slot per session minute, `null` for a minute nothing reached.
  List<double?> perMinuteHrDense() {
    final out = <double?>[..._perMinute];
    if (_minuteCount > 0 && _minuteBucket >= 0) {
      while (out.length <= _minuteBucket) {
        out.add(null);
      }
      out[_minuteBucket] = _minuteSum / _minuteCount;
    }
    return out;
  }

  /// The same series with the holes removed — for statistics (strain, mean),
  /// which want the readings and not the time axis.
  List<double> perMinuteHr() => [for (final v in perMinuteHrDense()) ?v];

  /// Seconds the bout has spent at each whole-bpm value — the calorie series.
  ///
  /// Deliberately NOT the per-minute means above. `estimateBoutCalories`, which
  /// the substrate re-score and every manually logged session run on, decides
  /// active-vs-resting per SAMPLE and weights each sample by the elapsed time to
  /// the next one. A per-minute mean cannot express either: it collapses a
  /// minute that straddles the activity gate onto one side of it, and it has no
  /// idea how many seconds actually backed the samples in it.
  ///
  /// A histogram rather than a sample list because heart rate is a small
  /// integer — this is bounded at a couple of hundred entries for a bout of any
  /// length, while retaining raw 1 Hz samples is not.
  final Map<int, double> _secondsByBpm = {};

  /// The most recent accepted sample, still unbilled: its duration is the time
  /// until the NEXT sample, which has not arrived. Also what makes a gap in the
  /// stream bill correctly — the sample before a contact-loss gap is charged
  /// for the gap, capped, exactly as the re-score charges it.
  int? _lastSampleHr;
  double? _lastSampleSec;

  /// A stream that stops for longer than this stopped being one bout; billing
  /// the pre-gap heart rate across an hour of no data would invent the hour.
  ///
  /// Taken from the analytics constant rather than restated, because the whole
  /// point of this scoring path is that it gives up at the same instant the
  /// re-score of the same stream does. A second literal 150.0 here would agree
  /// today and diverge silently the day the published cap moved.
  static const double _gapCapS = ana.Calories.defaultMergeGapCapS;

  LiveWorkoutState({
    required this.startTime,
    required this.targetKcal,
    this.workoutId,
    this.type = 'other',
    int? age,
    this.profile = const Profile(),
    this.hrMax,
    this.zoneSet,
    this.restingHr,
    this.quietHrr,
    this.quietSettled = true,
    bool resumed = false,
  })  : _hrPeak = RollingMaxHr(age: age),
        idleWatch = WorkoutIdleWatch(startedAt: startTime),
        // A resumed session is already warm, and may have buzzed before the
        // relaunch: its warm-up is never judged again.
        warmupWatch =
            WarmupSpikeWatch(startedAt: startTime, disabled: resumed);

  /// The forgotten-session watch — see [WorkoutIdleWatch]. Anchored on
  /// [startTime], which for a session the reconcile path rehydrated is the
  /// ORIGINAL start hours ago: the most forgotten a workout can be is exactly
  /// when the first tick should already be allowed to ask.
  final WorkoutIdleWatch idleWatch;

  /// Did the session go from rest to zone 4 inside its first minutes. Always
  /// on; the result is only a note on the live screen and one buzz.
  final WarmupSpikeWatch warmupWatch;

  /// Set once by [warmupWatch]; the live screen shows its note while true.
  bool warmupNudge = false;

  /// Feed a live HR sample; updates the spike-suppressed [maxHrSeen], the
  /// per-minute accumulator behind strain, the per-bpm second counts behind
  /// calories, and both derived figures.
  ///
  /// A non-positive reading is off-skin, not a heart rate, so it is dropped —
  /// but the time it covers is NOT thrown away. It is billed to the last real
  /// sample when the next one arrives, capped at [_gapCapS], which is what
  /// `estimateBoutCalories` does with the same gap once the zeros have been
  /// filtered out of the stream it re-scores.
  void accrueHr(int hr) {
    if (hr <= 0) return;
    _hrPeak.add(hr);
    if (_hrPeak.max > maxHrSeen) maxHrSeen = _hrPeak.max;

    // Close out the previous sample: its duration is the time until this one.
    // Sub-second and out-of-order arrivals fall back to one second, matching
    // `estimateBoutCalories`'s handling of a non-positive gap.
    final nowSec = elapsed.inMicroseconds / Duration.microsecondsPerSecond;
    final prevHr = _lastSampleHr;
    final prevSec = _lastSampleSec;
    if (prevHr != null && prevSec != null) {
      final gap = nowSec - prevSec;
      final dur = gap > 0 ? math.min(gap, _gapCapS) : 1.0;
      _secondsByBpm[prevHr] = (_secondsByBpm[prevHr] ?? 0) + dur;
    }
    _lastSampleHr = hr;
    _lastSampleSec = nowSec;

    // Fold into the current minute, measured from the session start so the
    // buckets are the session's own minutes rather than wall-clock ones.
    final minute = elapsed.inMinutes;
    if (minute != _minuteBucket) {
      // Close the finished bucket AT ITS OWN INDEX, padding the minutes that
      // produced nothing with null rather than skipping them.
      if (_minuteCount > 0 && _minuteBucket >= 0) {
        while (_perMinute.length <= _minuteBucket) {
          _perMinute.add(null);
        }
        _perMinute[_minuteBucket] = _minuteSum / _minuteCount;
      }
      _minuteBucket = minute;
      _minuteSum = 0;
      _minuteCount = 0;
    }
    _minuteSum += hr;
    _minuteCount++;

    // ONE strain method across the app (see strainFromPerMinuteHr). Null when
    // an anchor is missing — the gauge shows "—" rather than a number built on
    // an invented HRmax or resting HR.
    _scoreStrain();

    // Calories re-score off the same series, through the same estimator the
    // substrate re-score uses, so both live figures on the gauge mean the same
    // thing the finished session will.
    _scoreCalories();
  }

  /// Re-score [strain] from the per-minute series — see the note in
  /// [accrueHr]. Null as well while the quiet level has not landed.
  void _scoreStrain() {
    strain = strainFromPerMinuteHr(
      perMinuteHr(),
      profile: profile,
      restingHr: restingHr,
      hrMax: hrMax,
      quietHrr: quietHrr,
      quietSettled: quietSettled,
    );
  }

  /// Restore per-second tallies persisted mid-session by a PREVIOUS process,
  /// called once from `reconcileOrphanedLiveWorkout` right after a hard-kill
  /// relaunch rehydrates this session, before any new HR sample arrives.
  ///
  /// [minuteHr] must be ONLY completed minutes (`_perMinute`, never
  /// `perMinuteHrDense()` — the dense getter folds in the minute still in
  /// progress, which this would otherwise restore as if it were a full 60s
  /// minute; see `_persistLiveWorkoutTally`, the only writer of the snapshot
  /// this reads).
  ///
  /// Restores the finished-minute HR series, the zone-second tally, the
  /// calorie bpm histogram and the peak exactly — [_scoreCalories] and the
  /// strain recompute below then reproduce whatever the gauge showed at the
  /// last snapshot (up to ~30s of gap, the persist throttle). Deliberately
  /// does NOT restore [_lastSampleHr]/[_lastSampleSec] or the in-progress
  /// minute bucket: those describe a sample that is not still arriving, and
  /// resuming them would bill the entire offline gap (background, or the
  /// time the app was dead) as active minutes at the last known heart rate.
  /// The first new sample after this simply starts a fresh minute/gap, same
  /// as a real pause in the stream.
  void restoreTally({
    required List<double?> minuteHr,
    required List<double> zoneSecondsIn,
    required Map<int, double> secondsByBpm,
    required int maxHrSeenIn,
  }) {
    _perMinute
      ..clear()
      ..addAll(minuteHr);
    _minuteBucket = -1;
    _minuteSum = 0;
    _minuteCount = 0;
    for (var z = 0; z < zoneSeconds.length && z < zoneSecondsIn.length; z++) {
      zoneSeconds[z] = zoneSecondsIn[z];
    }
    _secondsByBpm
      ..clear()
      ..addAll(secondsByBpm);
    maxHrSeen = maxHrSeenIn;
    _scoreStrain();
    _scoreCalories();
  }
}

/// What a stop reads at the moment it is asked for, before any wait: its time,
/// the pause-adjusted session clock, the computed step count, the cadence and
/// the heart rate. A null one is a measurement that was absent, kept as such
/// rather than replaced by a later reading.
class _StopSnapshot {
  const _StopSnapshot({
    required this.at,
    required this.elapsed,
    required this.pausesJson,
    required this.steps,
    required this.cadence,
    required this.hr,
  });
  final DateTime at;
  final Duration elapsed;
  final String? pausesJson;
  final int? steps;
  final int? cadence;
  final int? hr;
}

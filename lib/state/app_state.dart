// AppState — the single ChangeNotifier the UI listens to. Orchestrates the BLE
// engine, local DB writes (raw-first), live telemetry, and the screen data SEAM.
//
// CLOUD EXCISED: there is no backend, no auth, no upload. Records are captured
// locally (raw_records / samples / events in lib/data/db.dart) and that is the
// system of record. Screens read through `repo` (a LocalRepository — the seam to
// the future on-device analytics re-layer); they no longer talk to a server.
//
// Onboarding gate (see app.dart):
//   not paired → Pairing (LOCAL device pref)
//   else       → main Shell (auto-connect saved band, drain, go live)

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/widgets.dart';

import 'app_lock.dart';
import '../exercise3d/clip_store.dart';
import '../exercise3d/exercise_clips.dart';
import '../voice/voice_store.dart';
import '../ai/ai_prefs.dart';
import 'locale_controller.dart';
import '../ai/briefing.dart';
import '../ai/briefing_engine.dart';
import '../ai/nightly_sweep.dart';
import '../ai/reminder_plan.dart';
import '../coach/coach_config.dart';
import '../coach/coach_engine.dart';
import '../models/app_status.dart';
import '../ble/accessory_setup.dart';
import '../ble/adapters/_registry.dart' show kBleHrs, kPolarPmd, kWhoopGen4;
import '../ble/adapters/host.dart' show BandHost;
import '../ble/adapters/whoop_gen4.dart' show WhoopFramedAdapter;
import '../ble/android_background.dart';
import '../ble/ble_engine.dart';
import '../ble/hrs_link.dart';
import '../ble/polar_pmd_link.dart';
import '../ble/live_step_runs.dart';
import '../ble/ble_state.dart'
    show AlarmConfirmation, AlarmEffect, BleUnavailableException, LiveStreamOwners;
import '../ble/ios_ble_restore.dart';
import '../ble/scale_presence.dart' show ScalePresenceWatcher, kAutoSyncAdapters;
import '../ble/session_link.dart' show SessionLink;
import '../ble/colmi_link.dart' show ColmiLink;
import '../ble/coros_link.dart' show CorosLink;
import '../ble/helio_strap_link.dart' show HelioStrapLink;
import '../ble/garmin_link.dart' show GarminLink;
import '../ble/sensor_firmware.dart';
import '../ble/miband_link.dart' show MiBand234Link;
import '../ble/oura_link.dart' show OuraLink;
import '../ble/pebble_link.dart' show PebbleLink;
import '../ble/polar_loop_link.dart' show PolarLoopLink;
import '../ble/ultrahuman_link.dart' show UltrahumanLink;
import '../cloud/companion_client.dart';
import '../compute/accepted_naps.dart' show coversHalfOfNap;
import '../compute/derivation_engine.dart';
import '../compute/derive_scheduler.dart';
import '../compute/inputs/garmin_inputs.dart' show isWearableFamily;
import '../compute/rep_exercises.dart';
import '../compute/rep_session.dart';
import '../compute/inputs/canonical.dart'
    show
        activeWearable,
        flagOnOrPrimary,
        wearableLastTs,
        onWearableDaysChanged,
        refreshSessionSensorSources,
        substrateDays;
import '../compute/manual_session.dart' show supersededSuggestionIds;
import '../compute/step_calibration_fit.dart';
import '../compute/hr_max.dart';
import '../compute/inputs/measurement_inputs.dart'
    show
        kWeighedAtMs,
        newestWeighing,
        profileWithWeighing,
        profileWithoutStaleWeighing;
import '../compute/profile.dart';
import '../health/health_nap_export.dart' show HealthNapExporter;
import '../data/backup_extras.dart';
import '../data/day_label.dart';
import '../data/journal_fields.dart'
    show JournalMetricValue, kJournalFieldsByKey;
import '../data/med_store.dart' show MedDb, MedDef;
import '../data/auto_backup.dart'
    show BackupCadence, BackupOutcome, BackupFolder, AndroidBackupStorage, runBackup;
import '../stress/breath_phases.dart';
// `runBackupIfDue` is also the name of the AppState method below, so the pure
// scheduler is imported under an alias rather than shadowed by it.
import '../data/auto_backup.dart' as backup
    show runBackupIfDue, selectedBackupFolder, saveBackupFolder,
        deleteAutomaticBackups, withBackupsQuiescedForReset;
import 'alarm_schedule.dart';
import 'auto_wake.dart';
import 'auto_wake_runtime.dart';
import 'derive_coordinator.dart';
import 'gesture_controller.dart';
import 'live_stream_controller.dart';
import 'sync_controller.dart';
import 'stay_awake.dart';
import 'bedtime_guard.dart';
import 'back_to_sleep.dart';
import '../ui2/activity/live.dart' show LiveDraft;
import 'workout_controller.dart';
import 'smart_wake.dart';
import 'wake_context.dart';
import 'live_sleep_policy.dart';
import 'prefs.dart';
import 'vitals_only.dart';
import '../ble/adapters/signals.dart' show InputSignal;
import '../ui2/activity/favorites.dart' show FavoriteActivities;
import '../ui2/activity/tiles.dart' show clearTileCache;
import '../ui2/profile/devices.dart' show liveSources, rankSources;
import '../data/activity_store.dart' show ActivityStore;
import '../data/db.dart';
import '../data/disk_space.dart' show freeDiskBytes;
import '../data/storage_operation.dart' show withStorageOperation;
import '../data/substrate_archive.dart' show SubstrateArchivePolicy;
import '../data/export_retention.dart' show purgeSharedHealthCopies;
import '../ecg/ble_ecg_transport.dart';
import '../ecg/ecg_controller.dart';
import '../ecg/ecg_guard_store.dart';
import '../ecg/ecg_models.dart';
import '../ecg/ecg_recovery.dart';
import '../data/live_coverage_policy.dart';
import '../data/local_repository.dart';
import '../gps/gps_source.dart';
import '../gps/route_tracker.dart';
import '../gps/screen_wake.dart';
import '../data/local_repository_impl.dart';
import '../data/series_codec.dart';
import '../notify/athlete_type_watch.dart' show checkAthleteTypeChange;
import '../notify/battery_forecast.dart';
import '../notify/hr_threshold_alert.dart';
import '../notify/habit_reminders.dart';
import '../notify/med_buzzer.dart';
import '../integrations/hue.dart' show HueBridge, hueSunriseFor;
import '../integrations/intervals_icu.dart' show IntervalsIcu;
import '../notify/notification_center.dart';
import '../notify/notification_event.dart';
import '../notify/notification_prefs.dart';
import '../gestures/gesture_settings.dart';
import '../health/auto_workout_import.dart';
import '../health/health_export.dart';
import '../health/health_permission_status.dart';
import '../health/phone_pedometer.dart';
import '../import/held_noop_import.dart';
import '../import/import_container.dart'
    show ImportStorageException;
import '../import/noop_import.dart';
import '../import/whoop_import.dart';
import '../platform/tasker_bridge.dart';
import '../data/models.dart';
import '../notify/device_alerts.dart';
import '../notify/notification_relay.dart';
import '../notify/notification_service.dart';
import '../notify/tap_router.dart';
import '../notify/focus_timer.dart';
import '../notify/water_buzzer.dart';
import '../sync/background_sync.dart'
    show checkSyncStaleness, loadPersistedAlarms, syncPairedWearables;
import '../sync/band_ownership.dart';
import '../sync/high_freq_wake_window.dart';
import '../sync/ios_bg_task.dart';
import '../sync/reset_gate.dart';
import '../sync/ios_shortcut_sync.dart';
import '../sync/shortcut_sync_task.dart';
import '../sync/paired_device.dart';
import '../sync/sync_policy.dart'
    show
        BandPromptPolicy,
        BandPromptRequest,
        WearableOpenSync,
        recordTimestampUntrusted;
import '../sync/update_service.dart';
import '../telemetry/telemetry_service.dart';
import '../telemetry/health_uploader.dart';
import '../widget/widget_service.dart';
import '../sync/file_log.dart';
import 'breathing_controller.dart';
import 'coalescing_runner.dart';
import 'package:uuid/uuid.dart';

export 'derive_coordinator.dart' show DeriveRunHook;
export 'workout_controller.dart' show LiveWorkoutState;

/// The onboarding/app gate states, in order. See [AppState.route].
/// Flow: loading → pairing → profile (only if incomplete) → shell. The profile
/// step collects age/weight/height/sex so the on-device analytics can
/// personalize (HRmax, calories, TRIMP); it's skipped once those are set.
///
/// [failed] is start-up itself failing — a state the app can BE in, with a name
/// and a retry, rather than the bare untimed spinner [loading] used to sit on
/// forever when anything in `_init` threw.
enum AppRoute { loading, failed, welcome, pairing, profile, shell }

/// The healed pairing to persist when the band reports [reportedSerial], or
/// null when nothing should change.
///
/// HEALS ONLY — it can never CREATE a pairing. The old inline form guarded on
/// `cleanSn != paired?.serial`, which is TRUE when `paired == null`, and then
/// rebuilt a PairedDevice from `paired?.remoteId ?? state.address`. BleEngine's
/// `_teardownSession` never clears `state.serial`/`state.address` (both are set
/// once in `_doConnect`), so a stale engine-state callback arriving AFTER the
/// user unpaired — e.g. the reconnect loop waking from its backoff delay and
/// calling `engine.clearReconnecting()` in its `finally`, which flips the phase
/// to idle and fires `onState` — silently re-created the pairing on disk and
/// bounced the app from Pairing straight back to the Shell. Unpair/sign-out was
/// undone with no user action at all.
PairedDevice? healedPairing(PairedDevice? current, String? reportedSerial) {
  if (current == null) return null; // nothing to heal — do NOT pair
  final clean = cleanDeviceLabel(reportedSerial);
  if (clean == null || clean == current.serial) return null;
  if (current.remoteId.isEmpty) return null;
  return PairedDevice(current.remoteId, clean, generation: current.generation);
}

/// Whether [dayId]'s night is settled enough to announce its recovery: today's
/// row goes through the same [overnightSettled] gate Home uses (#448), older
/// rows are past it. [dataEdgeSec] is for a row with no edge of its own.
@visibleForTesting
bool recoveryNightSettled({
  required String dayId,
  required Map<String, dynamic>? payload,
  required int dataEdgeSec,
  required int nowSec,
}) {
  if (dayId != todayLabel()) return true;
  // A no-sleep window's `value` is the string '—', not a Map.
  final sleep = payload?['sleep'];
  final window = sleep is Map ? sleep['window'] : null;
  final value = window is Map ? window['value'] : null;
  final offsetMs = value is Map ? value['offset_ms'] : null;
  // The edge the row was derived from, as Home reads it: records stored while
  // the pass ran must not settle a row still holding the partial night.
  final rowEdge = payload?['data_edge_sec'];
  return overnightSettled(
    sleepOffsetSec: offsetMs is num ? offsetMs ~/ 1000 : null,
    dataEdgeSec: rowEdge is num ? rowEdge.toInt() : dataEdgeSec,
    nowSec: nowSec,
  );
}

/// What "Re-analyze data" did: days derived, days the pass could not derive,
/// and the error when the pass itself failed.
typedef ReanalyzeOutcome = ({int days, int failedDays, String? error});

/// Outcome of [AppState.setHrBroadcast].
enum HrBroadcastResult { applied, notSaved, rejected }

/// Live-gauge resting HR: the steady median of the nights before the newest
/// (`ana.steadyRestingHr`, #471), the same ruler the day and saved sessions
/// use, falling back to the newest night when fewer than three prior exist.
double? steadyLiveRhr(List<double> last28, double newest) => ana.steadyRestingHr(
    newest, last28.isEmpty ? const [] : last28.sublist(0, last28.length - 1));

class AppState extends ChangeNotifier {
  late final BleEngine engine;

  /// The real constructor's [_init] future, so [checkPendingSiriRoute] can
  /// gate itself on it regardless of which call site reaches it first — a
  /// cold launch's very first `resumed` lifecycle callback (app.dart) can
  /// land before [_init] settles just as easily as the constructor's own
  /// unawaited call can, so the guard belongs HERE, once, not duplicated at
  /// every caller. Null under [AppState.forTesting], which never calls
  /// [_init] at all.
  Future<void>? _initDone;

  /// The primary band's route through [BandHost.commitNativeBatch] — see
  /// `WhoopFramedAdapter`'s own header for why `run()` stays unwired this
  /// wave. Constructed right after [engine] since [WhoopFramedAdapter]
  /// delegates to it.
  ///
  /// Not final: the host captures [ResetGate.generation] when it is built and
  /// refuses every commit once a reset has run since, so [resetAllData]
  /// replaces it. Kept, it would refuse every batch for the rest of the
  /// process — the drain never ACKs, and a band paired again after the reset
  /// never syncs until the app restarts.
  late BandHost _bandHost;
  PairedDevice? paired;

  // ── WHOOP MG ECG ──────────────────────────────────────────────────────────
  // The controller owns one reading's lifecycle (lib/ecg/); this object only
  // hosts it, hands it the engine through the transport adapter, and folds
  // its "capturing" into the live-consumer and pause paths.
  final EcgGuardStore _ecgGuard = PrefsEcgGuardStore();
  BleEngineEcgTransport? _ecgTransport;
  EcgController? _ecg;

  /// The ECG owner. Built on first use in the real app; injectable (or
  /// absent) under [AppState.forTesting].
  EcgController get ecg => _ecg ??= _buildEcg();

  /// Whether the paired band was ever positively identified as a WHOOP MG
  /// (a revision-1 HELLO in the MAVERICK interval). Loaded at startup from
  /// the per-serial flag and set the moment an MG identifies itself; the
  /// Health ECG entry is gated on exactly this, so saved readings stay
  /// reachable while the band is away.
  bool pairedIsMaverick = false;

  EcgController _buildEcg() {
    final t = _ecgTransport ??= BleEngineEcgTransport(
      engine: engine,
      serialOf: () => paired?.serial ?? engine.state.serial,
      onRequestSync: () => engine.requestHistorySync(),
    );
    return EcgController(
      transport: t,
      guard: _ecgGuard,
      save: (r, p) => LocalDb.insertEcgReading(
        r.toRow(),
        [for (final x in p) EcgPacketCodec.toRow(x)],
      ),
      busyReason: () => activeWorkout != null
          ? 'workout'
          : (breathingActive || breathingWindowOpen)
              ? 'breathing'
              : null,
      holdScreen: ScreenWake.hold,
      releaseScreen: ScreenWake.releaseOwner,
      log: _log,
    );
  }

  /// READY-time recovery of a retained ECG guard — controller-free, before
  /// the engine publishes READY or claims history (see BleEngine.onReadyEcgRecovery).
  Future<void> _recoverEcgGuardOnReady(BleEngine e) async {
    final t = _ecgTransport ??= BleEngineEcgTransport(
      engine: e,
      serialOf: () => paired?.serial ?? e.state.serial,
      onRequestSync: () => engine.requestHistorySync(),
    );
    await ecgRecoverRetainedGuard(
      guard: _ecgGuard,
      serial: paired?.serial ?? e.state.serial,
      cleanup: t.recoveryCleanup,
      log: _log,
    );
  }

  /// SEAM: the screen data layer. Wired to [LocalRepositoryImpl] in the ctor —
  /// it reads the precomputed day_result / metric_series rows (ZERO heavy
  /// compute on read). Screens still guard on `repo == null` exactly as they did
  /// on `api`.
  LocalRepository? repo;

  /// The on-device compute orchestrator. Kicked (light) after every drain/flush
  /// completion, and (heavy) on foreground finalize + throttled reconnect
  /// backlogs. (The old WorkManager background heavy pass was removed — see the
  /// tombstone in lib/compute/background_derivation.dart.)
  // `background` is final on the engine and picks the concurrency + per-day
  // timeout, so seeding the scheduler alone left a headless first sweep running
  // the foreground budget. Late-initialized, so this reads the value both
  // constructors have already set by the time anything touches `_derive`.
  late final DerivationEngine _derive = DerivationEngine(
    log: _log,
    background: _background,
    offloadActive: () => _deriveScheduler.offloadActive,
  );
  late final DeriveCoordinator _deriveCoordinator = DeriveCoordinator(
    derive: () => _derive,
    profile: () => _profile,
    repo: () => repo,
    background: () => _background,
    disposed: () => _disposed,
    log: _log,
    notify: notifyListeners,
    refreshPhoneStepsToday: _refreshPhoneStepsToday,
    maybeNotifyRecoveryReady: () async {
      await _maybeNotifyRecoveryReady();
      // Its own guards are inside.
      await checkAthleteTypeChange(user ?? const {}, log: _log);
    },
    runHealthExport: _runHealthExport,
    healthSyncEnabled: () => healthSyncEnabled,
    telemetryConsent: () => telemetryConsent,
    healthShareConsent: () => healthShareConsent,
    maybeReclaimDiskSpace: _maybeReclaimDiskSpace,
  );
  DeriveScheduler get _deriveScheduler => _deriveCoordinator.scheduler;

  late final LiveStreamController _liveStreamController =
      LiveStreamController(
    background: () => _background,
    activeWorkoutType: () => activeWorkout?.type,
    breathing: () => breathingActive || breathingWindowOpen,
    reconcileLiveStreams: () => engine.reconcileLiveStreams(),
  );

  late final WorkoutController _workoutController = WorkoutController(
    user: () => user,
    linkDeviceFamily: () => engine.linkDeviceFamily,
    clearRadioFallbackAndReconcile: () =>
        engine.clearRadioFallbackAndReconcile(),
    nudgeLive: _liveStreamController.nudge,
    retainHrHold: _liveStreamController.retainHrHold,
    releaseHrHold: _liveStreamController.releaseHrHold,
    setWorkoutActive: (active) {
      // Every way a workout ends stops the count, a band double tap too. A
      // stop that failed resumes the same workout, so its count starts again.
      final w = activeWorkout;
      final held = _repsHeld;
      if (!active) {
        final key = _repKey, onReps = _onReps;
        countReps(null, null);
        if (w != null && key != null) _repsHeld = (w, key, onReps);
      } else if (held != null && identical(held.$1, w)) {
        countReps(held.$2, held.$3);
      }
      _deriveScheduler.setWorkoutActive(active);
    },
    notify: notifyListeners,
    log: _log,
    liveHr: () => liveHr,
    liveHrFresh: () => liveHrFresh,
    liveRaw: () => _liveRaw,
    zoneAlertEnabled: () => zoneAlertEnabled,
    autoPause: () => autoPause,
    zoneAlertTargetZone: () => zoneAlertTargetZone,
    refreshNightlyRhr: _refreshNightlyRhr,
    restingHr: () => _restingHr,
    liveRestingHr: () => _liveRestingHr,
    observedCeilingBpm: () => _observedCeilingBpm,
    rhr28: () => _rhr28,
    bumpInsights: bumpInsights,
    forceResync: forceResync,
    dismissSupersededSuggestions: _dismissSupersededSuggestions,
    healthSyncEnabled: () => healthSyncEnabled,
    exportToHealth: (row) => _healthExport.exportWorkout(row),
    buzz: () => engine.buzz(),
    repo: () => repo,
    hostDisposed: () => _disposed,
    needsKeepAlive: () => needsKeepAlive,
    liveSensor: () {
      final from = liveHrDeviceId;
      if (from == null) return null;
      if (from == _hrsTraceId) return kBleHrs.id;
      if (from == _pmdTraceId) return kPolarPmd.id;
      return null;
    },
    requestHeavyDerive: () => _deriveScheduler.requestHeavy(),
  );

  late final BreathingController _breathingController = BreathingController(
    isConnected: () => isConnected,
    repo: () => repo,
    reconcileLiveStreams: () => engine.reconcileLiveStreams(),
    nudgeLive: _liveStreamController.nudge,
    buzzPattern: (pattern) => engine.buzzPattern(pattern),
    notify: notifyListeners,
  );

  /// Profile fed to the analytics (HRmax/calories/TRIMP personalization).
  Profile get _profile => Profile.fromMap(user);

  DeviceState get device => engine.state;
  final DeviceAlerts _deviceAlerts = DeviceAlerts();

  /// Band-gesture → action mapping (double-tap, etc.). Exposed for the settings UI.
  final GestureSettings gestureSettings = GestureSettings();
  late final GestureController _gestureController;

  /// Relay selected phone-app notifications to the strap as a buzz (Android only).
  /// Exposed for the settings UI; buzzes via the live BLE engine when connected.
  late final NotificationRelay notificationRelay = NotificationRelay(
    buzz: () => engine.buzz(),
    isConnected: () => engine.isConnected,
  );

  /// Fires a strap haptic at each water-reminder slot (best-effort, only when
  /// the band is connected). Armed at launch + whenever the toggle changes.
  late final WaterBuzzer _waterBuzzer = WaterBuzzer(
    buzz: () => engine.buzz(),
    isConnected: () => engine.isConnected,
  );

  /// Fires a strap haptic at each scheduled medication dose (best-effort, only
  /// when the band is connected). Same trade as [_waterBuzzer]: the OS
  /// notification is what actually reminds; the buzz is the bonus half that
  /// only works with a live link. Armed from `_ensureRemindersScheduled`,
  /// which is where the med schedule is already read for the OS slots — one
  /// read feeds both surfaces, so they cannot drift apart.
  late final MedBuzzer _medBuzzer = MedBuzzer(
    buzz: () => engine.buzz(),
    isConnected: () => engine.isConnected,
  );

  /// Fires a strap haptic at each habit-reminder time (best-effort, only when
  /// the band is connected), off the same instants the OS notifications are
  /// armed from. The same one-shot-instants buzzer the medication doses use.
  late final MedBuzzer _habitBuzzer = MedBuzzer(
    buzz: () => engine.buzz(),
    isConnected: () => engine.isConnected,
  );

  /// Focus timer: OS notification armed for the end time, plus a best-effort
  /// strap buzz when the app is alive and the band connected at that moment.
  late final FocusTimer focusTimer = FocusTimer(
    buzz: () => engine.buzz(),
    isConnected: () => engine.isConnected,
    schedule: NotificationCenter.instance.armFocusTimer,
    cancelScheduled: NotificationCenter.instance.cancelFocusTimer,
  );

  /// Tasker integration bridge — listens for Android broadcast intents from
  /// Tasker and buzzes the strap. Wired in the constructor.
  late final TaskerBridge taskerBridge = TaskerBridge(
    deliverPending: _checkPendingTaskerBuzz,
  );
  Sample? lastSynced;
  // REAL device time (epoch SECONDS) of the newest record we hold — the band's
  // own clock, NOT when the BLE frame arrived. During a flash backfill, frames
  // land "just now" but carry hours-old records; THIS is the timestamp the
  // "last data: …" indicator must show. Seeded from the DB at init, advanced as
  // records (drained + live) flow in.

  /// "Delete everything" is in progress — refuse every record ingest path.
  ///
  /// Now [ResetGate], not a private field: the headless drain
  /// (`runHeadlessSync`) builds its OWN BleEngine with callbacks wired straight
  /// to LocalDb and no AppState in scope, so a flag living here could never be
  /// consulted by it. Same isolate, so one static covers both — see
  /// reset_gate.dart for why that holds and what would break it.
  bool get _resetting => ResetGate.active;
  final List<String> logLines = [];
  String _prevConn = 'disconnected';
  // Last battery snapshot pushed to the Band Battery widget — so we only reload
  // the widget when pct/charging actually change (the engine-state hook fires
  // ~1 Hz on live HR). -2 = never pushed.
  int _widgetBattPct = -2;
  bool? _widgetBattCharging;
  String? _widgetBattName;
  DateTime? _widgetBattAt;
  int? _storedBatteryPct;

  /// Raw strapName last seen from the engine — change-gates the per-tick
  /// cleanDeviceLabel/Prefs work in [_onEngineState].
  String? _lastSeenStrapNameRaw;

  /// Band id last seen from the engine — change-gates the `device.adapter_id`
  /// write in [_onEngineState].
  String? _lastSeenGeneration;

  /// Minute-of-day last checked by [_maybeWarnOvernightBattery]'s clock
  /// pre-gate (it runs off the ~1 Hz engine-state pipeline).
  int? _lastForecastGateMin;

  /// Last time the overnight battery forecast ran. `_onEngineState` fires on
  /// every device-state update, and the forecast reads a few hundred rows, so
  /// it is throttled rather than run per tick. The user-visible fire-once
  /// guarantee comes from the dedupeKey, not from this.
  DateTime? _lastBatteryForecastAt;
  bool? _storedBatteryCharging;
  bool? _storedBatteryWristOn;
  bool initialized = false;

  late final SyncController _sync = SyncController(
    engine: () => engine,
    paired: () => paired,
    log: _log,
    notify: notifyListeners,
    isDisposed: () => _disposed,
    initialized: () => initialized,
    initError: () => initError,
    deriveScheduler: () => _deriveScheduler,
    phoneStepsEnabled: () => phoneStepsEnabled,
    syncPhoneSteps: () => syncPhoneSteps(),
    ecgOnAppPaused: () => _ecg?.onAppPaused(),
    nudgeLive: () => _liveStreamController.nudge(),
    recoverOrphanedLiveSession: _recoverOrphanedLiveSession,
    resetLivePedometer: _resetLivePedometer,
    refreshHighFreqWakeWindow: _refreshHighFreqWakeWindow,
    armNextAlarmOccurrence: _syncArmNextAlarmOccurrence,
    resetActivityReviewAttempts: () =>
        _deriveCoordinator.resetActivityReviewAttempts(),
    refreshActivityReviews: () => refreshActivityReviews(retry: true),
    needsKeepAlive: () => needsKeepAlive,
  );

  int? get _lastRecTs => _sync.lastRecTs;
  set _lastRecTs(int? value) => _sync.lastRecTs = value;
  // Mirror of LocalDb.hasGateDroppedArchive, read at boot and on every store.
  bool _bandUntimedArchive = false;
  bool get _background => _sync.background;
  set _background(bool value) => _sync.background = value;
  bool get busy => _sync.busy;
  set busy(bool value) => _sync.busy = value;

  bool get isPaired => paired != null;

  /// A flag-on active wearable is chosen (`activeWearable`), cached for the
  /// sync getters below; refreshed on boot, on device-row changes and on every
  /// wearable flag or choice change ([refreshWearableSource]).
  bool _wearableSource = false;

  /// Whether ANYTHING measures: the band, or the active wearable with its flag
  /// on. The gates that mean "this install has data coming" (onboarding, the
  /// data-driven cadence checks, Home's no-device card, pull-to-sync) read
  /// this; the ones that mean "the band" (its session, alarm, battery, find)
  /// keep [isPaired]. A flag-off wearable is not a source (rule R6).
  bool get hasSource => isPaired || _wearableSource;

  /// Whether Android's foreground service has work with the app in the
  /// background: a source, a live workout or its sensors' tail, the phone's
  /// step counter, or a paired scale to listen for.
  bool get needsKeepAlive =>
      hasSource ||
      activeWorkout != null ||
      _workoutController.strapTailRunning ||
      phoneStepsEnabled ||
      // A restored row has no handle until it is paired again.
      _sensors.any((r) =>
          kAutoSyncAdapters.contains(r['adapter_id']) &&
          ((r['remote_id'] as String?) ?? '').isNotEmpty);

  /// The active wearable's adapter id (`pebble`, …), or null with none.
  /// Cached with [_wearableSource]; Home's first-week card reads it so it
  /// does not promise resting HR to a watch that may have no HR sensor.
  String? _wearableAdapter;
  String? get wearableAdapter => _wearableAdapter;

  /// Its device id, so one ring replacing another of the same make is seen.
  String? _wearableId;

  /// Bumped by every [refreshWearableSource] and by a reset, so only the
  /// newest read may write [_wearableSource].
  int _wearableSourceSeq = 0;

  /// Re-reads [hasSource]'s wearable half; notifies only on a change. A read
  /// that a newer one (or a reset) overtook while it awaited writes nothing.
  Future<void> refreshWearableSource() async {
    final seq = ++_wearableSourceSeq;
    final active = await activeWearable();
    // A row a backup restore brought has no handle: it names old data, and
    // nothing can connect to it until it is paired here.
    final handle = active == null
        ? null
        : (await LocalDb.deviceRow(active.$1))?['remote_id'] as String?;
    final adapter = (handle ?? '').isEmpty ? null : active?.$2;
    final on = adapter != null;
    if (seq != _wearableSourceSeq) return;
    final id = on ? active?.$1 : null;
    final other = on && id != _wearableId;
    _wearableId = id;
    // Read at launch, or just paired: neither has synced it yet, and the
    // floor is about the device before it.
    if (other) {
      _wearableOpenSyncAt = null;
      unawaited(Future(syncWearableOnOpen));
    }
    if (on == _wearableSource && adapter == _wearableAdapter) return;
    _wearableSource = on;
    _wearableAdapter = adapter;
    if (!_disposed) notifyListeners();
  }

  DateTime? _wearableOpenSyncAt;

  /// Sync the paired wearable because the app was opened (or it was just
  /// paired). Without this only a pull on Home, its Sync button or a
  /// background wake ever did, so a ring's night was missing until asked for.
  ///
  /// Wearable-only installs: with a band, its own session drains on opening
  /// and the wearables follow in the background wakes. Quiet on failure: the
  /// user asked for nothing, and the Sync button says what went wrong.
  Future<void> syncWearableOnOpen({
    Future<void> Function() sync = syncPairedWearables,
    DateTime Function() clock = DateTime.now,
  }) async {
    if (_disposed || _resetting) return;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return; // headless or behind another app; opening it calls this again
    }
    if (isPaired || !_wearableSource) return;
    if (!WearableOpenSync.due(clock(), _wearableOpenSyncAt)) return;
    _wearableOpenSyncAt = clock();
    try {
      await sync();
    } catch (e) {
      _log('[wearable] sync on open failed: $e');
    }
  }

  /// Sensors paired ALONGSIDE the primary band — a chest strap, a ring.
  ///
  /// Raw `device` rows, minus the primary. Not `PairedDevice`: that type is the
  /// one band the offload engine drives, and it holds a serial, a trim cursor
  /// and a restore identity none of which a notify-class sensor has. These rows
  /// are the whole of what a sensor is (`id`, `adapter_id`, `remote_id`,
  /// `label`, `tier`), and `id` is the `device_id` its measurements carry.
  ///
  /// Read once at startup and after a pair or a forget — a `device` row only
  /// changes when the user changes it, so nothing polls this.
  List<Map<String, Object?>> _sensors = const [];
  List<Map<String, Object?>> get sensors => _sensors;

  /// Paired sensors behind a flag that is off (rule R6): listed, never
  /// ranked for a signal.
  Set<String> _flagOffSensorIds = const {};
  Set<String> get flagOffSensorIds => _flagOffSensorIds;

  StreamSubscription<String>? _deviceRowSub;

  /// Re-read the sensor rows. Call after pairing or forgetting one; also runs
  /// whenever a paired device's row changes (a sync, a battery report).
  Future<void> refreshSensors() async {
    // dispose() nulls the subscription; a late call must not re-create it.
    if (_disposed) return;
    // A read failing after a committed priority write would leave the cache
    // stale, so retry once.
    _deviceRowSub ??= LocalDb.deviceRowChanged.stream.listen((_) {
      unawaited(refreshSensors().catchError((_) async {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!_disposed) await refreshSensors().catchError((_) {});
      }));
    });
    final resetGen = ResetGate.generation;
    final rows = await LocalDb.deviceRows();
    // Rows read before a "Delete everything" must not come back after it.
    if (ResetGate.changedSince(resetGen)) return;
    _sensors = [
      for (final r in rows)
        if (r['id'] != LocalDb.kPrimaryDeviceId) r,
    ];
    final ids = [for (final r in _sensors) r['id'] as String];
    final kept = (await flagOnOrPrimary(ids)).toSet();
    if (ResetGate.changedSince(resetGen)) return;
    _flagOffSensorIds = {...ids}.difference(kept);
    // Same reason `_sensors` does not poll: a `signal_priority` row changes
    // only when the user changes it.
    final priorities = await LocalDb.signalPriorities();
    if (ResetGate.changedSince(resetGen)) return;
    _hrPriority = priorities[InputSignal.hr1Hz.name] ?? const [];
    await refreshWearableSource();
    // The scale watcher ends itself while no scale is paired; one may be now.
    if (initialized && !_background && _sensors.isNotEmpty) startScaleWatcher();
    notifyListeners();
  }

  // ── local profile (was server-side; now device-local) ───────────────────────
  // CLOUD EXCISED: the user's name/sex/age/height/weight + prefs (track_cycle,
  // step_goal, resting_hr…) used to live on the backend behind the JWT. They are
  // now a small LOCAL map persisted in shared_preferences. This is the on-device
  // profile the analytics re-layer will read for personalization. `null` until set.
  static const String _kProfile = 'local_profile_json';
  Map<String, dynamic>? user;

  // ── onboarding choice (new vs existing v2 user) ─────────────────────────────
  // 'new' | 'existing' | null (not chosen yet → the welcome screen shows). Once
  // set, the welcome screen never reappears (a returning paired user also skips
  // it). Persisted so a relaunch mid-onboarding doesn't re-prompt.
  static const String _kOnboard = 'onboarding_choice';
  String? _onboardChoice;

  Future<void> _loadProfile({bool loadOnboardChoice = true}) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_kProfile);
    if (raw != null) {
      try {
        user = (jsonDecode(raw) as Map).cast<String, dynamic>();
      } catch (_) {
        /* ignore corrupt blob */
      }
    }
    await resolveProfilePhoto(sweep: loadOnboardChoice);
    if (loadOnboardChoice) _onboardChoice = prefs.getString(_kOnboard);
    // The companion-URL override is loaded in _initCompanion (single source of
    // truth for every network call — announcements, OTA, telemetry, import).
    healthSyncEnabled = prefs.getBool(_kHealthSync) ?? false;
    phoneStepsEnabled = prefs.getBool(_kPhoneSteps) ?? false;
    sleepHmmStagesEnabled = prefs.getBool(kSleepHmmStagesPref) ?? false;
    sleepStagesV2Enabled = prefs.getBool(kSleepStagesV2Pref) ?? false;
    countRepsEnabled = prefs.getBool(_kCountReps) ?? false;
    // Pull early without delaying launch. syncPhoneSteps queues a fresh light
    // derive AFTER the sensor rows land, including when an earlier band pass
    // already finished. The screen must not wait for another BLE drain.
    //
    // ROUTINE window only (2 days, ~48 platform round trips). Each hourly
    // bucket is one platform call, so the 7-day backfill window is up to 168 of
    // them; only today can still change, and only yesterday if the app did not
    // run then. The full window runs on the explicit gestures instead.
    if (phoneStepsEnabled) {
      unawaited(syncPhoneSteps());
      unawaited(_refreshPhoneStepsToday());
    }
    // Best-effort, no prompt: learn the current health-permission state so the
    // Profile toggle reflects reality on open.
    if (healthSyncEnabled) unawaited(checkHealth());
  }

  // ── companion URL (the ONE backend: announcements, OTA, telemetry, import) ──
  // Resolved by CompanionClient as: this override → build-time COMPANION_URL →
  // empty. Loaded into CompanionClient.overrideUrl in _initCompanion.

  /// New-user path: record the choice and advance (welcome → pairing → profile).
  Future<void> chooseNewUser() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kOnboard, 'new');
    _onboardChoice = 'new';
    notifyListeners();
  }

  /// Undo the welcome choice while still unpaired, so the onboarding picker's
  /// back chevron returns to the welcome screen. The picker is the gate's root
  /// route at first run — there is nothing under it to pop — and once a choice
  /// is persisted the welcome screen (and its "bring my history first" import)
  /// would otherwise never come back short of Settings › sign out. No-op once
  /// a band is paired: the route has moved past pairing by then.
  Future<void> backToWelcome() async {
    if (_onboardChoice == null || isPaired) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kOnboard);
    _onboardChoice = null;
    notifyListeners();
  }

  /// Mark onboarding complete after a file import (welcome → import flow). No-op
  /// if a choice was already made (a returning user importing from Profile). The
  /// route then advances past `welcome` to pairing → profile → shell.
  Future<void> completeImportOnboard() async {
    if (_onboardChoice != null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kOnboard, 'imported');
    _onboardChoice = 'imported';
    notifyListeners();
  }

  bool _settingsRestorePending = false;

  /// An onboarding import landed but its report is still up. Stored without
  /// moving the route, so a restart before Continue does not start over as new.
  ///
  /// Held back while a restore still owes its settings: the choice on record
  /// would make the retry skip them.
  Future<void> noteImportLanded() async {
    if (_onboardChoice != null || _settingsRestorePending) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kOnboard, 'imported');
  }

  // ── data imports (NOOP raw CSV / Edge backup / WHOOP export) ────────────────
  // Reachable from onboarding (welcome.dart) AND from Settings › Your data
  // (ui2/profile/data.dart) — both go through `runImport`, so there is one
  // router. Each runs against the engine + local profile, then notifies so
  // every screen re-reads the freshly imported days. None of them overwrites a
  // day the band measured (LocalDb.isMeasuredDay).

  /// NOOP raw-sensor CSV → FULL 1 Hz re-derivation (memory-bounded streaming).
  Future<int> importNoopCsv(
    String path, {
    void Function(int days)? onProgress,
    int? resetGeneration,
  }) async {
    final resetGen = resetGeneration ?? ResetGate.generation;
    // Welcome comes before the profile step: these days are scored without
    // one now, and again once it is saved.
    final noProfile = _profile.sex == null;
    final NoopImportResult res;
    try {
      res = await NoopImporter.importFile(
        path,
        _profile,
        _derive,
        onProgress: onProgress,
        resetGeneration: resetGen,
      );
    } on NoopPartialImportException catch (e) {
      if (noProfile) {
        await _holdImport(path, resetGen);
        unawaited(_rescoreHeldImports());
      }
      lastNoopImport = e.partial;
      bumpInsights();
      notifyListeners();
      rethrow;
    }
    if (noProfile) {
      await _holdImport(path, resetGen);
      // The profile may have been saved while the import ran.
      unawaited(_rescoreHeldImports());
    }
    lastNoopImport = res;
    // The rows are durable — tell the screens that read them. Without this an
    // import landed days, sessions and journal rows into a database every live
    // tab had already finished reading, and the only way to see them was to
    // relaunch the app.
    bumpInsights();
    notifyListeners();
    return res.days;
  }

  Future<void> _holdImport(String path, int resetGen) async {
    try {
      await holdNoopImport(path, resetGeneration: resetGen);
    } catch (e) {
      // No room for the copy: the import itself landed and stands.
      _log('[import] could not keep the file for the profile step: $e');
    }
  }

  bool _rescoringHeld = false;

  /// Score the days imported before the profile existed again, now that it
  /// does. A file is deleted only once all its days are scored: a pass cut
  /// short by an app kill starts over at the next launch or resume, and one
  /// that left days unscored is tried again later ([retryHeldLater]). The days
  /// already scored are then kept as they are.
  Future<void> _rescoreHeldImports() async {
    if (_rescoringHeld || _background || _profile.sex == null) return;
    _rescoringHeld = true;
    final resetGen = ResetGate.generation;
    try {
      File? f;
      while (!_background && (f = await nextHeldNoopImport()) != null) {
        Object? failed;
        try {
          final res = await NoopImporter.importFile(f!.path, _profile, _derive,
              resetGeneration: resetGen);
          if (res.failedDates.isNotEmpty) failed = res.failedDates;
        } on NoopPartialImportException catch (e) {
          failed = e.cause;
        } catch (e) {
          failed = e;
        }
        if (ResetGate.changedSince(resetGen)) return; // the file went with it
        if (failed != null) {
          _log('[import] scoring with the new profile did not finish: $failed');
        }
        if (failed == null ||
            !await retryHeldLater(f!,
                counts: failed is! ImportStorageException &&
                    !saysDiskFull(failed))) {
          await f!.delete();
        }
        bumpInsights(); // see importNoopCsv
        notifyListeners();
      }
    } catch (e) {
      _log('[import] scoring with the new profile did not finish: $e');
    } finally {
      _rescoringHeld = false;
    }
  }

  /// The most recent NOOP import, so the import screen can report what the
  /// source cost us — days it presented out of order were folded in as context
  /// for the following day but never derived, and "imported N days" alone would
  /// hide that.
  NoopImportResult? lastNoopImport;

  /// The most recent vendor-CSV import, for the same reason [lastNoopImport]
  /// exists: the workouts it wrote and the days it refused to overwrite are
  /// not in the day count, and "0 days imported" alone reported an import that
  /// landed sixty sessions as a no-op.
  WhoopImportResult? lastWhoopImport;

  /// WHOOP export CSV(s) → derived-snapshot days (+ workouts). BETA.
  Future<int> importWhoopCsvs(
    List<String> paths, {
    void Function(int days)? onProgress,
    int? resetGeneration,
  }) async {
    try {
      final res = await WhoopImporter.importFiles(
        paths,
        engine: _derive,
        profile: _profile,
        onProgress: onProgress,
        resetGeneration: resetGeneration,
      );
      lastWhoopImport = res;
      bumpInsights(); // see importNoopCsv — imported rows have to reach the tabs
      notifyListeners();
      return res.days;
    } on WhoopPartialImportException catch (e) {
      lastWhoopImport = e.partial;
      bumpInsights();
      notifyListeners();
      rethrow;
    }
  }

  /// Another device's exported OpenStrap DB (.db) → merge into the local store.
  /// Returns total rows copied across tables.
  /// Set when an import landed its rows but the rollup rebuild after it threw.
  /// The days are in the database and the summaries built from them are not, so
  /// reporting only the row count would claim a success the user does not have.
  String? importRollupError;

  /// The import also failed at something a re-analysis does not redo (adopting
  /// settings, the step refit, the alarms), so one must not clear the notice.
  bool _importSetupFailed = false;
  /// Set when a restore committed some pages and then stopped.
  String? lastImportPartial;

  /// Days of stored raw history (substrate archive buckets) the last backup
  /// import could NOT merge, because they are in a format this build does
  /// not read. Reported in the import report, never dropped silently.
  int lastImportArchiveSkipped = 0;

  /// Days of stored raw history the last backup import added or filled in.
  int lastImportArchiveRestored = 0;

  List<String> lastImportNeedsReentry = const [];
  int lastImportPrefsRestored = 0;
  int lastImportPrefsRefused = 0;
  int lastImportRowsRestored = 0;

  /// Settings an import wrote take effect now, without a restart.
  Future<void> _adoptRestoredSettings(ImportSummary counts) async {
    lastImportNeedsReentry = counts.needsReentry;
    lastImportPrefsRestored = counts.keysWritten.length;
    lastImportPrefsRefused = counts.refusedPrefs.length;
    if (counts.keysWritten.isEmpty) return;
    await Prefs.reload();
    VitalsOnlyMode.instance.reloaded();
    FavoriteActivities.instance.reloaded();
    // Keep the active import on its report until Continue is chosen.
    await _loadProfile(loadOnboardChoice: false);
    unawaited(_rescoreHeldImports()); // the backup may have brought a profile
    final prefs = await SharedPreferences.getInstance();
    CompanionClient.overrideUrl = prefs.getString(_kCompanionUrl);
    await gestureSettings.bootstrap();
    await notificationRelay.reloadFromPrefs();
    _deviceAlerts.refreshThreshold();
    await armWaterReminder();
    // Restored reminder choices take effect now; the coach and locale
    // listeners only fire when those change.
    unawaited(_ensureRemindersScheduled());
    try {
      await coachConfig?.load(trusted: true)
          .timeout(const Duration(seconds: 6));
    } catch (e) {
      _log('[import] coach settings reload failed: $e');
    }
    settingsRestoredSignal.value++;
  }

  Future<int> importEdgeBackup(String path, {int? resetGeneration}) async {
    lastImportNeedsReentry = const [];
    lastImportPrefsRestored = 0;
    lastImportPrefsRefused = 0;
    importRollupError = null;
    _importSetupFailed = false;
    lastImportArchiveSkipped = 0;
    lastImportArchiveRestored = 0;
    lastImportRowsRestored = 0;
    // Gzipped auto-backups (`.db.gz`) are inflated INSIDE importFromDbFile —
    // do not add it back here. Its inflate checks the gzip trailer, so a
    // truncated backup fails loudly; `gzip.decoder` returns partial output
    // without raising and would restore short while reporting success.
    // Invalidated however the import ends: it commits page by page, so a later
    // page that throws can still leave merged calibration runs behind, and the
    // refit can fail after a clean import. The cache holds runs, not profiles.
    lastImportPartial = null;
    final progress = RestoreProgress();
    ImportSummary counts;
    try {
      counts = await LocalDb.importFromDbFile(path, progress: progress, resetGeneration: resetGeneration);
    } catch (e) {
      if (!progress.committed && progress.keysWritten.isEmpty) {
        // Nothing committed to report: the caller's zero-count error path.
        invalidateLiveStepCalibration();
        await _loadAlarmSchedule();
        if (isConnected) await _syncArmNextAlarmOccurrence();
        rethrow;
      }
      // Some pages, or some settings, are already durable. Report them and
      // carry on with the normal follow-up work instead of calling it a total
      // failure: a setting written before the failure has to take effect and
      // be counted, not sit in storage behind a report that says nothing came
      // in.
      lastImportPartial = progress.committed
          ? 'restored ${progress.days} days '
              '(${progress.rows} rows in finished tables), then stopped: '
              '${progress.phase}: $e'
              '${progress.settingsError == null ? '' : '; settings not restored: ${progress.settingsError}'}'
          : 'restored ${progress.keysWritten.length} '
              'setting${progress.keysWritten.length == 1 ? '' : 's'}, then '
              'stopped: ${progress.phase}: $e';
      _log('[import] $lastImportPartial');
      counts = ImportSummary({...progress.counts, '_days': progress.days},
          keysWritten: progress.keysWritten,
          needsReentry: progress.settings?.needsReentry ?? const [],
          unreadableSecrets: progress.settings?.unreadableSecrets ?? const [],
          refusedPrefs: progress.refusedPrefs);
    }
    // Rows are committed from here on. A later failure must not discard the
    // day count, so it is surfaced through importRollupError instead.
    try {
      _settingsRestorePending = await LocalDb.settingsRestorePending();
    } catch (e) {
      // Unknown counts as owed: the retry stays open, the setup below runs.
      _settingsRestorePending = true;
      _log('[import] could not read the pending settings marker: $e');
    }
    try {
      await _adoptRestoredSettings(counts);
      await LocalDb.refitAllLiveStepGains();
    } catch (e) {
      importRollupError = '$e';
      _importSetupFailed = true;
    } finally {
      invalidateLiveStepCalibration();
      // Table rows can arrive without settings, including from older backups.
      // Reload even after a partial merge, then use normal arm/dedupe handling.
      try {
        await _loadAlarmSchedule(rethrowOnError: true);
        // Not armed here is not a failed restore: the next connect arms it.
        if (isConnected) await _syncArmNextAlarmOccurrence();
      } catch (e) {
        importRollupError ??= '$e';
        _importSetupFailed = true;
      }
    }
    // An import can MERGE calibration rows (`live_step_calibration`) in from the
    // backup without this process knowing, and the cached fit is the only thing
    // `creditedStepsForRun` consults when a walk is banked. Without this, every
    // walk banked after a restore would use the pre-restore gain — including the
    // case where the backup is the reason the calibration exists at all (a new
    // phone). The docstring on [invalidateLiveStepCalibration] names this path;
    // the `finally` above is what makes that true.
    lastImportArchiveSkipped = counts['_substrate_archive_skipped'] ?? 0;
    lastImportArchiveRestored = counts['substrate_archive'] ?? 0;
    // Rows that changed something, not rows offered: a REPLACE of an
    // identical row or an ignored insert is a no-op, and restoring the same
    // backup twice must report nothing added.
    lastImportRowsRestored = counts[LocalDb.kRestoreChangedRowsKey] ?? 0;
    if (lastImportArchiveSkipped > 0) {
      _log(
        'import: $lastImportArchiveSkipped raw-history archive buckets are in '
        'a format this build cannot read; not imported',
      );
    }
    // Imported rows include derived day_result/metric_series → refresh rollups.
    try {
      await refreshActivityReviews();
      await _derive.finalizeImport(_profile);
      await LocalDb.refreshComputeFreshness();
    } catch (e) {
      importRollupError ??= '$e';
    }
    // The bedtime reminders follow the alarms, which can arrive without settings.
    unawaited(_ensureRemindersScheduled());
    try {
      final recTsHw = await LocalDb.getRecordFrontier();
      if (recTsHw != null && recTsHw > (_lastRecTs ?? 0)) _lastRecTs = recTsHw;
      _bandUntimedArchive = await LocalDb.hasGateDroppedArchive();
    } catch (e) {
      importRollupError ??= '$e';
      _importSetupFailed = true; // a re-analysis does not redo these reads
    }
    // Restored sensor rows and the heart-rate order fire no row event.
    try {
      await refreshSensors();
    } catch (e) {
      _log('[import] sensor refresh failed: $e');
    }
    bumpInsights(); // see importNoopCsv — imported rows have to reach the tabs
    notifyListeners();
    // DAYS, not rows. `_days` is a distinct day_id count taken from the source
    // file; the caller reports "N days imported" and a row total is not that.
    return counts['_days'] ?? 0;
  }

  // ── platform health export (Apple Health / Health Connect) ──────────────────
  // The shared instance, not a private one: the coach and the log-workout
  // sheet reach the exporter through `HealthExporter.exportWorkoutId` with no
  // AppState in hand, and two exporters would mean two `Health()` handles and
  // two Health-Connect availability probes doing the same work.
  final HealthExporter _healthExport = HealthExporter.shared;
  final HealthExportSingleFlight _healthExportSingleFlight =
      HealthExportSingleFlight();
  HealthLinkState healthState = HealthLinkState.unknown;
  bool healthSyncEnabled = false;
  /// Per-type WRITE authorization last read from the platform health store,
  /// keyed by [HealthPermType.key]. RAM-only on purpose: the store's answer is
  /// volatile (the user can flip it in OS Settings at any time), so it is
  /// re-read on every foreground resume instead of persisted.
  Map<String, HealthWriteAuth> healthPermissions = {};
  // Shared with `HealthExporter.exportWorkoutId`, which has to honour this
  // switch from callers that never see this class.
  static const String _kHealthSync = kHealthSyncPref;
  static const String _kCountReps = 'count_reps';

  /// EXPERIMENTAL, default off: the derivation engine re-stages the sleep
  /// window with the HMM classifier (it reads the pref itself on every pass).
  bool sleepHmmStagesEnabled = false;

  /// Default off: light / deep / REM from the newer split.
  bool sleepStagesV2Enabled = false;

  /// EXPERIMENTAL, default off: count reps from the band in strength sessions.
  bool countRepsEnabled = false;

  /// The field moves only once the pref write is accepted.
  Future<bool> setCountReps(bool on) async {
    bool saved;
    try {
      final prefs = await SharedPreferences.getInstance();
      saved = await prefs.setBool(_kCountReps, on);
    } catch (e) {
      _log('[settings] count reps switch not saved: $e');
      saved = false;
    }
    if (!saved) return false;
    countRepsEnabled = on;
    notifyListeners();
    return true;
  }

  /// Toggle the experimental HMM sleep staging.
  Future<bool> setSleepHmmStages(bool on) =>
      _setSleepStaging(kSleepHmmStagesPref, on);

  /// Toggle the newer light / deep / REM split.
  Future<bool> setSleepStagesV2(bool on) =>
      _setSleepStaging(kSleepStagesV2Pref, on);

  /// Whether the switch is on, and nothing about the nights.
  void _recordSleepStagesV2(String from) {
    if (!telemetryConsent) return;
    TelemetryService.instance.record(
        kind: 'event',
        message: 'sleep_stages_v2',
        context: {'on': sleepStagesV2Enabled ? 1 : 0, 'from': from});
  }

  Future<void> _stagingWrites = Future.value();

  /// One tap at a time, so two quick ones cannot both end up on.
  Future<bool> _setSleepStaging(String stager, bool on) {
    final done = _stagingWrites.then((_) => _writeSleepStaging(stager, on));
    _stagingWrites = done;
    return done;
  }

  /// One stager at a time. The fields move only once the pref writes are
  /// accepted, since the engine reads the prefs: a failed write leaves the
  /// switches showing what the engine will actually use. Then every day still
  /// on disk is re-derived, so the change shows up on recent nights rather than
  /// only on the next one.
  Future<bool> _writeSleepStaging(String stager, bool on) async {
    final hmm = stager == kSleepHmmStagesPref;
    // The other one goes off first: a failure between the two leaves neither.
    final writes = [
      if (on && (hmm ? sleepStagesV2Enabled : sleepHmmStagesEnabled))
        (hmm ? kSleepStagesV2Pref : kSleepHmmStagesPref, false),
      (stager, on),
    ];
    var changed = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      // Cleared before the write, so an app killed mid re-derive still owes the
      // nights a rescan, even when the switch is back where it started.
      try {
        await LocalDb.deleteCursor('baseline_sig');
      } catch (e) {
        _log('[settings] rescan not queued: $e');
      }
      for (final (key, value) in writes) {
        if (!await prefs.setBool(key, value)) {
          _log('[settings] $key not saved');
          return false;
        }
        changed = true;
        if (key == kSleepHmmStagesPref) {
          sleepHmmStagesEnabled = value;
        } else {
          sleepStagesV2Enabled = value;
          _recordSleepStagesV2('switch');
        }
      }
      return true;
    } catch (e) {
      _log('[settings] sleep staging switch not saved: $e');
      return false;
    } finally {
      notifyListeners();
      // Also when only the first write went through: that one counts.
      if (changed) _restageStoredNights();
    }
  }

  void _restageStoredNights() {
    // run(force: true) skips finalized nights; rederiveDays does not.
    unawaited(() async {
      try {
        if (!await rederiveDays(await substrateDays())) {
          _log('[settings] sleep staging re-derive failed; finalized nights '
              'keep their old stager until Re-analyze data');
        }
      } catch (e) {
        _log('[settings] sleep staging re-derive failed: $e');
      }
    }());
  }

  /// "Apple Health" (iOS) or "Health Connect" (Android).
  String get healthStoreName => HealthExporter.storeName;
  bool get healthIsApple => HealthExporter.isApple;

  /// Check current permission state WITHOUT prompting (startup-safe).
  Future<void> checkHealth() async {
    final s = await _healthExport.check();
    // `check` cannot see the grant, and closing the permission dialog is
    // itself a resume: it must not overwrite the answer just given.
    if (healthState != HealthLinkState.needsPermission ||
        s != HealthLinkState.ready) {
      healthState = s;
    }
    notifyListeners();
  }

  /// The authorization scope in the order the settings screen lists it.
  /// The iOS 27 RMSSD type follows HRV once a read has shown the OS has it.
  List<HealthPermType> get healthPermTypes => [
        for (final t
            in healthPermTypesFor(_healthExport.requestedHealthTypes)) ...[
          t,
          if (t == HealthPermType.hrv &&
              healthPermissions.containsKey(HealthPermType.hrvRmssd.key))
            HealthPermType.hrvRmssd,
        ],
      ];

  int _healthPermissionReads = 0;

  /// Re-read per-type WRITE authorization WITHOUT prompting (resume-safe).
  /// Never throws; an unreadable store leaves every key at `unknown`.
  /// The newest read wins: one started before a grant can finish after it.
  Future<void> refreshHealthPermissions() async {
    final read = ++_healthPermissionReads;
    try {
      final statuses = await _healthExport.permissionStatuses();
      if (read != _healthPermissionReads) return;
      healthPermissions = statuses;
    } catch (e) {
      _log('[health] permission status read: $e');
    }
    notifyListeners();
  }

  /// Prompt for write access (user gesture). On grant + enabled, kick a sync.
  Future<void> requestHealth() async {
    healthState = await _healthExport.request();
    unawaited(refreshHealthPermissions());
    notifyListeners();
    if (healthState == HealthLinkState.ready && healthSyncEnabled) {
      unawaited(healthSyncNow());
    }
  }

  bool _rmssdAsking = false;
  bool _rmssdPromptAllowed = false;

  /// Opened by the shell once its startup what's-new notes have closed, so a
  /// resume while they are open does not cover them with the HealthKit sheet.
  void allowRmssdPrompt() => _rmssdPromptAllowed = true;

  /// Foreground only. Asks iOS 27+ users with Health sync on for the RMSSD
  /// type once (see [HealthExporter.requestRmssdIfUndecided]), then syncs so
  /// the backfill runs now. The flag stops the resume the sheet itself causes
  /// from asking again while it is open.
  Future<void> maybeRequestRmssdHealth() async {
    if (!_rmssdPromptAllowed || !healthSyncEnabled || _rmssdAsking) return;
    _rmssdAsking = true;
    try {
      final asked = await _healthExport.requestRmssdIfUndecided();
      // The resume's own read can land before the sheet is answered.
      if (asked) unawaited(refreshHealthPermissions());
      if (asked && healthSyncEnabled) {
        // A pass already running read the grant before the answer, and a
        // sync started now would join it and skip the backfill. Run one more
        // after it.
        await healthSyncNow();
        if (healthSyncEnabled) unawaited(healthSyncNow());
      }
    } catch (e) {
      _log('[health] rmssd request: $e');
    } finally {
      _rmssdAsking = false;
    }
  }

  /// Android: open the Play Store to install/update Health Connect.
  Future<void> installHealthConnect() => _healthExport.install();

  /// Android: open the Health Connect app/settings so the user can enable our
  /// per-app access manually. Re-checks state when they come back.
  Future<void> openHealthConnect() async {
    // The user is going to change the grant; trust the next `check` again.
    if (healthState == HealthLinkState.needsPermission) {
      healthState = HealthLinkState.ready;
      notifyListeners();
    }
    await _healthExport.openSettings();
  }

  /// Toggle continuous export. Enabling requests permission + does a first sync.
  Future<void> setHealthSync(bool on) async {
    healthSyncEnabled = on;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kHealthSync, on);
    notifyListeners();
    if (on) {
      await requestHealth();
      // A second tap may have switched it off again while the authorization
      // request was in flight — recheck before kicking the first sync.
      if (healthState == HealthLinkState.ready && healthSyncEnabled) {
        unawaited(healthSyncNow());
      }
    }
  }

  /// Export all finalized-but-unexported days now. Returns days written.
  Future<int> healthSyncNow() async {
    // Both halves of this seam matter and neither subsumes the other: the
    // export runs through the single-flight guard (main), and the phone-steps
    // sync stays gated on the user's preference (this branch).
    final n = await _runHealthExport(forceRetry: true);
    // Gate on the user's own preference. `disablePhoneSteps` deliberately does
    // NOT revoke the platform permission (that is the user's to do in
    // Settings), so an unconditional sync here would write phone rows straight
    // back after the user turned the feature off — and the ladder ranks a
    // phone span above any band span that does not look like gait, so those
    // rows would go on taking steps off the band. The exact outcome
    // `disablePhoneSteps` exists to prevent.
    // An explicit health sync is a user gesture — take the full window.
    if (phoneStepsEnabled) {
      unawaited(syncPhoneSteps(days: PhonePedometer.fullSyncDays));
    }
    return n;
  }

  Future<int> _runHealthExport({bool forceRetry = false}) =>
      _healthExportSingleFlight.run(
        () => _healthExport.exportAll(
          forceRetry: forceRetry,
          stillEnabled: () => healthSyncEnabled,
        ),
        force: forceRetry,
      );

  // ── phone pedometer — the fallback tier, and the only 24/7 one ────────────
  // Not "the only real source": the strap's 100 Hz counter is measured and
  // ranks above it, but only inside a gait workout, and the gen5 on-chip
  // counter only exists on a gen5. Both are windows; this is the one that
  // covers a whole day.
  final PhonePedometer _phonePedometer = PhonePedometer();
  bool phoneStepsEnabled = false;
  static const String _kPhoneSteps = 'phone_steps';

  /// Ask the OS for this phone's own step SENSOR (user gesture).
  ///
  /// `CMPedometer` on iOS, `Sensor.TYPE_STEP_COUNTER` on Android, read straight
  /// off the device — see [PhonePedometer] for why a pocket beats a wrist here.
  /// It is the FALLBACK tier of the step ladder: our 100 Hz strap counter only
  /// runs inside a gait workout and the gen5 on-chip counter only exists on a
  /// gen5, so with a WHOOP 4 and this off a user gets steps for the workout and
  /// nothing for the other twenty-odd hours.
  ///
  /// NOT the health store, and nobody may "restore" that. This used to read
  /// `HealthDataType.STEPS`, which is a multi-writer aggregate any app can
  /// write into (an `HKStatisticsQuery` sum on iOS, a `StepsRecord` aggregate
  /// on Android) — so "real pedometer measurements only" was not enforceable
  /// while we read it. The sensor is the one writer we actually want. Nothing
  /// is uploaded and nothing is written back.
  Future<bool> requestPhoneSteps() async {
    final ok = await _phonePedometer.requestPermission();
    // PERSIST BEFORE mutating in-memory state. Setting the field first and
    // then awaiting the write leaves the two disagreeing if the write throws:
    // the toggle reads ON for this run and OFF on the next launch, and the
    // syncs below would bank phone rows the restored state says the user never
    // enabled — rows that then keep overriding the band, since `disablePhone
    // Steps` is the only thing that clears them and the user never sees the
    // toggle on to turn it off.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kPhoneSteps, ok);
    phoneStepsEnabled = ok;
    notifyListeners();
    // The user just asked for this, so pull the full backfill window rather
    // than the cheap routine one — and then RE-DERIVE, symmetric with
    // [disablePhoneSteps]. Banking rows into `live_coverage` changes nothing a
    // screen can see: they all read scalars persisted in `day_result`/
    // `metric_series`, and the only automatic derive is drain-triggered. Grant
    // the permission with the band not connected and, without this, the step
    // tile keeps showing a dash indefinitely — indistinguishable from the
    // feature not working.
    if (ok) {
      unawaited(() async {
        await syncPhoneSteps(days: PhonePedometer.fullSyncDays);
        // Waits out any derive already running (see _reanalyzeForOverride).
        await _reanalyzeForOverride();
      }());
    }
    return ok;
  }

  /// Turn phone steps off and DROP the counts we pulled.
  ///
  /// Leaving the rows behind would keep serving phone-sourced steps from a
  /// source the user just switched off, and the ladder in `resolveDaySteps`
  /// ranks a phone span ABOVE any band span that does not look like gait — so
  /// a stale phone row would go on taking steps off the band indefinitely.
  /// Revoking the OS motion permission is the user's to do in Settings; all we
  /// can do is stop reading and forget what we read.
  ///
  /// Clearing `live_coverage` only changes what FUTURE derives compute — the
  /// screens read scalars persisted in `day_result`/`metric_series`. So this
  /// also re-derives, exactly as `setSleepOverride` does for the equivalent
  /// case; without it the user turns the toggle off and keeps seeing
  /// phone-sourced counts.
  ///
  /// The re-derive is bounded: its scope is days that still hold raw
  /// (`rawRetentionDays`), not the whole history. Older days keep their
  /// phone-sourced value permanently — there is no substrate left to recompute
  /// them from, which is the same limit every other version bump has.
  Future<void> disablePhoneSteps() async {
    // Persist first, for the reason in [requestPhoneSteps].
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kPhoneSteps, false);
    phoneStepsEnabled = false;
    phoneStepsLastSyncedDays = null;
    phoneStepsLastTotal = null;
    phoneStepsToday = 0;
    _phoneStepsDay = null;
    // A read still in flight belongs to the old setting. Drop the shared slot
    // and bump the token so turning the feature back on starts a fresh read
    // instead of joining the stopped one, and the old read cannot clear the
    // new slot or touch state when it ends.
    _phoneStepsToken++;
    _phoneStepsSync = null;
    _phoneStepsSyncDays = 0;
    // Stop the sensor BEFORE dropping the rows: on Android the counter keeps
    // accumulating into its own on-device store, so clearing `live_coverage`
    // alone would leave this app counting a user who just asked it to stop.
    await _phonePedometer.stop();
    try {
      await LocalDb.clearPhoneCoverage();
    } catch (e) {
      debugPrint('[phone_steps] clear: $e');
    }
    notifyListeners();
    unawaited(_reanalyzeForOverride());
  }

  /// Days successfully read on the last phone-step sync, and the total banked.
  ///
  /// Surfaced in Profile because the failure mode is otherwise INVISIBLE: on
  /// iOS `requestAuthorization` returns true even when the user denies READ
  /// (HealthKit hides read denial by design), so the toggle sits on, every read
  /// comes back empty, and no step count ever appears with nothing to act on.
  int? phoneStepsLastSyncedDays;
  int? phoneStepsLastTotal;

  /// Steps the PHONE has banked for today, mirroring `liveStepsForDay`'s own
  /// source rule (phone wins only when it actually has data).
  ///
  /// No screen reads this today. It fed `todayStepsFromPhone`, the phone-vs-band
  /// precedence gate — deleted with [liveSteps], because no screen ever added a
  /// live band count on top of the day total, so there was never a double-count
  /// for it to arbitrate. The precedence rule that DOES matter is
  /// `LocalDb.liveStepsForDay`'s, which the derivation reads.
  int phoneStepsToday = 0;

  /// Which local day [phoneStepsToday] was read for. The cache is worthless
  /// past midnight, and a process here routinely lives for days (Android
  /// foreground service, iOS suspend/resume), so a day-less cache would hold
  /// yesterday's answer through the whole of today.
  String? _phoneStepsDay;

  Future<void> _refreshPhoneStepsToday() async {
    if (!phoneStepsEnabled) return;
    try {
      final day = todayLabel();
      final n = await LocalDb.phoneStepsForDay(day);
      if (_disposed || !phoneStepsEnabled || ResetGate.active) return;
      if (n != phoneStepsToday || day != _phoneStepsDay) {
        phoneStepsToday = n;
        _phoneStepsDay = day;
        notifyListeners();
      }
    } catch (_) {
      /* best-effort — the gate just falls back to showing band live steps */
    }
  }

  Future<int>? _phoneStepsSync;
  int _phoneStepsSyncDays = 0;
  int _phoneStepsToken = 0;

  /// How long one phone step read may hold the shared slot. Longer than the
  /// manual sync's own wait, so a tap gives up first and this reclaims the slot
  /// afterwards. A platform call that never returns would otherwise block every
  /// later refresh and backfill until the app restarts.
  @visibleForTesting
  static Duration phoneStepsReadTimeout = const Duration(seconds: 90);

  /// Pull the last [days] days of phone step counts into `live_coverage`.
  ///
  /// Share overlapping reads so a slower, older sensor walk cannot overwrite a
  /// newer one. A larger explicit backfill waits for the routine read, then
  /// runs its full window. A read that outlives [phoneStepsReadTimeout] is
  /// retired (it can no longer bank rows or touch state) and frees the slot.
  /// Queue derivation after the rows land: screens read
  /// day_result/metric_series, not phoneStepsToday. Best-effort; never throws.
  Future<int> syncPhoneSteps({
    int days = PhonePedometer.routineSyncDays,
  }) async {
    if (!phoneStepsEnabled || _disposed || ResetGate.active) return 0;
    final running = _phoneStepsSync;
    if (running != null) {
      if (days <= _phoneStepsSyncDays) return running;
      await running;
      return syncPhoneSteps(days: days);
    }
    final token = ++_phoneStepsToken;
    _phoneStepsSyncDays = days;
    final progress = _PhoneReadProgress();
    final future = _readPhoneSteps(days, token, progress).timeout(
      phoneStepsReadTimeout,
      onTimeout: () {
        // Only a read that still owns the slot may be retired. A timer from an
        // older read that outlived a disable and re-enable must not retire the
        // newer read that replaced it.
        if (token != _phoneStepsToken) return 0;
        debugPrint('[phone_steps] read still running after '
            '${phoneStepsReadTimeout.inSeconds}s; abandoning it');
        // Retire the stuck read BEFORE the slot frees: a late completion must
        // not write older rows over a newer read's.
        _phoneStepsToken++;
        progress.retired = true;
        _phonePedometer.abandonInFlight();
        // Days it already stored are real: queue derivation for them, since
        // the retired read never reaches its own derive request.
        _queuePhoneDerive(progress);
        return 0;
      },
    );
    _phoneStepsSync = future;
    try {
      return await future;
    } finally {
      // Only the read that owns the slot may clear it.
      if (identical(_phoneStepsSync, future)) {
        _phoneStepsSync = null;
        _phoneStepsSyncDays = 0;
      }
    }
  }

  /// Queue derivation for the days a phone read stored. Today is covered by the
  /// light pass; a day BEFORE today that changed needs a heavy one, because the
  /// light pass only targets today or the latest pending day.
  void _queuePhoneDerive(_PhoneReadProgress progress) {
    if (progress.days == 0 ||
        !phoneStepsEnabled ||
        _disposed ||
        ResetGate.active) {
      return;
    }
    _deriveScheduler.markStoredData();
    if (progress.pastDayChanged) _deriveScheduler.requestHeavy();
    notifyListeners();
  }

  Future<int> _readPhoneSteps(
      int days, int token, _PhoneReadProgress progress) async {
    bool stale() =>
        token != _phoneStepsToken ||
        !phoneStepsEnabled ||
        _disposed ||
        ResetGate.active;
    try {
      final r = await _phonePedometer.syncRecent(
        days: days,
        onDayBanked: (day, changed) {
          // A rewrite that left the total alone needs no derive: a resume
          // with nothing moved used to queue a full light pass.
          if (!changed) return;
          progress.days++;
          if (day != todayLabel()) progress.pastDayChanged = true;
          // A day committing after its read was retired is still real.
          if (progress.retired) _queuePhoneDerive(progress);
        },
      );
      if (stale()) {
        // Rows already committed are real even if a newer read took over.
        _queuePhoneDerive(progress);
        return 0;
      }
      phoneStepsLastSyncedDays = r.daysRead;
      phoneStepsLastTotal = r.totalSteps;
      await _refreshPhoneStepsToday();
      if (stale()) {
        _queuePhoneDerive(progress);
        return 0;
      }
      if (r.daysRead > 0) {
        // Use the normal durable queue: capture, workout and background holds
        // still apply, and a read finishing during derive gets a later pass.
        _queuePhoneDerive(progress);
      }
      notifyListeners();
      return r.daysRead;
    } catch (e) {
      debugPrint('[phone_steps] sync: $e');
      _queuePhoneDerive(progress);
      return 0;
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
      _workoutController.exportWorkoutToHealth(sessionId);

  // ── companion: anonymous telemetry + health-data contribution ────────────────
  // All anchored to a stable anonymous install id (no account). Two SEPARATE
  // consent scopes, BOTH DEFAULTING OFF, both switchable in Settings › Privacy
  // (ui2/profile/settings.dart). There is no consent screen in onboarding: the
  // one the old `lib/ui` had was deleted with that package, and for a while
  // afterwards `setHealthShareConsent` had no caller anywhere — an install
  // carrying `consent_health_data = true` from before the rebuild kept
  // uploading its whole database with no way to stop it. Nothing here may be
  // enabled except by an explicit tap (health-data sharing). Anonymous
  // diagnostics are the one exception: ON by default, announced once on Home,
  // off in Settings. `consent_chosen` records only that the user has answered
  // at least once.
  static const String _kDeviceId = 'install_device_id';
  static const String _kTelemetryConsent = 'consent_telemetry';
  static const String _kHealthShareConsent = 'consent_health_data';
  static const String _kConsentChosen = 'consent_chosen';
  static const String _kCompanionUrl = 'companion_url';

  /// Stable anonymous install id — the device_id every companion call is keyed on.
  String deviceId = '';
  bool telemetryConsent = false;
  bool healthShareConsent = false;

  int termsVersion = 1; // current Terms version (refreshed from /app/status)

  /// One-time wiring of the companion layer: install id, consent flags, the band
  /// snapshot hook, and the persisted-outbox replay. Runs OFF the startup critical
  /// path (fire-and-forget, after `initialized`) and is fully guarded — it must
  /// NEVER block or break app boot.
  Future<void> _initCompanion() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      deviceId = prefs.getString(_kDeviceId) ?? '';
      if (deviceId.isEmpty) await _mintInstallId();
      // Diagnostics are ON unless the user switched them off; Home shows a
      // one-time notice (TelemetryNotice). Health-data sharing stays default OFF.
      telemetryConsent = prefs.getBool(_kTelemetryConsent) ?? true;
      healthShareConsent = prefs.getBool(_kHealthShareConsent) ?? false;
      CompanionClient.overrideUrl = prefs.getString(_kCompanionUrl);

      final t = TelemetryService.instance;
      t.deviceId = deviceId;
      // The ONE point where Firebase collection may be switched on, and only
      // with the user's AFFIRMATIVELY LOADED consent (the prefs read above).
      // Until this runs, TelemetryService.enforceCollectionOffUntilConsent()
      // (called from main after Firebase.initializeApp) keeps every SDK off.
      t.applyConsent(telemetryConsent);
      t.consentVersion = termsVersion;
      t.bandSnapshot = _bandSnapshot;
      HealthUploader.instance.deviceId = deviceId;
      HealthUploader.instance.consentVersion = termsVersion;
      notifyListeners(); // reflect loaded consent flags in the UI

      await t.load();
      if (sleepStagesV2Enabled) _recordSleepStagesV2('open');
      if (telemetryConsent) unawaited(t.flush()); // ship last session's records

      // Learn the live Terms version — best-effort, and ONLY for an install
      // that is actually sending something. The version exists to stamp the
      // consent records we post; someone who has consented to nothing has
      // nothing to stamp, so fetching it was a launch-time call to the
      // operator's server on behalf of a user who had opted out of all of it.
      if (telemetryConsent || healthShareConsent) await _refreshTermsVersion();
    } catch (e) {
      _log('[companion] init failed (non-fatal): $e');
    }
  }

  /// A new install id, in every place that sends one, then saved.
  Future<void> _mintInstallId() async {
    deviceId = const Uuid().v4();
    TelemetryService.instance.deviceId = deviceId;
    HealthUploader.instance.deviceId = deviceId;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDeviceId, deviceId);
  }

  /// Best-effort fetch of the live Terms version into every consent stamp.
  Future<void> _refreshTermsVersion() async {
    final status = await CompanionClient.getStatus();
    final v = status?['terms']?['version'];
    if (v is int && v > 0) {
      termsVersion = v;
      TelemetryService.instance.consentVersion = v;
      HealthUploader.instance.consentVersion = v;
    }
  }

  /// Posts a consent record. An opt-in first learns the live Terms version:
  /// a fresh install never fetched it at launch, so it would otherwise stamp
  /// the compiled-in placeholder.
  Future<void> _postConsent(String scope, bool on) async {
    if (on) {
      await _refreshTermsVersion();
      // Opted out while the fetch was in flight: the disable already posted
      // granted=false, so a late grant must not follow it.
      if (!(scope == 'telemetry' ? telemetryConsent : healthShareConsent)) {
        return;
      }
    }
    await CompanionClient.postConsent(
      deviceId: deviceId,
      scope: scope,
      granted: on,
      termsVersion: termsVersion,
    );
  }

  /// The live band fields folded into each telemetry batch's device snapshot.
  ///
  /// NOT the band's serial. It used to be, and a hardware serial is a stable
  /// cross-install device identifier — outside what the privacy policy
  /// enumerates as the payload ("crash reports, basic device info, coarse
  /// performance timing"), and not something a crash report has ever needed.
  /// Nothing here distinguishes one band from another.
  Map<String, dynamic> _bandSnapshot() {
    final s = engine.state;
    return {
      if (s.batteryPct != null) 'band_battery_pct': s.batteryPct!.round(),
      'ble_state': s.connection,
    };
  }

  /// Toggle anonymous diagnostics (telemetry). Persists, records the consent on the
  /// server, and flips the transmission gate.
  Future<void> setTelemetryConsent(bool on) async {
    telemetryConsent = on;
    // Apply before persisting: an opt-out must stop collection now, even if the
    // preference write below fails.
    TelemetryService.instance.applyConsent(on);
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_kTelemetryConsent, on) &&
        await prefs.setBool(_kConsentChosen, true);
    notifyListeners();
    // Collection is already switched as asked above; a rejected write must not
    // look like a saved choice (the absent key means ON after a restart).
    if (!saved) throw StateError('telemetry consent was not saved');
    // Flush only after the terms version is learned, so the first batch is
    // stamped with the live version, not the compiled-in placeholder.
    unawaited(_postConsent('telemetry', on).whenComplete(() {
      if (on && telemetryConsent) unawaited(TelemetryService.instance.flush());
    }));
  }

  /// Toggle full-.db health-data contribution. Persists + records server consent.
  Future<void> setHealthShareConsent(bool on) async {
    healthShareConsent = on;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kHealthShareConsent, on);
    await prefs.setBool(_kConsentChosen, true);
    notifyListeners();
    unawaited(_postConsent('health_data', on));
  }

  /// Adopts the newest weighing a paired scale banked as the profile's weight
  /// when it is newer than the last one adopted ([profileWithWeighing]) and
  /// near the current weight (another person's is not ours), then re-derives
  /// the open days from the weighing's day on: calories, BMR and the strain
  /// anchors read the weight at derive time.
  ///
  /// First, a weighing adopted from a scale whose flag is now off is undone
  /// (rule R6, [profileWithoutStaleWeighing]): the weight goes back to the
  /// one it replaced.
  ///
  /// Nothing is written once a reset has started since this began: the hook
  /// runs after a scale session the reset itself ended, and a profile written
  /// back after the preferences are cleared is the deleted install's weight.
  Future<void> adoptWeighing() async {
    final resetGen = ResetGate.generation;
    bool reset() => ResetGate.changedSince(resetGen);
    if (reset()) return;
    final staleAtMs = (user?[kWeighedAtMs] as num?)?.toInt();
    final reverted = await profileWithoutStaleWeighing(user);
    if (reset()) return;
    if (reverted != null) {
      await updateProfile(reverted, resetGeneration: resetGen);
    }
    final w = await newestWeighing(near: user?['weight_kg'] as num?);
    final next = w == null ? null : profileWithWeighing(user, w);
    if (reset()) return;
    if (next != null) await updateProfile(next, resetGeneration: resetGen);
    final fromMs = [
      if (reverted != null && staleAtMs != null) staleAtMs,
      if (next != null) w!.atMs,
    ];
    if (fromMs.isEmpty) return;
    final from = dayLabelOf(
        DateTime.fromMillisecondsSinceEpoch(fromMs.reduce(math.min)));
    await _rederiveOpenDays(from, resetGen);
  }

  /// Re-derives the days from [from] on that are not finalized yet, unless a
  /// reset has started since [resetGen].
  Future<void> _rederiveOpenDays(String from, int resetGen) async {
    final open = await LocalDb.recentDayResultsMeta(14);
    if (ResetGate.changedSince(resetGen)) return;
    await rederiveDays({
      for (final r in open)
        if (r['finalized'] != 1 &&
            (r['day_id'] as String).compareTo(from) >= 0)
          r['day_id'] as String,
    });
  }

  /// After a profile edit: re-derives the open days when the body or the
  /// manual heart rate zones they were computed from ([before], the profile
  /// until then) changed. Best effort,
  /// the next derive picks the profile up too.
  Future<void> rederiveAfterBodyEdit(Map<String, dynamic>? before) async {
    final now = user;
    if (!const ['weight_kg', 'height_cm', 'age', 'sex', 'max_hr']
            .any((k) => now?[k] != before?[k]) &&
        listEquals<Object?>(now?['hr_zone_bounds'] as List?,
            before?['hr_zone_bounds'] as List?)) {
      return;
    }
    try {
      await _rederiveOpenDays('', ResetGate.generation);
    } catch (e) {
      _log('[derive] re-derive after a profile edit failed: $e');
    }
  }

  /// Merge + persist local profile fields. Returns the updated map. Replaces the
  /// old cloud PATCH /profile (no network).
  ///
  /// [resetGeneration] is [ResetGate.generation] when the caller's work
  /// began; it defaults to now. A "delete everything" that runs while this
  /// waits for the preferences store has cleared it, and the profile must
  /// not be written back over that: the change is then refused, unapplied,
  /// and throws like any other failed save so the caller does not report it
  /// as saved.
  Future<Map<String, dynamic>> updateProfile(
    Map<String, dynamic> fields, {
    int? resetGeneration,
  }) async {
    final resetGen = resetGeneration ?? ResetGate.generation;
    final prefs = await SharedPreferences.getInstance();
    if (ResetGate.changedSince(resetGen)) {
      throw StateError('profile not saved: the app data was reset');
    }
    // Read right before the merge, after the await: an overlapping update can
    // change the goal while this one waits.
    final goalBefore = user?['step_goal'];
    final sexBefore = user?['sex'];
    final before = user;
    final merged = user = {...?user, ...fields};
    try {
      // setString reports a refused write as false rather than throwing; it
      // is a failed save all the same (the photo deletes its old file on a
      // "saved" profile).
      if (!await prefs.setString(_kProfile, jsonEncode(merged))) {
        throw StateError('profile not saved: the preferences store refused it');
      }
    } catch (_) {
      // A failed write must not leave unsaved values in memory, or a retry
      // sees "no change". Only roll back if nobody else updated meanwhile.
      if (identical(user, merged)) user = before;
      rethrow;
    }
    notifyListeners();
    // Home bakes the step goal into its loaded data and re-reads only on the
    // insights revision; `notifyListeners` alone left its "% of goal", "steps
    // left" and goal ring on the old goal until the next derive, while the
    // steps detail screen one tap away already showed the new one.
    if (fields.containsKey('step_goal') && fields['step_goal'] != goalBefore) {
      bumpInsights();
    }
    // The exercise figures come in the body of the profile's sex.
    if (fields.containsKey('sex') && fields['sex'] != sexBefore) {
      unawaited(syncExerciseClips());
    }
    if (sexBefore == null && merged['sex'] != null) {
      unawaited(_rescoreHeldImports());
    }
    return user!;
  }

  // ── automatic backup ────────────────────────────────────────────────────────

  BackupCadence get backupCadence =>
      BackupCadence.fromName(Prefs.getString(Prefs.backupCadence, ''));

  BackupFolder? get backupFolder => backup.selectedBackupFolder;

  String? get lastBackupError {
    final error = Prefs.getString(Prefs.backupLastError, '');
    return error.isEmpty ? null : error;
  }

  Future<void> setBackupFolder(BackupFolder? folder) async {
    await backup.saveBackupFolder(folder);
    Prefs.setString(Prefs.backupLastError, '');
    notifyListeners();
  }

  DateTime? get lastBackupAt {
    final ms = Prefs.getInt(Prefs.backupLastRunMs, 0);
    return ms == 0 ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// Change the cadence. Switching it ON takes a backup immediately rather
  /// than waiting for the interval — otherwise nothing visible happens and the
  /// setting looks broken.
  Future<void> setBackupCadence(BackupCadence cadence) async {
    Prefs.setString(Prefs.backupCadence, cadence.name);
    notifyListeners();
    if (cadence != BackupCadence.off) await runBackupNow();
  }

  void _markBackupRun(DateTime when) {
    Prefs.setInt(Prefs.backupLastRunMs, when.millisecondsSinceEpoch);
    notifyListeners();
  }

  /// Take one now, whatever the schedule says. Returns what happened so the
  /// caller can say so — a backup that silently did not happen is the failure
  /// this feature exists to prevent.
  Future<BackupOutcome> runBackupNow() async {
    final resetGeneration = ResetGate.generation;
    if (ResetGate.active) return const BackupOutcome(skipped: true);
    final outcome = await runBackup();
    // Reset deletes the copy and clears these preferences. An outcome that
    // outlived it must not recreate backup status in the fresh install.
    if (ResetGate.changedSince(resetGeneration)) {
      return const BackupOutcome(skipped: true);
    }
    _recordBackupOutcome(outcome);
    if (outcome.succeeded) _markBackupRun(DateTime.now());
    return outcome;
  }

  void _recordBackupOutcome(BackupOutcome outcome) {
    if (outcome.skipped) return;
    Prefs.setString(Prefs.backupLastError, outcome.error ?? '');
    notifyListeners();
  }

  /// Foreground hook. Silent unless it actually writes something.
  ///
  /// The timestamp is read and written INSIDE the backup lock, via these
  /// callbacks — reading it here and passing the value in would let a second
  /// resume decide against a stale timestamp while the first backup was still
  /// finishing, and start a duplicate export.
  Future<void> runBackupIfDue() async {
    if (backupCadence == BackupCadence.off) return;
    // Guarded: this is fired with `unawaited` from the resume hook, and
    // `markRun` notifies listeners — which throws if the state was disposed
    // during a long export, surfacing as an unhandled async error.
    try {
      await _runBackupIfDue();
    } catch (e) {
      _log('Backup failed: $e');
    }
  }

  Future<void> _runBackupIfDue() async {
    final outcome = await backup.runBackupIfDue(
      // Re-read inside the lock, not captured here: a call that waits behind a
      // running export would otherwise act on the setting as it was when it
      // queued, and someone who switched backup off in the meantime would
      // still get a copy of their health data written after disabling it.
      cadence: () => ResetGate.active ? BackupCadence.off : backupCadence,
      lastRun: () => lastBackupAt,
      markRun: (when) async => _markBackupRun(when),
    );
    _recordBackupOutcome(outcome);
    if (outcome.error != null) _log('Backup failed: ${outcome.error}');
  }

  /// The profile picture shown in the avatar, or null for none (the avatar
  /// then shows the name's initial). A copy in app storage, never the picked
  /// original: picker results live in a cache the OS is free to clear.
  ///
  /// The profile stores only the file NAME — the documents directory moves
  /// between iOS app updates — and a restored backup carries the name but not
  /// the file, so a name with no file behind it is simply no photo.
  String? profilePhotoPath;

  /// Only names [setProfilePhoto] writes. The name comes back from the prefs
  /// blob, which a restored backup can write, so it must not be able to
  /// point outside the documents directory.
  @visibleForTesting
  static final profilePhotoName = RegExp(r'^profile_photo_\d+\.[a-z0-9]{1,5}$');

  /// Point [profilePhotoPath] at the profile's photo. With [sweep], also
  /// delete every other photo file: one a replacement killed between its copy
  /// and its profile write left unreferenced, or the old photo one killed
  /// before its delete left behind. Only ever names [setProfilePhoto] writes.
  ///
  /// Sweep at launch only. A backup restore re-reads the profile too, and
  /// must not delete this phone's photo because the restored profile names
  /// another phone's.
  @visibleForTesting
  Future<void> resolveProfilePhoto({bool sweep = false}) =>
      _photoSerial(() => _resolveProfilePhoto(sweep));

  /// Photo file work, one operation at a time. The shell is usable before
  /// launch finishes, and a photo copied in while the sweep runs is one it
  /// would see as unreferenced; two overlapping saves could each publish
  /// their file and delete the other's.
  ///
  /// Null when idle, so a lone operation runs straight away rather than
  /// chained off a future made earlier, possibly in another zone (a test's
  /// fake clock), whose callback would wait on that zone.
  Future<void>? _photoOps;
  Future<T> _photoSerial<T>(Future<T> Function() op) {
    final prev = _photoOps;
    final next = prev == null ? op() : prev.then((_) => op());
    late final Future<void> tail;
    tail = _photoOps = next.then((_) {}, onError: (_) {}).whenComplete(() {
      if (identical(_photoOps, tail)) _photoOps = null;
    });
    return next;
  }

  Future<void> _resolveProfilePhoto(bool sweep) async {
    final name = user?['photo'];
    final keep =
        name is String && profilePhotoName.hasMatch(name) ? name : null;
    String? path;
    // Nothing to find and nothing to sweep: no need for the directory.
    if (keep == null && !sweep) {
      profilePhotoPath = null;
      return;
    }
    try {
      final dir = (await getApplicationDocumentsDirectory()).path;
      if (keep != null && await File('$dir/$keep').exists()) {
        path = '$dir/$keep';
      }
      if (sweep) {
        await for (final e in Directory(dir).list(followLinks: false)) {
          final n = e.uri.pathSegments.last;
          if (e is File && n != keep && profilePhotoName.hasMatch(n)) {
            try {
              await e.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {/* no documents directory (tests): no photo */}
    profilePhotoPath = path;
  }

  /// Copy [source] in as the profile picture, or remove it when null. Throws
  /// when the copy or the profile write fails, leaving the old photo in place.
  ///
  /// [framing] is where the new photo sits in its circle (`photo_align`,
  /// `photo_zoom`); null starts it centred and unzoomed.
  Future<void> setProfilePhoto(String? source,
      {({List<double> align, double zoom})? framing}) {
    // Taken at the call, not by updateProfile after the copy: a "delete
    // everything" that lands while this waits or copies must refuse the
    // write, or the wiped profile comes back holding the photo.
    final resetGen = ResetGate.generation;
    return _photoSerial(
        () => _setProfilePhoto(source, framing: framing, resetGen: resetGen));
  }

  Future<void> _setProfilePhoto(String? source,
      {({List<double> align, double zoom})? framing,
      required int resetGen}) async {
    final dir = (await getApplicationDocumentsDirectory()).path;
    final old = profilePhotoPath;
    String? name;
    if (source != null) {
      final ext = source.split('.').last.toLowerCase();
      final safeExt = RegExp(r'^[a-z0-9]{1,5}$').hasMatch(ext) ? ext : 'jpg';
      // Never an existing name: copying over the current photo would leave
      // nothing to fall back to if the write below fails, and an unchanged
      // path lets the image cache keep showing the old picture.
      var ms = DateTime.now().millisecondsSinceEpoch;
      while (await File('$dir/profile_photo_$ms.$safeExt').exists()) {
        ms++;
      }
      name = 'profile_photo_$ms.$safeExt';
      await File(source).copy('$dir/$name');
    }
    try {
      // A new photo never inherits the old one's framing.
      await updateProfile({
        'photo': name,
        'photo_align': name == null ? null : framing?.align,
        'photo_zoom': name == null ? null : framing?.zoom,
      }, resetGeneration: resetGen);
    } catch (_) {
      if (name != null) {
        try {
          await File('$dir/$name').delete();
        } catch (_) {}
      }
      rethrow;
    }
    profilePhotoPath = name == null ? null : '$dir/$name';
    notifyListeners();
    if (old != null && old != profilePhotoPath) {
      try {
        await File(old).delete();
      } catch (_) {}
    }
  }

  /// Clear the local profile + unpair the band (the former "sign out", now purely
  /// local — there is no session to end).
  ///
  /// This is the PROFILE half only. "Reset all data" is [resetAllData], which
  /// calls this last; do not use this one for a destructive user action.
  Future<void> signOut() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kProfile);
    await prefs.remove(_kOnboard);
    _onboardChoice = null;
    _settingsRestorePending = false;
    user = null;
    // user is null now, so this keeps nothing: every profile_photo_* file
    // goes, including strays a restored backup's missing photo left behind.
    await resolveProfilePhoto(sweep: true);
    await unpair();
  }

  /// True when the last [resetAllData] could not confirm every sensor
  /// pairing key was removed from secure storage. Separate from the returned
  /// backup error because it is a different thing left behind, and the
  /// confirmation would otherwise read as a clean wipe.
  bool resetLeftPairingKeys = false;

  /// Set by [resetAllData] when the ChatGPT sign-in may outlive it: OpenAI did
  /// not confirm the revocation, or the keychain item could not be deleted.
  bool resetLeftChatGpt = false;

  /// Set by [resetAllData] when the intervals.icu token or the Hue link key
  /// could not be removed from secure storage.
  bool resetLeftIntegrationCreds = false;

  /// "Delete everything", and mean it.
  ///
  /// The old reset walked `availableDays()` — the non-skipped DERIVED days —
  /// and deleted those, which left about twenty tables standing: blood panels,
  /// every meal, every medication dose, every breathing session, every logged
  /// set, the rolling baselines, the raw of any day that never derived. It
  /// then removed exactly two preferences, so the install id, the consent
  /// flags, the keychain API key, the home-screen widget's copy of yesterday's
  /// readiness and every scheduled notification all survived a dialog that
  /// said they would not.
  ///
  /// Order matters and is deliberate:
  ///   0. Read the paired sensors' ids, the one step that can fail without
  ///      anything lost: it aborts the reset before the first deletion.
  ///   1. Quiesce backups, then storage jobs, then derivation. That is the
  ///      shared lock order, so reset cannot deadlock with compaction and no
  ///      queued restore can run after the wipe.
  ///   2. Stop the network paths FIRST. Everything below takes time, and a
  ///      derive or backup finishing mid-reset must not upload or write a
  ///      snapshot of data the user just asked to destroy.
  ///   3. The database, then the preferences, then the keychain — the reads
  ///      that could re-create state are all downstream of the writes.
  ///   4. [signOut] last, because it flips the route and the UI unwinds.
  ///
  /// Every session that persists captures [ResetGate.generation] when it
  /// starts and refuses to write once it has moved, so nothing begun before
  /// this reset writes after it. What this method can end, it ends before the
  /// gate lowers: the secondary links, any derive pass, and the primary link.
  /// Returns a cleanup error if backup copies or folder access remain;
  /// [resetLeftPairingKeys] says whether a sensor pairing key may.
  Future<String?> resetAllData() async {
    // First, before any await: stop an app-lock enable that is mid-prompt and
    // refuse new ones until the reset is over, however it ends.
    AppLock.instance.beginReset();
    // whenComplete: released on success, on a failed preflight and on a throw.
    return _resetAllDataGuarded().whenComplete(AppLock.instance.endReset);
  }

  Future<String?> _resetAllDataGuarded() async {
    // The paired sensors' ids. The wipe deletes the `device` rows, and those
    // ids are the only way to find each sensor's pairing key afterwards. A
    // lookup that fails aborts the reset here, while nothing is gone yet,
    // rather than wiping the rows and leaving keys behind that nothing can
    // find again.
    final secondaryIds = await _secondaryDeviceIdsForReset();
    // A wipe ends any armed watch: it must not keep buzzing a user who just
    // asked for everything to be erased. Keep the fallible sensor lookup first
    // so a failed preflight still leaves the current session untouched.
    _disarmStayAwake();
    // Same for a running focus timer: stopped now, not after the long cleanup,
    // so it cannot finish and buzz the band mid-reset. Left running on
    // purpose: reset_generation_rule_test pins that nothing before the gate
    // may wait, and the Dart timer and state are cleared synchronously. If the notification
    // cancel fails, cancelAll in the cleanup below clears it.
    unawaited(focusTimer.stop());
    return backup.withBackupsQuiescedForReset(
      () => withStorageOperation(() => _resetAllDataLocked(secondaryIds)),
    );
  }

  /// Runs only after reset owns the backup and storage queues.
  Future<String?> _resetAllDataLocked(List<String> secondaryIds) async {
    // And any derive pass: one running now read the store before the wipe and
    // would write its results after it, and its writes are not refused by the
    // gate. Held until the gate lowers. A pass that will not finish in time
    // stops the reset here, with nothing deleted, rather than wiping
    // underneath it.
    if (!await DerivationEngine.acquireForReset()) {
      _log('[reset] a derive pass did not finish in time');
      throw StateError('a calculation is still running; nothing was '
          'deleted. Try again in a minute.');
    }
    // Kept import files can write the days back, so the reset stops here too
    // if they can't be put out of reach: before the gate, which ends the
    // band's link and every sensor's session.
    final bool heldDeleted;
    try {
      heldDeleted = await dropHeldNoopImports();
    } catch (_) {
      DerivationEngine.releaseForReset();
      rethrow;
    }
    // 0 · nothing further ENTERS the database either. The band is still
    //     connected and still draining — see [_resetting]. Raised inside
    //     the Helio pairing lock: a pairing mid-persist finishes before the
    //     gate rises (and the wipe below removes what it wrote), and one
    //     that has not started persisting sees the generation moved. The
    //     section is only the raise, so it waits on nothing.
    var gateEntered = false;
    try {
      await HelioStrapLink.exclusive(() async {
        ResetGate.enter();
        gateEntered = true;
      });
    } catch (_) {
      if (gateEntered) ResetGate.leave();
      DerivationEngine.releaseForReset();
      rethrow;
    }
    var primaryEnded = false;
    try {
      // Remove copies while the selected folder grant is still known. The
      // outer backup queue prevents another automatic backup from starting.
      // 1 · nothing further leaves this phone, starting now.
      telemetryConsent = false;
      healthShareConsent = false;
      sleepHmmStagesEnabled = false;
      sleepStagesV2Enabled = false;
      countRepsEnabled = false;
      TelemetryService.instance.applyConsent(false);
      HealthUploader.instance.deviceId = null; // maybeUpload bails without one
      TelemetryService.instance.deviceId = null; // and so does flush
      deviceId = '';

      String? backupCleanupError =
          heldDeleted ? null : 'held imports not deleted';
      try {
        await backup.deleteAutomaticBackups();
      } catch (e) {
        // An unavailable backup folder must not prevent deleting app data.
        backupCleanupError = e.toString();
        _log('[reset] backup cleanup failed: $e');
      }
      // Cleanup waits for in-flight folder saves, including on failure.
      final folderToRelease = backupFolder;

      // The secondary sensors next. signOut's unpair reaches only the primary
      // band, so an armed chest strap or an Oura offload kept writing across
      // the wipe. ResetGate already refuses their commits; this ends the
      // sessions so nothing is left running against the emptied store.
      await _stopSecondaryLinksForReset();

      // 2 · every row in every table (see LocalDb.wipeAll for why it is not a
      // hand-written table list, and for the sync_cursor decision). The reset
      // holds the derive latch from before the gate went up, so no pass that
      // read the substrate before the wipe can write its days back after it.
      await LocalDb.wipeAll();
      // An old database a rebuild set aside is a file, not rows.
      try {
        final left = await LocalDb.deleteQuarantinedFiles();
        if (left > 0) _log('[reset] $left old database files not deleted');
      } catch (e) {
        _log('[reset] old database delete failed: $e');
      }
      // The Android step counter keeps its own store and listener outside the
      // database, so turning the flag off alone left deleted steps to come
      // back. Off first: a sync starting now would arm the counter again.
      phoneStepsEnabled = false;
      _phoneStepsToken++;
      _phoneStepsSync = null;
      _phoneStepsSyncDays = 0;
      await _phonePedometer.stop();
      SensorFirmware.clear();
      // The rows are gone; the cached fit is not. Without this a walk banked
      // after a data reset would still be corrected by the pre-reset gain.
      invalidateLiveStepCalibration();
      // The copies already handed to share sheets (exports, CSVs, issue
      // reports) are the same records in plaintext, sitting in the cache.
      await purgeSharedHealthCopies();
      // Map tiles of the workout routes, cached beside them.
      await clearTileCache();
      // The sync log too, which an issue report attaches.
      logLines.clear();
      await FileLog.clear();

      // Surfaces outside the database that were still showing it. Neither
      // may stop the reset short of [signOut]: the primary band is still
      // connected and still draining, and only the end of this method
      // disconnects it.
      // Passes already running finish first, or they arm again after the
      // cancel. A pass that starts from here on arms nothing: the gate is up.
      // Both catch their own errors.
      await _ensureRemindersScheduled();
      await armHabitReminders();
      try {
        await NotificationService.instance.cancelAll();
        focusTimer.confirmClearedByReset();
      } catch (e) {
        _log('[reset] notification clear failed: $e');
      }
      try {
        await WidgetService.clear();
      } catch (e) {
        _log('[reset] widget clear failed: $e');
      }
      try {
        await coachConfig?.save(
          apiKey: '', // deletes the keychain entry
          useChatGpt: false,
          model: '',
        );
      } catch (e) {
        _log('[reset] keychain clear failed: $e');
      }
      try {
        resetLeftChatGpt = !(await coachConfig?.chatgpt.forgetAll() ?? true);
      } catch (e) {
        resetLeftChatGpt = true;
        _log('[reset] ChatGPT sign-in clear failed: $e');
      }
      // Coach chats are files, not rows, so wipeAll does not reach them.
      try {
        final left = await CoachEngine.deleteAllSavedSessions();
        if (left > 0) _log('[reset] $left coach chat files not deleted');
      } catch (e) {
        _log('[reset] coach chat delete failed: $e');
      }
      // The ring's, Mi Band's and Helio Strap's pairing keys. iOS keeps keychain
      // items across an uninstall, and a ring still holding the old key needs
      // a factory reset before it pairs again. A delete of a key that was
      // never written is a no-op, so every non-primary id is tried for both,
      // along with any key a crash mid-pair left with no row at all.
      final keysDropped = [
        await OuraLink.dropStoredKeys(secondaryIds),
        await MiBand234Link.dropStoredKeys(secondaryIds),
        // One fixed item, not keyed by device: the strap's key.
        await HelioStrapLink.dropStoredKey(),
      ];
      resetLeftPairingKeys = keysDropped.contains(false);
      // intervals.icu's token (and the live singleton, which would keep
      // pushing the new install's data) and the Hue link key.
      resetLeftIntegrationCreds = false;
      try {
        await IntervalsIcu.instance.signOut();
      } catch (e) {
        resetLeftIntegrationCreds = true;
        _log('[reset] intervals.icu sign-out failed: $e');
      }
      try {
        await HueBridge.forgetStored();
      } catch (e) {
        resetLeftIntegrationCreds = true;
        _log('[reset] hue clear failed: $e');
      }

      // Voice cues: choice, enabled flag and the installed packs' files. Before
      // the preference clear so a failure there cannot leave the packs behind.
      try {
        await VoiceStore.instance.reset();
      } catch (e) {
        _log('[reset] voice reset failed: $e');
      }
      // Which figures are on the phone says which exercises were logged.
      _alsoClips.clear();
      try {
        await ClipStore.instance.reset();
      } catch (e) {
        _log('[reset] exercise clips reset failed: $e');
      }

      // The alarm cache too: wipeAll emptied the table, and a re-pair in this
      // process would otherwise arm the deleted schedule on the new band.
      _cancelAlarmRetry();
      _schedule = fillDefaultAlarmSchedule(const []);
      _alarms = const [];
      await _cancelAlarmOnBand();

      // 3 · the whole preference namespace, not a remembered subset — same
      // reason as wipeAll. A fresh install is the state being restored, and a
      // fresh install has no preferences. The install id is replaced below: the
      // old anonymous id must not follow the user through a "delete everything".
      // The unsent diagnostics are in memory too, and the next record would
      // write the whole list back under the new id.
      TelemetryService.instance.clearOutbox();
      try {
        final prefs = await SharedPreferences.getInstance();
        final cleared = await prefs.clear();
        if (!cleared) {
          throw const FileSystemException('Preferences were not cleared');
        }
        IntervalsIcu.instance.resetForWipe();
        AppLock.instance.resetAfterWipe();
        // theme, locale, units and clock format reload from the cleared prefs
        settingsRestoredSignal.value++;
        // The relay's app list lives in memory too, and the next post from a
        // new app would write the deleted list back.
        try {
          await notificationRelay.reloadFromPrefs();
        } catch (e) {
          _log('[reset] notification relay reload failed: $e');
        }
        // So do the double-tap action and the low-battery levels, and the next
        // band would run them.
        try {
          await gestureSettings.bootstrap();
        } catch (e) {
          _log('[reset] double-tap reload failed: $e');
        }
        _deviceAlerts.refreshThreshold();
        // The water buzz re-arms itself from the slots it holds in memory.
        try {
          await armWaterReminder();
        } catch (e) {
          _log('[reset] water reminder reload failed: $e');
        }
        if (Platform.isAndroid && folderToRelease != null) {
          try {
            await AndroidBackupStorage.release(folderToRelease);
          } catch (e) {
            backupCleanupError ??= e.toString();
            _log('[reset] backup folder access release failed: $e');
          }
        }
      } catch (e) {
        _log('[reset] prefs clear failed: $e');
        // The saved folder and its grant both survive; say so.
        if (Platform.isAndroid && folderToRelease != null) {
          backupCleanupError ??= e.toString();
        }
      }
      // Always a new id, never re-read: a failed clear leaves the old one.
      try {
        await _mintInstallId();
      } catch (e) {
        _log('[reset] install id not saved: $e');
      }
      appStatus = null;
      _appStatusGen++;
      _savedAlarm = null;
      device.alarmEpoch = null; // or unpair below cancels a second time
      _armGen++;
      _alarmClears++;
      _smartWakeProfile = null;
      _smartWakeProfileDay = null;
      _smartWakeFiredForEpoch = null;
      _alarmFiredAt = null;
      _autoWakeConfig = AutoWakeConfig.defaults;
      _autoWakePlan = null;
      _autoWakeSpentNight = null;
      _autoWakeSleepNeed = const AutoWakeSleepNeed(
          minutes: kAutoWakeDefaultSleepNeedMin, isEstimate: true);
      _autoWakeLastStoreReconcile = null;

      // 4 · the in-memory mirrors of what we just deleted. These are plain
      // fields, restored only by the profile load at launch, so leaving them
      // alone kept both features RUNNING against the wiped database for the rest
      // of the session — a re-pair without a relaunch would find phone steps
      // still on and health export still syncing, which is not "a fresh install".
      healthSyncEnabled = false;
      healthState = HealthLinkState.unknown;
      phoneStepsToday = 0;
      _phoneStepsDay = null;
      // The data edge, for the same reason. It only ever moves FORWARD, so a
      // wipe that left it set meant a re-pair without a relaunch showed the
      // deleted install's "Synced through …" — and no amount of syncing the new
      // band could pull the label back to the truth.
      _lastRecTs = null;
      _bandUntimedArchive = false;
      lastSynced = null;
      // The active wearable's cached source flag: left on, `hasSource` kept
      // a wiped install out of the welcome screen until the next refresh.
      _wearableSource = false;
      _wearableAdapter = null;
      _wearableId = null;
      _wearableSourceSeq++; // an in-flight refresh must not restore it
      // The sensor rows went with the wipe, which fires no row event. Left
      // here, a deleted ring refused the next wearable's pairing.
      _sensors = const [];
      _flagOffSensorIds = const {};
      _hrPriority = const [];

      // signOut() unpairs, so by the time it returns nothing is delivering.
      await signOut();
      primaryEnded = true;
      return backupCleanupError;
    } finally {
      // THE PRIMARY LINK ENDS BEFORE THE GATE LOWERS, on every exit. Its
      // commits go through the shared [_bandHost], and the one built below
      // accepts them: a drain that was running when the reset started and
      // was still connected after it would bank the band's records into the
      // emptied store. signOut ends it on the normal path; any earlier exit
      // ends it here. The link's last foreign-transfer banks run at teardown,
      // so they are awaited too, while the gate still refuses them. A reset
      // that aborts before changing anything does so above the gate and never
      // reaches here, so the drain carries on into an intact store.
      try {
        if (!primaryEnded) await engine.disconnect();
        await engine.settleShutdownBanks();
      } catch (e) {
        _log('[reset] primary link did not close cleanly: $e');
      }
      // The old host read the generation before this reset, so it would
      // refuse every commit from now on. Built here, after the link that was
      // open during the reset has gone, the new one reads the generation this
      // reset moved to: it still refuses while the gate is up (here, or a
      // second reset on top of this one), and accepts once it lowers.
      _bandHost = _newPrimaryBandHost();
      DerivationEngine.releaseForReset();
      // Never leave ingest refused if the reset threw part-way: a half-reset
      // install that silently drops every record is worse than the race.
      ResetGate.leave();
    }
  }

  BandHost _newPrimaryBandHost() => BandHost(
        adapter: WhoopFramedAdapter(engine, kWhoopGen4),
        deviceId: LocalDb.kPrimaryDeviceId,
        onLog: (msg) => _log('[COMMIT] $msg'),
      );

  /// Ends every secondary sensor session for [resetAllData]. Best-effort and
  /// bounded: a link that will not tear down must not hold the reset open,
  /// and ResetGate already refuses whatever it might still try to write.
  Future<void> _stopSecondaryLinksForReset() async {
    Future<void> bounded(String what, Future<void> Function() stop) async {
      try {
        await stop().timeout(const Duration(seconds: 10));
      } catch (e) {
        _log('[reset] $what did not stop cleanly: $e');
      }
    }

    await bounded('workout sensors', _workoutController.discardForReset);
    await bounded('oura', OuraLink.instance.stop);
    await bounded('ultrahuman', UltrahumanLink.instance.stop);
    await bounded('colmi', ColmiLink.instance.stop);
    await bounded('garmin', GarminLink.instance.stop);
    await bounded('miband234', MiBand234Link.instance.stop);
    await bounded('helio_strap', HelioStrapLink.instance.stop);
    await bounded('pebble', PebbleLink.instance.stop);
    await bounded('polar_loop', PolarLoopLink.instance.stop);
    await bounded('coros', CorosLink.instance.stop);
    for (final link in SessionLink.all) {
      await bounded(link.entry.id, link.stop);
    }
  }

  Future<List<String>> _secondaryDeviceIdsForReset() async {
    try {
      return [
        for (final row in await LocalDb.deviceRows())
          if (row['id'] is String && row['id'] != LocalDb.kPrimaryDeviceId)
            row['id']! as String,
      ];
    } catch (e) {
      _log('[reset] could not list paired sensors: $e');
      rethrow;
    }
  }

  /// The single onboarding/route the UI gate is in. `_Gate` selects on THIS so it
  /// rebuilds only on a real route transition — NOT on every ~1 Hz notifyListeners
  /// (live HR, log lines), which used to repaint the whole home stack each second
  /// and starve the background BLE connection.
  AppRoute get route {
    if (initError != null) return AppRoute.failed;
    if (!initialized) return AppRoute.loading;
    // First run, fresh install: offer "existing v2 user vs new user" before we
    // ask anyone to pair. A returning (already-paired) user skips it even if the
    // choice flag predates this build.
    if (_onboardChoice == null && !hasSource) return AppRoute.welcome;
    if (!hasSource) return AppRoute.pairing;
    if (!profileComplete) return AppRoute.profile;
    return AppRoute.shell;
  }

  /// True once the profile has the fields the analytics personalization needs.
  bool get profileComplete => _profile.isComplete;

  // ── app status: the OTA update pointer ──────────────────────────────────────
  // Fetched directly by UpdateService from a public, unauthenticated pointer
  // URL — independent of any backend / JWT (the authed client was deleted).
  //
  // The operator-pushed alert banner that used to live here is GONE: it was
  // fetched, dismissible and persisted, but no screen ever drew one, so the
  // dismissed-id set could only ever be empty. Deleted rather than wired —
  // nothing in the product asks for an operator broadcast channel.
  AppStatus? appStatus;
  // Bumped whenever appStatus is dropped, so a fetch in flight cannot put it back.
  int _appStatusGen = 0;
  int _currentBuild = 0; // our build number (from package_info); 0 if unknown

  UpdateInfo? get _update => appStatus?.update;

  /// A newer build is published (we're behind latest_build).
  ///
  /// Gated on [UpdateService.supported] (Android + [kSideloadOtaEnabled]):
  /// store builds (Play Store / App Store) and any non-Android build must
  /// never surface a self-update prompt at all, not just fall back to a
  /// browser link — see update_service.dart.
  bool get updateAvailable =>
      UpdateService.supported &&
      _update != null &&
      _currentBuild > 0 &&
      _update!.latestBuild > _currentBuild;

  /// We're below the mandatory floor — the prompt can't be dismissed.
  bool get updateMandatory =>
      UpdateService.supported &&
      _update != null &&
      _currentBuild > 0 &&
      _currentBuild < _update!.minBuild;

  Future<void> _loadAppStatus() async {
    try {
      final info = await PackageInfo.fromPlatform();
      _currentBuild = int.tryParse(info.buildNumber) ?? 0;
    } catch (_) {
      /* keep 0 → update prompts simply won't fire */
    }
    await refreshAppStatus();
  }

  /// Whether Cycle is shown at all.
  ///
  /// Until it is set, ON for a female profile and off otherwise. It used to be
  /// off for everyone and opt-in only in Settings, which is where nobody found
  /// it. Onboarding now asks, and an explicit choice either way always wins.
  ///
  /// Turning it off hides the tab and stops its query running. It deletes
  /// NOTHING — cycle entries already logged stay on disk and come back intact
  /// if it is switched on again.
  static const String _kCycleTracking = 'cycle_tracking_enabled';
  /// `track_cycle` is the Cycle page's own old switch: off there stays off.
  bool get cycleTrackingEnabled =>
      (cycleTrackingChoice ??
          '${user?['sex'] ?? ''}'.toLowerCase() == 'f') &&
      user?['track_cycle'] != false;

  /// The explicit choice, or null when none was ever made.
  bool? get cycleTrackingChoice => Prefs.getBoolOrNull(_kCycleTracking);

  Future<void> setCycleTrackingEnabled(bool on) async {
    Prefs.setBool(_kCycleTracking, on);
    if (on && user?['track_cycle'] == false) {
      await updateProfile({'track_cycle': true});
    }
    notifyListeners();
    bumpInsights(); // screens kept alive drop, or pick up, what it gates
  }

  /// Whether this install checks for updates. Only meaningful on a sideload
  /// build ([kSideloadOtaEnabled]) — that is the only build whose binary can
  /// contact the endpoint at all. Defaults ON there, because a sideloaded app
  /// has no store to tell it a fix exists, but it is refusable and the
  /// Settings row says what the check discloses.
  static const String _kUpdateChecks = 'update_checks_enabled';
  bool get updateChecksEnabled => Prefs.getBool(_kUpdateChecks, true);

  /// Whether the update-check row should appear at all: a build with the
  /// feature compiled out has nothing to switch.
  bool get updateChecksAvailable => kSideloadOtaEnabled;

  Future<void> setUpdateChecksEnabled(bool on) async {
    Prefs.setBool(_kUpdateChecks, on);
    if (!on) {
      appStatus = null; // drop whatever the last check answered
      _appStatusGen++;
    }
    notifyListeners();
    if (on) await refreshAppStatus();
  }

  /// Out-of-workout HR target alert (see [HrThresholdAlert]). Prefs only. It
  /// reads samples the app already has; it never retains a stream of its own.
  final HrThresholdAlert _hrAlert = HrThresholdAlert();

  bool get hrAlertEnabled => hrAlertTarget != null;

  /// Target bpm, or null when off.
  int? get hrAlertTarget {
    final v = Prefs.getInt(Prefs.hrAlertTarget, 0);
    return v >= 60 && v <= 220 ? v : null;
  }

  /// Save the target (clamped to 60..220), which also switches the alert on;
  /// null turns it off. One key, so the switch and the number cannot diverge.
  /// The policy forgets its hold, cooldown and arming: they belonged to the
  /// old setting.
  Future<void> setHrAlert(int? bpm) async {
    final next = bpm == null ? 0 : bpm.clamp(60, 220);
    if (next != Prefs.getInt(Prefs.hrAlertTarget, 0)) {
      Prefs.setInt(Prefs.hrAlertTarget, next);
      _hrAlertGen++; // queued requests belong to the old setting
      _hrAlertRestored = true; // the old target's timestamp must not come back
      Prefs.setInt(Prefs.hrAlertLastFired, 0);
      _hrAlert.reset();
    }
    notifyListeners();
  }

  bool _hrAlertRestored = false;
  String? _hrAlertDevice;
  bool _hrAlertInFlight = false;

  /// Bumped when the saved target changes; a queued alert from an older value
  /// is withdrawn even if the target later returns to the same number.
  int _hrAlertGen = 0;

  /// Fed from [_appendLiveHr] (the one way a reading enters), so it sees
  /// exactly what the live card sees and asks for nothing more. A null [hr]
  /// is a missing or invalid reading: it breaks the hold.
  void _hrAlertTick(String deviceId, {bool missing = false, DateTime? at}) {
    final target = hrAlertTarget;
    if (target == null) return; // off by default: skip the device lookup
    final now = at ?? DateTime.now();
    if (missing) {
      // Only the monitored signal losing a reading breaks the hold; another
      // device's gap or disconnect says nothing about it.
      final monitored = liveHrDeviceId;
      if (monitored != null && monitored != deviceId) return;
      _hrAlert.onSample(now, null);
      return;
    }
    // A tick from a device that is not the monitored one would re-stamp the
    // winner's newest reading as fresh and splice two devices into one hold.
    if (deviceId != liveHrDeviceId) return;
    if (!_hrAlertRestored) {
      _hrAlertRestored = true;
      final ms = Prefs.getInt(Prefs.hrAlertLastFired, 0);
      if (ms > 0) _hrAlert.restore(DateTime.fromMillisecondsSinceEpoch(ms));
    }
    _hrAlert.target = target;
    final monitoredId = liveHrDeviceId;
    if (_hrAlertDevice != monitoredId) {
      _hrAlertDevice = monitoredId;
      _hrAlert.breakHold();
    }
    if (!_hrAlert.onSample(now, liveHr,
        workoutLive: activeWorkout != null, canAsk: !_hrAlertInFlight)) {
      return;
    }
    unawaited(_fireHrAlert(now, target, _hrAlertGen));
  }

  @visibleForTesting
  void debugHrAlertTick(String deviceId, DateTime at) =>
      _hrAlertTick(deviceId, at: at);

  Future<void> _fireHrAlert(DateTime now, int bpm, int gen) async {
    _hrAlertInFlight = true;
    try {
      final day = todayLabel(now);
      final fired = await NotificationCenter.instance.emit(
        NotificationEvent(
          // Date first: that is where FiredKeyStore and pruneNotifFired look.
          dedupeKey: '$day:hr_alert:${now.hour * 60 + now.minute}',
          category: NotifCategory.health,
          priority: NotifPriority.normal,
          title: 'Heart rate alert',
          body: hrAlertBody(bpm),
          date: day,
          route: '/heart',
        ),
        // Fed by the BLE pipeline, so headless: permission is asked in
        // context when the target is set (settings), never from here.
        allowPermissionPrompt: false,
        // Waiting on the notification lock can outlast the switch or the
        // start of a workout.
        stillWanted: () =>
            gen == _hrAlertGen &&
            hrAlertTarget == bpm &&
            activeWorkout == null,
      );
      if (fired && gen == _hrAlertGen) {
        // The cooldown starts when the alert was shown, not when it was asked.
        final shownAt = DateTime.now();
        _hrAlert.confirmFired(shownAt);
        Prefs.setInt(Prefs.hrAlertLastFired, shownAt.millisecondsSinceEpoch);
      }
    } catch (_) {/* best-effort; the policy retries */} finally {
      _hrAlertInFlight = false;
    }
  }

  /// localizedNotificationText parses this exact wording back to translate it.
  static String hrAlertBody(int bpm) =>
      'Your heart rate is at or above your $bpm bpm target.';

  /// The live-workout HR-zone-crossing haptic (see [ZoneCrossingAlert]). Off
  /// by default, and read fresh at [startWorkout] rather than watched mid-
  /// session — flipping the switch while a session is already running takes
  /// effect on the next one, same as every other session-start anchor.
  bool get zoneAlertEnabled => Prefs.getBool(Prefs.zoneAlertEnabled, false);

  /// Re-buzz the band if the heart rate settles back to a sleeping level after
  /// the alarm fired. Read when the alarm fires.
  bool get backToSleepEnabled => Prefs.getBool(Prefs.backToSleepEnabled, false);

  Future<void> setBackToSleepEnabled(bool on) async {
    Prefs.setBool(Prefs.backToSleepEnabled, on);
    if (!on) _stopBackToSleep();
    notifyListeners();
  }

  Timer? _backToSleepTimer;

  /// Watches the heart rate after the alarm fired. In memory only: a process
  /// killed inside the half hour just skips the check.
  void _startBackToSleep(DateTime firedAt) {
    _stopBackToSleep();
    if (!backToSleepEnabled) return;
    final watch = BackToSleepWatch(firedAt: firedAt);
    // The half hour after an alarm is the one stretch where the HR stream must
    // stay on with the app closed, so hold it for exactly that long.
    _liveStreamController.retainHrHold();
    _backToSleepHeld = true;
    _backToSleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final now = DateTime.now();
      // A restored backup can switch the preference off mid-watch.
      if (!backToSleepEnabled) {
        _stopBackToSleep();
        return;
      }
      if (watch.onTick(now, liveHr)) unawaited(buzzBand());
      if (watch.done(now)) _stopBackToSleep();
    });
  }

  bool _backToSleepHeld = false;

  void _stopBackToSleep({bool release = true}) {
    _backToSleepTimer?.cancel();
    _backToSleepTimer = null;
    if (_backToSleepHeld) {
      _backToSleepHeld = false;
      if (release) _liveStreamController.releaseHrHold();
    }
  }

  Future<void> setZoneAlertEnabled(bool on) async {
    Prefs.setBool(Prefs.zoneAlertEnabled, on);
    notifyListeners();
  }

  bool get autoPause => Prefs.getBool(Prefs.autoPause, false);

  Future<void> setAutoPause(bool on) async {
    Prefs.setBool(Prefs.autoPause, on);
    notifyListeners();
  }

  /// The zone (1..5) the crossing alert watches. Clamped on read so a stray
  /// value can never hand [ZoneCrossingAlert] a target outside the table.
  int get zoneAlertTargetZone =>
      Prefs.getInt(Prefs.zoneAlertTargetZone, 3).clamp(1, 5).toInt();

  Future<void> setZoneAlertTargetZone(int zone) async {
    Prefs.setInt(Prefs.zoneAlertTargetZone, zone.clamp(1, 5).toInt());
    notifyListeners();
  }

  bool _hrBroadcastBusy = false;
  bool get hrBroadcastBusy => _hrBroadcastBusy;

  String? get _hrBroadcastPrefKey {
    final id = (paired?.remoteId.isNotEmpty == true)
        ? paired!.remoteId
        : device.address;
    if (id == null || id.isEmpty) return null;
    return Prefs.hrBroadcastFor(id);
  }

  bool get hrBroadcastEnabled {
    final live = device.hrBroadcast;
    if (live != null) return live;
    final key = _hrBroadcastPrefKey;
    return key == null ? false : Prefs.getBool(key, false);
  }

  /// Toggle WHOOP Heart Rate Broadcast (0x180D) on the connected strap.
  /// [HrBroadcastResult.applied]: strap confirmed and the preference saved.
  /// [HrBroadcastResult.notSaved]: strap confirmed but the save failed, so
  /// the strap already changed. [HrBroadcastResult.rejected]: no confirmation.
  Future<HrBroadcastResult> setHrBroadcast(bool enabled) async {
    if (!isConnected || _hrBroadcastBusy) return HrBroadcastResult.rejected;
    _hrBroadcastBusy = true;
    notifyListeners();
    try {
      final ok = await engine.setHrBroadcast(enabled);
      if (!ok) return HrBroadcastResult.rejected;
      device.hrBroadcast = enabled;
      final key = _hrBroadcastPrefKey;
      if (key != null && !await Prefs.setBoolAcked(key, enabled)) {
        _log('[hr_broadcast] failed to persist preference for $key');
        return HrBroadcastResult.notSaved;
      }
      return HrBroadcastResult.applied;
    } finally {
      _hrBroadcastBusy = false;
      notifyListeners();
    }
  }

  /// Re-poll the update pointer (best-effort; called on launch and on app resume).
  Future<void> refreshAppStatus() async {
    if (!updateChecksEnabled) return;
    final gen = _appStatusGen;
    final status = await UpdateService.fetchStatus();
    if (status == null || gen != _appStatusGen || !updateChecksEnabled) return;
    appStatus = status;
    notifyListeners();
  }


  /// A tapped notification asks the shell to switch to this tab index. The shell
  /// listens; it resets to -1 after consuming. Kept off the ChangeNotifier path so
  /// a deep-link doesn't repaint the whole tree.
  final ValueNotifier<int> navRequest = ValueNotifier<int>(-1);

  /// A tapped notification may also ask for a SUB-SCREEN on top of the tab
  /// (AI briefing breakdown, journal compose). The shell listens, pushes the
  /// screen and resets to null. Same off-ChangeNotifier design as [navRequest].
  final ValueNotifier<String?> screenRequest = ValueNotifier<String?>(null);

  /// Bumped whenever stored insights change so listeners can re-query without a
  /// full ChangeNotifier repaint.
  ValueNotifier<int> get insightsRevision => _deriveCoordinator.insightsRevision;
  StreamSubscription<String>? _tapSub;

  void _handleTapRoute(String route) {
    final t = resolveTapRoute(route); // pure — lib/notify/tap_router.dart
    if (t.screen != null) screenRequest.value = t.screen;
    navRequest.value = t.tab;
  }

  AppState() {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final isHeadless = views.isEmpty || 
                       lifecycle == AppLifecycleState.detached || 
                       lifecycle == null || 
                       lifecycle == AppLifecycleState.paused || 
                       lifecycle == AppLifecycleState.hidden;
    _background = isHeadless;

    _gestureController = GestureController(
      settings: gestureSettings,
      log: _log,
      onMarkMoment: _markMomentFromGesture,
      onWorkoutToggle: _toggleWorkoutFromGesture,
      onLogWater: _logWaterFromGesture,
    );
    engine = BleEngine(
      onRecord: _onRecord,
      onState: (s) => _onEngineState(LocalDb.kPrimaryDeviceId, s),
      log: _log,
      // M2: forward the session's real device id once DeviceSession exists;
      // BleEngine's EventSink typedef has no device field, so the id names
      // itself at this construction closure rather than widening the
      // engine's callback shape for a value it does not have.
      onEvent: (id, ts, hex, profile) =>
          _onLiveEvent(id, ts, hex, profile, LocalDb.kPrimaryDeviceId),
      onEcgEvent: (e) => _ecgTransport?.onEngineEvent(e),
      onReadyEcgRecovery: _recoverEcgGuardOnReady,
      // Gated for the same reason as [_onRecord] — this one is wired straight
      // to LocalDb, so it bypasses every check AppState makes.
      onRecordsBatch: (raws, samples) async {
        if (_resetting || _replacingBand) return; // candidate is not the primary yet
        await LocalDb.insertRecordsBatch(raws, samples);
      },
      // RESUMABLE SYNC: atomic commit of decoded rows + continuation cursor
      // before the HISTORY_END ACK, and a reader to seed the offload frontier
      // from the durable high-water on (re)connect. Routed through BandHost
      // (M1a) rather than calling LocalDb.commitSyncBatch directly — same
      // durable commit, same arguments, one extra await frame, and the SAME
      // failure contract: `commitNativeBatch` rethrows so
      // `DrainController.commit` still reads durability from a throw.
      onCommitBatch: (raws, samples, trimTokenHex,
          {archives, ecgRawPackets, deviceFamily}) async {
        try {
          // THROWS, never silently succeeds. This is the ACK gate: only
          // `onCommit` can bank raws + archives + trim cursor in one
          // transaction, and DrainController reads durability FROM A THROW
          // (see its safe-trim invariant). Returning quietly here would tell
          // the drain the chunk was banked, it would ACK, and the band would
          // trim flash that this reset refused to store — turning a race into
          // real data loss on a band the user may not be deleting after all if
          // the reset then fails. A throw blocks the ACK and the records stay
          // on the strap.
          if (ResetGate.active || _replacingBand) {
            throw StateError('data reset or band replacement in progress — refusing to commit');
          }
          await _bandHost.commitNativeBatch(raws, samples, trimTokenHex,
              archives: archives,
              ecgRawPackets: ecgRawPackets,
              deviceFamily: deviceFamily);
        } catch (_) {
          IosShortcutSync.foregroundCommitFailed();
          rethrow;
        }
        IosShortcutSync.foregroundCommitted(samples.length);
      },
      // Pre-setup fallback only: the drain path archives inside commitSyncBatch.
      onArchiveRecord: (raw) async {
        if (_resetting || _replacingBand) return; // candidate is not the primary yet
        await LocalDb.archiveRawRecord(raw);
        if (raw.reason == kGateDroppedReason && !_bandUntimedArchive) {
          _bandUntimedArchive = true;
          notifyListeners();
        }
      },
      cursorReader: (base) =>
          LocalDb.getCursorInt(LocalDb.cursorKeyFor(base, LocalDb.kPrimaryDeviceId)),
      // Debounced compute trigger: with continuous listening there's no discrete
      // "sync done", so the engine coalesces stored-record bursts and fires this
      // once a burst goes quiet. Light pass = freshness-first (TODAY when data has
      // reached today, else the latest pending day). The foreground heavy finalize
      // still runs in openSession after the backlog fully drains.
      onDataStored: _onDataStored,
      onOffloadState: (active) => _deriveScheduler.setOffloadActive(active),
      // Smart Wake Window: piggyback on the engine's own 30 s keep-alive
      // tick rather than a second timer. See _checkSmartWake's doc for the
      // safety argument (short version: this can only ever ADD an early
      // buzz — the band's already-armed SET_ALARM fallback is never touched
      // here, in any branch).
      onKeepAlive: () async {
        await Future.wait([_checkSmartWake(), _checkBedtimeGuard()]);
      },
      // LIVE high-rate frames (0x28/0x2B/0x33) are ephemeral — routed here for the
      // live UI / breathing session, never persisted.
      onLiveFrame: _onLiveFrame,
      // Live HR/IMU ownership (#287): the engine reads the owner set inside
      // its reconcile loop; this side only mutates owners and nudges.
      liveOwners: _liveOwners,
      deriveDataStaleness: () {
        final ts = _lastRecTs;
        if (ts == null || ts <= 0) return const Duration(days: 3650);
        final at = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
        return DateTime.now().difference(at);
      },
      // Foreground-aware debounce tier (see DeriveDebouncer's doc): without
      // this, a catch-up sync's data staleness dropping below the fresh/stale
      // threshold — i.e. records finally reaching "now", exactly what the
      // user is watching for — flips the debounce into its SLOWEST tier
      // (60s quiet / 5min floor) at precisely the worst moment. `_background`
      // already exists for the derive-scheduler's own foreground/background
      // gate (see pauseForBackground/openSession); reusing it here costs
      // nothing new and keeps both signals consistent with each other.
      isForegroundActive: () => !_background,
    );
    _bandHost = _newPrimaryBandHost();
    // Seed the engine's link-power state (issue #200). `setBackground` is
    // otherwise only called on TRANSITIONS, and a headless start begins
    // backgrounded — without this the very case that most needs the cheap
    // connection interval would run at the fast one until the user next
    // foregrounded the app.
    engine.setBackground(_background);
    // Same reasoning for the derive pacing budget: it defaults to foreground and
    // otherwise only flips on a transition, so a headless start paced its very
    // first sweep as if the app were on screen.
    _deriveScheduler.setBackground(_background);
    // First-time use on a Polar Loop writes the wearer's physical data, which
    // lives here.
    PolarLoopLink.profile = () => user;
    repo = LocalRepositoryImpl(
      getProfileMap: () => user,
      saveProfileFields: updateProfile,
      onActivitiesChanged: refreshActivityReviews,
    );
    // Settings › Vitals only: the home-screen widgets read the setting only
    // when pushed, and reminders already armed carry their text (an evening
    // note naming recovery). Here, not in Settings, so every path that flips
    // the setting re-pushes them.
    VitalsOnlyMode.instance.addListener(_onVitalsOnlyChanged);
    // iOS BGProcessing/BGAppRefresh wakes while the FOREGROUND app owns the band
    // skip the headless BLE path (it would fight FBP for the peripheral) — route
    // them to a catch-up pull over the existing live connection instead.
    IosBgTask.foregroundPull = foregroundCatchUp;
    IosShortcutSync.attachForeground(syncForShortcut, () => engine);
    taskerBridge; // force init: register the method channel handler
    // A paired sensor's live beats, into the same trace as the band's. Touches
    // no radio — `HrsLink.reading` is a plain notifier whose identity survives
    // arm/disarm, which is why one listener for the life of this object works.
    HrsLink.instance.reading.addListener(_onHrsReading);
    // Same wiring, second notify-class sensor: PMD readings otherwise never
    // reach liveHr/the live trace at all (arm/disarm alone don't feed it).
    PolarPmdLink.instance.reading.addListener(_onPmdReading);
    _workoutController.reconcilePending = true;
    // Cleared by the reconcile itself, not by start-up ending: `_init` catches
    // its own failures, and one that stopped before the reconcile has
    // reconciled nothing. [retryInit] reaches it again.
    _initDone = _init();
    // Notification taps → request a tab switch (the shell listens to navRequest).
    _tapSub = NotificationService.instance.taps.listen(_handleTapRoute);
    unawaited(NotificationService.instance.consumeLaunchRoute());
    unawaited(checkPendingSiriRoute());
    if (!isHeadless) unawaited(syncExerciseClips());
  }

  /// Build the object graph WITHOUT running [_init] and without touching a
  /// single platform plugin (no DB read, no prefs load, no BLE session, no
  /// notification/widget channels), so the state machines above can be
  /// unit-tested. Tests only.
  ///
  /// [engine] lets a test substitute a BleEngine subclass (e.g. one whose
  /// stream arming throws). When supplied it is used AS GIVEN — its callbacks
  /// are the test's responsibility, not wired back into this AppState.
  @visibleForTesting
  AppState.forTesting({BleEngine? engine, EcgController? ecg}) {
    _background = false;
    _ecg = ecg;
    _gestureController = GestureController(
      settings: gestureSettings,
      log: _log,
      onMarkMoment: _markMomentFromGesture,
      onWorkoutToggle: _toggleWorkoutFromGesture,
      onLogWater: _logWaterFromGesture,
    );
    this.engine = engine ??
        BleEngine(
          onRecord: _onRecord,
          onState: (s) => _onEngineState(LocalDb.kPrimaryDeviceId, s),
          log: _log,
          // M2: same marker as the constructor above.
          onEvent: (id, ts, hex, profile) =>
              _onLiveEvent(id, ts, hex, profile, LocalDb.kPrimaryDeviceId),
          liveOwners: _liveOwners,
        );
    // Same wiring as the real constructor, and for the same reason it is safe
    // here: a ValueNotifier, no plugin.
    HrsLink.instance.reading.addListener(_onHrsReading);
    PolarPmdLink.instance.reading.addListener(_onPmdReading);
  }

  /// A Siri/Shortcuts App Intent (e.g. "start breathing") may have set a
  /// pending route in the App Group before launching/foregrounding the app —
  /// see WidgetService.consumePendingRoute + StartBreathingIntent in
  /// OpenStrapIntents.swift. Checked on cold launch (constructor, above) AND
  /// on every foreground resume (app.dart's didChangeAppLifecycleState),
  /// since `openAppWhenRun = true` may just foreground an already-running
  /// process rather than trigger a fresh launch.
  ///
  /// Waits for [_initDone] FIRST — a launch's very first `resumed` lifecycle
  /// callback can fire before [_init] has loaded `_schedule` from disk just
  /// as easily as the constructor's own unawaited call can, and
  /// [_maybeEnableTomorrowAlarmFromSiri] must never run
  /// [setScheduleDay] against the still-default placeholder schedule. Both
  /// call sites route through here, so the guard lives once, here, rather
  /// than duplicated at each of them.
  Future<void> checkPendingSiriRoute() async {
    if (_initDone != null) await _initDone;
    await _maybeEnableTomorrowAlarmFromSiri();
    final route = await WidgetService.consumePendingRoute();
    if (route != null) _handleTapRoute(route);
  }

  final Set<String> _alsoClips = {};

  /// Keeps the 3D figures of the exercises logged in the last 30 days on the
  /// phone and drops the rest. Silent: without a figure the drawing shows.
  /// [also] is kept while the app runs (the running workout, the gallery's
  /// samples).
  Future<void> syncExerciseClips({Iterable<String> also = const []}) async {
    if (_resetting) return;
    _alsoClips.addAll(also);
    try {
      if (_initDone != null) await _initDone;
      final since = DateTime.now().subtract(const Duration(days: 30));
      final logged = await LocalDb.exercisesLoggedSince(since.millisecondsSinceEpoch ~/ 1000);
      final body = '${user?['sex'] ?? ''}'.toLowerCase() == 'f' ? 'female' : 'male';
      await ClipStore.instance.sync({
        for (final key in [...logged, ..._alsoClips])
          if (exerciseClips[key] case (final name, _)?) '$name-$body',
      });
    } catch (e) {
      _log('[clips] sync failed: $e');
    }
  }

  /// Siri latches the request time even when the app resumes after midnight.
  /// Only consume the request permanently after the local write succeeds.
  Future<void> _maybeEnableTomorrowAlarmFromSiri() async {
    final request = await WidgetService.consumeEnableTomorrowAlarmRequest();
    if (request == null) return;
    final at = request.requestedAt;
    final requestedAt =
        at != null ? DateTime.fromMillisecondsSinceEpoch(at * 1000) : null;
    try {
      await enableSiriAlarm(requestedAt, request.weekday);
    } catch (e) {
      _log('[alarm] siri enable-tomorrow failed, will retry next resume: $e');
      await WidgetService.relatchEnableTomorrowAlarm(request);
    }
  }

  /// Resolve inside the mutation queue so a preceding delete or edit wins.
  /// A multi-day rule is split atomically, leaving the other days paused.
  @visibleForTesting
  Future<void> enableSiriAlarm(DateTime? requestedAt, int? weekday) {
    final prior = _alarms;
    return _onceSerial((gen) async {
      if (_resetOrDisposed(gen)) return;
      await _loadAlarmSchedule(rethrowOnError: true, resetGeneration: gen);
      if (_resetOrDisposed(gen)) return;
      final now = DateTime.now();
      final plan = siriAlarmPlanForRequest(
        _alarms,
        requestedAt: requestedAt,
        now: now,
        fallbackWeekdayZeroBased: weekday,
      );
      final selected = plan.toEnable;
      if (selected == null) {
        if (isConnected) await _armNextAlarmOccurrence();
        return;
      }
      if (selected.id.isEmpty) {
        // A queued deletion must not turn into a fresh 07:00 fallback.
        final before = siriAlarmPlanForRequest(
          prior,
          requestedAt: requestedAt,
          now: now,
          fallbackWeekdayZeroBased: weekday,
        );
        if (before.toEnable?.id != '') return;
      } else if (selected.isRecurring) {
        final original = _alarms.firstWhere((a) => a.id == selected.id);
        final rest = original.weekdaysMask & ~selected.weekdaysMask;
        if (rest != 0) {
          await _saveAlarmLocked(selected.copyWith(id: ''), gen,
              splitRemainder: original.copyWith(weekdaysMask: rest));
          return;
        }
      }
      await _saveAlarmLocked(selected, gen);
    });
  }

  /// Set in [dispose]. Async work that resumes AFTER teardown must not touch
  /// state or call notifyListeners() — see dispose()'s own note about
  /// notifying a disposed ChangeNotifier (which throws in release). Timers are
  /// cancelled there, but an already-suspended `await` cannot be, so every
  /// continuation past an await in this class needs to re-check this.
  bool _disposed = false;
  ScalePresenceWatcher? _scaleWatcher;

  /// Android: start the scale watcher (idempotent). Also called when the app
  /// resumes, so a process that was launched headless (boot wake) and opened
  /// later gets it too.
  void startScaleWatcher() {
    if (_disposed || !Platform.isAndroid) return;
    (_scaleWatcher ??= ScalePresenceWatcher()).start();
  }

  /// Central disposal guard.
  ///
  /// Setting `_disposed` and checking it at each await point only covers the
  /// paths someone remembered to guard. Several notifications reach here from
  /// places that never see that flag — the derive scheduler's `onChanged`
  /// callback, in-flight derive-pass continuations, BLE engine callbacks —
  /// and notifying a disposed ChangeNotifier throws in release. Overriding the
  /// single funnel every one of them goes through makes the guard total instead
  /// of a list of remembered sites.
  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _stayAwakeTimer?.cancel();
    _liveHrStaleTimer?.cancel();
    _stopBackToSleep(release: false);
    unawaited(_scaleWatcher?.stop());
    _deriveCoordinator.cancelActivityReviewRetry();
    _deriveCoordinator.stopNapReviewListener();
    if (IosShortcutSync.foregroundSync == syncForShortcut) {
      IosShortcutSync.foregroundSync = null;
      IosShortcutSync.foregroundEngine = null;
    }
    _sync.cancelQuietTimer();
    _disposed = true;
    _derive.dispose();
    _ecg?.dispose();
    _ecgTransport?.dispose();
    // EVERY timer this object owns, not just three of them.
    // The breathing recompute timer and _workoutTimer used to survive dispose, and
    // each of their callbacks ends in notifyListeners() on a disposed
    // ChangeNotifier (which throws in release).
    _tapSub?.cancel();
    _deviceRowSub?.cancel();
    _deviceRowSub = null;
    _sync.dispose();
    _alarmGraceTimer?.cancel();
    _alarmGraceTimer = null;
    _cancelAlarmRetry();
    _breathingController.dispose();
    _workoutController.dispose();
    // The sensor's notifier OUTLIVES this object (HrsLink is a singleton), so
    // a listener left on it is a leak that calls into a disposed
    // ChangeNotifier on the next beat.
    VitalsOnlyMode.instance.removeListener(_onVitalsOnlyChanged);
    HrsLink.instance.reading.removeListener(_onHrsReading);
    final hrsId = _hrsTraceId;
    _hrsTraceId = null;
    if (hrsId != null) _clearLiveHrTrace(hrsId);
    PolarPmdLink.instance.reading.removeListener(_onPmdReading);
    final pmdId = _pmdTraceId;
    _pmdTraceId = null;
    if (pmdId != null) _clearLiveHrTrace(pmdId);
    BandOwnership.markForegroundIntent(false);
    _sync.releaseForegroundLease();
    _deriveCoordinator.disposeScheduler();
    _waterBuzzer.dispose();
    focusTimer.dispose();
    _medBuzzer.dispose();
    _habitBuzzer.dispose();
    // Owned notifiers/observers. notificationRelay in particular holds a
    // WidgetsBindingObserver, a 120 s Timer.periodic and a StreamSubscription —
    // its observer accumulated on the binding across every hot restart.
    notificationRelay.dispose();
    gestureSettings.dispose();
    navRequest.dispose();
    screenRequest.dispose();
    _deriveCoordinator.disposeInsightsRevision();
    super.dispose();
  }

  /// Arm every periodic/one-shot timer this object owns, so a test can prove
  /// [dispose] actually cancels all of them (an outstanding Timer fails a
  /// `testWidgets` case). Tests only — nothing in the app calls this.
  @visibleForTesting
  void debugArmOwnedTimers() {
    _sync.debugArmBackfillTimer();
    _alarmGraceTimer ??= Timer(const Duration(minutes: 5), () {});
    _alarmRetry ??= Timer(const Duration(minutes: 1), () {});
    _breathingController.debugArmTimer();
    _workoutController.debugArmTimer();
  }

  /// Stand-ins for the derive engine's per-pass work, so a test can hold or
  /// fail a pass without a substrate. Null (the default) runs the real engine.
  /// Tests only.
  @visibleForTesting
  DeriveRunHook? get debugDeriveRun => _deriveCoordinator.debugDeriveRun;
  @visibleForTesting
  set debugDeriveRun(DeriveRunHook? value) =>
      _deriveCoordinator.debugDeriveRun = value;
  @visibleForTesting
  Future<int> Function(Profile profile)? get debugRescanRecent =>
      _deriveCoordinator.debugRescanRecent;
  @visibleForTesting
  set debugRescanRecent(Future<int> Function(Profile profile)? value) =>
      _deriveCoordinator.debugRescanRecent = value;
  @visibleForTesting
  Future<bool?> Function(Profile profile)? get debugRefreshActivityReviews =>
      _deriveCoordinator.debugRefreshActivityReviews;
  @visibleForTesting
  set debugRefreshActivityReviews(Future<bool?> Function(Profile profile)? value) =>
      _deriveCoordinator.debugRefreshActivityReviews = value;

  /// Run one post-drain derive pass directly, as the scheduler's run callback
  /// does. Tests only.
  @visibleForTesting
  Future<void> debugAfterDrain({bool heavy = false}) =>
      _deriveCoordinator.afterDrain(heavy: heavy);

  /// The derive scheduler the engine callbacks and lifecycle transitions drive.
  /// Tests only.
  @visibleForTesting
  DeriveScheduler get debugDeriveScheduler => _deriveScheduler;

  /// The live-stream owner set the engine reads right now. Tests only.
  @visibleForTesting
  LiveStreamOwners get debugLiveOwners => _liveOwners();

  /// Run start-up (guarded, exactly as the constructor fires it) so a test can
  /// drive the failure path. Tests only.
  @visibleForTesting
  Future<void> debugInit() => _init();

  /// Run the orphaned-live-workout reconcile directly. Tests only — in the app
  /// it is kicked unawaited from [_init].
  @visibleForTesting
  Future<void> debugReconcileOrphanedLiveWorkout() =>
      _reconcileOrphanedLiveWorkout();

  /// Mark the reconcile as not yet started, the way the app constructor does
  /// before start-up reaches it. Tests only.
  @visibleForTesting
  void debugMarkReconcilePending() =>
      _workoutController.reconcilePending = true;

  /// Run the cross-day anchor read (nightly RHR, quiet-waking level) that
  /// `_initSteps` awaits before the reconcile above. Tests only.
  @visibleForTesting
  Future<void> debugRefreshNightlyRhr() => _refreshNightlyRhr();

  /// Feed one live accel frame through the live-pedometer path exactly as
  /// [_onLiveFrame] does, with the ingest wall-clock supplied by the caller.
  /// Tests only — lets a test replay a session's frames deterministically.
  @visibleForTesting
  void debugFeedLiveAccel(
    List<double> mags, {
    int? recTs,
    required int atMs,
  }) {
    _ingestLiveMagsAt(proto.ImuFrame(recTs ?? 0, 0, mags), atMs);
    _trackCoverage(recTs);
  }

  /// Run one live frame through [_onLiveFrame], the router the engine's
  /// `onLiveFrame` callback feeds (a `forTesting` engine is not wired to it).
  /// Tests only.
  @visibleForTesting
  void debugOnLiveFrame(int pt, String hex, int? recTs) =>
      _onLiveFrame(pt, hex, recTs);

  /// End the live-pedometer session (persist the coverage window) without a
  /// BLE disconnect. Tests only.
  @visibleForTesting
  Future<void> debugFinalizeLivePedometer() => _finalizeLivePedometer();

  /// Run one 1 Hz live-workout tick without the timer. Tests only — the tick is
  /// where a stale heart rate would be billed into zone-seconds and strain.
  @visibleForTesting
  void debugTickWorkout() => _workoutController.debugTickWorkout();

  /// Feed a strap alarm-lifecycle event (56 set / 57–58 fired / 59 cleared)
  /// without going through the BLE event path. Tests only.
  @visibleForTesting
  void debugHandleAlarmEvent(int id,
          {int? tsSec, String? hex, bool bodyVerified = true}) =>
      _handleAlarmEvent(
          id, tsSec ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
          hex: hex, bodyVerified: bodyVerified);

  /// Feed one `DeviceState` through [_onEngineState] for [deviceId], exactly
  /// as `BleEngine`'s `onState` callback does. Tests only — lets a test drive
  /// the per-device live-HR dedupe (M6 §11) without a real BLE stream.
  @visibleForTesting
  void debugFeedEngineState(String deviceId, DeviceState s) =>
      _onEngineState(deviceId, s);

  /// (Re)arm the strap-buzz timer for the water reminder from the current
  /// notification prefs. Call at launch and whenever the toggle changes (the
  /// Notifications screen passes [prefs] so we skip a reload). Timers don't
  /// persist, so launch is not optional.
  /// Give a habit a daily reminder time, or take it away with a null
  /// [minuteOfDay]. Arms the OS notifications and the strap buzz at once, and
  /// asks the OS for notifications when it has not been asked.
  Future<void> setHabitReminder(String habitKey, int? minuteOfDay) async {
    final prefs = await SharedPreferences.getInstance();
    final next = {...parseHabitReminders(prefs.getString(kHabitRemindersKey))};
    if (minuteOfDay == null) {
      next.remove(habitKey);
    } else {
      next[habitKey] = minuteOfDay;
    }
    if (!await prefs.setString(kHabitRemindersKey, encodeHabitReminders(next))) {
      throw Exception('Could not save the reminder');
    }
    if (minuteOfDay != null) {
      await NotificationService.instance.ensurePermission();
    }
    await armHabitReminders();
  }

  /// Which habit-reminder pass is the newest. A pass reads preferences and
  /// journal data across several awaits; one that was overtaken meanwhile (the
  /// user switched a reminder off, a newer pass already committed) must not
  /// commit its older snapshot over the newer answer.
  int _habitArmGen = 0;

  /// Re-arm every habit reminder from what is stored and what is ticked on the
  /// current log day. Run from the standing-reminder pass and after a reminder
  /// changes.
  Future<void> armHabitReminders() async {
    final gen = ++_habitArmGen;
    bool stale() => _disposed || gen != _habitArmGen;
    try {
      final prefs = await SharedPreferences.getInstance();
      final reminders =
          parseHabitReminders(prefs.getString(kHabitRemindersKey));
      if (stale()) return;
      if (reminders.isEmpty || _resetting) {
        await NotificationCenter.instance.armHabitReminders(const []);
        if (!stale()) _habitBuzzer.configure(slotInstants: const []);
        return;
      }
      final specs = await repo?.getJournalFields() ?? const [];
      final labels = {
        for (final f in specs)
          if (f.custom && f.max == 1) f.key: f.label,
      };
      final schedules = {
        for (final f in specs)
          if (f.custom && f.max == 1) f.key: f.weekdays,
      };
      final rollover = Prefs.logDayRollover;
      final todayLog = logDayLabel(null, rollover);
      final today = await LocalDb.journalMetricsForDay(todayLog);
      if (stale()) return;
      final doneToday = {
        for (final e in today.entries)
          if (e.value.value >= 1) e.key,
      };
      String logDayOf(DateTime at) => logDayLabel(at, rollover);
      final now = DateTime.now();
      final slots = habitReminderSlots(
        reminders: reminders,
        labels: labels,
        schedules: schedules,
        doneToday: doneToday,
        todayLog: todayLog,
        logDayOf: logDayOf,
        now: now,
        max: NotificationService.maxHabitSlots,
      );
      if (stale()) return;
      // How many fit is decided inside the notification lock; the buzzer is
      // armed from the list that was actually armed.
      final armed = await NotificationCenter.instance.armHabitReminders(
        slots,
        owed: (key, at) => habitReminderOwed(
          key: key,
          at: at,
          reminders: reminders,
          labels: labels,
          schedules: schedules,
          doneToday: doneToday,
          todayLog: todayLog,
          logDayOf: logDayOf,
          now: now,
        ),
      );
      if (stale()) return;
      _habitBuzzer.configure(slotInstants: [for (final s in armed) s.at]);
    } catch (e) {
      _log('[habit] reminders arm failed: $e');
    }
  }

  /// Turn the master "Medication reminders" switch on, and ask the OS for
  /// notifications if it has not been asked, when the user has just chosen to
  /// be reminded of a dose. A no-op when it is already on. The switch in
  /// Settings stays the way to mute every dose reminder at once.
  Future<void> enableMedicationReminders() async {
    final prefs = await NotificationPrefs.load();
    if (!prefs.medsEnabled) {
      await prefs.copyWith(medsEnabled: true).save();
    }
    // Outside the switch: Settings can turn it on without ever asking the OS,
    // and scheduling never prompts, so a dose reminder would stay silent.
    await NotificationService.instance.ensurePermission();
    await refreshAiReminders();
  }

  Future<void> armWaterReminder([NotificationPrefs? prefs]) async {
    final p = prefs ?? await NotificationPrefs.load();
    _waterBuzzer.configure(
      enabled: p.waterEnabled,
      slotMinutes: NotificationCenter.waterSlotMinutes(p),
    );
  }

  /// Push a just-saved low-battery threshold into the device-alert pipeline.
  /// DeviceAlerts restores its threshold once per process; without this a
  /// change made in Settings would not apply until the next restart.
  Future<void> refreshBatteryThreshold(NotificationPrefs prefs) async {
    _deviceAlerts.refreshThreshold();
  }

  bool _vacuumedThisLaunch = false;

  /// Give the FILESYSTEM back the pages the retention prune freed.
  ///
  /// Deleting rows only moves pages to SQLite's freelist; the file never
  /// shrinks below its all-time high-water mark, so an install that once let a
  /// substrate backlog build (or that went through v39's two shadow-copy
  /// migrations) keeps that size forever even though the space is unused. See
  /// [LocalDb.vacuumIfBloated] for why this is a one-off VACUUM and not
  /// `auto_vacuum`.
  ///
  /// A VACUUM rewrites the whole file under an exclusive lock and wants ~2× the
  /// file size free on disk, so it runs at exactly one moment: right after a
  /// FOREGROUND heavy derive, with no live session and nothing else in flight.
  /// Never on the sync/ACK path, never backgrounded, and at most once a launch
  /// — steady state has nothing left to reclaim on a second pass.
  Future<void> _maybeReclaimDiskSpace() async {
    if (_vacuumedThisLaunch || _disposed) return;
    if (_background || busy || _liveSessionActive) return;
    _vacuumedThisLaunch = true;
    try {
      // Under the derive latch, skipped if a pass holds it: a VACUUM can
      // renumber the archive's rowids under a replay reading them.
      final freed =
          await DerivationEngine.ifIdle(-1, () => LocalDb.vacuumIfBloated());
      if (freed < 0) {
        _vacuumedThisLaunch = false; // the next heavy derive tries again
        return;
      }
      if (freed > 0) {
        _log('[db] vacuum returned ${freed >> 20} MB to the filesystem');
      }
    } catch (e) {
      // Out of disk, or another connection holds a lock. Storage hygiene —
      // nothing user-facing depends on it, and the next launch tries again.
      _log('[db] vacuum skipped: $e');
    }
  }

  /// Local push when a NEW physiological day's recovery lands (sleep window
  /// closed + recovery computed). Best-effort; fires at most once per day_id —
  /// the last-notified day is persisted so a relaunch/re-derive never re-fires.
  ///
  /// This is the user-need cadence hook from the derive-completion path: you
  /// wake into a new day and your recovery is ready.
  static const String _kLastRecoveryNotifDay = 'last_recovery_notif_day';
  Future<void> _maybeNotifyRecoveryReady() async {
    try {
      final row = await LocalDb.latestDayResult();
      if (row == null) return;
      final dayId = (row['day_id'] ?? row['date'])?.toString();
      if (dayId == null || dayId.isEmpty) return;
      // The pinned headline wins, same as Home: a later re-derive can move
      // day_result's readiness off the number every other surface shows.
      final score = await LocalDb.headlinePinFor(dayId) ??
          (row['readiness'] as num?)?.round();
      if (score == null) {
        return; // recovery not computed (no nocturnal HRV) → no fire
      }
      // Settings › Vitals only: the whole message is the recovery score.
      if (await VitalsOnlyMode.stored()) return;
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_kLastRecoveryNotifDay) == dayId) {
        return; // already fired
      }
      final payload = SeriesCodec.decodePayloadJson(
        (row['payload_json'] ?? '{}').toString(),
      );
      // Home holds a partial night back; announcing it would also spend the
      // day's guard before the real recovery lands.
      if (!recoveryNightSettled(
        dayId: dayId,
        payload: payload,
        // The edge of the device the night came off: the active wearable's
        // for a wearable night (the band's is 0 there, so it settled only
        // through the 12 h give-up), the band's otherwise. Never the larger
        // of the two: a wearable synced to 08:00 would certify a band night
        // whose own data stops at its 06:00 wake.
        dataEdgeSec: isWearableFamily(payload?['device_family'] as String?)
            ? await wearableLastTs() ?? 0
            : await LocalDb.lastDecodedRecTs() ?? 0,
        nowSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      )) {
        return;
      }

      // Sleep hours from the day's bundle accounting (tst), for the body copy.
      String slept = '';
      try {
        if (payload != null) {
          final acct = ((payload['sleep'] as Map?)?['accounting'] as Map?);
          final tstSec = ((acct?['value'] as Map?)?['tst_sec'] as num?)
              ?.toDouble();
          if (tstSec != null && tstSec > 0) {
            final m = (tstSec / 60).round();
            slept = ', slept ${m ~/ 60}h ${m % 60}m';
          }
        }
      } catch (_) {
        /* body just omits the slept-for clause */
      }

      // GUARD AFTER PRESENT. Writing _kLastRecoveryNotifDay before the emit
      // burned the once-per-day guard on an event that never reached the user:
      // a band syncing at 06:40 lands the new day's recovery inside the DEFAULT
      // 22:00–07:00 quiet window, emit drops it, and the guard then blocked
      // every retry for the rest of the day. emitOncePerDay consumes the guard
      // only on a real present, so the next derive pass after 07:00 fires it.
      final fired = await NotificationCenter.instance.emitOncePerDay(
        prefsKey: _kLastRecoveryNotifDay,
        dayId: dayId,
        e: NotificationEvent(
          dedupeKey: '$dayId:recovery_ready',
          category: NotifCategory.recovery,
          priority: NotifPriority.normal,
          title: 'Your recovery is ready',
          body: 'Recovery $score$slept.',
          date: dayId,
          // kRouteRecovery, NOT the bare /today: this event sat dead for
          // months because the recovery channel was one `classOf` dropped —
          // it is the route that re-sanctions it as a prompt (and
          // recoveryEnabled that mutes it).
          route: kRouteRecovery,
        ),
        // Vitals only may go on while this waits on the data edge or the
        // notification lock: withdrawn, so the day's guard stays unspent.
        stillWanted: () => !VitalsOnlyMode.instance.on,
      );
      if (fired) {
        _log('[notify] recovery-ready fired for $dayId (score=$score)');
      }
    } catch (e) {
      _log('[notify] recovery-ready skipped: $e');
    }
  }

  /// Foreground cadence pass. Wind-down + weekly recap are now REAL OS-scheduled
  /// notifications (see _ensureRemindersScheduled) so they fire even when the app
  /// is closed — we just re-assert that schedule here (cheap, idempotent, picks up
  /// any prefs change), then run the data-driven foreground nudges.
  Future<void> runCadenceChecks() async {
    try {
      // Medication and habit reminders need no band or wearable.
      await _ensureRemindersScheduled();
      if (!hasSource) return;
      await _maybeNotifyStepGoal();
      await _maybeNotifyInactivity();
      // Auto-import of Health workouts (on by default; self-gates on
      // permission + a 1 h throttle, see AutoWorkoutImport). Foreground
      // cadence is the trigger: workouts are not live data, and this never
      // prompts.
      unawaited(AutoWorkoutImport.maybeRun().then((r) {
        // The tabs are kept alive, so new rows need the re-read signal.
        if (r == AutoImportOutcome.ran && !_disposed) bumpInsights();
      }));
      await _maybeGenerateBriefing();
      unawaited(_checkSchemaHealth()); // throttled internally to 24h
      // Staleness-escalation meta-layer: the SAME check the headless path
      // runs (shared cooldown via SharedPreferences, so foreground and
      // background never double-fire) — a foreground open is exactly when a
      // background wake-source failure streak should finally surface.
      // allowPermissionPrompt:true is correct HERE (unlike the headless
      // default) — runCadenceChecks only ever runs from an active foreground
      // scene (app.dart's didChangeAppLifecycleState), so this is a genuinely
      // contextual moment to ask, per Apple's/Android's notification docs.
      unawaited(checkSyncStaleness(allowPermissionPrompt: true));
    } catch (e) {
      _log('[notify] cadence checks skipped: $e');
    }
  }

  // ── AI briefings (BYOK — see lib/ai/) ────────────────────────────────────────

  /// The BYOK provider config (owned by main.dart's provider tree). Attached
  /// once by the app widget so briefings/reminders can check `hasKey` and call
  /// the shared plumbing. A key change re-asserts the notification schedule.
  CoachConfig? coachConfig;
  void attachCoachConfig(CoachConfig c) {
    if (identical(coachConfig, c)) return;
    coachConfig = c;
    c.addListener(() => unawaited(_ensureRemindersScheduled()));
    unawaited(_ensureRemindersScheduled());
  }

  /// Scheduled notifications carry their text in the language they were
  /// armed in, so a language change re-arms them.
  LocaleController? _locale;
  void attachLocale(LocaleController l) {
    if (identical(_locale, l)) return;
    _locale = l;
    l.addListener(() => unawaited(_ensureRemindersScheduled()));
  }

  /// Move the habits/journal/check-in day boundary. Armed reminders were
  /// planned against the old boundary, so they are re-planned here.
  /// False when the write did not land; nothing is re-planned then.
  Future<bool> setLogDayRollover(int minutes) async {
    if (!await Prefs.setIntAcked(Prefs.logDayRolloverMin, minutes)) {
      return false;
    }
    unawaited(refreshAiReminders());
    notifyListeners();
    return true;
  }

  /// Re-assert the AI notification schedule (settings screens call this after
  /// a prefs change; also runs on every foreground via runCadenceChecks).
  Future<void> refreshAiReminders() => _ensureRemindersScheduled();

  void _onVitalsOnlyChanged() {
    if (_disposed) return;
    unawaited(WidgetService.refresh(repo));
    unawaited(refreshAiReminders());
  }

  /// Screens that just wrote a briefing/journal state call this so Today's
  /// AI card (which reads BriefingStore synchronously at build) repaints.
  void briefingUpdated() => notifyListeners();

  int _lastBriefingAttemptMs = 0;
  String? _lastBriefingLang;

  /// Opportunistic generation on foreground: iOS can't run BYOK network in the
  /// background, so the scheduled notification is only a light prompt — the
  /// real summary is generated (a) when the breakdown screen opens, and (b)
  /// HERE, on the first foreground of the morning/evening window, so the Today
  /// card + breakdown open instantly. Cached per day+period; rate-limited so a
  /// failing provider never gets hammered.
  Future<void> _maybeGenerateBriefing({DateTime? now}) async {
    final cfg = coachConfig;
    final r = repo;
    if (cfg == null || !cfg.configured || r == null) return;
    final at = now ?? DateTime.now();
    // A language switch since the last attempt is not a retry: the cached
    // note is in the old language and must be redone now.
    final lang = await LocaleController.presentationLanguageCode();
    if (at.millisecondsSinceEpoch - _lastBriefingAttemptMs < 10 * 60 * 1000 &&
        lang == _lastBriefingLang) {
      return; // one attempt per 10 min — never a retry storm
    }
    try {
      final ai = await AiPrefs.load();
      final minOfDay = at.hour * 60 + at.minute;
      BriefingPeriod? want;
      // The SAME resolved time the sweep notification is armed for. Reading
      // the raw `eveningMin` here would generate — and permanently cache —
      // tonight's sweep at 20:00 for a user whose slot is 21:45, off a day
      // that was not over yet.
      final eveningMin = ai.resolvedEveningMin(
        bedtimeMinOfDay: _bedtimeTonight(await _readCrossdaySummary()),
      );
      if (ai.eveningEnabled && minOfDay >= eveningMin) {
        want = BriefingPeriod.evening;
      } else if (ai.morningEnabled && minOfDay >= AiPrefs.morningFloorMin) {
        want = BriefingPeriod.morning;
      }
      if (want == null) return;
      // Another language, or another journal-reasons setting, than now reads
      // as absent: redo it.
      final cached = BriefingStore.read(want,
          lang: lang, journalReasons: ai.journalReasons);
      // A morning briefing cached while last night was still building is
      // provisional: redo it once the night is ready. So is one written before
      // the user corrected or rejected that night.
      if (cached != null &&
          !(want == BriefingPeriod.morning &&
              (briefingIsProvisional(cached.inputs) ||
                  BriefingStore.nightEdited(cached.day)))) {
        return;
      }
      if (want == BriefingPeriod.morning) {
        // Don't opportunistically write (and permanently cache) a morning
        // briefing off a still-syncing/truncated overnight — e.g. the band
        // disconnected mid-sleep and the app is only foregrounded at 5am, so
        // "overnight_state" is still 'building'. Wait for it to genuinely
        // settle; the 10-min rate limit above already caps how often we check.
        final today = await r.getToday();
        final status = (today['status'] as Map?)?.cast<String, dynamic>();
        final overnightState = status?['overnight_state']?.toString();
        if (overnightState != 'ready') return;
      }
      _lastBriefingAttemptMs = at.millisecondsSinceEpoch;
      _lastBriefingLang = lang;
      await BriefingEngine(config: cfg, repo: r, languageCode: lang)
          .generate(want, now: at);
      _log('[ai] ${want.id} briefing generated');
      notifyListeners(); // Today card reads the store synchronously
    } catch (e) {
      _log('[ai] briefing generation skipped: $e');
    }
  }

  /// Fire once per day when the daily step ESTIMATE crosses the user's goal.
  /// Reads the latest derived `steps` series (an estimate — same tier as the
  /// Steps tile), so it never claims a precise count.
  static const String _kLastStepGoalDay = 'last_stepgoal_day';
  Future<void> _maybeNotifyStepGoal() async {
    try {
      // Same default every other step-goal reader uses — a user who never
      // opened the goal editor still sees "100% of goal" on Home.
      final goal =
          (user?['step_goal'] as num?)?.toInt() ?? kDefaultStepGoal;
      if (goal <= 0) return;
      final rows = await LocalDb.metricSeries('steps');
      if (rows.isEmpty) return;
      final last = rows.last;
      final date = last['date'] as String?;
      final steps = (last['value'] as num?)?.toInt();
      if (date == null || steps == null || steps < goal) return;
      // GUARD AFTER PRESENT — same shape as the recovery-ready fix above: the
      // guard used to be written before the emit, so a goal crossed inside
      // quiet hours (or with notifications denied) burned the day's only shot.
      await NotificationCenter.instance.emitOncePerDay(
        prefsKey: _kLastStepGoalDay,
        dayId: date,
        e: NotificationEvent(
          dedupeKey: '$date:step_goal',
          category: NotifCategory.reminders,
          // NORMAL + kRouteSteps, not low + /today: reminders-at-low was one
          // of the dropped pairs, so this achievement never once reached a
          // shade. It is a prompt now (route-keyed), muted via
          // stepGoalEnabled.
          priority: NotifPriority.normal,
          title: 'Step goal reached',
          body: 'You hit about $steps steps — at or above your $goal goal.',
          date: date,
          route: kRouteSteps,
        ),
      );
    } catch (_) {
      /* best-effort */
    }
  }

  /// Sedentary desk-job posture check. HONEST LIMIT: movement/posture are only
  /// visible while the band is streaming live IMU, so this only evaluates on
  /// foreground open (issue #123 doesn't cover this branch — "recently prone"
  /// is a short rolling ~15 min window, not a monotonic idle timer, so it
  /// doesn't translate into a single OS-scheduled instant the way the
  /// "time to move" nudge below does; still foreground-only for now).
  ///
  /// WIRED under the Movement-nudge switch: this event used to emit on
  /// reminders/low with a bare `/today` route — exactly the pair `classOf`
  /// drops — so it never once reached a shade (the stillness nudge's own
  /// history, pre-schedulableIds). It now rides [kRouteMovement] at prompt
  /// class, gated by `movementEnabled`, and on a real present it also buzzes
  /// the band — safe because this only ever runs with recent live IMU, i.e. a
  /// link that was alive moments ago.
  static const String _kLastInactivityMs = 'last_inactivity_ms';
  Future<void> _maybeNotifyInactivity() async {
    try {
      if (_lastWalkMs == 0) return; // no live data
      final now = DateTime.now();
      if (now.hour < 9 || now.hour >= 21) return; // daytime only
      final nowMs = now.millisecondsSinceEpoch;

      final walkIdleMs = nowMs - _lastWalkMs;
      final recentlyProne =
          _lastProneMs > 0 && (nowMs - _lastProneMs) < 15 * 60 * 1000;
      if (walkIdleMs < 90 * 60 * 1000 || !recentlyProne) return;

      final prefs = await SharedPreferences.getInstance();
      final lastFired = prefs.getInt(_kLastInactivityMs) ?? 0;
      if (nowMs - lastFired < 2 * 60 * 60 * 1000) return; // rate-limit to /2h

      // CodeRabbit caught this as un-padded (e.g. "2026-7-5" instead of
      // "2026-07-05") — breaks the YYYY-MM-DD convention every other
      // dedupeKey/date field in this file already follows.
      final today = todayLabel();
      // GUARD AFTER PRESENT — same shape as the two above. Stamping the
      // rate-limit before the emit meant a nudge dropped by quiet hours or a
      // muted category silenced the check for the next two hours, so unmuting
      // it at 09:20 bought you nothing until 11:05.
      final fired = await NotificationCenter.instance.emit(
        NotificationEvent(
          dedupeKey: '$today:posture:${nowMs ~/ (2 * 60 * 60 * 1000)}',
          category: NotifCategory.reminders,
          // NORMAL, not low: reminders-at-low is one of the dropped pairs,
          // and prompt class requires normal priority.
          priority: NotifPriority.normal,
          title: 'Time to move',
          body:
              'You’ve been in a typing posture for over 90 minutes without walking.',
          date: today,
          route: kRouteMovement,
        ),
      );
      if (fired) {
        await prefs.setInt(_kLastInactivityMs, nowMs);
        // Strap haptic alongside the shade card — the WaterBuzzer trade in a
        // place that doesn't need its own timer: the live IMU feed this check
        // just read IS the proof of a recent link.
        unawaited(engine.buzz());
      }
    } catch (_) {
      /* best-effort */
    }
  }

  // ── "Time to move" — provisional OS-scheduled nudge (issue #123) ───────────
  // Previously this was ALSO only ever evaluated on foreground open (same
  // in-memory `_lastMovementMs` this function used to read, presented via an
  // immediate NotificationCenter.emit — no wall-clock timer, so it could only
  // ever "fire" the instant the app happened to be opened). Fixed per the
  // issue's own recommended lowest-risk shape: whenever live IMU shows real
  // motion, OS-schedule a ONE-SHOT "time to move" for `now + 2h`
  // (NotificationService.scheduleOnce, same zonedSchedule plumbing wind-down/
  // weekly-recap/hydration already use) and cancel+reschedule it on every
  // subsequent movement the app sees. It fires from the OS wall-clock even
  // while the app is closed, when no movement is seen, so firing does not
  // prove the user was still and the text must not say so.
  int _lastStillnessScheduleMs = 0;
  static const int _stillnessThrottleMs = 10 * 60 * 1000;
  Future<void> _rescheduleStillnessNudge(int nowMs) async {
    // Throttle: _ingestLiveMags can call this many times a second while the
    // user is actively moving — the 2h nudge window doesn't need OS-scheduler
    // churn anywhere near that tight. Movement swallowed by the throttle does
    // not push the one-shot out, so it is armed one throttle window late:
    // it never fires sooner than 2h after the last movement seen.
    if (nowMs - _lastStillnessScheduleMs < _stillnessThrottleMs) return;
    _lastStillnessScheduleMs = nowMs;
    try {
      // Opt-in, off by default. Read here rather than cached because this runs
      // at most once every ten minutes and SharedPreferences is already in
      // memory — and because the switch has to bite on the next movement, not
      // at the next launch. It is also what makes the slot allow-listed at all
      // (NotificationService.schedulableIds): a nudge with no off switch was
      // refused there, and had never once fired.
      final prefs = await NotificationPrefs.load();
      if (!prefs.movementEnabled) return;
      await NotificationService.instance.cancel(NotificationService.idStillness);
      final at = NotificationCenter.stillnessNudgeAt(
          prefs,
          DateTime.fromMillisecondsSinceEpoch(nowMs + _stillnessThrottleMs));
      if (at == null) return;
      await NotificationService.instance.scheduleOnce(
        id: NotificationService.idStillness,
        category: NotifCategory.reminders,
        title: 'Time to move',
        // Says nothing about the user having been still: the app may have been
        // closed, and seen none of the movement since this was armed.
        body: 'Get up and move for a few minutes.',
        at: at,
        route: '/today',
      );
    } catch (_) {
      /* best-effort */
    }
  }

  /// True while a user-initiated full re-analysis is running (drives the button's
  /// spinner). Separate from the engine's internal coalescing flag.
  bool reanalyzing = false;

  /// Human-readable progress for the Re-analyze button, e.g. "Analyzing 3/12".
  /// Empty when idle. Updated per-day as the sweep advances.
  String reanalyzeProgress = '';

  /// Force-derive [days] (a wearable was enabled, disabled or switched), then
  /// refresh. Waits out a pass already running rather than dropping the ask.
  /// False when the pass threw or any day failed (logged), so a caller that
  /// owes the user more than a log line can tell.
  Future<bool> rederiveDays(Set<String> days) async {
    // A wearable's flag or the choice of wearable moved (the only caller of
    // this through `onWearableDaysChanged`): whether anything measures may
    // have too.
    await refreshWearableSource();
    if (days.isEmpty) return true;
    while (_derive.running) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    // No `await` between the check above and the call below, and runDays
    // claims the engine before its own first `await`: nothing can start in
    // between, so this call cannot hit runDays' "already running" return.
    try {
      await _derive.runDays(_profile, days, force: true);
      // runDays swallows a failing day and counts it instead. Read the count
      // before any further await: another pass resets it as it starts.
      final failedDays = _derive.lastRunFailedDays;
      _reexportHealthFrom(days.reduce((a, b) => a.compareTo(b) <= 0 ? a : b));
      await LocalDb.refreshComputeFreshness();
      bumpInsights();
      unawaited(WidgetService.refresh(repo));
      return failedDays == 0;
    } catch (e) {
      _log('[derive] wearable re-derive failed: $e');
      return false;
    }
  }

  /// Set how long pruned raw readings stay in `substrate_archive`. A shorter
  /// window evicts the days it no longer covers right away, behind the derive
  /// latch so a prune that is archiving a bucket finishes first.
  ///
  /// The eviction runs on every set, not only on a shortening: it deletes
  /// nothing past what a longer window keeps, and an eviction that failed
  /// after the setting was saved is retried by choosing the same window again.
  Future<void> setSubstrateArchiveWindow(SubstrateArchivePolicy next) async {
    await LocalDb.setSubstrateArchivePolicy(next);
    final edge = await LocalDb.substrateArchiveEdge();
    if (edge == null) return;
    final evicted = await DerivationEngine.whileIdle(
        () => LocalDb.evictSubstrateArchive(next, edge));
    if (evicted > 0) _log('[db] archive window shortened: $evicted bucket(s)');
  }

  /// The data settings' "Compact database": prune per the retention and
  /// archive policies, VACUUM, truncate the WAL. Null when it declined to
  /// start because a sync, an offload or a live session is running — a
  /// VACUUM holds the write lock for the whole rewrite, and those are the
  /// writers that must not wait on it. A derive in flight is waited for
  /// rather than refused (see [DerivationEngine.compactStorage]).
  Future<CompactResult?> compactDatabase({
    void Function(CompactStep step)? onStep,
  }) async {
    bool writerRunning() =>
        busy ||
        syncingNow ||
        _liveSessionActive ||
        _deriveScheduler.offloadActive;
    if (writerRunning()) return null;
    final result = await _derive.compactStorage(
      freeDiskBytes: freeDiskBytes,
      onStep: onStep,
      busy: writerRunning,
    );
    _log('[db] compact: ${result.beforeBytes >> 20} MB -> '
        '${result.afterBytes >> 20} MB (vacuumed=${result.vacuumed}, '
        'deferred=${result.deferred})');
    // Same answer as refusing up front: the prune ran, the VACUUM waits for
    // the sync to finish.
    return result.deferred ? null : result;
  }

  /// User-initiated "Re-analyze data": force-derive EVERY day that has raw,
  /// ignoring the derived cursor, then refresh the UI. Returns the days derived,
  /// the days that could not be, and the error when the pass itself failed (for
  /// a result message). Use when screens are empty despite stored raw — which
  /// is exactly when a failing derive is the likely cause, so a failure must
  /// not come back looking like an ordinary "0 days".
  Future<ReanalyzeOutcome> reanalyzeAll() async {
    if (reanalyzing) return (days: 0, failedDays: 0, error: null);
    reanalyzing = true;
    reanalyzeProgress = 'Analyzing…';
    notifyListeners();
    try {
      // The user asked for a fresh answer: today's morning pin would otherwise
      // hold the old number in the ring while the re-analysis summary reports
      // the new one. The re-derive below re-pins once the night is final.
      // run() drops a call while another pass holds the latch, so wait it out
      // and release right before ours takes it (as _reanalyzeForOverride).
      do {
        while (_derive.running) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        await LocalDb.releaseFrozenHeadline(LocalDb.localDayLabelNow());
      } while (_derive.running);
      // The outcome comes back through onOutcome rather than the engine's
      // lastRun* fields: run() releases its latch before this resumes, and a
      // drain's light pass taking it during the awaits below would reset those
      // fields and hand its result back as this re-analysis's.
      var failedDays = 0;
      String? runError;
      final n = await _derive.run(
        _profile,
        heavy: true,
        force: true,
        onOutcome: (failed, error) {
          failedDays = failed;
          runError = error;
        },
        // Per-day callback: surface progress AND refresh the UI so each real day's
        // metrics appear as soon as it's derived (Today fills in one day at a time).
        onDayDone: (day, index, total) async {
          reanalyzeProgress = 'Analyzing $index/$total';
          if (index == total || index == 1 || index % 3 == 0) {
            notifyListeners();
          }
        },
      );
      await LocalDb.refreshComputeFreshness();
      // A clean pass can return before the rollup (a restore with no decoded
      // data), so the post-import notice goes only once the rollup lands.
      if (importRollupError != null && runError == null && failedDays == 0) {
        final resetGen = ResetGate.generation;
        if (!await _derive.rebuildRollup(_profile)) {
          // After a "delete everything" there is nothing left to rebuild.
          if (!ResetGate.changedSince(resetGen)) {
            runError = 'trends were not rebuilt';
          }
        } else if (!_importSetupFailed) {
          importRollupError = null;
        }
      }
      bumpInsights();
      return (
        days: n,
        failedDays: failedDays,
        error: runError,
      );
    } catch (e) {
      _log('[derive] reanalyze failed: $e');
      return (days: 0, failedDays: 0, error: '$e');
    } finally {
      // Whatever the outcome, the engine is free: start a nap review that had to wait.
      _deriveCoordinator.resumeWantedNapReviews();
      reanalyzing = false;
      reanalyzeProgress = '';
      notifyListeners(); // screens re-read the derived store
    }
  }

  // ── SLEEP OVERRIDE (manual entry + fallback confirm) ────────────────────────

  /// Whether a sleep correction on [date] can reach the derived night. The
  /// forced re-derive only covers days that still have substrate (decoded band
  /// rows or the active wearable's rows); once retention prunes a day's raw,
  /// nothing re-stages it, so an override stored for it would never show and
  /// "Re-analyze everything" couldn't apply it either.
  ///
  /// The prune cuts on local midnight, so the oldest kept day still has its
  /// own rows but lost the evening half of its night. The derive declines to
  /// overwrite a stored night from that partial window, so on that day a
  /// correction only lands when the night it asks for doesn't reach below the
  /// cut: [sleepSource] is what the night would become ('rejected', 'manual',
  /// 'confirmed', or 'auto' when clearing) and [onsetSec] the user's bedtime
  /// for a user-set window.
  Future<bool> sleepCorrectable(
    String date, {
    String sleepSource = 'auto',
    int? onsetSec,
  }) async =>
      (await substrateDays()).contains(date) &&
      !await DerivationEngine.pruneDeclinesSleepRederive(
        date,
        sleepSource: sleepSource,
        sleepOnsetSec: onsetSec,
      );

  /// Why [sleepCorrectable] can be false for a day with no substrate: its
  /// recordings were pruned (true), or there never were any (false).
  Future<bool> sleepRecordingsPruned(String date) =>
      LocalDb.decodedPrunedFor(date);

  /// Refuses a correction [sleepCorrectable] rules out, before anything is
  /// written: the row would sit in sleep_override unapplied.
  ///
  /// [requireSubstrate] false is for a window typed before the band has synced
  /// the night (or for a night it never recorded): a day with no recordings is
  /// let through, the row waits, and the next derive applies it. A day whose
  /// recordings were pruned is still refused, since no pass can ever apply it.
  Future<void> _requireSleepSubstrate(
    String date, {
    required String sleepSource,
    int? onsetSec,
    bool requireSubstrate = true,
  }) async {
    if (!(await substrateDays()).contains(date)) {
      if (requireSubstrate || await LocalDb.decodedPrunedFor(date)) {
        throw SleepCorrectionUnavailable(date);
      }
    }
    // The prune guard applies to a day with no recordings too: its stored
    // night is kept when the cut reaches into the typed bedtime.
    if (await DerivationEngine.pruneDeclinesSleepRederive(
      date,
      sleepSource: sleepSource,
      sleepOnsetSec: onsetSec,
    )) {
      throw SleepCorrectionUnavailable(date, eveningPruned: true);
    }
  }

  /// Manual sleep entry (Approach 1): the user gives the in-bed window for [date]
  /// (local YYYY-MM-DD). Stored as the source of truth, then a force re-derive
  /// restages that day FROM the window — even if it was finalized/locked.
  ///
  /// True when the row is stored and the re-derive ran; false when it is
  /// stored but the re-derive failed (or the window is empty and nothing was
  /// written), so a caller that says "saved" can tell.
  Future<bool> setSleepOverride(
    String date,
    DateTime onset,
    DateTime offset, {
    String source = 'manual',
    bool requireSubstrate = true,
  }) async {
    final onsetSec = onset.millisecondsSinceEpoch ~/ 1000;
    final offsetSec = offset.millisecondsSinceEpoch ~/ 1000;
    if (offsetSec <= onsetSec) return false;
    // Under the nap lock, like the live tap: an hour counts as a nap or as the
    // night, never both.
    await HealthNapExporter.shared.synchronized(() async {
      if (await _overlapsNap(onsetSec, offsetSec,
          correctingNight: true)) {
        throw SleepCorrectionUnavailable(date, napOverlap: true);
      }
      await _storeSleepOverride(date, onsetSec, offsetSec,
          source: source, requireSubstrate: requireSubstrate);
    });
    return _reanalyzeForOverride(date);
  }

  Future<void> _storeSleepOverride(String date, int onsetSec, int offsetSec,
      {String source = 'manual', bool requireSubstrate = true}) async {
    await _requireSleepSubstrate(date,
        sleepSource: source,
        onsetSec: onsetSec,
        requireSubstrate: requireSubstrate);
    await LocalDb.putSleepOverride(
      dayId: date,
      onsetTs: onsetSec,
      offsetTs: offsetSec,
      source: source,
    );
  }

  /// Pending "going to bed" tap, epoch seconds, or null. A pref, not a table:
  /// it is one number that lives until the wake tap or a cancel.
  static const kSleepLiveStartPref = 'sleep_live_start_ts';
  int? get sleepLiveStart {
    final v = Prefs.getInt(kSleepLiveStartPref, 0);
    return v > 0 ? v : null;
  }

  /// "Going to bed". A second tap while one is pending keeps the first. True
  /// once the platform acknowledged the write; on a refusal the start is not
  /// kept (it would show now and be gone after a restart) and this is false.
  Future<bool> startSleepLive([DateTime? now]) async {
    if (sleepLiveStart != null) return true;
    // setIntAcked updates the cache before its first await, so the screen
    // shows the start at once.
    final startedAt = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    final write = Prefs.setIntAcked(kSleepLiveStartPref, startedAt);
    notifyListeners();
    final ok = await write;
    // Clear only the start this call wrote; a newer one survives.
    if (!ok && sleepLiveStart == startedAt) {
      Prefs.setInt(kSleepLiveStartPref, 0);
      notifyListeners();
    }
    return ok;
  }

  void cancelSleepLive() {
    Prefs.setInt(kSleepLiveStartPref, 0);
    notifyListeners();
  }

  /// Drops a pending start that a saved night already used: the process can
  /// die between the override write and the clear in [endSleepLive], and the
  /// stale start would then be reused by the next wake tap. A start is stale
  /// when an override row begins at exactly that second.
  Future<void> dropCommittedSleepLive() async {
    final start = sleepLiveStart;
    if (start == null) return;
    final day = await LocalDb.sleepOverrideDayAt(start);
    if (day == null) {
      final naps = await LocalDb.napEdits(
          dayLabelOf(DateTime.fromMillisecondsSinceEpoch(start * 1000)));
      if (naps.any((n) => _isKeptNap(n) && n['start_ts'] == start) &&
          sleepLiveStart == start) {
        cancelSleepLive();
        await reanalyzeForNapEdit();
      }
      return;
    }
    if (sleepLiveStart != start) return;
    // The process may have died before the re-derive: apply the saved window
    // first, and keep the start pending if that does not land.
    if (await _reanalyzeForOverride(day) && sleepLiveStart == start) {
      cancelSleepLive();
    }
  }

  /// "I'm awake". Writes the existing manual override on the wake day, with no
  /// substrate required (the band usually hasn't synced yet), and clears the
  /// pending start only once the row is stored, and only if it is still the
  /// start this tap used. A mis-tap or an implausibly long stretch writes
  /// nothing and keeps the start for the UI to resolve. So does a stretch on a
  /// day whose night it does not overlap, unless that night is [replacing], the
  /// (onset, wake) the user agreed to lose: the day holds one window, and a nap
  /// or a second half would wipe it. Null when no start is
  /// pending.
  Future<LiveSleepResult?> endSleepLive(
      [DateTime? now, (int, int)? replacing]) async {
    final start = sleepLiveStart;
    if (start == null) return null;
    final nowSec = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    final r = LiveSleepPolicy.resolve(start, nowSec);
    if (r.verdict != LiveSleepVerdict.ok) return r;
    final saved = await _savedNight(r.dayId);
    if (LiveSleepPolicy.isNap(r.onsetSec, r.wakeSec, nightEndSec: saved?.$2)) {
      // The start stays pending until the user removes the other one or cancels.
      final verdict = await _saveLiveNap(r);
      if (verdict != LiveSleepVerdict.ok) return r.refused(verdict);
      if (sleepLiveStart == start) cancelSleepLive();
      try {
        await reanalyzeForNapEdit();
      } catch (e) {
        _log('[sleep] nap saved, refresh failed: $e');
        return r.asNap().withReanalysisFailed();
      }
      return r.asNap();
    }
    if (saved != null &&
        saved != replacing &&
        (r.onsetSec >= saved.$2 || r.wakeSec <= saved.$1)) {
      return r.withDayHasNight(saved.$1, saved.$2);
    }
    // Under the nap lock, so a nap being saved right now is seen. The
    // re-derive stays outside it.
    final stored = await HealthNapExporter.shared.synchronized(() async {
      if (await _overlapsNap(r.onsetSec, r.wakeSec)) return false;
      await _storeSleepOverride(r.dayId, r.onsetSec, r.wakeSec,
          requireSubstrate: false);
      return true;
    });
    if (!stored) return r.refused(LiveSleepVerdict.napOverlap);
    final rederived = await _reanalyzeForOverride(r.dayId);
    // A new bedtime recorded while the write was in flight stays.
    if (sleepLiveStart == start) cancelSleepLive();
    if (!rederived) return r.withReanalysisFailed();
    try {
      final n = await repo?.getDaySleep(r.dayId);
      if (n?['has_sleep'] == true) return r.withScored();
    } catch (_) {}
    return r;
  }

  /// The (onset, wake) seconds of the main sleep [day] already has, or null.
  Future<(int, int)?> _savedNight(String day) async {
    final row = await LocalDb.getSleepOverride(day);
    if (row?['source'] == 'rejected') return null;
    final sleep = row == null ? await repo?.getDaySleep(day) : null;
    final onset = ((row?['onset_ts'] ?? sleep?['onset_ts']) as num?)?.toInt();
    final wake = ((row?['offset_ts'] ?? sleep?['wake_ts']) as num?)?.toInt();
    if (onset == null || wake == null) return null;
    // Before today is derived the repo answers with the previous night.
    if (row == null &&
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(wake * 1000)) != day) {
      return null;
    }
    return (onset, wake);
  }

  /// A nap the user logged or confirmed, not one they removed.
  static bool _isKeptNap(Map<String, dynamic> n) =>
      n['source'] == 'manual' || n['source'] == 'confirmed';

  /// Whether a kept nap on any day the stretch touches covers part of it.
  Future<bool> _overlapsNap(int startSec, int endSec,
      {bool correctingNight = false}) async {
    for (final day in {
      for (final t in [startSec, endSec])
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t * 1000)),
    }) {
      for (final n in await LocalDb.napEdits(day)) {
        if (!_isKeptNap(n)) continue;
        final start = n['start_ts'] as int, end = n['end_ts'] as int;
        if (start >= endSec || end <= startSec) continue;
        // The proposed night will absorb this automatic nap (#1496). Keep
        // its row so it can reappear if the night is later shortened.
        if (correctingNight &&
            n['source'] == 'confirmed' &&
            ActivityStore.snapshotOf(n['payload_json'])?['auto_logged'] == true &&
            coversHalfOfNap(start, end, startSec, endSec)) {
          continue;
        }
        return true;
      }
    }
    return false;
  }

  /// Whether a night the user stored on either day [r] touches, or a scored
  /// one, covers part of its time.
  Future<bool> _overlapsNight(LiveSleepResult r) async {
    final startDay =
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(r.onsetSec * 1000));
    for (final day in {startDay, r.dayId}) {
      final n = await LocalDb.getSleepOverride(day);
      if (n != null &&
          n['source'] != 'rejected' &&
          (n['onset_ts'] as num) < r.wakeSec &&
          (n['offset_ts'] as num) > r.onsetSec) {
        return true;
      }
    }
    return LocalDb.napOverlapsMainSleep(r.onsetSec, r.wakeSec);
  }

  /// Not ok when another logged or confirmed nap, or the night, covers part of
  /// the same time, and nothing is written. The very same window is already
  /// saved.
  Future<LiveSleepVerdict> _saveLiveNap(LiveSleepResult r) async {
    return HealthNapExporter.shared.synchronized(() async {
      for (final n in await LocalDb.napEdits(r.dayId)) {
        if (_isKeptNap(n) &&
            n['start_ts'] == r.onsetSec &&
            n['end_ts'] == r.wakeSec) {
          return LiveSleepVerdict.ok;
        }
      }
      if (await _overlapsNap(r.onsetSec, r.wakeSec)) return LiveSleepVerdict.napOverlap;
      // A night can be stored while the nap was being told apart from one.
      if (await _overlapsNight(r)) return LiveSleepVerdict.nightOverlap;
      await LocalDb.putNapEdit(
          dayId: r.dayId,
          startTs: r.onsetSec,
          endTs: r.wakeSec,
          source: 'manual');
      await HealthNapExporter.exportConfirmedNap(
          dayId: r.dayId, startTs: r.onsetSec, endTs: r.wakeSec);
      return LiveSleepVerdict.ok;
    });
  }

  /// Confirm the HR-led fallback's proposal for [date] (Approach 2): accept the
  /// window it already computed, promoting 'auto_fallback' → 'confirmed' so the
  /// prompt stops showing. Reads the current window from the derived day.
  Future<void> confirmSleep(String date) async {
    if (repo == null) return;
    final sleep = await repo!.getDaySleep(date);
    final onset = (sleep['onset_ts'] as num?)?.toInt();
    final offset = (sleep['wake_ts'] as num?)?.toInt();
    if (onset == null || offset == null || offset <= onset) return;
    await _requireSleepSubstrate(date,
        sleepSource: 'confirmed', onsetSec: onset);
    await LocalDb.putSleepOverride(
      dayId: date,
      onsetTs: onset,
      offsetTs: offset,
      source: 'confirmed',
    );
    // The window is the one already shown, so the briefing still holds.
    await _reanalyzeForOverride(date, false);
  }

  /// Reject a day's detected main sleep entirely — "this was not sleep at
  /// all", the missing counterpart to [confirmSleep] (naps already have this
  /// via `sleep_nap` source='rejected'; main-sleep sessions didn't — edge#248).
  /// Same table, same force-re-derive; `source: 'rejected'` tells
  /// `calendarDays` (substrate.dart) to skip staging this window rather than
  /// force it, so the day re-derives with no main sleep at all. Reversible
  /// the same way as any other override: [clearSleepOverride].
  Future<void> rejectSleep(String date) async {
    if (repo == null) return;
    final sleep = await repo!.getDaySleep(date);
    final onset = (sleep['onset_ts'] as num?)?.toInt();
    final offset = (sleep['wake_ts'] as num?)?.toInt();
    // The rejected window is stored like a rejected nap. Staging never reads
    // it (it is skipped outright); nap detection does, so the same stretch is
    // not offered back as a nap. An absent detected window falls back to a
    // one-second placeholder rather than blocking the rejection.
    final fallback = DateTime.parse(date).millisecondsSinceEpoch ~/ 1000;
    await _requireSleepSubstrate(date, sleepSource: 'rejected');
    await LocalDb.putSleepOverride(
      dayId: date,
      onsetTs: onset ?? fallback,
      offsetTs: offset ?? (fallback + 1),
      source: 'rejected',
    );
    await _reanalyzeForOverride(date);
  }

  /// Remove a manual/confirmed override for [date] — revert to auto/fallback.
  /// Refused on a pruned day like the others: deleting the row there would
  /// leave the derived night still showing the user's window.
  Future<void> clearSleepOverride(String date) async {
    await _requireSleepSubstrate(date, sleepSource: 'auto');
    await LocalDb.deleteSleepOverride(date);
    await _reanalyzeForOverride(date);
  }

  /// Force-derive after a sleep-override change so the affected day restages from
  /// the user's window. A force pass re-derives finalized override days, but
  /// only among days that still have substrate, and it keeps the stored night
  /// when the prune has cut into the asked-for window — callers check both
  /// first ([sleepCorrectable]).
  /// False when the re-derive threw: the row is stored but not applied.
  /// [nightChanged] false leaves this morning's briefing as it is.
  Future<bool> _reanalyzeForOverride(
      [String? editedDay, bool nightChanged = true]) async {
    // run() returns 0 without queueing while ANY pass holds the derive latch
    // (a drain's light pass, the post-drain rescan, another edit), and only a
    // force pass reaches a finalized edited day. Wait our turn rather than
    // drop the edit; the latch is released in a finally, so this ends.
    while (reanalyzing) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    reanalyzing = true;
    notifyListeners();
    try {
      // A pass that was already running prepared the edited day from the old
      // window and re-pins that night's readiness when it lands, after the
      // edit's own release. Release again once it's done, right before the
      // force pass takes the latch (no await between the check and run()).
      do {
        while (_derive.running) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        if (editedDay != null) await LocalDb.releaseFrozenHeadline(editedDay);
      } while (_derive.running);
      await _derive.run(
        _profile,
        force: true,
        editedDays: {?editedDay},
      );
      _deriveCoordinator.resumeWantedNapReviews();
      // Judged by the edited day's own outcome, not the pass. A day with no
      // recordings yet is not a failure: the row waits for the next sync.
      final applied = editedDay == null ||
          !_derive.lastRunFailedDayIds.contains(editedDay);
      if (editedDay != null) {
        _reexportHealthFrom(editedDay);
        if (applied && nightChanged) BriefingStore.markNightEdited(editedDay);
      }
      await LocalDb.refreshComputeFreshness();
      // The day_result rows just changed — without this no RevisionReload screen
      // re-reads, so an override/nap edit only showed up after a restart.
      bumpInsights();
      unawaited(WidgetService.refresh(repo));
      return applied;
    } catch (e) {
      _log('[derive] sleep-override re-derive failed: $e');
      return false;
    } finally {
      reanalyzing = false;
      notifyListeners();
    }
  }

  /// Sends [day] and every day after it to the health store again after a
  /// forced re-derive. A finalized day behind the export cursor is never
  /// re-written, so its new values (or a rejected night) would not get there.
  /// Not awaited: the rewind waits out any export already running, and the
  /// edit shouldn't spin for that long.
  void _reexportHealthFrom(String day) {
    unawaited(
      HealthExporter.reexportFrom(day).then((_) {
        if (healthSyncEnabled) unawaited(_runHealthExport());
      }),
    );
  }

  Future<void> refreshActivityReviews({bool retry = false}) =>
      _deriveCoordinator.refreshActivityReviews(retry: retry);

  Future<void> reanalyzeForNapEdit() => _deriveCoordinator.reanalyzeForNapEdit();

  Future<int> dataFileBytes() => LocalDb.databaseFileBytes();

  Future<String> exportDaysDb(Set<String> dayIds) =>
      LocalDb.exportDaysDb(dayIds);

  Future<int> deleteDays(Set<String> dayIds) async {
    // Same race as resetAllData: a pass in flight would write the deleted
    // days back after the delete, with no substrate left to ever remove them.
    final deleted =
        await DerivationEngine.whileIdle(() => LocalDb.deleteDays(dayIds));
    await LocalDb.refreshComputeFreshness();
    lastSynced = await LocalDb.latestSample();
    // Deleting days is a durable write like any other, so the screens holding a
    // cached read have to be told. `notifyListeners()` alone leaves a
    // RevisionReload screen showing days that are gone until some unrelated
    // bump or a restart — and this is the one write where the stale copy is of
    // data the user explicitly asked to destroy.
    if (deleted > 0) {
      bumpInsights();
      unawaited(WidgetService.refresh(repo));
    }
    notifyListeners();
    return deleted;
  }

  /// Debounced "new data stored" callback from the engine (continuous listening has
  /// no discrete sync end). The engine already coalesced the burst; we run a single
  /// LIGHT derive over the affected day(s).
  ///
  /// This is also THE reliable place to refresh `_lastRecTs` (the "last data"
  /// freshness banner reads it). `_runSyncBurst`'s own before/after frontier
  /// check can race the async commit — HISTORY_END's commit+ACK sometimes
  /// lands just after `engine.runSync()` already returned, so that
  /// checkpoint-based refresh can miss a burst entirely. This callback fires
  /// on EVERY successful persist path (foreground burst, background/headless
  /// drain, live-triggered store) after the write is durable, so it can't
  /// race it.
  void _onDataStored() {
    // Synchronously, before the async read below: this is the moment records
    // became durable, and it is the only path that sees every commit.
    _sync.markSyncActivity();
    _maybeReconcileAutoWakeFromStore();
    unawaited(() async {
      final recTsHw = await LocalDb.getRecordFrontier();
      if (recTsHw != null && recTsHw > (_lastRecTs ?? 0)) {
        _lastRecTs = recTsHw;
      }
      try {
        _bandUntimedArchive = await LocalDb.hasGateDroppedArchive();
      } catch (_) {} // display-only; never block the derive below
      notifyListeners();
      _deriveScheduler.markStoredData();
      // A sync that just stored last night's data is exactly when the morning
      // briefing's readiness gate can flip to true — re-arm the AI reminders
      // now, on every durable store path, so a morning sync arms the slot
      // even when no foreground pass or alarm event follows.
      unawaited(_ensureRemindersScheduled());
    }());
  }

  // Live (foreground / kept-alive) event path: persist every event, then let the
  // gesture dispatcher act on it. Headless drain (background_sync) persists only —
  // it must never replay an old tap as a live action.
  void _onLiveEvent(
    int id,
    int ts,
    String hex,
    proto.BandProfile profile,
    String deviceId,
  ) {
    if (_resetting || _replacingBand) return; // candidate is not the primary yet
    unawaited(LocalDb.insertEvent(id, ts, hex, deviceId: deviceId, profile: profile)
        .catchError((Object e) {
      debugPrint('[event] persist failed: $e');
    }));
    // M3: gesture dispatch and the alarm handler stay unscoped — neither is
    // device-scoped in M3's scope, and a double-tap on either band should
    // still log water.
    _handleAlarmEvent(id, ts,
        hex: hex, bodyVerified: profile == proto.BandProfile.gen4);
    // strap RTC can lag wall clock; the dispatcher's recency check is wall time
    _gestureController.onEvent(id, ts + (engine.clockRef?.driftSec ?? 0), hex);
  }

  /// Why start-up failed, or null if it did not. Drives [AppRoute.failed].
  ///
  /// The message is whatever actually threw, verbatim. It is not translated
  /// into a friendlier guess: if the app does not know why it could not start,
  /// it says what it does know rather than inventing a cause.
  String? initError;

  /// The database had to be rebuilt on this launch — see [LocalDb.lastRebuild].
  /// Non-null means the old file is parked on disk and only what
  /// `salvaged` lists came back. The user has to be TOLD; a rebuild the user
  /// never hears about is indistinguishable from data quietly vanishing.
  DbRebuild? get dbRebuild => LocalDb.lastRebuild;

  bool _retryingInit = false;

  /// Run start-up again after [AppRoute.failed]. Every step in [_initSteps] is
  /// idempotent (prefs/DB reads, and `openSession` is guarded by `busy`), so a
  /// retry that partially succeeded before simply redoes it.
  Future<void> retryInit() async {
    if (initialized || _retryingInit) return;
    _retryingInit = true;
    initError = null;
    notifyListeners(); // back to the spinner while this runs
    try {
      await _init();
    } finally {
      _retryingInit = false;
    }
  }

  /// [_initSteps], with the guard that turns a start-up failure into a state
  /// the app can be in and get out of.
  ///
  /// This is fired UNAWAITED from the constructor, so before the guard any
  /// throw — a corrupt prefs blob, a DB read, the derive scheduler's job
  /// recovery — became an unhandled async error that skipped `initialized =
  /// true` and reached nothing but Crashlytics. The user got `AppRoute.loading`
  /// forever: a bare spinner with no timeout, no message and no retry, on every
  /// single launch. `main.dart` already wraps every OTHER start-up step exactly
  /// like this.
  Future<void> _init() async {
    try {
      await _initSteps();
    } catch (e, st) {
      _log('[init] FAILED: $e');
      TelemetryService.instance.recordNonFatal(e, st, reason: 'app_init_failed');
      // A throw AFTER `initialized` is a late, non-fatal step (the background
      // BLE arm at the tail) — the shell is already usable, so it must not
      // throw the user onto an error screen.
      if (!initialized) {
        initError = '$e';
        notifyListeners();
      }
    }
  }

  Future<void> _initSteps() async {
    paired = await PairedDevice.load();
    final pairedSerial = paired?.serial;
    pairedIsMaverick = pairedSerial != null &&
        await _ecgGuard.isRememberedMaverick(pairedSerial);
    await refreshSensors();
    await _loadProfile();
    await _refreshNightlyRhr();
    // Wearable flags (rule R6): the workout sensors admitted in sessions, and
    // a flag or active-wearable change re-derives the days it moves.
    await refreshSessionSensorSources();
    onWearableDaysChanged = rederiveDays;
    // A wearable's sync queues the derive of every pending day it banked.
    BandHost.onWearableStored = wearableStored;
    // A scale's newest weighing becomes the profile's weight: after each
    // session, and now for one a background pass took.
    SessionLink.onSessionDone = adoptWeighing;
    // Android: hear a paired scale wake up and sync it without a Devices tap.
    if (!_background) startScaleWatcher();
    // In the background: its re-derive must not hold the shell's launch.
    unawaited(adoptWeighing().catchError(
        (Object e) => debugPrint('[AppState] adoptWeighing failed: $e')));
    await _deriveScheduler.init();
    // Headless wakes don't roll up; openSession picks pending reviews up.
    if (!_background) unawaited(refreshActivityReviews());
    lastSynced = await LocalDb.latestSample();
    // The true data-edge frontier is the `rec_ts_hw` sync cursor, NOT
    // lastDecodedRecTs() (MAX(rec_ts) FROM decoded_onehz). decoded_onehz only
    // gets a row when a record decodes to the FULL 1 Hz shape (R24-family);
    // historical R10 "lite" records (hr-only, no accel/optical) decode fine
    // but land in `samples` instead — so on an R10-lite-heavy backlog,
    // decoded_onehz's max freezes while the strap is genuinely, successfully
    // syncing, and "last data" reads as stuck/stale. `rec_ts_hw` advances for
    // every record commitSyncBatch durably persists, decoded_onehz-eligible
    // or not, so it's the honest frontier (same one RecordGate/backfill
    // policies already trust).
    _lastRecTs = await LocalDb.getRecordFrontier() ?? lastSynced?.tsEpoch;
    _bandUntimedArchive = await LocalDb.hasGateDroppedArchive();
    // Survives a relaunch: any import can land before the restore is retried.
    _settingsRestorePending = await LocalDb.settingsRestorePending();
    await LocalDb.refreshComputeFreshness();
    final alarmPrefs = await SharedPreferences.getInstance();
    _savedAlarm = persistedAlarmEpoch(alarmPrefs, paired?.remoteId);
    final firedSec = alarmPrefs.getInt('alarm_fired_at');
    if (firedSec != null) {
      _alarmFiredAt = DateTime.fromMillisecondsSinceEpoch(firedSec * 1000);
    }
    _smartWakeFiredForEpoch = alarmPrefs.getInt('smart_wake_fired_epoch');
    // Seed the confirmation machine from what the last session (foreground OR
    // headless — background_sync.dart writes the same two keys) actually
    // learned, so a relaunch doesn't forget a confirmed headless arm and
    // wrongly read it as unconfirmed, nor trust an arm that never confirmed.
    if (_savedAlarm != null) {
      _seedAlarmFromPrefs(_savedAlarm!, alarmPrefs);
      // Resume the not-confirmed alert a killed process was still holding.
      final saved = _savedAlarm!;
      final resume = alarmLatchAlertResumeDelay(
          alarmPrefs.getStringList('alarm_latch_alert'),
          savedEpoch: saved,
          confirmed: _alarm.confirmed,
          nowMs: DateTime.now().millisecondsSinceEpoch);
      if (resume != null) {
        _alarmGraceTimer = Timer(resume, () {
          if (!_disposed) unawaited(_notifyAlarmLatchFailed(saved));
        });
      }
    }
    await _loadAlarmSchedule();
    _autoWakeConfig = readAutoWakeConfig(alarmPrefs);
    _autoWakeSpentNight = readAutoWakeSpentNight(alarmPrefs);
    _autoWakeSleepNeed = await _readAutoWakeSleepNeed();
    final storedAutoPlan = readAutoWakeActivePlan(alarmPrefs);
    _autoWakePlan = sanitizeAutoWakeActivePlan(
      plan: storedAutoPlan,
      config: _autoWakeConfig,
      pairedRemoteId: paired?.remoteId,
      now: DateTime.now(),
    );
    if (storedAutoPlan != null && _autoWakePlan == null) {
      await clearAutoWakeActivePlan(alarmPrefs);
    }
    await _seedAlarmScheduleFromLegacyIfNeeded();
    // Band-gesture mapping: load the saved action + query native capabilities so the
    // settings UI knows what this platform supports. Best-effort, non-blocking.
    unawaited(gestureSettings.bootstrap());
    // Notification relay (Android only; inert + invisible elsewhere). Best-effort.
    unawaited(notificationRelay.bootstrap());
    // DB integrity check — see _checkSchemaHealth doc. Best-effort, non-blocking.
    unawaited(_checkSchemaHealth());
    // A pass the last run did not finish.
    unawaited(_rescoreHeldImports());
    // Rehydrate/finalize any workout left `status='live'` by a killed previous
    // run (issue: "can't stop workout, only delete"). Best-effort, non-blocking.
    unawaited(_reconcileOrphanedLiveWorkout());
    initialized = true;
    notifyListeners();
    // Companion (anonymous telemetry + health-data contribution) — best-effort,
    // OFF the critical path so it can never block/break boot. Guarded internally.
    unawaited(_initCompanion());
    // arm the water-reminder strap buzz (timers don't persist)
    unawaited(armWaterReminder());
    // App status (OTA pointer + admin alert banner) — best-effort, non-blocking.
    unawaited(_loadAppStatus());
    // Register the recurring wall-clock nudges as real OS-scheduled notifications
    // (wind-down, weekly recap) so they fire even when the app is closed.
    if (hasSource) unawaited(_ensureRemindersScheduled());
    // SECOND FRAMED BAND (iOS 18+): the ASK picker must run with NO
    // CBCentralManager alive in the process. This is the only such moment —
    // `main()`'s two flutter_blue_plus calls (setOptions/setLogLevel) return
    // before the plugin's lazy central init, and the block below is the first
    // start-up code that creates one. DO NOT move this later, and do not add a
    // radio call above it.
    if (Prefs.getBool(Prefs.kAskAddPendingKey, false)) {
      await _provisionAdditionalAccessory();
    }
    if (isPaired) {
      if (_background) {
        await _sync.startBackgroundSession();
      } else {
        openSession();
      }
    }
    unawaited(_checkPendingTaskerBuzz());
  }

  // Single-flight guard for _checkPendingTaskerBuzz — it's now invoked both
  // from _init() and from every "became connected" transition
  // (_onEngineState), so an overlapping call (e.g. a connect landing while
  // the _init()-triggered call is still in its bounded wait) must no-op
  // rather than race a second concurrent buzz/clear.
  bool _taskerBuzzCheckInFlight = false;
  // A nudge that lands mid-check can't be seen by that check; flag it so the
  // running call loops once more instead of dropping it.
  bool _taskerBuzzRerun = false;

  Future<void> _checkPendingTaskerBuzz() async {
    if (!Platform.isAndroid) return;
    if (_taskerBuzzCheckInFlight) {
      _taskerBuzzRerun = true;
      return;
    }
    _taskerBuzzCheckInFlight = true;
    try {
      do {
        _taskerBuzzRerun = false;
        await _checkPendingTaskerBuzzOnce();
      } while (_taskerBuzzRerun);
    } finally {
      _taskerBuzzCheckInFlight = false;
    }
  }

  Future<void> _checkPendingTaskerBuzzOnce() async {
    {
      final pending = await TaskerBridge.peekPendingBuzz();
      if (pending == null) return;
      final pattern = pending.pattern;
      if (!pending.isFresh(DateTime.now())) {
        _log('[tasker] dropping stale pending buzz (pattern=$pattern, '
            'requestedAtMs=${pending.requestedAtMs})');
        await TaskerBridge.clearPendingBuzz(
            requestedAtMs: pending.requestedAtMs);
        return;
      }
      // A Tasker BUZZ_STRAP can arrive while the app is fully dead; the
      // reconnect this _init() already kicked off may not have landed by the
      // time we get here. Wait (bounded) for a live link rather than firing
      // into a not-yet-connected engine and silently losing the request —
      // and only clear the persisted flag once we actually attempt delivery
      // on a live connection. If this 20s wait still times out, the request
      // is NOT lost: _onEngineState calls back in here on every subsequent
      // "became connected" transition for the rest of this process's life,
      // so a slower reconnect still delivers it — but only while it is
      // younger than PendingTaskerBuzz.maxAge; older requests are dropped.
      final connected = await _waitUntil(
        () => engine.isConnected,
        const Duration(seconds: 20),
      );
      if (!connected) {
        _log('[tasker] pending buzz (pattern=$pattern) still queued — '
            'no connection within 20s, will retry on the next reconnect');
        return;
      }
      // Re-read: a newer request may have replaced the flag while we waited.
      final latest = await TaskerBridge.peekPendingBuzz();
      if (latest == null) return;
      if (!latest.isFresh(DateTime.now())) {
        _log('[tasker] pending buzz (pattern=${latest.pattern}) went stale '
            'waiting for a connection — dropping it');
        await TaskerBridge.clearPendingBuzz(requestedAtMs: latest.requestedAtMs);
        return;
      }
      _log('[tasker] consuming pending buzz (pattern=${latest.pattern})');
      if (!await engine.buzzPatternDelivered(latest.pattern)) {
        _log('[tasker] buzz write failed — still queued for the next reconnect');
        return;
      }
      // Native clears only if the flag is still the request we just
      // delivered (compare-and-clear); a newer one stays queued and is
      // picked up by the rerun.
      await TaskerBridge.clearPendingBuzz(requestedAtMs: latest.requestedAtMs);
      final after = await TaskerBridge.peekPendingBuzz();
      if (after != null && after.requestedAtMs != latest.requestedAtMs) {
        _taskerBuzzRerun = true;
      }
    }
  }

  /// One-shot: release the restore central, show the ASK picker for an additional
  /// accessory, re-create the restore central around the new band, and re-arm the
  /// primary. The flag is cleared in `finally` — a cancelled or failed picker must
  /// not re-open the sheet on every launch forever.
  ///
  /// NOT surfaced from any UI in M4 (see devices.dart's addFramedBand) — this is
  /// plumbing + its test only, since no second framed band exists to provision
  /// against yet.
  Future<void> _provisionAdditionalAccessory() async {
    try {
      if (!await AccessorySetup.isSupported()) return;
      // NOT disarm(): that clears the persisted band list too, and a process death
      // between here and `provisioned` below would leave the primary with no
      // restore key and no error anywhere. See ios_ble_restore.releaseCentralForPicker.
      await IosBleRestore.releaseCentralForPicker();
      final remoteId = await AccessorySetup.showPicker(addAnother: true);
      // Recreates the restore central and appends to the band list.
      await IosBleRestore.provisioned(remoteId);
      // Arm policy is unchanged: the PRIMARY is what gets background restore.
      // The new band is provisioned and connectable in the foreground.
      final p = paired;
      if (p != null) await IosBleRestore.arm(p.remoteId);
      // NO FAMILY CLAIM. `AccessorySetup.showPicker` offers both the WHOOP 4.0
      // and the WHOOP 5.0/MG display items and hands back only an
      // `ASAccessory.bluetoothIdentifier` — nothing here knows which one the
      // user chose. Stamping `gen4` filed a WHOOP 5 under gen4's decode
      // constants; a null `adapter_id` is the honest answer until discovery
      // reads the service and says. That also means no `HrsLink.mintDeviceId`
      // call is possible yet (its prefix IS the family), so the row keeps a
      // provisional id.
      await LocalDb.upsertDevice(
        id: 'whoop:$remoteId',
        remoteId: remoteId,
      );
    } catch (e) {
      debugPrint('[ask] additional accessory not provisioned: $e');
      // The restore central is gone at this point if the picker threw after the
      // release. Put it back for the primary, or overnight sync silently stops.
      final p = paired;
      if (p != null) await IosBleRestore.provisioned(p.remoteId);
    } finally {
      Prefs.setBool(Prefs.kAskAddPendingKey, false);
    }
  }

  /// Poll [check] every 500ms until it's true or [timeout] elapses. Small and
  /// generic on purpose — currently only used for the Tasker pending-buzz
  /// handoff, which needs to wait for a real BLE connection rather than a
  /// fixed delay.
  Future<bool> _waitUntil(bool Function() check, Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (!check()) {
      if (DateTime.now().isAfter(deadline)) return check();
      await Future.delayed(const Duration(milliseconds: 500));
    }
    return true;
  }

  /// Serializes whole reminder passes. The readiness read inside a pass and
  /// the (internally serialized) scheduling must run in the same order:
  /// without this chain, an older `lastNightDataReady: false` pass can reach
  /// the scheduler after a newer ready pass and cancel the briefing it armed.
  ///
  /// Requests that arrive while a pass is queued but not yet started join it
  /// (it reads its inputs when it starts), so a drain's many store paths cost
  /// at most one running pass and one waiting pass, not one pass per batch.
  late final CoalescingRunner _reminderRunner =
      CoalescingRunner(_ensureRemindersScheduledLocked);

  /// (Re)register standing scheduled reminders per the user's prefs. Idempotent;
  /// safe to call repeatedly (cancels + re-schedules). Best-effort.
  Future<void> _ensureRemindersScheduled() => _reminderRunner.run();

  Future<void> _ensureRemindersScheduledLocked() async {
    // "Delete everything" cancels these while the old settings still load.
    if (_resetting) {
      _medBuzzer.configure(slotInstants: const []);
      return;
    }
    try {
      final prefs = await NotificationPrefs.load();
      // ONE crossday read feeds every schedule that hangs off the rollup:
      // the Sleep Coach bedtime (check-in, wind-down, nightly sweep) AND the
      // weekly lookback's finding. Two separate baseline reads were how this
      // used to be written; the second one is also where the weekly finding
      // silently never got computed at all.
      final cd = await _readCrossdaySummary();
      final meds = await _medScheduleToday(prefs);
      await NotificationCenter.instance.scheduleStandingReminders(
        prefs,
        bedtimeMinOfDay: _bedtimeTonight(cd),
        weeklyFinding: prefs.remindersEnabled
            ? NotificationCenter.weeklyLookbackFinding(cd.recent,
                today: NotificationCenter.weeklyLookbackEnd(DateTime.now()))
            : null,
        checkInDoneToday: await _checkInDoneToday(),
        medDefs: meds.defs,
        medDosesToday: meds.doses,
        armedTonight: _alarmArmedTonight,
        alarmExpectedTonight: alarmsExpectTonight(_alarms, DateTime.now()) ||
            _autoWakeExpectsTonight(DateTime.now()),
      );
      // The strap-buzz half of the medication reminder, off the SAME schedule
      // read the OS dose slots above were armed from — one read feeds both
      // surfaces. Three answers, matching the scheduler's own rule: the
      // switch OFF is an explicit choice and CLEARS the armed buzzes (a timer
      // left standing would buzz for doses the user has muted); a real
      // (possibly empty) schedule re-arms from it; only a FAILED read while
      // enabled preserves, because cancelling would disarm doses that are
      // still real.
      if (!prefs.medsEnabled) {
        _medBuzzer.configure(slotInstants: const []);
      } else if (meds.defs != null) {
        final instants = <DateTime>[];
        for (final s in NotificationCenter.medPromptSlots(
            prefs, meds.defs!, meds.doses)) {
          final at = NotificationCenter.medSlotInstant(s);
          if (at != null) instants.add(at);
        }
        _medBuzzer.configure(slotInstants: instants);
      }
      unawaited(armHabitReminders());
      // AI slots. The nightly sweep is armed only when today actually produced
      // a finding — see [_sweepHeadlineNow], which is also where the body of
      // that notification comes from.
      final ai = await AiPrefs.load();
      await NotificationCenter.instance.scheduleAiReminders(
        prefs,
        ai,
        aiConfigured: aiRemindersConfigured(coachConfig),
        lastNightDataReady: await _lastNightDataReady(cd.recent),
        bedtimeMinOfDay: _bedtimeTonight(cd),
        typicalWakeMinOfDay: cd.wakeMin,
        journalDoneToday: BriefingStore.journalDoneToday(journalSlotLogDay(
            ai, DateTime.now(), Prefs.logDayRollover,
            bedtimeMinOfDay: cd.bedtimeMin)),
        sweepHeadline: await _sweepHeadlineNow(),
      );
    } catch (e) {
      _log('[notify] schedule reminders skipped: $e');
    }
  }

  /// The resolved nightly-sweep slot (minutes from midnight), same value the
  /// notification and [_maybeGenerateBriefing] use.
  Future<int> eveningSlotMin() async => (await AiPrefs.load())
      .resolvedEveningMin(bedtimeMinOfDay: _bedtimeTonight(await _readCrossdaySummary()));

  /// The learned bedtime, moved to the alarm that ends the night ahead, if any:
  /// the reminders must name the time the screens show (`getInsights`). The
  /// bedtime guard and the morning brief keep the learned times.
  double? _bedtimeTonight(
      ({double? bedtimeMin, double? wakeMin, List<Map<String, dynamic>> recent})
          cd) {
    final bed = cd.bedtimeMin, wake = cd.wakeMin;
    final alarm = nextMorningAlarmMin(_alarms, DateTime.now());
    if (bed == null || wake == null || alarm == null) return bed;
    return bedtimeForAlarm(bed, wake, alarm);
  }

  /// The last [_readCrossdaySummary] and the `updated_at` it was parsed from.
  (
    int,
    ({double? bedtimeMin, double? wakeMin, List<Map<String, dynamic>> recent})
  )? _crossdaySummary;

  /// Everything the reminder scheduler needs from the crossday rollup, in ONE
  /// read: the Sleep Coach's recommended bedtime and typical wake (local
  /// minutes past midnight, or null when not yet learned) and the per-day
  /// `recent[]` rows the weekly lookback's finding summarizes. Read in one
  /// place because three schedules hang off it — check-in, wind-down, nightly
  /// sweep, weekly lookback — and a second copy of this parse is a second
  /// thing to get wrong.
  ///
  /// Parsed once per write of the rollup: the bedtime guard asks on every 30 s
  /// keep-alive tick until a bedtime is learned, and every stored burst asks
  /// again, while the bundle only changes when a derive lands.
  Future<
      ({double? bedtimeMin,
      double? wakeMin,
      List<Map<String, dynamic>> recent})> _readCrossdaySummary() async {
    try {
      final stamp = await LocalDb.baselineUpdatedAt('crossday');
      final memo = _crossdaySummary;
      if (stamp != null && memo != null && memo.$1 == stamp) return memo.$2;
      final cd = await LocalDb.baseline('crossday');
      final m = cd?['payload_json'];
      if (m is! String) {
        return (bedtimeMin: null, wakeMin: null, recent: const <Map<String, dynamic>>[]);
      }
      final j = jsonDecode(m);
      if (j is! Map) {
        return (bedtimeMin: null, wakeMin: null, recent: const <Map<String, dynamic>>[]);
      }
      final coach = (j['sleep_coach'] as Map?)?.cast<String, dynamic>();
      final bt = coach?['bedtime'];
      final v = bt is Map ? bt['value'] : null;
      final bedtime =
          (v is Map ? (v['bedtime_min_of_day'] as num?) : null)?.toDouble();
      final wk = coach?['wake'];
      final wv = wk is Map ? wk['value'] : null;
      final wake =
          (wv is Map ? (wv['wake_min_of_day'] as num?) : null)?.toDouble();
      // Same rows `DerivationEngine._runNotifications` consumes for the daily
      // exception — {date, rhr, unsettled, illness, anomaly, temp}.
      final rawRecent = j['recent'];
      final recent = <Map<String, dynamic>>[
        if (rawRecent is List)
          for (final r in rawRecent)
            if (r is Map) r.cast<String, dynamic>(),
      ];
      final summary = (bedtimeMin: bedtime, wakeMin: wake, recent: recent);
      final readAt = cd?['updated_at'];
      if (readAt is int) _crossdaySummary = (readAt, summary);
      return summary;
    } catch (_) {
      // No rollup → no learned bedtime/wake and an empty week: every consumer
      // has its own honest silence for that.
      return (bedtimeMin: null, wakeMin: null, recent: const <Map<String, dynamic>>[]);
    }
  }

  /// Whether data for the night that just ended has actually arrived: a synced
  /// band sample from TODAY (local day label), or — for sources that write
  /// derived days without raw samples, e.g. a cloud ring — a crossday row
  /// already derived for today. This is the morning briefing's arm gate: the
  /// notification promises last night's sleep, so it is armed only when that
  /// data exists. False on a read failure too — the next pass (sync
  /// completion, foreground resume) re-arms as soon as the data lands, and a
  /// silently missing briefing beats one the deep link cannot back.
  Future<bool> _lastNightDataReady(List<Map<String, dynamic>> recent) async {
    try {
      final today = todayLabel();
      // The crossday pipeline flags today's row `unsettled` while the night is
      // still settling — same rows the weekly lookback skips. A same-day band
      // sample is NOT sufficient while that row is unsettled: the overnight
      // is still building and the briefing cannot be generated yet.
      if (recent.isNotEmpty) {
        final last = recent.last;
        if (last['date'] == today && last['unsettled'] == true) return false;
      }
      // Query the DB first: the cached `lastSynced` is only refreshed at
      // startup and on wipe, so it can hold yesterday's sample and would hide
      // a freshly synced one from the `??` fallback. latestSample() is
      // primary-band only, so a peripheral sensor cannot unlock the briefing.
      final s = await LocalDb.latestSample() ?? lastSynced;
      if (s != null &&
          s.tsEpoch > 0 &&
          dayLabelOf(DateTime.fromMillisecondsSinceEpoch(s.tsEpoch * 1000)) ==
              today) {
        return true;
      }
      // Cloud sources without raw samples: a settled derived row for today.
      if (recent.isEmpty) return false;
      final last = recent.last;
      return last['date'] == today && last['unsettled'] != true;
    } catch (e) {
      _log('[notify] last-night data check skipped: $e');
      return false;
    }
  }

  /// Whether today's self-report is already written — the check-in prompt's
  /// "do not ask for something already logged" gate.
  ///
  /// NOT `BriefingStore.journalDoneToday()`: that flag is set by any journal
  /// save, and the check-in asks only about ratings. The rating rows are the
  /// truth here.
  /// NULL, NOT FALSE, when the journal could not be read. The scheduler reads
  /// `false` as "today is known to be unanswered" and arms the prompt on it —
  /// so a transient read failure asked a user who had already written their
  /// rating how their day was. Null is the answer it already has a branch for:
  /// leave the check-in exactly as it is and let the next pass decide.
  Future<bool?> _checkInDoneToday() async {
    try {
      // The CALENDAR date, not the current log day: this answer decides
      // whether tonight's prompt is armed, and tonight (evening, past the
      // rollover) belongs to today's date. Between midnight and the rollover
      // the log day is still yesterday, which is already rated, and reading
      // it cancelled a prompt for a day nobody had rated yet.
      return NotificationCenter.checkInDone(
          await LocalDb.journalMetricsForDay(dayLabelOf(DateTime.now())));
    } catch (_) {
      return null;
    }
  }

  /// The medication schedule + today's recorded doses. Two indexed reads, only
  /// on the path that will use them.
  ///
  /// NULL `defs` means UNREAD — the switch is off, or the read threw — and is
  /// not the same answer as an empty list, which means "this user has no
  /// medications". The scheduler cancels the armed doses on the second and
  /// preserves them on the first; returning `[]` for a failed read handed it
  /// the wrong one of those.
  Future<({List<MedDef>? defs, Map<String, Map<int, Map<String, Object?>>> doses})>
      _medScheduleToday(NotificationPrefs prefs) async {
    const empty = <String, Map<int, Map<String, Object?>>>{};
    if (!prefs.medsEnabled) return (defs: null, doses: empty);
    try {
      final db = await LocalDb.instance;
      return (
        defs: await MedDb.defs(db),
        doses: await MedDb.dosesForDay(db, todayLabel()),
      );
    } catch (_) {
      return (defs: null, doses: empty);
    }
  }

  String? _sweepHeadline;
  String _sweepDay = '';
  // Settings › Vitals only at the last scan: a flip invalidates the cached
  // headline, which may name a score.
  bool _sweepScores = true;
  int _lastSweepScanMs = 0;

  /// Today's strongest sweep finding, or null when nothing stands out — which
  /// is most days, and is the answer that keeps tonight's notification silent.
  ///
  /// Pure-Dart and offline: no model is involved in DECIDING there is something
  /// to say, only in phrasing it afterwards. Not run before midday (the day is
  /// not in yet) and at most hourly, because this sits on the foreground
  /// cadence path and it is seven trend queries.
  Future<String?> _sweepHeadlineNow({DateTime? now}) async {
    final r = repo;
    final at = now ?? DateTime.now();
    final day = todayLabel(at);
    final scores = !VitalsOnlyMode.instance.on;
    if (day != _sweepDay || scores != _sweepScores) {
      _sweepDay = day;
      _sweepScores = scores;
      _sweepHeadline = null;
      _lastSweepScanMs = 0;
    }
    if (r == null || at.hour < 12) return null;
    if (_lastSweepScanMs != 0 &&
        at.millisecondsSinceEpoch - _lastSweepScanMs < 60 * 60 * 1000) {
      return _sweepHeadline;
    }
    _lastSweepScanMs = at.millisecondsSinceEpoch;
    try {
      _sweepHeadline =
          sweepHeadline(sweepFindings(
              await collectSweepSeries(r, at, scores: scores)));
    } catch (e) {
      _log('[ai] sweep scan skipped: $e');
    }
    return _sweepHeadline;
  }

  void _log(String line) {
    debugPrint('[OpenStrap] $line');
    FileLog.write(line);
    logLines.insert(0, line);
    if (logLines.length > 200) logLines.removeLast();
  }

  /// `LocalDb.schemaHealth()` (real `PRAGMA integrity_check` + schema
  /// presence check) was previously fully implemented but never called
  /// anywhere in the app — corruption or schema drift could accumulate
  /// silently forever with nothing to notice it. Wired here: once at
  /// startup, and at most once per [_schemaHealthCheckInterval] thereafter
  /// via the existing foreground cadence (runCadenceChecks) so it doesn't
  /// need its own timer infrastructure. Best-effort, never blocks boot.
  static const Duration _schemaHealthCheckInterval = Duration(hours: 24);
  DateTime? _lastSchemaHealthCheckAt;

  /// When a check last passed. Persisted, or every cold start (iOS background
  /// relaunches included) reads the whole database again. Stored as
  /// `schemaVersion:epochMs` so an upgrade's migration is checked at once.
  static const _schemaHealthOkKey = 'db.health_ok';

  @visibleForTesting
  Future<void> debugCheckSchemaHealth() => _checkSchemaHealth();

  Future<void> _checkSchemaHealth({bool force = false}) async {
    final last = _lastSchemaHealthCheckAt;
    if (!force) {
      if (last != null &&
          DateTime.now().difference(last) < _schemaHealthCheckInterval) {
        return;
      }
      final ok = Prefs.getString(_schemaHealthOkKey, '').split(':');
      final age = DateTime.now().millisecondsSinceEpoch -
          (ok.first == '${LocalDb.schemaVersion}'
              ? int.tryParse(ok.last) ?? 0
              : 0);
      // A negative age is a clock that was set back: check again.
      if (age >= 0 && age < _schemaHealthCheckInterval.inMilliseconds) return;
    }
    _lastSchemaHealthCheckAt = DateTime.now();
    try {
      // The result is LOGGED, not stored: the field that used to hold it had
      // no reader, and a failing integrity check needs a human looking at the
      // log, not a widget nobody built.
      final health = await LocalDb.schemaHealth();
      if (health['ok'] != true) {
        _log('[db] schemaHealth FAILED: $health');
      } else {
        // Only a pass is stamped: a failure or a killed run checks again.
        await Prefs.setStringAcked(_schemaHealthOkKey,
            '${LocalDb.schemaVersion}:${DateTime.now().millisecondsSinceEpoch}');
      }
    } catch (e) {
      _log('[db] schemaHealth check skipped: $e');
    }
  }

  void bumpInsights() => _deriveCoordinator.bumpInsights();

  /// Called when the app goes to the background.
  ///
  /// iOS keeps an app alive in the background ONLY while it holds an active BLE
  /// connection with a subscribed characteristic (UIBackgroundModes: bluetooth-central).
  /// So we DELIBERATELY keep the live CONNECTION up here instead of
  /// disconnecting — but not the live STREAMS. The 1 Hz realtime-HR stream
  /// used to be held purely so iOS would resume us once a second; that was
  /// ~86,400 wakes a day and most of a day's battery. Now the band is asked
  /// to prompt us every [kIosBackgroundPromptIntervalSeconds] (its
  /// HIGH_FREQ_SYNC mode); each prompt event resumes the process, the engine
  /// drains the flash, and the process suspends again.
  ///
  /// We still own the band, so the restore central must NOT arm a competing connect.
  /// `BleRestoreManager` is armed only as a RECOVERY path if the connection actually
  /// drops (band out of range / app jettisoned) — see [_onEngineState] / [_armRecovery].
  ///
  /// On Android the Edge Tracking foreground service keeps the process + connection alive.
  Future<void> pauseForBackground() {
    _derive.trimForBackground();
    return _sync.pauseForBackground();
  }

  void resumeDerivationRetention() => _derive.resumeFromBackground();
  void handleMemoryPressure() => _derive.handleMemoryPressure();

  /// A feature session (workout, breathing, ECG capture) is running — the
  /// "nothing else in flight" bar the one-off VACUUM waits for. ECG matters
  /// here specifically: a VACUUM takes an exclusive DB lock and rewrites the
  /// whole file, and an ECG capture in progress is actively writing captured
  /// packets — the two must never overlap.
  bool get _liveSessionActive =>
      activeWorkout != null ||
      breathingActive ||
      breathingWindowOpen ||
      (_ecg?.isCapturing ?? false);

  /// A screen that displays the live heart rate is on screen: own the HR
  /// stream while it is. Pair with [releaseLiveHrView] in `dispose`.
  void retainLiveHrView() => _liveStreamController.retainLiveHrView();

  void releaseLiveHrView() => _liveStreamController.releaseLiveHrView();

  /// A bounded feature watching live HR (stay-awake, back-to-sleep, bedtime
  /// guard, recovery check). Pair retain with release.
  void retainHrHold() => _liveStreamController.retainHrHold();
  void releaseHrHold() => _liveStreamController.releaseHrHold();

  /// A bounded movement-sampling window is open (IMU-only owner). Driven by the
  /// step-calibration routine (which needs the live count as feedback), and in
  /// future by a validated movement-reminder scheduler. See
  /// [LiveStreamController.setMovementSamplingWindow] for why the reminder
  /// preference itself must not hold this.
  ///
  /// Opening it is an explicit user action that needs the 100 Hz stream, like
  /// a workout start, so it also clears the sticky radio fallback, which would
  /// otherwise mask this owner and leave the count at 0.
  void setMovementSamplingWindow(bool active) {
    final opening = active && !_liveOwners().movementSampling;
    _liveStreamController.setMovementSamplingWindow(active);
    if (opening) unawaited(engine.clearRadioFallbackAndReconcile());
  }

  LiveStreamOwners _liveOwners() => _liveStreamController.owners;

  // Historical singles only now (live frames go through _onLiveFrame and are
  // never persisted). Just write the raw record (+ optional decoded sample).
  Future<void> _onRecord(Sample? sample, RawRecord raw) async {
    if (_resetting || _replacingBand) return; // candidate is not the primary yet
    final ts = raw.recTs ?? sample?.tsEpoch;
    // AFTER the write, and gated on the write SAYING it wrote. `_lastRecTs` is
    // the DATA EDGE — what is banked — and it only ever moves forward, so
    // advancing it first meant a failed insert advertised a record the
    // database does not hold, for the rest of the process. Now surfaced on
    // Home ("Synced through …"), where claiming data we do not have is the one
    // thing the line must not do. `insertRecord` returns false rather than
    // throwing if it ever stops committing; today it can only return true or
    // throw, and reading the result costs nothing to keep that honest.
    final inserted = await LocalDb.insertRecord(raw, sample);
    if (inserted && ts != null && ts > 0 && ts > (_lastRecTs ?? 0)) {
      _lastRecTs = ts;
    }
  }

  // Ephemeral live high-rate frame (0x28/0x2B/0x33) — NOT persisted. The
  // breathing session taps the RR-bearing frames (0x28 compact HR, 0x2B R10)
  // into its in-memory buffer. Cheap-bounded; cleared at each session start.
  void _onLiveFrame(int pt, String hex, int? recTs) {
    // NOTE: deliberately do NOT advance _lastRecTs from live frames. Live frames
    // (0x28/0x2B/0x33) are ephemeral and NEVER persisted, and they carry the
    // CURRENT wall-clock time — so bumping _lastRecTs here pinned the "last data"
    // label to "now" while the app was connected, hiding whether the overnight
    // HISTORICAL backlog had actually synced. "Last data" must reflect the newest
    // STORED record (the data edge), which only _onRecord advances.
    // `breathingWindowOpen` is the quiet window either side of the
    // paced block — the same buffer, held open across the pacing's own start
    // and stop so a "before" and an "after" exist at all.
    // A 0x2B envelope also carries gen5 Maverick's rev-21 100 Hz IMU record
    // (byte[1] != 10) — realtimeRr already yields no beats from it, but it
    // should not occupy the breathing R-R buffer at all (edge#286).
    // Checked last: isR10Record parses the whole frame's hex.
    if ((breathingActive || breathingWindowOpen) &&
        (pt == 0x28 || (pt == 0x2B && proto.isR10Record(hex)))) {
      _breathingController.tapFrame(hex);
    }
    // LIVE STEP COUNTER. Gen4: dedicated 0x33 IMU (~10 frames/s × 10 samples)
    // is preferred; full R10 (0x2B) is only a fallback when 0x33 isn't flowing.
    // Gen5 Maverick: live IMU is 0x2B (rec 0x15, 100 Hz planar) — see
    // protocol's frameAccelForBand. Once gen4 0x33 is seen we ignore 0x2B to avoid
    // double-counting the same motion from two stream formats.
    if (pt == 0x33) {
      _imuStreamSeen = true;
      final f = _safeFrameAccel(hex);
      if (f != null) {
        _ingestLiveMags(f);
        _trackCoverage(recTs);
        _feedReps(f);
      }
    } else if (pt == 0x2B && !_imuStreamSeen) {
      // Gen5 Maverick live IMU is 0x2B (100 Hz planar), not top-level 0x33.
      final f = _safeFrameAccel(hex);
      if (f != null) {
        _ingestLiveMags(f);
        _trackCoverage(recTs);
        _feedReps(f);
      }
    }
  }

  // ── rep counting (strength sessions, opt-in) ────────────────────────────────
  RepSession? _repSession; // non-null only while the strength screen counts
  void Function(int reps)? _onReps;
  String? _repKey;

  @visibleForTesting
  bool get debugCountingReps => _repSession != null;

  /// What was being counted when a stop tore the workout down.
  (LiveWorkoutState, String, void Function(int reps)?)? _repsHeld;

  /// Start a fresh count for [exerciseKey], reporting each finished set to
  /// [onReps]. Stops counting when the key is null or unsupported, or the
  /// setting is off. Any half-received set is dropped either way.
  void countReps(String? exerciseKey, void Function(int reps)? onReps) {
    final on = countRepsEnabled &&
        onReps != null &&
        kRepCountExercises.contains(exerciseKey);
    _repsHeld = null;
    _onReps = on ? onReps : null;
    _repKey = on ? exerciseKey : null;
    _repSession = on ? RepSession() : null;
    _liveStreamController.setRepCounting(on);
  }

  void _feedReps(proto.ImuFrame f) {
    final session = _repSession;
    final xs = f.xs, ys = f.ys, zs = f.zs;
    if (session == null || xs == null || ys == null || zs == null) return;
    // Nothing done while paused counts, not even once it is resumed.
    // The same once a stop has begun: the end time is already taken.
    if (LiveDraft.current?.pausedAt != null || _workoutController.stopping) {
      return session.reset();
    }
    // Raw counts to g.
    List<double> g(List<double> raw) => [for (final v in raw) v / 4096];
    final set = session.add(g(xs), g(ys), g(zs),
        nowMs: DateTime.now().millisecondsSinceEpoch);
    if (set != null) _onReps?.call(set.reps);
  }

  proto.ImuFrame? _safeFrameAccel(String hex) {
    try {
      // Gen5 Maverick live IMU is 0x2B; gen4 stays on frameAccel (0x33 / R10).
      // protocol's gen5 path abstains unless the record is the IMU buffer.
      // A 0x33 frame can only be gen4's, so it skips the gen5 attempt, which
      // would parse the same hex a second time.
      return hex.startsWith('33')
          ? proto.frameAccel(hex)
          : proto.frameAccelForBand(hex);
    } catch (_) {
      return null;
    }
  }

  // ── live pedometer (foreground 100 Hz R10 accel) ────────────────────────────
  // Real step counting via the LOCKED AN-2554 pedometer (analytics `pedometer`),
  // the same algorithm + ×1.11 gain the backend calibrated on a 100-step walk.
  // AN-2554's gain was calibrated on PER-MINUTE contiguous signals, so we count
  // in 60 s chunks: each full minute is committed into `_committedRaw`, and the
  // still-filling partial minute is re-counted each frame for a live readout.
  // AN-2554's CONFIRM=8 regularity gate reads 0 at rest (rejects fidgeting).
  final List<double> _magMin = []; // current minute's magnitude signal
  int _committedRaw = 0; // raw (pre-gain) steps from completed minutes
  bool _imuStreamSeen = false; // prefer the 0x33 IMU stream once it appears
  static const int _minuteSamples = 6000; // 60 s @ 100 Hz — calibration chunk
  int _lastWalkMs = 0; // last time steps were accumulated
  int _lastProneMs = 0; // last time the wrist was in a flat/typing posture
  int _lastLiveUiNotifyMs = 0;
  // The band's record timestamp on the FIRST live frame of this session — the
  // ANCHOR, and only the anchor. It keeps every span this session banks in the
  // same base as `decoded_onehz.rec_ts` (what `coverageWindowsOverlapping`
  // compares against). It is never a duration: in practice every live frame of
  // a session repeats the same `recTs`, so its own extent is 0. Duration comes
  // from what we ingested — see [_bandTsAt].
  //
  // The session-END record timestamp used to be tracked alongside it, for the
  // hull [deriveLiveCoverageWindow] built. Nothing reads a hull any more.
  int? _liveCoverStartTs;
  int? _liveFirstIngestMs; // phone clock at the first ingested live frame
  int? _liveLastIngestMs; // …and at the last one
  void _trackCoverage(int? recTs) {
    if (recTs == null || recTs <= 0) return;
    _liveCoverStartTs ??= recTs;
  }

  /// The spans of THIS session in which the pedometer actually counted — what
  /// gets banked, one `live_coverage` row each. See [GaitRuns]: a session hull
  /// says "a live link was up", which is not a step measurement and is not
  /// something a source ladder can rank.
  final GaitRuns _gaitRuns = GaitRuns();

  /// The reset generation the buffered [_gaitRuns] were first collected under.
  /// Finalization must judge them by THIS, not by the generation current when
  /// it happens to run: a reset between collection and finalization would
  /// otherwise be invisible and a deleted session's steps could be banked back.
  int? _gaitRunsGeneration;

  /// Admitted calibration runs for the live 100 Hz pedometer, cached per
  /// session.
  ///
  /// Lazily loaded rather than fetched per banked run: the fit reads the WHOLE
  /// run history, and a session banks a handful of runs, so a query per run
  /// would be a query per walk for an answer that cannot change mid-session.
  ///
  /// The calibration screen MUST call [invalidateLiveStepCalibration] once it has
  /// saved, or a walk that started before the save would bank with the old gain.
  List<StepCalibrationRun>? _liveStepCalibration;

  /// Bumped by every invalidation. A load that started before an invalidation
  /// must not put its result back: the calibration screen saves while a banked
  /// walk may already have triggered a read, and a stale list restored after the
  /// save would have every later walk fit the previous gain.
  int _liveStepCalibrationGeneration = 0;

  @visibleForTesting
  Future<List<StepCalibrationRun>> Function()? debugReadLiveStepCalibration;

  Future<List<StepCalibrationRun>> _liveStepCalibrationRuns() async {
    while (true) {
      final cached = _liveStepCalibration;
      if (cached != null) return cached;
      final generation = _liveStepCalibrationGeneration;
      final rows = await (debugReadLiveStepCalibration?.call() ??
          LocalDb.liveStepCalibrationRuns());
      // Invalidated while the read was in flight: these rows may predate the
      // save that invalidated them, so read again rather than hand the caller
      // the previous calibration.
      if (generation != _liveStepCalibrationGeneration) continue;
      return _liveStepCalibration = rows;
    }
  }

  /// Drop the cached fit so the next banked run uses a newly saved calibration.
  /// Also called after a database import, which merges calibration rows in
  /// without this process knowing.
  void invalidateLiveStepCalibration() {
    _liveStepCalibration = null;
    _liveStepCalibrationGeneration++;
  }

  /// Map a phone-clock instant onto the BAND's record-time base, the base
  /// `live_coverage` rows live in.
  ///
  /// Same rule [deriveLiveCoverageWindow] uses: the band's first record
  /// timestamp is the ANCHOR (it places the session on the band's timeline),
  /// the phone clock supplies the DURATION (the band repeats one record
  /// timestamp for a whole live session, so it cannot). Null before anything
  /// has been ingested — there is no session to place.
  int? _bandTsAt(int nowMs) {
    final first = _liveFirstIngestMs;
    if (first == null) return null;
    final band = _liveCoverStartTs;
    final anchor = (band != null && band > 0) ? band : first ~/ 1000;
    return anchor + (nowMs - first) ~/ 1000;
  }

  /// Record one completed pedometer chunk — [samples] of signal that finished
  /// arriving at [endMs] (phone clock) and produced [rawSteps].
  void _addGaitChunk(int endMs, int samples, int rawSteps) {
    if (rawSteps <= 0 || samples <= 0) return;
    final endTs = _bandTsAt(endMs);
    final floorTs = _bandTsAt(_liveFirstIngestMs ?? endMs);
    if (endTs == null || floorTs == null) return;
    _gaitRunsGeneration ??= ResetGate.generation;
    _gaitRuns.addChunk(
      endTs: endTs,
      // The chunk covers the time it SAMPLED, not the wall time it took to
      // dribble in over a flaky link — see live_step_runs.dart.
      seconds: (samples / kLiveSampleRateHz).round(),
      rawSteps: rawSteps,
      floorTs: floorTs,
    );
  }

  /// Steps counted on the live 100 Hz stream this connected session. Used for
  /// cadence calibration. 0 when not streaming.
  ///
  /// This used to read "(real, gain-applied)". It is NOT, and cannot be:
  /// `_committedRaw` holds "raw (pre-gain) steps from completed minutes" and
  /// `ana.pedometer` returns "Raw count — no calibration gain". Corrected rather
  /// than left standing, because the calibration reads this value and depends on
  /// it being raw.
  ///
  /// The still-filling partial minute is dropped once the stream has been
  /// MEASURED below [kMinLiveSampleRateHz] — a count off a stream that slow is
  /// 60-90% short, so it is absent rather than wrong.
  ///
  /// ponytail: the rate used here is the last COMPLETED chunk's, so the first
  /// minute of a too-slow session can still show a live readout before the
  /// first measurement lands. It is never banked (the commit path measures its
  /// own chunk, below). Measure the partial too only if a rate that low is ever
  /// seen on real hardware.
  int get _liveRaw {
    if (_magMin.isEmpty) return _committedRaw;
    final hz = _liveHz;
    if (hz != null && hz < kMinLiveSampleRateHz) return _committedRaw;
    return _committedRaw + ana.pedometer(_magMin);
  }

  /// The strap's live RAW step count for this connected session — what the
  /// calibration screen shows while the wearer walks.
  ///
  /// PUBLIC AND RAW ON PURPOSE. The screen's whole job is to show the gap
  /// between what the wearer counted and what the band saw, and that gap IS the
  /// correction. Applying the gain here would hide the answer behind the number
  /// being calibrated, and at the moment of calibration the gain is the thing
  /// the wearer is trying to change.
  int get liveStrapRawSteps => _liveRaw;

  // ── the two safety gates on this tier — see live_step_runs.dart ────────────
  /// Phone-clock instant the current chunk's first sample arrived AFTER, i.e.
  /// the previous frame's arrival. The span from here to the frame that
  /// completes the chunk is exactly the wall time those samples took.
  int? _chunkStartMs;

  /// The partial minute was dropped because the stream stopped, so the next
  /// frame starts a fresh chunk clock at its own arrival: the previous frame's
  /// arrival is before the pause and would put the pause into the chunk's span.
  bool _chunkAfterGap = false;

  /// Measured samples/second of the last completed chunk. Null until one
  /// completes — nothing has been measured yet.
  double? _liveHz;
  bool _liveHzLogged = false;

  /// Set when the last completed chunk was refused for running under the floor.
  bool _liveTooSlow = false;

  /// Why the strap contributed no steps right now, or null when it did.
  ///
  /// Never a number and never a zero: both gates make a window ABSENT, and this
  /// is the sentence that says which one did it. A workout screen or a per-day
  /// source view reads this instead of drawing a bare dash.
  String? get liveStepsAbsentReason {
    final t = activeWorkout?.type;
    if (t != null && !isGaitStepType(t)) {
      return 'Steps are only counted from the strap while you are on foot — '
          'a wrist counts arm rhythm as strides. Your phone covers these '
          'minutes.';
    }
    if (_liveTooSlow) {
      final hz = _liveHz;
      final rate = hz == null
          ? ''
          : ' (${hz.toStringAsFixed(0)} Hz, needs '
              '${kMinLiveSampleRateHz.toStringAsFixed(0)})';
      return 'The strap sent motion too slowly to count steps$rate.';
    }
    return null;
  }

  // The session-total getter that used to feed persistence is gone with the
  // session-hull row it wrote. What persists is per-run now ([_bankGaitRuns]),
  // and the gain is applied there; a second, session-level application was
  // exactly the silent x1.23 this path should not be able to express.

  int? get workoutStepsMeasured => _workoutController.workoutStepsMeasured;

  /// Whether the sensors are still recording a stopped workout's tail.
  @visibleForTesting
  bool get strapTailRunning => _workoutController.strapTailRunning;

  /// How long a stopped workout's sensors stay armed; a test shortens it.
  @visibleForTesting
  Duration get strapTailFor => _workoutController.strapTailFor;
  @visibleForTesting
  set strapTailFor(Duration d) => _workoutController.strapTailFor = d;

  /// Asks for the derive that reads a banked tail.
  @visibleForTesting
  void Function() get onStrapTailBanked =>
      _workoutController.onStrapTailBanked;
  @visibleForTesting
  set onStrapTailBanked(void Function() f) =>
      _workoutController.onStrapTailBanked = f;

  void _ingestLiveMags(proto.ImuFrame f) =>
      _ingestLiveMagsAt(f, DateTime.now().millisecondsSinceEpoch);

  // `nowMs` is passed in (rather than read here) so the coverage bookkeeping
  // this method feeds is drivable from a test without a fake clock.
  void _ingestLiveMagsAt(proto.ImuFrame f, int nowMs) {
    final mags = f.mags;
    if (mags.isEmpty) return;
    // `e` is this frame's 1 Hz-equivalent ENMO (mean |a| − 1 g), read below by
    // the stillness nudge and the posture check. Computed for EVERY frame:
    // those two are about wear and movement, not about steps, so neither gate
    // below may switch them off. It no longer feeds a cadence calibration —
    // that was deleted along with the 1 Hz step estimator that was its only
    // consumer (kAlgoVersion v55).
    var magSum = 0.0;
    for (final m in mags) {
      magSum += m;
    }
    final e = (magSum / mags.length) - 1.0;

    // GATE 1 — gait activities only. See kGaitStepTypeKeys. No active session
    // is countable (passive wear is the case the ladder was built for); a
    // session that is not locomotion on foot is not.
    final w = activeWorkout;
    if (w == null || isGaitStepType(w.type)) {
      // Survives `_resetLivePedometer()` through WorkoutController.
      if (w != null) _workoutController.noteWorkoutSample(nowMs);
      // The chunk's clock starts at the PREVIOUS frame's arrival (this one is
      // when its samples landed), so the span measured at commit is exactly the
      // wall time this chunk's samples took. `_liveLastIngestMs` is still the
      // previous frame here — it is advanced below.
      final lastIngest = _liveLastIngestMs;
      if (lastIngest != null && nowMs - lastIngest > kLiveImuGapMs) {
        _magMin.clear();
        _chunkStartMs = null;
        _chunkAfterGap = true;
      }
      if (_chunkStartMs == null) {
        _chunkStartMs = _chunkAfterGap ? nowMs : (_liveLastIngestMs ?? nowMs);
        _chunkAfterGap = false;
      }
      // Append this frame's |a|(g) samples (gravity INCLUDED — AN-2554's
      // dynamic threshold rides the ~1 g baseline).
      _magMin.addAll(mags);
    } else if (_magMin.isNotEmpty) {
      // Drop the partial minute rather than splice non-gait signal onto gait
      // signal and count the seam. Up to 60 s of real walking is lost at the
      // moment a non-gait session starts; absent beats a fabricated seam, and
      // the pedometer re-seeds `dynVal` from each chunk's own mean anyway.
      _magMin.clear();
      _chunkStartMs = null;
    }
    // Phone-clock extent of the ingested stream — the only observation that
    // reports how long this session actually ran (the band's record timestamp
    // typically repeats). Used as a DURATION only; see [_bandTsAt].
    _liveFirstIngestMs ??= nowMs;
    if (_liveLastIngestMs == null || nowMs > _liveLastIngestMs!) {
      _liveLastIngestMs = nowMs;
    }
    // Any real movement pushes the "Time to move" nudge back out. 0.02 g over
    // baseline is clearly dynamic movement, not resting jitter. (The posture
    // nudge is the sibling below, and keys off `_lastWalkMs` instead.)
    if (e > 0.02) {
      unawaited(_rescheduleStillnessNudge(nowMs));
    }

    // Feature 3: Live Posture Tracking (detect desk-job pronation)
    // Only trust orientation when not highly dynamic (e < 0.05).
    if (e.abs() < 0.05 && f.ys != null && f.zs != null && f.ys!.isNotEmpty) {
      final my = f.ys!.reduce((a, b) => a + b) / f.ys!.length;
      final mz = f.zs!.reduce((a, b) => a + b) / f.zs!.length;
      final rollDeg = math.atan2(my, mz) * 180.0 / math.pi;
      if (rollDeg.abs() > 135) {
        _lastProneMs = nowMs; // flat wrist / typing posture
      }
    }

    // Commit each completed minute into the raw total (matches the gain's
    // per-minute calibration), then keep counting the next partial minute.
    var committedThisTick = false;
    while (_magMin.length >= _minuteSamples) {
      final minute = _magMin.sublist(0, _minuteSamples);
      _magMin.removeRange(0, _minuteSamples);
      // GATE 2 — the MEASURED rate of the samples in this chunk, not
      // kLiveSampleRateHz. See achievedSampleRateHz / kMinLiveSampleRateHz.
      final hz = achievedSampleRateHz(_minuteSamples, _chunkStartMs, nowMs);
      _chunkStartMs = nowMs;
      if (hz != null) {
        _liveHz = hz;
        if (!_liveHzLogged) {
          _liveHzLogged = true;
          // The number STEPS_ALGO §5 says is documented nowhere. Once per
          // connected session, so it finally gets recorded somewhere.
          _log(
            '[steps] live IMU measured ${hz.toStringAsFixed(1)} Hz '
            '(floor ${kMinLiveSampleRateHz.toStringAsFixed(0)} Hz)',
          );
        }
      }
      _liveTooSlow = hz == null || hz < kMinLiveSampleRateHz;
      if (_liveTooSlow) {
        // ABSENT, never zero: nothing committed, nothing banked, no minute
        // handed to sessionCadenceSpm. `liveStepsAbsentReason` says why.
        continue;
      }
      final before = _committedRaw;
      final minuteSteps = ana.pedometer(minute);
      _committedRaw += minuteSteps;
      if (_committedRaw > before) _lastWalkMs = nowMs;
      // A counting minute is a COVERED minute; a silent one is not, and does
      // not extend the run in progress. This is what keeps a 20-minute walk
      // inside a ten-hour connected session from claiming ten hours.
      _addGaitChunk(nowMs, _minuteSamples, minuteSteps);
      // A completed chunk is exactly 60 s, so its count is a steps-per-minute
      // reading — session cadence is a summary of these, not a second decode.
      // Workout-scoped: gen4's R10 is live-only, so there is no 24/7 cadence.
      _workoutController.addWorkoutMinuteSteps(minuteSteps);
      committedThisTick = true;
    }
    // Checkpoint once a minute (only on an actual commit, not every frame) so
    // a killed process doesn't lose the whole session — only whatever hasn't
    // completed a minute yet. See _recoverOrphanedLiveSession.
    if (committedThisTick) unawaited(_checkpointLiveSession());
    if (nowMs - _lastLiveUiNotifyMs >= 1000) {
      _lastLiveUiNotifyMs = nowMs;
      notifyListeners(); // live readout re-counts the partial minute on read
    }
  }

  /// Drops the partially filled minute and its clock when the last owner lets
  /// go of the IMU stream, so the next owner's baseline and its first chunk
  /// start clean. Not while a workout is counting (that minute is the
  /// workout's) and not while another owner keeps the stream running (the
  /// minute is still filling).
  void discardLivePartialMinute() {
    if (activeWorkout != null || engine.imuStreamWanted) return;
    _magMin.clear();
    _chunkStartMs = null;
    _chunkAfterGap = true;
  }

  /// Reset the live step counter for a fresh connected session.
  ///
  /// This zeroes the connection-lifetime raw counter (`_liveRaw`). If a
  /// workout is active, its raw base was snapshotted from a *previous*
  /// (now-stale) `_liveRaw` value — left untouched, `workoutStepsMeasured` would
  /// compute a negative delta on the next BLE disconnect/reconnect blip,
  /// clamp to 0, and visibly reset the walk's step count instead of counting
  /// monotonically. Rebase it here so the already-accrued workout steps
  /// carry through the reset.
  void _resetLivePedometer() {
    _workoutController.rebaseWorkoutSteps();
    _magMin.clear();
    _committedRaw = 0;
    _lastLiveUiNotifyMs = 0;
    _imuStreamSeen = false;
    // The measured rate is a property of THIS link — a reconnect must re-measure
    // rather than carry a verdict (or a "too slow" note) across the gap.
    _chunkStartMs = null;
    _chunkAfterGap = false;
    _liveHz = null;
    _liveHzLogged = false;
    _liveTooSlow = false;
    _liveCoverStartTs = null;
    _liveFirstIngestMs = null;
    _liveLastIngestMs = null;
    _gaitRuns.clear();
    _gaitRunsGeneration = null;
  }

  /// End-of-session: bank the REAL 100 Hz step spans into `live_coverage`.
  ///
  /// ONE ROW PER GAIT RUN, not one per session. The single row this replaces
  /// spanned the whole connected hull, so it claimed the still hours between
  /// two walks as measured coverage — see live_step_runs.dart for the
  /// measurement off the owner's own export that killed it.
  ///
  /// No cadence calibration any more — its only consumer was the deleted 1 Hz
  /// `dailyStepEstimate` (see kAlgoVersion v55).
  Future<void> _finalizeLivePedometer() async {
    // The still-filling partial minute is real signal that was about to be
    // discarded: count it over the time it actually sampled — but only if that
    // time says it arrived fast enough to count (GATE 2). The tail has its own
    // measurable span, so it is measured on its own rather than inheriting the
    // last chunk's rate.
    final tailHz = achievedSampleRateHz(
      _magMin.length,
      _chunkStartMs,
      _liveLastIngestMs,
    );
    if (_magMin.isNotEmpty &&
        _liveLastIngestMs != null &&
        tailHz != null &&
        tailHz >= kMinLiveSampleRateHz) {
      _addGaitChunk(_liveLastIngestMs!, _magMin.length, ana.pedometer(_magMin));
    }
    final runs = _gaitRuns.runs;
    // Collected under this generation, not the one current now (see
    // [_gaitRunsGeneration]). Nothing collected: nothing to bank either way.
    final resetGeneration = _gaitRunsGeneration ?? ResetGate.generation;
    _resetLivePedometer();
    // CLAIM(orphan-checkpoint-preserved): no live runs means nothing was banked;
    // retain a killed session's checkpoint for recovery after the next connect.
    if (runs.isEmpty) return;
    try {
      await _bankGaitRuns(runs, resetGeneration: resetGeneration);
    } catch (_) {
      // Reset cancelled this session; disconnect finalization is unawaited.
      if (!ResetGate.changedSince(resetGeneration)) rethrow;
      return;
    }
    if (ResetGate.changedSince(resetGeneration)) return;
    // The session ended cleanly and is now durably recorded — the checkpoint
    // that would otherwise let a killed-process session recover is no longer
    // needed.
    await _clearLiveSessionCheckpoint();
  }

  /// Persist [runs] as `live_coverage` rows under the STRAP source.
  ///
  /// The step trim is applied HERE, and on the checkpoint path ONLY through the
  /// same [creditedStepsForRun] call — the runs carry the raw count exactly as
  /// `pedometer()` returns it, and this is the daily-sum layer `calcSteps`
  /// documents as the gain's home. Two formulas, or one formula applied at both
  /// ends, is the silent x1.23 this method's history records; one shared
  /// function with one factor per run is the invariant that prevents it.
  Future<void> _bankGaitRuns(List<LiveStepRun> runs,
      {required int resetGeneration}) async {
    if (runs.isEmpty) return;
    final calibration = await _liveStepCalibrationRuns();
    for (final run in runs) {
      // ONE factor per run. When the wearer has calibrated a family this file
      // uses THAT gain; otherwise it is exactly the shipped `StepParams.gain`
      // this line used before, to the digit. The two are never multiplied —
      // multiplying them is the silent x1.23 this method's docstring records.
      final steps = creditedStepsForRun(
        rawSteps: run.rawSteps,
        seconds: run.seconds,
        runs: calibration,
        fallbackGain: ana.StepParams.gain,
      );
      if (steps <= 0) continue;
      // Per RUN, so a walk either side of midnight lands on the right days
      // instead of both going to whichever day the session started on.
      final day = dayLabelOf(
        DateTime.fromMillisecondsSinceEpoch(run.startTs * 1000),
      );
      await LocalDb.addLiveCoverage(
        run.startTs,
        run.endTs,
        steps,
        day,
        source: kStepSourceStrap,
        resetGeneration: resetGeneration,
      );
      // AGENTS.md §4.7 — the other two callers of `addLiveCoverage` are
      // enumerated here so this capability cannot be wired into one path and
      // forgotten in the rest:
      //   * `_recoverOrphanedLiveSessionOnce` (below) banks a checkpoint's
      //     numbers VERBATIM, and that checkpoint is written through this same
      //     `creditedStepsForRun`, so it carries the calibration too.
      //   * `lib/import/noop_ingest.dart` banks another app's exported step
      //     runs. Those are the vendor's own counts, already measured by a
      //     device that is not this strap's pedometer, so this calibration must
      //     NOT be applied to them — the gain describes our counter's residual,
      //     not theirs.
    }
  }

  // Whatever accrued via _committedRaw/_magMin between minute-commits is
  // in-memory ONLY — if the OS kills the app (backgrounded walk, phone
  // reboot) mid-session, none of it was ever going to reach
  // _finalizeLivePedometer, so it just vanished with no trace and no
  // fallback (the 1 Hz estimator only backfills minutes a coverage row
  // says are UNCOVERED). Checkpoint the committed total once a minute so
  // the next session start can recover it instead of losing it outright.
  static const String _kLiveSessionCheckpoint = 'live_session_checkpoint';

  Future<void> _checkpointLiveSession() async {
    if (_gaitRuns.isEmpty) return;
    // The runs were collected under THEIR generation, not the one current now:
    // a reset that began or finished since must not have its deleted steps
    // written back (and recovered after the next connect). Refused up front
    // and again after the reads below.
    final resetGeneration = _gaitRunsGeneration ?? ResetGate.generation;
    if (ResetGate.changedSince(resetGeneration)) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final calibration = await _liveStepCalibrationRuns();
      if (ResetGate.changedSince(resetGeneration)) return;
      await prefs.setString(
        _kLiveSessionCheckpoint,
        // Runs are stored gain-applied, i.e. exactly the numbers
        // [_bankGaitRuns] would have written — recovery banks them verbatim, so
        // this path has one gain application too. Rewritten whole each minute
        // (the open run keeps growing), never appended to.
        jsonEncode({
          'runs': [
            for (final r in _gaitRuns.runs)
              [
                r.startTs,
                r.endTs,
                // The SAME single application as [_bankGaitRuns], because
                // recovery banks these numbers verbatim. A second formula here
                // would be a second application of the gain.
                creditedStepsForRun(
                  rawSteps: r.rawSteps,
                  seconds: r.seconds,
                  runs: calibration,
                  fallbackGain: ana.StepParams.gain,
                ),
              ],
          ],
        }),
      );
    } catch (e) {
      _log('[steps] checkpoint skipped: $e');
    }
  }

  Future<void> _clearLiveSessionCheckpoint() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kLiveSessionCheckpoint);
    } catch (_) {
      // best-effort
    }
  }

  /// Recover a checkpoint left behind by a session that never reached
  /// [_finalizeLivePedometer] (the process was killed, not a clean
  /// disconnect) — folds the committed steps into `live_coverage` just like
  /// a normal session end, so a killed background walk doesn't just vanish.
  /// Call this BEFORE starting a fresh session ([_resetLivePedometer]).
  /// Single-flight: two entry points can now call this (openSession's full
  /// connect and the background cold-launch branch). Interleaving them would
  /// let both read the checkpoint before either removed it, and
  /// `live_coverage` is an append-only SUM with no window uniqueness — the
  /// duplicate would silently inflate the day's real steps.
  Future<void>? _orphanRecovery;

  Future<void> _recoverOrphanedLiveSession() =>
      _orphanRecovery ??= _recoverOrphanedLiveSessionOnce().whenComplete(() {
        _orphanRecovery = null;
      });

  /// Every disconnect's banking so far. Recovery waits for it: a quick reconnect
  /// could otherwise bank the checkpoint of a session still being banked.
  Future<void>? _liveFinalize;

  /// [banking], and [earlier] over as well, however that one ended.
  static Future<void> _bankedWith(
      Future<void>? earlier, Future<void> banking) async {
    try {
      await banking;
    } finally {
      try {
        await earlier;
      } catch (_) {}
    }
  }

  Future<void> _recoverOrphanedLiveSessionOnce() async {
    final resetGeneration = ResetGate.generation;
    try {
      await _liveFinalize;
    } catch (_) {
      // Banking failed: the checkpoint is what is left of it.
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_kLiveSessionCheckpoint);
      if (raw == null || raw.isEmpty) return;
      // Durable-FIRST, like everywhere else in this codebase (commit-before-ACK
      // is the same rule): the checkpoint is only dropped once its steps are
      // banked, so a kill anywhere in here re-runs the recovery rather than
      // losing the bout. Replay is safe because of the coverage-window check
      // below and because this method is single-flight. The one exception is a
      // checkpoint that can never be recovered — dropped immediately so it
      // can't be retried on every single connect forever.
      Future<void> drop() => prefs.remove(_kLiveSessionCheckpoint);
      final m = jsonDecode(raw);
      if (m is! Map) return await drop();
      // `runs` is the current shape. A checkpoint written by the PREVIOUS build
      // carries a single session-hull window instead; it is recovered as one
      // run, through the derivation that wrote it, so an in-flight walk is not
      // lost to the upgrade.
      final spans = <List<int>>[];
      final storedRuns = m['runs'];
      if (storedRuns is List) {
        for (final r in storedRuns) {
          if (r is! List || r.length < 3) continue;
          final s = (r[0] as num).toInt();
          final e = (r[1] as num).toInt();
          final n = (r[2] as num).toInt();
          if (n > 0 && e > s) spans.add([s, e, n]);
        }
      } else {
        final steps = (m['steps'] as num?)?.toInt() ?? 0;
        final startTs = (m['cover_start_ts'] as num?)?.toInt();
        final endTs = (m['cover_end_ts'] as num?)?.toInt();
        if (steps > 0 && startTs != null && endTs != null && endTs > startTs) {
          final window = deriveLiveCoverageWindow(
            steps: steps,
            samples100Hz: (m['samples'] as num?)?.toInt() ?? 0,
            bandStartTs: startTs,
            bandEndTs: endTs,
            firstIngestMs: (m['first_ingest_ms'] as num?)?.toInt(),
            lastIngestMs: (m['last_ingest_ms'] as num?)?.toInt(),
          );
          if (window != null) spans.add([window.startTs, window.endTs, steps]);
        }
      }
      if (spans.isEmpty) return await drop();
      var recovered = 0;
      for (final s in spans) {
        // The clean-shutdown path writes coverage BEFORE clearing the
        // checkpoint, so a kill in that gap leaves a checkpoint whose runs are
        // already banked — and `live_coverage` has no uniqueness on the window,
        // so replaying it would silently inflate the day. Skip what is already
        // recorded.
        if (await LocalDb.hasLiveCoverageWindow(s[0], s[1],
            source: kStepSourceStrap)) {
          continue;
        }
        final day = dayLabelOf(
          DateTime.fromMillisecondsSinceEpoch(s[0] * 1000),
        );
        await LocalDb.addLiveCoverage(
          s[0],
          s[1],
          s[2],
          day,
          source: kStepSourceStrap,
          resetGeneration: resetGeneration,
        );
        recovered += s[2];
      }
      await drop();
      if (recovered == 0) {
        _log('[steps] orphan checkpoint already banked — not re-adding');
      } else {
        _log('[steps] recovered $recovered orphaned step(s) '
            'from a killed session');
      }
    } catch (e) {
      _log('[steps] orphan recovery skipped: $e');
    }
  }

  /// "Charge it now or lose tonight" — the one battery warning that is about
  /// DATA rather than about the battery.
  ///
  /// A band that dies at 03:00 costs the whole night: no nocturnal HRV, no
  /// stages, no recovery score in the morning, and a hole in the rolling
  /// baselines that quietly degrades baseline-relative metrics for days. The
  /// band has been reporting battery every few minutes and we have been
  /// persisting it all along, so the drain rate needed to see this coming was
  /// already on disk.
  ///
  /// Deliberately conservative. It fires only in the evening run-up to bedtime
  /// (while there is still time to act), only when the projection actually
  /// lands under the reserve, and never on an abstention — an unknown rate must
  /// stay silent, because the user can always read the battery number
  /// themselves and a false "you're fine" is worse than no message at all.
  Future<void> _maybeWarnOvernightBattery() async {
    try {
      final now = DateTime.now();
      final last = _lastBatteryForecastAt;
      if (last != null && now.difference(last) < const Duration(minutes: 15)) {
        return;
      }
      // Clock-only pre-gate: this runs off _onEngineState, which fires ~1 Hz
      // during live HR — and the 15-min stamp above is (deliberately) written
      // only once the evening-window check passes, so outside the window every
      // tick fell through to the prefs load below. One check per wall-clock
      // minute is plenty; the first tick of a minute still runs the full path,
      // so the first evening forecast is delayed by <1 min at most.
      final gateMin = now.hour * 60 + now.minute;
      if (gateMin == _lastForecastGateMin) return;
      _lastForecastGateMin = gateMin;

      final prefs = await NotificationPrefs.load();
      final nowMin = now.hour * 60 + now.minute;
      if (!BatteryForecaster.inEveningWindow(nowMin, prefs.quietStartMin)) {
        return;
      }
      // Stamped only once the cheap checks have PASSED, so the throttle governs
      // the expensive work (a few hundred rows off `band_battery`) rather than
      // the clock check. Stamping earlier meant a tick that arrived just before
      // the evening window opened would push the first real forecast back by up
      // to another 15 minutes for no reason.
      _lastBatteryForecastAt = now;

      final rows = await LocalDb.recentBandBatterySamples(limit: 400);
      final samples = <BatterySample>[
        for (final r in rows)
          if (r['battery_pct'] != null && r['ts'] != null)
            BatterySample(
              tsSec: (r['ts'] as num).toInt(),
              pct: (r['battery_pct'] as num).toDouble(),
              charging: (r['charging'] as num?)?.toInt() == 1,
            ),
      ];

      const forecaster = BatteryForecaster();
      final wakeAt = BatteryForecaster.nextWakeTime(now, prefs.quietEndMin);
      final f = forecaster.forecast(samples: samples, now: now, wakeAt: wakeAt);
      if (!forecaster.willNotSurvive(f)) return;

      final day = todayLabel(
        BatteryForecaster.eveningDay(now, prefs.quietStartMin),
      );
      await NotificationCenter.instance.emit(
        NotificationEvent(
          dedupeKey: '$day:battery_overnight',
          category: NotifCategory.device,
          title: 'Charge your strap before bed',
          body: BatteryForecaster.describe(f, wakeAt: wakeAt),
          date: day,
          route: '/profile',
        ),
        // This runs off the BLE state pipeline, which is headless on both
        // platforms — the same reason DeviceAlerts' sink passes false. An OS
        // authorization prompt with no foreground scene to show it in is a
        // prompt the user never sees and cannot answer.
        allowPermissionPrompt: false,
      );
    } catch (e) {
      // A forecast is a nicety; it must never take down the state update that
      // carries the actual band data.
      _log('[battery-forecast] skipped: $e');
    }
  }

  /// The last readings the live stream delivered, newest last.
  ///
  /// Lives here rather than in the widget that draws it: `lib/ui2` is
  /// presentation, and a `Timer.periodic` inside a card is both a design-system
  /// violation (see the ungated-Duration rule) and a trace that resets every
  /// time the screen is opened. The engine already pushes state at about 1 Hz
  /// while streaming, so appending here is the natural sampling point.
  static const int liveHrTraceMax = 90;

  /// A RECORD PER SAMPLE, not a bare bpm. Two devices streaming at once is two
  /// signals, and a flat `List<int>` drew them as one line with one headline
  /// (final-plan §5.2). The `deviceId` is what lets the card show exactly ONE
  /// device's trace — never a merge, never an average, never two traces on one
  /// card.
  ///
  /// STILL NEVER PERSISTED (invariant 1). RAM, capped at [liveHrTraceMax] PER
  /// DEVICE.
  final List<({int at, int hr, String deviceId})> _liveHrTrace = [];

  /// Last delivered stamp PER DEVICE — what the old scalar was always trying
  /// to be. Two devices reporting in the same second are two samples; one
  /// device reporting the same stamp twice is one.
  final Map<String, int> _liveHrTraceAt = {};

  /// The last stamp each device had when its trace was cleared. The engine
  /// keeps its last reading across a drop, so the next state tick would
  /// otherwise re-append that pre-drop sample to the new session.
  final Map<String, int> _liveHrClearedAt = {};

  /// One-shot, re-armed by every sample; see [_appendLiveHr].
  Timer? _liveHrStaleTimer;

  /// One device's recent readings, newest last, bpm only — the shape
  /// `LiveHrCard` already draws. Null [deviceId] means [liveHrDeviceId], the
  /// device the priority order says wins.
  List<int> liveHrTrace([String? deviceId]) {
    final id = deviceId ?? liveHrDeviceId;
    if (id == null) return const [];
    return [for (final e in _liveHrTrace) if (e.deviceId == id) e.hr];
  }

  /// Bumped on every appended sample. A `select` on the trace's LENGTH stops
  /// firing the moment the buffer is full — length is pinned at
  /// [liveHrTraceMax] from then on — so a card watching length would draw the
  /// first 90 readings and then freeze while the numbers kept arriving. This is
  /// the thing that actually changes.
  int liveHrTraceRev = 0;

  /// The devices' priority order for `hr1Hz`, highest first. Loaded once and
  /// refreshed with the device rows — a `signal_priority` row changes only when
  /// the user changes it, which is the same reason `_sensors` does not poll.
  List<String> _hrPriority = const [];

  bool _isStreaming(String id) {
    final at = _liveHrTraceAt[id];
    return at != null &&
        DateTime.now().millisecondsSinceEpoch - at <= liveHrMaxAge.inMilliseconds;
  }

  /// THE DEVICE WHOSE LIVE TRACE IS SHOWN, or null when nothing is streaming.
  ///
  /// The resolver's rule — exclusive ownership — applied to the live axis. Not
  /// merged, not averaged, not interleaved. Resolved from [_hrPriority] against
  /// the in-memory dedupe map, so it costs no query and works while the app is
  /// mid-stream with no derived day in sight.
  String? get liveHrDeviceId {
    final override = _liveHrDeviceOverride;
    if (override != null && _isLive(override)) return override;
    for (final id in _hrPriority) {
      if (_isLive(id)) return id;
    }
    // No priority row for any streaming device: fall through to the physics
    // ladder, which is precedence rule 3 (final-plan §4.5). `rankSources`
    // already answers it and needs no table.
    for (final s in rankSources(liveSources(this))) {
      final id = s.isBand ? LocalDb.kPrimaryDeviceId : s.deviceId;
      if (id != null && _isLive(id)) return id;
    }
    return null;
  }

  /// Streaming, and not a workout sensor whose flag is off. Rule R6: a
  /// flag-off strap is never the live device, so it scores nothing in a
  /// workout (peak, zones, strain, calories all read [liveHr]).
  bool _isLive(String id) =>
      _isStreaming(id) &&
      !(id == _hrsTraceId &&
          !LocalDb.sessionSensorSources.contains(kBleHrs.id)) &&
      !(id == _pmdTraceId &&
          !LocalDb.sessionSensorSources.contains(kPolarPmd.id));

  /// TWO OR MORE DEVICES HAVE DELIVERED A LIVE READING INSIDE [liveHrMaxAge]
  /// — i.e. are streaming, not merely paired.
  ///
  /// Read off the in-memory dedupe map, which is the only place that knows.
  /// No query, and nothing persisted (invariant 1).
  /// A flag-off strap is not counted ([_isLive]): its pill would set an
  /// override [liveHrDeviceId] refuses, a tap that does nothing.
  bool get liveHrMultiDevice {
    if (_liveHrTraceAt.length < 2) return false;
    var live = 0;
    for (final id in _liveHrTraceAt.keys) {
      if (_isLive(id) && ++live >= 2) return true;
    }
    return false;
  }

  /// Whether the card's pill may switch to [id] ([_isLive]).
  bool liveHrSelectable(String id) => _isLive(id);

  /// The user's tap on the card's pill. Session-only and deliberately NOT
  /// persisted: it is "show me the other one for a moment", not a preference.
  /// A preference is `signal_priority`, and the way to set one is the metric
  /// screen's "Prefer this device" or the priority editor.
  String? _liveHrDeviceOverride;
  void showLiveHrFrom(String? deviceId) {
    final before = liveHrDeviceId;
    _liveHrDeviceOverride = deviceId;
    if (liveHrDeviceId != before) _hrAlert.breakHold();
    liveHrTraceRev++; // the card watches this, not the map
    notifyListeners();
  }

  /// ONE SAMPLE PER DELIVERED READING PER DEVICE. Keyed on (device, stamp):
  /// keyed on the stamp alone, a second band reporting in the same second was
  /// dropped and which one survived depended on notification arrival order.
  ///
  /// The ONE way a reading enters the trace, whichever radio delivered it —
  /// the band's engine state or a `HrsLink` sensor's notifier. A second
  /// append path is a second dedupe rule, and the pair of them is what makes
  /// `liveHrMultiDevice` disagree with the chart. Returns true when it took
  /// the sample, i.e. when a listener has something new to draw.
  bool _appendLiveHr(String deviceId, int? hr, int? at) {
    if (hr == null || hr <= 0) _hrAlertTick(deviceId, missing: true);
    if (hr == null ||
        hr <= 0 ||
        at == null ||
        at == _liveHrTraceAt[deviceId] ||
        at == _liveHrClearedAt[deviceId]) {
      return false;
    }
    _liveHrTraceAt[deviceId] = at;
    // A stream that stalls sends nothing to rebuild on, so say when the last
    // reading stops being live.
    _liveHrStaleTimer?.cancel();
    _liveHrStaleTimer =
        Timer(liveHrMaxAge + const Duration(seconds: 1), notifyListeners);
    _liveHrTrace.add((at: at, hr: hr, deviceId: deviceId));
    _hrAlertTick(deviceId);
    // The cap is PER DEVICE, so a second band cannot evict the first band's
    // trace by streaming faster.
    // ponytail: reverse scan is O(n) at n <= 90 * devices, once per
    // delivered reading (~1 Hz). A per-device ring buffer is the upgrade if
    // a device count ever makes that matter, which two bands does not.
    var n = 0;
    for (var i = _liveHrTrace.length - 1; i >= 0; i--) {
      if (_liveHrTrace[i].deviceId != deviceId) continue;
      if (++n > liveHrTraceMax) {
        _liveHrTrace.removeAt(i);
        break;
      }
    }
    liveHrTraceRev++;
    return true;
  }

  /// Forget one device's live trace. A dropped link ends a session; the next
  /// one is not a continuation of it, and splicing the two draws a line across
  /// a gap that never happened.
  bool _clearLiveHrTrace(String deviceId) {
    if (!_liveHrTraceAt.containsKey(deviceId)) return false;
    _liveHrTrace.removeWhere((e) => e.deviceId == deviceId);
    _hrAlertTick(deviceId, missing: true);
    _liveHrClearedAt[deviceId] = _liveHrTraceAt.remove(deviceId)!;
    liveHrTraceRev++;
    return true;
  }

  /// The HRS sensor whose samples are in the trace right now. Remembered
  /// because [HrsLink.disarm] drops its host BEFORE it clears the reading, so
  /// the disarm tick cannot name the device it is ending.
  String? _hrsTraceId;

  /// Same as [_hrsTraceId], for the second notify-class sensor. Both can be
  /// armed at once (`kMaxConcurrentSecondaryLinks` is 2), each keyed under
  /// its own `device_id` in `_liveHrTrace`, so one trace id each is enough —
  /// no shared state between the two listeners.
  String? _pmdTraceId;

  /// A paired heart-rate sensor's reading, into the SAME trace the band's
  /// engine state feeds.
  ///
  /// Without this the multi-device live axis is structurally dead in
  /// production: `_onEngineState` only ever runs for the primary band, so
  /// `_liveHrTraceAt` never held a second key, `liveHrMultiDevice` was always
  /// false and `liveHrDeviceId` could never name the strap that was actually
  /// measuring. NOT a second persistence path — nothing here writes; the
  /// sensor's own rows are banked by `BandHost` (invariant 1 unchanged).
  ///
  /// Oura is deliberately absent: the ring has no live link and delivers no
  /// live reading at all, so it has nothing to select between.
  void _onHrsReading() {
    if (_disposed) return;
    final r = HrsLink.instance.reading.value;
    final id = HrsLink.instance.deviceId ?? _hrsTraceId;
    if (id == null) return;
    if (r == null) {
      // Disarmed. Same rule as the band's disconnect below.
      _hrsTraceId = null;
      if (_clearLiveHrTrace(id)) notifyListeners();
      return;
    }
    // `HrsReading()` with no bpm is the armed-but-searching state, not a
    // measurement — it is never billed as one.
    _hrsTraceId = id;
    final atSec = r.atSec ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (_appendLiveHr(id, r.bpm, atSec * 1000)) notifyListeners();
  }

  /// Same wiring as [_onHrsReading], for `PolarPmdLink` — a second, parallel
  /// live-reading source, not a widening of the first (see that link's own
  /// doc). Without this a Polar sensor's PPI-derived beats arm/disarm the
  /// link but never reach `liveHr`, workout zones, or the live trace.
  void _onPmdReading() {
    if (_disposed) return;
    final r = PolarPmdLink.instance.reading.value;
    final id = PolarPmdLink.instance.deviceId ?? _pmdTraceId;
    if (id == null) return;
    if (r == null) {
      _pmdTraceId = null;
      if (_clearLiveHrTrace(id)) notifyListeners();
      return;
    }
    _pmdTraceId = id;
    final atSec = r.atSec ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (_appendLiveHr(id, r.bpm, atSec * 1000)) notifyListeners();
  }

  void _onEngineState(String deviceId, DeviceState s) {
    if (_resetting || _replacingBand) return; // candidate is not the primary yet
    _appendLiveHr(deviceId, s.liveHr, s.liveHrAt);
    // Bank the name the moment the band says it, so it survives the
    // disconnect. Written through `cleanDeviceLabel` for the same reason the
    // BLE side reads through it: a garbled response must never become the
    // remembered name. Change-gated on the RAW value first (same pattern as
    // _widgetBattName below): this handler fires ~1 Hz during live HR, and
    // cleanDeviceLabel's regex work per tick is pure waste when the name
    // hasn't moved.
    // WHICH band this is, the moment the link says so — service discovery is
    // the only place it is ever known, and `_persistPaired` runs before any
    // session exists. Without this `device.adapter_id` (schema 49) is
    // structurally blank for everyone who paired once, and every per-family
    // metric abstains for a reason that is our bookkeeping, not the band's.
    // Change-gated: this handler fires ~1 Hz during live HR.
    if (!_pairingInProgress &&
        s.generation != null && s.generation != _lastSeenGeneration) {
      _lastSeenGeneration = s.generation;
      unawaited(LocalDb.upsertDevice(adapterId: s.generation));
    }
    if (s.strapName != _lastSeenStrapNameRaw) {
      _lastSeenStrapNameRaw = s.strapName;
      final nm = cleanDeviceLabel(s.strapName);
      if (nm != null && nm != Prefs.getString(_kStrapName, '')) {
        Prefs.setString(_kStrapName, nm);
      }
    }
    if (s.hrBroadcast != null) {
      final key = _hrBroadcastPrefKey;
      if (key != null && s.hrBroadcast != Prefs.getBool(key, false)) {
        unawaited(Prefs.setBoolAcked(key, s.hrBroadcast!));
      }
    }
    // Battery-low / charging OS notifications (edge-triggered + de-duped inside).
    _deviceAlerts.onDeviceState(
      batteryPct: s.batteryPct,
      charging: s.charging,
      chargingTs: s.chargingTs,
    );
    final roundedPct = s.batteryPct?.round();
    if (roundedPct != _storedBatteryPct ||
        s.charging != _storedBatteryCharging ||
        s.wristOn != _storedBatteryWristOn) {
      _storedBatteryPct = roundedPct;
      _storedBatteryCharging = s.charging;
      _storedBatteryWristOn = s.wristOn;
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      unawaited(
        LocalDb.insertBandBatterySample(
          ts: nowSec,
          // `_onEngineState` drives the PRIMARY band's engine, so this is the
          // real originating device, not a placeholder.
          deviceId: LocalDb.kPrimaryDeviceId,
          batteryPct: roundedPct?.toDouble(),
          charging: s.charging,
          wristOn: s.wristOn,
          source: 'device_state',
        ),
      );
    }
    // A fresh battery reading is exactly when the overnight forecast is worth
    // re-running — and only then, so this costs nothing on idle ticks.
    unawaited(_maybeWarnOvernightBattery());
    // Heal a stale/garbled persisted serial: once the band reports a clean serial
    // (HELLO body, fixed offset), persist it so the disconnected display stops
    // showing any old "?*" junk left by a previous build. HEAL ONLY — see
    // [healedPairing]: this must never CREATE a pairing.
    final healed = healedPairing(paired, s.serial);
    if (healed != null) {
      paired = healed;
      unawaited(PairedDevice.save(healed.remoteId, healed.serial,
          generation: s.generation, onlyIfPaired: true));
    }
    // Pin the discovered generation onto the pairing record (HEAL ONLY — same
    // rule as the serial above: never CREATE a pairing here). A known-device
    // reconnect skips scanning, and the official gen5 connect order differs
    // before discovery, so the next connect needs this persisted hint.
    final p = paired;
    if (p != null &&
        (s.generation == 'gen4' || s.generation == 'gen5') &&
        s.generation != p.generation) {
      paired =
          PairedDevice(p.remoteId, p.serial, generation: s.generation);
      unawaited(
          PairedDevice.save(p.remoteId, p.serial,
              generation: s.generation, onlyIfPaired: true));
    }
    // WHOOP MG identity, remembered per serial so the ECG entry survives a
    // disconnect. Set only from a positive revision-1 MAVERICK hello — never
    // from the family, the name or a command's acceptance.
    final mgSerial = paired?.serial;
    if (!pairedIsMaverick && engine.isMaverick && mgSerial != null) {
      pairedIsMaverick = true;
      unawaited(_ecgGuard.rememberMaverick(mgSerial));
    }
    // Keep the lock-screen Band Battery widget current — when it changed, or
    // on a heartbeat while connected so a reading that sits still (100% on
    // the charger overnight) doesn't age into "last known".
    // No reading yet (every launch starts that way) leaves the last known
    // level up; only [_clearBatteryWidget] takes it down.
    final now = DateTime.now();
    if (roundedPct != null &&
        (roundedPct != _widgetBattPct ||
            s.charging != _widgetBattCharging ||
            s.strapName != _widgetBattName ||
            WidgetService.batteryHeartbeatDue(
              _widgetBattAt,
              now,
              connected: s.connection == 'connected',
            ))) {
      _widgetBattAt = now;
      _widgetBattPct = roundedPct;
      _widgetBattCharging = s.charging;
      _widgetBattName = s.strapName;
      unawaited(
        WidgetService.pushBattery(roundedPct, s.charging, s.strapName),
      );
    }
    if (_prevConn != 'disconnected' && s.connection == 'disconnected') {
      // Live stream ended → bank this bout's step window into `live_coverage`
      // and reset the counter. (No cadence calibration is involved: it was
      // removed with the 1 Hz step estimator at v55/v56.)
      unawaited(_liveFinalize =
          _bankedWith(_liveFinalize, _finalizeLivePedometer()));
      // A new connection is a new live-HR session: without this the trace
      // buffer spliced readings from before the drop (or from a previously
      // paired band) onto the next session's chart as one continuous line.
      // THIS device only — a second device's trace is a separate session.
      _clearLiveHrTrace(deviceId);
      _sync.onLinkDropped();
      _repSession?.reset(); // half a set, however soon the band is back
    }
    if (_prevConn != 'connected' && s.connection == 'connected') {
      // A Tasker BUZZ_STRAP that arrived while disconnected/dead only gets a
      // bounded wait inside _checkPendingTaskerBuzz (called from _init()) —
      // if that timed out before this connection landed, nothing else was
      // going to retry it before a full process restart (see PR #89 review).
      // Re-check on every fresh "became connected" transition instead; the
      // method no-ops instantly if nothing's pending, and is single-flight
      // guarded against overlapping with its own in-progress wait.
      unawaited(_checkPendingTaskerBuzz());
    }
    _prevConn = s.connection;
    notifyListeners();
  }

  // ── pairing (LOCAL only) ────────────────────────────────────────────────────
  /// [remoteId] / [generation]: only the band the user chose ([BleEngine.scan]).
  Future<BluetoothDevice?> scanForBand({String? remoteId, String? generation}) =>
      engine.scan(remoteId: remoteId, generation: generation);

  /// True on iOS 18+, where pairing must go through the AccessorySetupKit picker so
  /// the band is provisioned for iOS-26 background relaunch (TN3115). False on Android
  /// and iOS < 18 — those use the service-filtered scan flow ([scanForBand]/[pairWith]).
  Future<bool> accessorySetupSupported() => AccessorySetup.isSupported();

  /// iOS 18+ pairing: show the ASK picker, persist the provisioned band by its
  /// CoreBluetooth UUID (== flutter_blue_plus remoteId) AFTER a working bootstrap,
  /// then open the session. Throws if setup fails. The picker is skipped (returns
  /// the known id) if a WHOOP is already provisioned via ASK.
  Future<void> pairViaAccessorySetup({String? serial}) async {
    final remoteId = await AccessorySetup.showPicker();
    // CRITICAL ORDERING: the ASK picker has now provisioned the accessory. Only NOW is it
    // safe for the native restore central (BleRestoreManager) to exist — it was deferred
    // at launch on a fresh install so showPicker could run with no CBCentralManager alive.
    // Create it here, BEFORE _persistPaired → openSession touches flutter_blue_plus.
    await IosBleRestore.provisioned(remoteId);
    await _persistPaired(remoteId, serial);
  }

  Future<void> pairWith(BluetoothDevice d, {String? serial}) async {
    await _persistPaired(d.remoteId.str, serial);
  }

  /// AppState owns the replacement lifetime and cancellation epoch.
  bool _replacingBand = false;
  bool _replacementPickerInProgress = false;
  int _pairingEpoch = 0;
  bool _pairingInProgress = false;

  /// Substitute the native approval-retirement transport in lock tests.
  @visibleForTesting
  Future<void> Function(String remoteId)? debugRetireBandApproval;

  /// Test hook: replaces the read-back of the identity a replacement just
  /// saved, so a failing read after a successful save can be exercised.
  @visibleForTesting
  Future<PairedDevice?> Function()? debugLoadPaired;

  /// Test hook: runs right after the picker's accessory was provisioned, so a
  /// forget can be made to land inside that await.
  @visibleForTesting
  Future<void> Function()? debugAfterReplacementProvisioned;

  /// Verify and save the replacement before retiring the old phone approval.
  /// A failed attempt keeps the old pairing and attempts to reconnect it.
  Future<void> replaceWith(BluetoothDevice d) =>
      _persistPaired(d.remoteId.str, null, replacing: true);

  /// The system sheet chooses the replacement on iOS 18+. The tapped scan
  /// identity is not enforced by ASK. Picker errors retain the old pairing.
  Future<void> replaceViaAccessorySetup() async {
    if (_pairingInProgress || _replacementPickerInProgress) {
      throw StateError('Pairing is already in progress.');
    }
    final old = paired;
    if (old == null) throw StateError('There is no band to replace.');
    final epoch = _pairingEpoch;
    _replacementPickerInProgress = true;
    try {
      await IosBleRestore.releaseCentralForPicker();
      final id = await AccessorySetup.showPicker(addAnother: true);
      if (epoch != _pairingEpoch || paired?.remoteId != old.remoteId) {
        throw StateError('The current pairing changed.');
      }
      await IosBleRestore.provisioned(id);
      await debugAfterReplacementProvisioned?.call();
      // The provisioning await can outlive a forget/reset that started after
      // the check above. _persistPaired captures the CURRENT epoch as its own,
      // so a stale picker result would otherwise enter replacement, and its
      // save could recreate the pairing the user just cancelled.
      if (epoch != _pairingEpoch || paired?.remoteId != old.remoteId) {
        throw StateError('The current pairing changed.');
      }
      _replacementPickerInProgress = false;
      await _persistPaired(id, null, replacing: true);
    } finally {
      _replacementPickerInProgress = false;
      // A dismissed/refused picker must not leave background restore disabled.
      final current = paired;
      if (current != null) await IosBleRestore.provisioned(current.remoteId);
    }
  }

  /// The band the Band Battery widget describes is no longer ours.
  void _clearBatteryWidget() {
    _widgetBattPct = -1;
    unawaited(WidgetService.pushBattery(null, null, null));
  }

  /// Forget what the link knows about the band it was on, so a new bootstrap
  /// starts clean. The remembered strap name is a separate, persisted thing:
  /// it is also what the old band is shown under while it is still the paired
  /// one, so a replacement that has not committed must leave it alone.
  void _resetBandIdentity({bool clearSavedName = true}) {
    _clearLiveHrTrace(LocalDb.kPrimaryDeviceId);
    device.reset();
    _deviceAlerts.forgetBand();
    pairedIsMaverick = false;
    _lastSeenGeneration = null;
    _lastSeenStrapNameRaw = null;
    if (clearSavedName) Prefs.setString(_kStrapName, '');
  }

  Future<void> _persistPaired(String remoteId, String? serial,
      {bool replacing = false}) async {
    if (_pairingInProgress || _replacementPickerInProgress) {
      throw StateError('Pairing is already in progress.');
    }
    final existing = paired;
    final existingIsMaverick = pairedIsMaverick;
    if (existing != null && !replacing) {
      if (existing.remoteId != remoteId) {
        throw Exception('Forget the current band before pairing another.');
      }
      await openSession();
      if (!engine.isConnected) throw Exception('Connection setup did not complete.');
      return;
    }
    if (replacing && existing == null) throw StateError('There is no band to replace.');
    if (replacing && existing!.remoteId == remoteId) {
      throw const SameBandSelectedException();
    }
    final epoch = _pairingEpoch;
    // A reset empties the store without bumping the pairing epoch (only forget
    // does), and lowers the gate once it is done. Capture the generation too,
    // or a save that was queued behind a finished reset writes into the
    // emptied store and resurrects a pairing.
    final resetGen = ResetGate.generation;
    _pairingInProgress = true;
    _replacingBand = replacing;
    var committed = false;
    var started = false;
    // The device state, bond refusals included, is the candidate's from here.
    var candidateState = false;
    try {
      // The primary peripheral must never also hold a secondary connection. A
      // candidate that is already a workout sensor here would be saved as the
      // primary with its secondary row and link still alive, and the sensor
      // link would reconnect the same peripheral. Refuse before anything starts.
      if (replacing &&
          (await LocalDb.deviceRows()).any((r) =>
              r['remote_id'] == remoteId &&
              r['id'] != LocalDb.kPrimaryDeviceId)) {
        throw Exception(
            'That device is already paired as a sensor. Forget it there first.');
      }
      final confirmed = await _sync.connectForPairing(
        PairedDevice(remoteId, serial),
        replacingRemoteId: replacing ? existing?.remoteId : null,
        onStarted: () => started = true,
        beforeDisconnect: () async {
          final epoch = alarmEpoch;
          // Out of reach: it still holds the alarm, so the epoch stays. If the
          // replacement fails, its next connect needs it to send a cancel.
          if (!isConnected || epoch == null) return;
          if (await _cancelAlarmOnBand()) {
            await _clearArmedAlarmState();
          } else {
            await (await SharedPreferences.getInstance())
                .setInt('alarm_resend_epoch', epoch);
          }
        },
        prepare: replacing ? () async {
          // Replacement suppresses disconnect callbacks; bank the old band's
          // still-filling minute before the new session clears its pedometer.
          await _finalizeLivePedometer();
          _resetBandIdentity(clearSavedName: false);
          candidateState = true;
        } : null,
        confirm: () async {
          // Only READY proves we can talk to this band. Until then neither
          // the persisted record nor isPaired may advance onboarding. Save
          // the identity THIS bootstrap discovered, not a stale device hint.
          if (epoch != _pairingEpoch || ResetGate.changedSince(resetGen)) {
            throw StateError('Pairing was cancelled.');
          }
          if (replacing) {
            // CLAIM(alarm-band-ownership): bind legacy epochs before switching
            // identity, so a failed remove cannot arm the replacement on paper.
            final prefs = await SharedPreferences.getInstance();
            if (!await bindAlarmEpochToBand(prefs, existing!.remoteId)) {
              throw StateError('Could not preserve alarm ownership.');
            }
          }
          // The ownership write above can outlive a completed forget/reset;
          // PairedDevice must not start a new save after that cancellation.
          if (epoch != _pairingEpoch || ResetGate.changedSince(resetGen)) {
            throw StateError('Pairing was cancelled.');
          }
          await PairedDevice.save(remoteId, serial ?? device.serial,
              generation: device.generation);
          if (epoch != _pairingEpoch || ResetGate.changedSince(resetGen)) {
            throw StateError('Pairing was cancelled.');
          }
          // `save` returned, so the new band is durable. A failed read-back
          // must not be mistaken for a failed save: the catch below would
          // reconnect the OLD band while storage already names the new one,
          // and the next launch would disagree with this process. Publish
          // what was just written instead.
          final savedSerial = cleanDeviceLabel(serial ?? device.serial);
          final savedGeneration = device.generation;
          PairedDevice? reloaded;
          var reloadFailed = false;
          try {
            reloaded = await (debugLoadPaired ?? PairedDevice.load)();
          } catch (e) {
            reloadFailed = true;
            _log('Paired band saved, but reading it back failed: $e');
          }
          paired = reloadFailed
              ? PairedDevice(remoteId, savedSerial,
                  generation: (savedGeneration == 'gen4' ||
                          savedGeneration == 'gen5')
                      ? savedGeneration
                      : null)
              : reloaded;
          committed = paired?.remoteId == remoteId;
          // The old band's name belongs to the old band; the new one banks
          // its own as soon as it reports it.
          if (committed && replacing) {
            Prefs.setString(_kStrapName, '');
            _clearBatteryWidget();
            // An epoch confirms the OLD physical band, never the replacement.
            // Clear persistence before openSession can reload it and skip SET.
            await _clearArmedAlarmState();
            await _clearAutoWakePlan();
          }
        },
      );
      if (!confirmed) {
        final blocker = engine.bluetoothBlocker;
        if (blocker != null) throw BleUnavailableException(blocker);
        // Said here: the rollback below wipes the count before the screen can
        // read it.
        if (candidateState && device.bondRefusals > 0) {
          throw Exception('The band refused the bond.');
        }
        throw Exception('Connection setup did not complete.');
      }
      if (replacing && committed) {
        // CLAIM(pairing-retirement-lock): retirement can revoke approval; a
        // second replacement must wait until both native calls finish.
        await IosBleRestore.disarmOne(existing!.remoteId);
        await (debugRetireBandApproval?.call(existing.remoteId) ??
            AccessorySetup.removeBand(existing.remoteId));
      }
    } catch (error, stack) {
      // PairedDevice.save rolls back its transaction and preference mirror.
      // Only reconnect while the old pairing still owns this attempt.
      if (replacing && started && !committed && epoch == _pairingEpoch &&
          paired?.remoteId == existing?.remoteId) {
        _replacingBand = false;
        _resetBandIdentity(clearSavedName: false);
        pairedIsMaverick = existingIsMaverick;
        try {
          await IosBleRestore.provisioned(existing!.remoteId);
          // As below: the user can leave during the connect.
          await openSession(
              foreground: WidgetsBinding.instance.lifecycleState !=
                  AppLifecycleState.paused);
        } catch (restoreError) {
          _log('Replacement failed; old band is still paired: $restoreError');
        }
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      _replacingBand = false;
      _pairingInProgress = false;
    }
    if (replacing && committed) _onEngineState(LocalDb.kPrimaryDeviceId, device);
    // Now that there's a band to alert about, ask for notification permission
    // (a natural moment; battery/charging alerts depend on it). Best-effort.
    unawaited(NotificationService.instance.ensurePermission());
    // Android: associate the band with CompanionDeviceManager (one-time system
    // dialog) so the OS lets us restart the tracking service from the
    // background and — API 31+ — relaunches us when the band appears.
    // Fire-and-forget: logging happens inside; pairing must never block on it.
    unawaited(AndroidBackground.associateCompanion(remoteId));
    notifyListeners();
    // The user can leave during the connect; no second pause arrives after this.
    await openSession(
        foreground: WidgetsBinding.instance.lifecycleState !=
            AppLifecycleState.paused);
  }

  // ── Android background keep-alive (battery-optimization exemption) ──────────
  /// Whether the app is exempt from battery optimizations (always true on iOS).
  Future<bool?> isIgnoringBatteryOptimizations() =>
      AndroidBackground.isIgnoringBatteryOptimizations();

  /// Fire the system "ignore battery optimizations" request dialog (Android).
  Future<void> requestIgnoreBatteryOptimizations() =>
      AndroidBackground.requestIgnoreBatteryOptimizations();

  /// True when this device's OEM (Xiaomi/Huawei/Honor/Oppo/Vivo/OnePlus) is
  /// known to gate background survival behind an extra autostart/protected-
  /// apps allowlist the stock battery-optimization exemption doesn't cover.
  /// Always false on iOS.
  Future<bool> needsOemAutostartSettings() =>
      AndroidBackground.needsOemAutostartSettings();

  /// Settings row: shown by manufacturer alone (see
  /// [AndroidBackground.hasOemAutostartSettings]).
  Future<bool> hasOemAutostartSettings() =>
      AndroidBackground.hasOemAutostartSettings();

  /// Open this OEM's autostart allowlist screen (falls back to the app's
  /// standard settings page if none exists on this device).
  Future<void> openOemAutostartSettings() =>
      AndroidBackground.openOemAutostartSettings();

  /// The band runs its alarm on its own clock, and the epoch that lets a later
  /// re-arm cancel it is dropped with the band: cancel it while still linked.
  /// The app's own alarms stay. Best effort, never throws. True only when the
  /// band took the cancel.
  Future<bool> _cancelAlarmOnBand() async {
    if (!isConnected || alarmEpoch == null) return false;
    try {
      if (await engine.disableAlarm().timeout(const Duration(seconds: 5))) {
        return true;
      }
      _log('[alarm] the band did not take the alarm cancel');
    } catch (e) {
      _log('[alarm] cancel on the band failed: $e');
    }
    return false;
  }

  /// A forget is under way: a sync that finishes now must not arm the band
  /// again after its alarm was cancelled.
  bool _forgettingBand = false;

  Future<void> unpair() async {
    _pairingEpoch++;
    _forgettingBand = true;
    try {
      // Mid-replacement the link can already be the candidate's.
      if (!_replacingBand) await _cancelAlarmOnBand();
      await _sync.unpairSession();
    } finally {
      _forgettingBand = false;
    }
    // CLAIM(alarm-band-ownership): the armed alarm belonged to the band being
    // forgotten. An upgraded install can hold an epoch with no owner tag, which
    // every band reads as its own: a new band would be treated as already armed
    // and never receive SET_ALARM. Drop it, in memory too.
    final forgotten = paired?.remoteId ?? (await PairedDevice.load())?.remoteId;
    await _clearArmedAlarmState();
    await _clearAutoWakePlan();
    if (forgotten != null) {
      // The clear swallows platform errors. If the epoch is still on disk,
      // tag it with the forgotten band so no other band can adopt it.
      final alarmPrefs = await SharedPreferences.getInstance();
      if (alarmPrefs.getInt('alarm_epoch') != null &&
          !await bindAlarmEpochToBand(alarmPrefs, forgotten)) {
        _log('[alarm] could not clear or tag the forgotten band\'s alarm');
      }
    }
    await PairedDevice.clear();
    pairedIsMaverick = false;
    // Everything the old band told us about itself. The engine's DeviceState
    // lives as long as the process and the persisted strap name outlives even
    // that, so without both of these a re-pair — with a DIFFERENT band —
    // inherits the forgotten one's name, serial, generation and bond verdicts.
    device.reset();
    _deviceAlerts.forgetBand();
    Prefs.setString(_kStrapName, '');
    // AND THE CHANGE GATES THAT GUARD WHAT THOSE TWO LINES JUST CLEARED. Both
    // are per-tick caches in [_onEngineState], and both compare against the
    // OLD band: pair a second band that reports the same generation and the
    // `device.adapter_id` write is skipped, leaving the new pairing's adapter
    // structurally blank (schema 49) and every per-family metric abstaining for
    // a reason that is our bookkeeping. Same for a same-named band and the
    // strap-name pref this method just emptied.
    _lastSeenGeneration = null;
    _lastSeenStrapNameRaw = null;
    paired = null;
    _clearBatteryWidget();
    notifyListeners();
  }

  // ── alarm + strap name (require a live connection) ──────────────────────────
  bool get isConnected => device.connection == 'connected';

  /// How old a live HR reading may be and still be a reading of NOW.
  ///
  /// CALIBRATION KNOB. The foreground stream delivers roughly 1 Hz, so this is
  /// about ten missed frames: long enough to ride out a radio hiccup, short
  /// enough that a band which stopped reporting is not still being billed as a
  /// live measurement. Widen it if real straps turn out to gap more than this
  /// under load.
  static const Duration liveHrMaxAge = Duration(seconds: 10);

  /// The band's heart rate RIGHT NOW, or null when there isn't one.
  ///
  /// `DeviceState.liveHr` on its own is only "the last value the engine saw":
  /// nothing clears it on an unintentional drop (only an applied HR OFF does),
  /// so it keeps reading like a measurement long after
  /// the band is gone. Freshness rather than connection alone is the test,
  /// because it also covers the connected-but-stalled stream, which no
  /// disconnect hook can see. Every live consumer must read THIS.
  /// [liveHr] only when the sample itself is at most 2 s old, for checks that
  /// must not judge a minute window on a reading from the one before it.
  int? get liveHrFresh {
    final hr = liveHr;
    if (hr == null) return null;
    final id = liveHrDeviceId;
    int? at = id == null ? device.liveHrAt : null;
    if (id != null) {
      for (var i = _liveHrTrace.length - 1; i >= 0; i--) {
        if (_liveHrTrace[i].deviceId == id) {
          at = _liveHrTrace[i].at;
          break;
        }
      }
    }
    if (at == null) return hr;
    return DateTime.now().millisecondsSinceEpoch - at <= 2000 ? hr : null;
  }

  int? get liveHr {
    final id = liveHrDeviceId;
    if (id != null) {
      // The newest sample from the device that won, which is by construction
      // inside `liveHrMaxAge` (that is what `_isStreaming` tested).
      //
      // THE BAND'S CONNECTION IS NOT THE GATE HERE. `liveHrDeviceId` can name
      // a chest strap or a ring driven by `HrsLink` over its own GATT link,
      // and `isConnected` reads the PRIMARY band's engine state. Gating on it
      // meant that starting a workout with the strap on and the band on its
      // charger returned null from a device that was streaming: `_tickWorkout`
      // then banked no zone seconds, no strain and no calories from a real
      // measurement. `_isStreaming` is already the stricter freshness test.
      for (var i = _liveHrTrace.length - 1; i >= 0; i--) {
        if (_liveHrTrace[i].deviceId == id) return _liveHrTrace[i].hr;
      }
    }
    // The fallback below IS the band's, so it keeps the band's gate.
    if (!isConnected) return null;
    // FALLBACK: nothing in the trace yet — a caller that sets `DeviceState`
    // directly without going through `_onEngineState` (every existing test,
    // and any future path that bypasses the engine callback). The original
    // single-device freshness check on `device.liveHr` itself, so behaviour
    // stays byte-identical for anything that never reaches the trace.
    final at = device.liveHrAt;
    if (at == null) return null;
    final age = DateTime.now().millisecondsSinceEpoch - at;
    if (age > liveHrMaxAge.inMilliseconds) return null;
    return device.liveHr;
  }
  // The locally-set value is authoritative: the band has no independent alarm
  // source (its alarm is always what the app last wrote, and SET_ALARM is
  // HW-verified), while the GET_ALARM readback format is unconfirmed and was
  // clobbering the display (see the parked block in ble_engine._onDecoded).
  // device.alarmEpoch = this-session optimistic set; _savedAlarm = persisted.
  int? get alarmEpoch => device.alarmEpoch ?? _savedAlarm;
  /// The band's advertising name, LAST KNOWN when the link has not answered.
  ///
  /// `DeviceState.strapName` only exists after a connect and a GET round-trip,
  /// and [PairedDevice] persists the remote id and serial but never this — so
  /// every cold start, and every minute spent disconnected, showed the generic
  /// "WHOOP band" instead of whatever the user named their strap. A name the
  /// band told us once does not stop being true while the radio is off.
  static const String _kStrapName = 'band.strap_name';
  String? get strapName {
    final live = device.strapName;
    if (live != null && live.isNotEmpty) return live;
    return savedStrapName;
  }

  String? get savedStrapName {
    final saved = Prefs.getString(_kStrapName, '');
    return saved.isEmpty ? null : saved;
  }
  int? _savedAlarm;

  /// Bumped by every arm and every clear. A continuation that resumes after an
  /// await only touches confirmation state if this still matches the arm it
  /// started for: an epoch comparison can't tell two arms of the same wake
  /// time apart, and a newer arm owns the timer and the pending alert.
  int _armGen = 0;

  /// Moves on every clear from this side. An arm whose reply only comes after
  /// one was sent before the cancel, so the band no longer holds it.
  int _alarmClears = 0;

  /// The cancel-all in progress, if any. Only a marker for code outside the
  /// alarm queue (the legacy seed skips while a cancel clears the table); the
  /// queued mutations themselves are ordered by [_onceAlarmsLock].
  Future<void>? _disableInFlight;

  // ── unified band alarms (repeating + one-time) ─────────────────────────────
  // Legacy `_schedule` is kept loaded for backward-compat
  // callers/tests; `_alarms` (SQLite `alarms` table) is the canonical source
  // that drives the Alarm screen, BLE arming, Smart Wake, and reminders.
  List<AlarmScheduleEntry> _schedule = fillDefaultAlarmSchedule(const []);
  List<AlarmScheduleEntry> get alarmSchedule => _schedule;

  List<AlarmItem> _alarms = const [];
  List<AlarmItem> get alarms => _alarms;

  // ── opt-in Auto Wake (MVP: max sleep for free days) ───────────────────────
  AutoWakeConfig _autoWakeConfig = AutoWakeConfig.defaults;
  AutoWakeConfig get autoWakeConfig => _autoWakeConfig;
  AutoWakeActivePlan? _autoWakePlan;
  AutoWakeActivePlan? get autoWakePlan => _autoWakePlan;
  String? _autoWakeSpentNight;
  String? get autoWakeSpentNight => _autoWakeSpentNight;
  AutoWakeSleepNeed _autoWakeSleepNeed = const AutoWakeSleepNeed(
      minutes: kAutoWakeDefaultSleepNeedMin, isEstimate: true);
  AutoWakeSleepNeed get autoWakeSleepNeed => _autoWakeSleepNeed;
  DateTime? _autoWakeLastStoreReconcile;

  /// The single resolved next wake target for the Alarm UI, Smart Wake check,
  /// high-frequency wake window and strap arming (see wake_context.dart).
  ActiveWakeContext get wakeContext => resolveActiveWakeContext(
        alarms: _alarms,
        config: _autoWakeConfig,
        plan: _autoWakePlan,
        spentNightLabel: _autoWakeSpentNight,
        pairedRemoteId: paired?.remoteId,
        now: DateTime.now(),
      );

  /// Whether Auto Wake is explicitly enabled with a complete rule.
  bool get autoWakeEnabled => _autoWakeConfig.isEffective;

  Future<AutoWakeSleepNeed> _readAutoWakeSleepNeed() async {
    try {
      final values = await LocalDb.trailingSeriesValues('sleep_need_min', 1);
      return resolveAutoWakeSleepNeed(
          values.isEmpty ? null : values.last);
    } catch (e) {
      _log('[auto-wake] sleep need read failed: $e');
      return _autoWakeSleepNeed;
    }
  }

  /// Re-read the learned sleep need for the Auto Wake readout (called when the
  /// Alarm screen opens and after config saves).
  Future<void> refreshAutoWakeSleepNeed() async {
    final need = await _readAutoWakeSleepNeed();
    if (_disposed || need == _autoWakeSleepNeed) return;
    _autoWakeSleepNeed = need;
    notifyListeners();
  }

  Future<void> _clearAutoWakePlan({bool notify = true}) async {
    final had = _autoWakePlan != null;
    _autoWakePlan = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      await clearAutoWakeActivePlan(prefs);
    } catch (e) {
      _log('[auto-wake] clearing the active plan failed: $e');
    }
    if (had && notify && !_disposed) notifyListeners();
  }

  Future<void> _loadAlarmSchedule({
    bool rethrowOnError = false,
    int? resetGeneration,
  }) async {
    try {
      final gen = resetGeneration ?? ResetGate.generation;
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();
      final loaded = await loadPersistedAlarms(
        prefs,
        now: now,
        preserveArmedEpoch: armedEpochWithinSkewGrace(
          connected: isConnected,
          armedEpoch: alarmEpoch,
          now: now,
        ),
        resetGeneration: gen,
      );
      if (_resetOrDisposed(gen)) return;
      final rows = await LocalDb.alarmScheduleRows();
      if (_resetOrDisposed(gen)) return;
      final changed = !listEquals(_alarms, loaded);
      _alarms = loaded;
      _schedule = fillDefaultAlarmSchedule(
          [for (final r in rows) AlarmScheduleEntry.fromRow(r)]);
      // The bedtime on screen follows the alarm: re-read it.
      if (changed) insightsRevision.value++;
    } catch (e) {
      _log('[alarm] schedule load failed: $e');
      if (rethrowOnError) rethrow;
    }
  }

  /// Serialize alarm mutations so overlapping UI taps never overwrite each
  /// other or race BLE re-arms. Captures [ResetGate.generation] synchronously
  /// at enqueue time so a mutation queued before [resetAllData] can never
  /// commit into the freshly wiped store.
  Future<void> _onceAlarmsLock = Future.value();

  Future<T> _onceSerial<T>(Future<T> Function(int resetGen) body) {
    final resetGen = ResetGate.generation;
    final run = _onceAlarmsLock.then((_) => body(resetGen));
    _onceAlarmsLock = run.then((_) {}, onError: (_) {});
    return run;
  }

  bool _resetOrDisposed(int resetGen) =>
      _disposed || ResetGate.active || ResetGate.changedSince(resetGen);

  Future<bool> _saveAlarmLocked(AlarmItem alarm, int resetGen,
      {AlarmItem? splitRemainder}) async {
    if (_resetOrDisposed(resetGen)) return false;
    final now = DateTime.now();
    var item = alarm.copyWith(
      id: alarm.id.isEmpty ? 'alarm_${now.microsecondsSinceEpoch}' : alarm.id,
      label: alarm.label.trim(),
      updatedAtMs: now.millisecondsSinceEpoch,
    );
    if (item.isOneTime) {
      item = item.copyWith(smartWindowMinutes: 0);
      if (item.onceDate == null || item.onceDateTime() == null) {
        item = item.copyWith(
          onceDate: nextOnceDateForTime(item.hour, item.minute, now),
        );
      }
      if (item.enabled) {
        final at = item.onceDateTime();
        if (at == null || !at.isAfter(now)) {
          throw Exception('Pick a time that is still ahead');
        }
      }
    } else {
      item = item.copyWith(clearOnceDate: true);
    }
    if (_resetOrDisposed(resetGen)) return false;
    try {
      await LocalDb.upsertAlarm(
        item.toRow(),
        splitRemainder: splitRemainder?.copyWith(updatedAtMs: item.updatedAtMs).toRow(),
        resetGeneration: resetGen,
      );
    } on StateError {
      if (ResetGate.changedSince(resetGen)) return false;
      rethrow;
    }
    if (_resetOrDisposed(resetGen)) return false;
    await (await SharedPreferences.getInstance())
        .remove('alarm_schedule_cleared');
    if (_resetOrDisposed(resetGen)) return false;
    await _loadAlarmSchedule(rethrowOnError: true, resetGeneration: resetGen);
    if (_resetOrDisposed(resetGen)) return false;
    notifyListeners();
    unawaited(_ensureRemindersScheduled());
    if (!isConnected) {
      if (!_alarms.any((a) => a.enabled)) _cancelHueSunrise();
      return false;
    }
    return _armNextAlarmOccurrence(userSave: true);
  }

  /// Create or update an [AlarmItem] (recurring or one-time) and re-arm the
  /// band immediately when connected. Always saves locally; returns false when
  /// offline or the band did not take the write (re-armed on next sync).
  Future<bool> saveAlarm(AlarmItem alarm) =>
      _onceSerial((resetGen) => _saveAlarmLocked(alarm, resetGen));

  /// Create/update the single opt-in Auto Wake rule and re-arm the band
  /// immediately when connected. A changed rule always clears tonight's
  /// active plan so a deadline computed under the old rule can never keep
  /// waking the user; the emergency fallback is re-armed from the new rule.
  Future<bool> saveAutoWakeConfig(AutoWakeConfig config) =>
      _onceSerial((resetGen) async {
        if (_resetOrDisposed(resetGen)) return false;
        if (config.enabled && !config.isComplete) {
          throw Exception(
              'Choose days, a fallback time, max sleep, and a smart wake window first');
        }
        final prefs = await SharedPreferences.getInstance();
        await writeAutoWakeConfig(prefs, config);
        if (_resetOrDisposed(resetGen)) return false;
        final changed = config != _autoWakeConfig;
        if (changed) {
          await clearAutoWakeActivePlan(prefs);
          _autoWakePlan = null;
        }
        _autoWakeConfig = config;
        _autoWakeSleepNeed = await _readAutoWakeSleepNeed();
        if (_resetOrDisposed(resetGen)) return false;
        notifyListeners();
        unawaited(_ensureRemindersScheduled());
        unawaited(_refreshHighFreqWakeWindow());
        if (!isConnected) return false;
        // Saving the same rule as a resend path still re-arms optimistically.
        return _armNextAlarmOccurrence(userSave: true);
      });

  /// Toggle an existing alarm on or off. Reads the current stored row from
  /// SQLite inside the serialized queue so a prior save or delete whose
  /// cache reload failed can never be reverted or resurrected. Re-enabling a
  /// spent one-time alarm advances its date to the next upcoming occurrence.
  Future<bool> toggleAlarm(String id, bool enabled) =>
      _onceSerial((resetGen) async {
        if (_resetOrDisposed(resetGen)) return false;
        final row = await LocalDb.alarmRow(id);
        if (row == null) return false;
        final existing = AlarmItem.fromRow(row);
        var updated = existing.copyWith(enabled: enabled);
        if (enabled && updated.isOneTime) {
          final now = DateTime.now();
          final at = updated.onceDateTime();
          if (at == null || !at.isAfter(now)) {
            updated = updated.copyWith(
              onceDate: nextOnceDateForTime(updated.hour, updated.minute, now),
            );
          }
        }
        return _saveAlarmLocked(updated, resetGen);
      });

  /// Delete an alarm and re-arm (or send DISABLE_ALARM if none remain active).
  Future<bool> deleteAlarm(String id) => _onceSerial((resetGen) async {
        if (_resetOrDisposed(resetGen)) return false;
        try {
          await LocalDb.deleteAlarm(id, resetGeneration: resetGen);
        } on StateError {
          if (ResetGate.changedSince(resetGen)) return false;
          rethrow;
        }
        if (_resetOrDisposed(resetGen)) return false;
        await LocalDb.setCursor('alarms_migrated_v1', '1');
        if (_resetOrDisposed(resetGen)) return false;
        await _loadAlarmSchedule(rethrowOnError: true);
        if (_resetOrDisposed(resetGen)) return false;
        notifyListeners();
        unawaited(_ensureRemindersScheduled());
        if (!isConnected) {
          if (!_alarms.any((a) => a.enabled)) _cancelHueSunrise();
          return false;
        }
        return _armNextAlarmOccurrence();
      });

  /// Turn off every saved alarm without deleting them, and disarm the strap
  /// when connected (or on next sync when offline).
  Future<bool> disableAllAlarms() => _onceSerial((resetGen) async {
        if (_resetOrDisposed(resetGen)) return false;
        try {
          await LocalDb.setAllAlarmsEnabled(
            false,
            updatedAtMs: DateTime.now().millisecondsSinceEpoch,
            resetGeneration: resetGen,
          );
        } on StateError {
          if (ResetGate.changedSince(resetGen)) return false;
          rethrow;
        }
        if (_resetOrDisposed(resetGen)) return false;
        await LocalDb.setCursor('alarms_migrated_v1', '1');
        if (_resetOrDisposed(resetGen)) return false;
        await _loadAlarmSchedule(rethrowOnError: true);
        if (_resetOrDisposed(resetGen)) return false;
        if (_autoWakeConfig.enabled || _autoWakePlan != null) {
          final prefs = await SharedPreferences.getInstance();
          final next = _autoWakeConfig.copyWith(enabled: false);
          await writeAutoWakeConfig(prefs, next);
          await clearAutoWakeActivePlan(prefs);
          _autoWakeConfig = next;
          _autoWakePlan = null;
        }
        notifyListeners();
        unawaited(_ensureRemindersScheduled());
        // The bridge is independent of BLE. A background sync may disarm
        // the band before the next foreground connection.
        if (!isConnected) {
          _cancelHueSunrise();
          return false;
        }
        return _armNextAlarmOccurrence();
      });

  /// One-time 49→50 seed: a legacy single-alarm value with nothing yet in
  /// `alarm_schedule` becomes that weekday's slot. Safe to call on every
  /// launch — it is a no-op the moment ANY row exists, and after Cancel-all
  /// (which deletes the rows) `_savedAlarm` is null, so a schedule the user
  /// cleared stays cleared rather than resurrecting the old value.
  Future<void> _seedAlarmScheduleFromLegacyIfNeeded() async {
    try {
      if (_savedAlarm == null) return;
      if (_alarms.isNotEmpty) return;
      if (await LocalDb.getCursor('alarms_migrated_v1') != null) return;
      final rows = await LocalDb.alarmScheduleRows();
      if (rows.isNotEmpty) return;
      final seed = seedEntryFromLegacyEpoch(_savedAlarm!);
      if (_disableInFlight != null) return; // the cancel clears it anyway
      await LocalDb.setAlarmScheduleDay(
        weekday: seed.weekday,
        hour: seed.hour,
        minute: seed.minute,
        enabled: seed.enabled,
      );
      await _loadAlarmSchedule();
    } catch (e) {
      _log('[alarm] legacy schedule seed failed: $e');
    }
  }

  /// Change one weekday's slot and re-arm immediately when connected —
  /// waiting for the next connect/sync would leave the band holding the OLD
  /// schedule while the screen already claims the new one.
  ///
  /// The row is saved either way. Returns false when the band does not hold
  /// the new schedule yet (offline, or the arm write failed or was rejected)
  /// so the alarm screen can say so instead of reporting it as sent; the
  /// next connect/sync re-arms it. It does not throw for that: the Siri
  /// enable-tomorrow path re-latches its request on a throw, and a saved row
  /// needs no retry.
  Future<bool> setScheduleDay({
    required int weekday,
    int? hour,
    int? minute,
    bool? enabled,
    int? smartWindowMinutes,
  }) =>
      _onceSerial((resetGen) async {
        if (_resetOrDisposed(resetGen)) return false;
        final current = _schedule.firstWhere(
          (e) => e.weekday == weekday,
          orElse: () => AlarmScheduleEntry(
              weekday: weekday,
              hour: defaultAlarmHour,
              minute: defaultAlarmMinute,
              enabled: false),
        );
        final next = current.copyWith(
          hour: hour,
          minute: minute,
          enabled: enabled,
          smartWindowMinutes: smartWindowMinutes,
        );
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        // Mirror into unified `alarms` so legacy callers/tests stay in sync with
        // `_armNextAlarmOccurrence`. Strip this weekday bit from any migrated group
        // first so one weekday is never represented twice. One transaction: a
        // failed insert must not leave the weekday removed from its group.
        final deleteIds = <String>[];
        final groupRows = <Map<String, Object?>>[];
        for (final a in _alarms) {
          if (a.id.startsWith('migrated_rec_') && a.repeatsOn(next.weekday + 1)) {
            final stripped = a.weekdaysMask & ~(1 << next.weekday);
            if (stripped == 0) {
              deleteIds.add(a.id);
            } else {
              groupRows.add(
                  a.copyWith(weekdaysMask: stripped, updatedAtMs: nowMs).toRow());
            }
          }
        }
        try {
          await LocalDb.replaceLegacyWeekday(
            scheduleRow: {
              'weekday': next.weekday,
              'hour': next.hour,
              'minute': next.minute,
              'enabled': next.enabled ? 1 : 0,
              'smart_window_minutes': next.smartWindowMinutes,
            },
            deleteAlarmIds: deleteIds,
            upsertAlarmRows: [
              ...groupRows,
              AlarmItem(
                id: 'legacy_wd_${next.weekday}',
                hour: next.hour,
                minute: next.minute,
                weekdaysMask: 1 << next.weekday,
                enabled: next.enabled,
                smartWindowMinutes: next.smartWindowMinutes,
                updatedAtMs: nowMs,
              ).toRow(),
            ],
            resetGeneration: resetGen,
          );
        } on StateError {
          if (ResetGate.changedSince(resetGen)) return false;
          rethrow;
        }
        if (_resetOrDisposed(resetGen)) return false;
        // The user chose a slot: the schedule is no longer "cancelled".
        await (await SharedPreferences.getInstance())
            .remove('alarm_schedule_cleared');
        await _loadAlarmSchedule(rethrowOnError: true, resetGeneration: resetGen);
        if (_resetOrDisposed(resetGen)) return false;
        notifyListeners();
        // The 7pm "no alarm set for tonight" check keys off the schedule: a night
        // just switched off must not still be warned about, and one just switched
        // on must be.
        unawaited(_ensureRemindersScheduled());
        if (!isConnected) {
          if (!_alarms.any((a) => a.enabled)) _cancelHueSunrise();
          return false;
        }
        return _armNextAlarmOccurrence();
      });

  /// Compute + arm the next scheduled occurrence, skipping the write when it
  /// already matches what's armed (don't hammer the strap on every sync).
  /// Called after every successful connect and after each sync completes —
  /// see the `_armNextAlarmOccurrence()` call sites in openSession,
  /// _reconnect, and their `_kickSyncBurst` completion callbacks — so an
  /// edited schedule or a just-fired alarm re-arms with no manual step, and a
  /// fired one-shot (which clears `_savedAlarm`) picks up its next occurrence
  /// on the very next connect.
  /// Restore the confirmation machine for a persisted arm. `setAtMs` is the
  /// REAL arm time (`alarm_set_at_ms`), not now: it is the floor the replay
  /// gate holds a strap event 56 against, and a late genuine 56 delivered
  /// after a relaunch is stamped at the original arm. An arm persisted before
  /// that key existed gets 0, i.e. no floor (the old accept-any behaviour).
  void _seedAlarmFromPrefs(int epoch, SharedPreferences prefs) {
    _alarm.set(epoch, prefs.getInt('alarm_set_at_ms') ?? 0);
    _alarm.confirmed = prefs.getBool('alarm_epoch_confirmed') ?? false;
    // Only an offload extension moves the grace-window end past
    // `alarm_set_at_ms + grace`; it persists that end here so a relaunch inside
    // it keeps showing "Setting alarm…". (`alarm_latch_alert` is the later
    // critical-alert time, not the end of the grace window.)
    final pending = prefs.getStringList('alarm_pending_until');
    if (pending != null && pending.length == 2 && pending[0] == '$epoch') {
      _alarm.pendingUntilMs = int.tryParse(pending[1]);
    }
  }

  @visibleForTesting
  void debugSeedAlarmFromPrefs(int epoch, SharedPreferences prefs) =>
      _seedAlarmFromPrefs(epoch, prefs);

  /// Auto-disable any enabled one-time alarms whose scheduled time has passed
  /// (called when the Alarm screen opens or its live expiry timer fires).
  /// Serialized with other alarm mutations, preserves an armed epoch within
  /// [kAlarmSkewGrace] on a connected strap so a slow RTC is never disarmed
  /// before executing, and reconciles cached `_alarms` even when a headless
  /// isolate already updated SQLite (so `changed == 0` still refreshes UI).
  Future<void> expireSpentOneTimeAlarms() => _onceSerial((resetGen) async {
        if (_resetOrDisposed(resetGen)) return;
        final now = DateTime.now();
        final preserve = armedEpochWithinSkewGrace(
          connected: isConnected,
          armedEpoch: alarmEpoch,
          now: now,
        );
        final int changed;
        try {
          changed = await LocalDb.disableSpentOneTimeAlarms(
            now,
            preserveArmedEpoch: preserve,
            resetGeneration: resetGen,
          );
        } on StateError {
          if (ResetGate.changedSince(resetGen)) return;
          rethrow;
        }
        if (_resetOrDisposed(resetGen)) return;
        final prefs = await SharedPreferences.getInstance();
        final refreshed = await loadPersistedAlarms(
          prefs,
          now: now,
          preserveArmedEpoch: preserve,
          resetGeneration: resetGen,
        );
        if (_resetOrDisposed(resetGen)) return;
        final cacheChanged = !listEquals(_alarms, refreshed);
        if (changed == 0 && !cacheChanged) return;
        _alarms = refreshed;
        notifyListeners();
        unawaited(_ensureRemindersScheduled());
        await _rearmAfterExpiry(resetGen);
      });

  /// Auto-disable any one-time alarms spent at [firedEpoch] (reusing
  /// [loadPersistedAlarms]'s shared cleanup) and re-arm the next alarm.
  Future<void> _onAlarmFiredRearm(int? firedEpoch, {DateTime? firedAt}) =>
      _onceSerial((resetGen) async {
        if (_resetOrDisposed(resetGen)) return;
        try {
          final prefs = await SharedPreferences.getInstance();
          if (firedAt != null) {
            await markAutoWakeNightSpent(prefs, firedAt);
            await clearAutoWakeActivePlan(prefs);
            _autoWakeSpentNight = autoWakeSpentNightLabel(firedAt);
            _autoWakePlan = null;
          }
          final refreshed = await loadPersistedAlarms(
            prefs,
            now: alarmRearmFrom(DateTime.now(), firedEpoch),
            resetGeneration: resetGen,
          );
          if (_resetOrDisposed(resetGen)) return;
          _alarms = refreshed;
          notifyListeners();
        } catch (e) {
          _log('[alarm] post-fire one-time cleanup failed: $e');
        }
        if (_resetOrDisposed(resetGen)) return;
        try {
          final prefs = await SharedPreferences.getInstance();
          await _reconcileAutoWakeLocked(
            prefs: prefs,
            now: alarmRearmFrom(DateTime.now(), firedEpoch),
            resetGeneration: resetGen,
          );
        } catch (e) {
          _log('[auto-wake] post-fire reconcile failed: $e');
        }
        if (_resetOrDisposed(resetGen)) return;
        await _rearmAfterExpiry(resetGen, firedEpoch: firedEpoch);
      });

  Timer? _alarmRetry;
  int _alarmRetryAttempt = 0;

  void _cancelAlarmRetry() {
    _alarmRetry?.cancel();
    _alarmRetry = null;
    _alarmRetryAttempt = 0;
  }

  // Expiry may already be committed when SET fails. Retry the band write
  // independently of row changes, using the current schedule on each pass.
  Future<void> _rearmAfterExpiry(int gen,
      {int? firedEpoch, bool retry = false}) async {
    if (!isConnected || _resetOrDisposed(gen)) return;
    final owner = paired?.remoteId;
    try {
      if (retry) {
        await _loadAlarmSchedule(rethrowOnError: true, resetGeneration: gen);
        if (_resetOrDisposed(gen) || paired?.remoteId != owner) return;
      }
      if (await _armNextAlarmOccurrence(firedEpoch: firedEpoch)) return;
    } catch (e) {
      _log('[alarm] retry could not reload the schedule: $e');
    }
    if (!isConnected || _resetOrDisposed(gen) || paired?.remoteId != owner) return;
    if (_alarmRetryAttempt >= 12) {
      _alarmRetry?.cancel();
      return;
    }
    _alarmRetryAttempt++;
    _scheduleRearm(alarmExpiryRetryDelay(_alarmRetryAttempt), gen, owner,
        firedEpoch: firedEpoch);
  }

  void _scheduleRearm(Duration delay, int gen, String? owner,
      {int? firedEpoch}) {
    _alarmRetry?.cancel();
    late final Timer timer;
    _alarmRetry = timer = Timer(delay, () {
      unawaited(_onceSerial((_) async {
        if (_alarmRetry != timer ||
            _resetOrDisposed(gen) ||
            paired?.remoteId != owner) {
          return;
        }
        await _rearmAfterExpiry(gen, firedEpoch: firedEpoch, retry: true);
      }));
    });
  }

  /// Recompute tonight's Auto Wake plan from stored data. Must be called
  /// inside the alarm mutation queue (`_onceSerial`) so it cannot race a
  /// config save, clear or arm. Returns true when the persisted plan changed.
  Future<bool> _reconcileAutoWakeLocked({
    required SharedPreferences prefs,
    required DateTime now,
    int? resetGeneration,
  }) async {
    final resetGen = resetGeneration ?? ResetGate.generation;
    if (_disposed ||
        _resetting ||
        _replacingBand ||
        _forgettingBand ||
        ResetGate.changedSince(resetGen)) {
      return false;
    }
    final owner = paired?.remoteId;
    if (owner == null) {
      final had = _autoWakePlan != null || readAutoWakeActivePlan(prefs) != null;
      await clearAutoWakeActivePlan(prefs);
      _autoWakeConfig = readAutoWakeConfig(prefs);
      _autoWakePlan = null;
      _autoWakeSpentNight = readAutoWakeSpentNight(prefs);
      if (had) notifyListeners();
      return had;
    }
    final AutoWakeReconcileResult result;
    try {
      result = await reconcileAutoWakeNight(
        prefs: prefs,
        pairedRemoteId: owner,
        now: now,
        resetGeneration: resetGen,
      );
    } catch (e) {
      // A failed read must leave the existing plan and fallback untouched.
      _log('[auto-wake] reconcile skipped: $e');
      return false;
    }
    if (_disposed ||
        paired?.remoteId != owner ||
        ResetGate.changedSince(resetGen)) {
      return false;
    }
    final changed = result.planChanged ||
        result.plan != _autoWakePlan ||
        result.config != _autoWakeConfig ||
        result.spentNight != _autoWakeSpentNight;
    _autoWakeConfig = result.config;
    _autoWakePlan = result.plan;
    _autoWakeSpentNight = result.spentNight;
    if (result.plan != null) {
      _autoWakeSleepNeed = AutoWakeSleepNeed(
        minutes: result.plan!.sleepNeedMin,
        isEstimate: result.plan!.sleepNeedIsEstimate,
      );
    }
    if (changed) notifyListeners();
    return result.planChanged;
  }

  /// Reconcile Auto Wake after a completed store/backfill (throttled), then
  /// re-arm if tonight's plan became available or was discarded.
  void _maybeReconcileAutoWakeFromStore() {
    if (!_autoWakeConfig.isEffective && _autoWakePlan == null) return;
    final now = DateTime.now();
    final last = _autoWakeLastStoreReconcile;
    if (last != null &&
        !now.isBefore(last) &&
        now.difference(last) < const Duration(seconds: 60)) {
      return;
    }
    _autoWakeLastStoreReconcile = now;
    unawaited(_onceSerial((gen) async {
      if (_resetOrDisposed(gen) || !isConnected) return;
      final prefs = await SharedPreferences.getInstance();
      final changed = await _reconcileAutoWakeLocked(
        prefs: prefs,
        now: DateTime.now(),
        resetGeneration: gen,
      );
      if (_resetOrDisposed(gen) || !isConnected) return;
      if (changed) {
        unawaited(_refreshHighFreqWakeWindow());
        await _armNextAlarmOccurrence();
      }
    }));
  }

  Future<void> _updateAutoWakeRearmed(
    SharedPreferences prefs,
    int? armedEpoch, {
    DateTime? now,
  }) async {
    if (_autoWakePlan == null) return;
    try {
      final updated =
          await updateAutoWakePlanRearmed(prefs, armedEpoch, now: now);
      if (updated == null || _disposed) return;
      final spent = readAutoWakeSpentNight(prefs);
      final spentChanged = spent != _autoWakeSpentNight;
      final changed = spentChanged ||
          updated.rearmedToDeadline != _autoWakePlan?.rearmedToDeadline;
      _autoWakeSpentNight = spent;
      _autoWakePlan = updated;
      if (changed) notifyListeners();
    } catch (e) {
      _log('[auto-wake] recording the re-arm state failed: $e');
    }
  }

  bool _autoWakeExpectsTonight(DateTime now) {
    final config = _autoWakeConfig;
    if (!config.isEffective) return false;
    final wakeDate = autoWakeMorningOf(now);
    final label = autoWakeNightLabel(wakeDate);
    if (_autoWakeSpentNight == label) return false;
    if (!config.isActiveOnWeekday(wakeDate.weekday)) return false;
    final plan = _autoWakePlan;
    if (plan != null &&
        plan.nightDayLabel == label &&
        plan.deadline.isAfter(now)) {
      return true;
    }
    return autoWakeEmergencyInstant(config, wakeDate).isAfter(now);
  }

  /// True when the band now holds what the schedule says (armed, disabled,
  /// or already matching); false when offline or a needed write failed.
  /// Sync-initiated re-arm: serialized on the mutation queue and refreshes
  /// canonical rules first so a failed mirror write cannot leave stale alarms
  /// armed or race an in-flight delete/disable.
  Future<bool> _syncArmNextAlarmOccurrence({int? firedEpoch}) =>
      _onceSerial((gen) async {
        if (_resetOrDisposed(gen)) return false;
        try {
          await _loadAlarmSchedule(rethrowOnError: true, resetGeneration: gen);
        } catch (e) {
          _log('[alarm] reload before sync arm failed: $e');
          return false;
        }
        if (_resetOrDisposed(gen)) return false;
        final prefs = await SharedPreferences.getInstance();
        await _reconcileAutoWakeLocked(
          prefs: prefs,
          now: alarmRearmFrom(DateTime.now(), firedEpoch),
          resetGeneration: gen,
        );
        if (_resetOrDisposed(gen)) return false;
        return _armNextAlarmOccurrence(firedEpoch: firedEpoch);
      });

  /// [userSave]: the user just saved an alarm, so an arm the band never
  /// confirmed is sent again instead of being skipped as already armed.
  Future<bool> _armNextAlarmOccurrence(
      {int? firedEpoch, bool userSave = false}) async {
    if (!isConnected || _replacingBand || _forgettingBand) return false;
    final resetGen = ResetGate.generation;
    try {
      // A headless re-arm (background_sync.dart) can have rewritten
      // `alarm_epoch`/`alarm_epoch_confirmed` under this same live process
      // since init() last read them — refresh from the shared store before
      // comparing, or a stale in-memory `_savedAlarm` makes this issue a
      // needless duplicate setAlarm write on every connect.
      final prefs = await SharedPreferences.getInstance();
      final onDisk = persistedAlarmEpoch(prefs, paired?.remoteId);
      if (onDisk != _savedAlarm) {
        _savedAlarm = onDisk;
        // Adopting another process's arm: a retry still in flight for the
        // old one must not confirm this one with the old arm's echo.
        _armGen++;
        // The optimistic in-session epoch is older than what headless armed,
        // and it wins in [alarmEpoch]; drop it so Home and the alarm screen
        // show the arm that's actually on the strap.
        device.alarmEpoch = null;
        if (onDisk != null) {
          _seedAlarmFromPrefs(onDisk, prefs);
          // The band never confirmed it, and an epoch already armed is not
          // sent again below: give it the re-send and alert of a fresh arm.
          final when = DateTime.fromMillisecondsSinceEpoch(onDisk * 1000);
          if (!_alarm.confirmed && when.isAfter(DateTime.now())) {
            _alarmAutoRetried = false;
            _alarmGraceExtensions = 0;
            _armAlarmGraceTimer(when);
          }
        } else {
          _alarm.disable();
        }
        notifyListeners();
      }
      // The band that receives this SET. unpair()/replacement can finish while
      // the write waits for its reply; the result then belongs to a band that
      // is no longer the paired one (see [_onArmed]).
      final armedFor = paired?.remoteId;
      final clears = _alarmClears;
      final armedEpoch = _savedAlarm ?? device.alarmEpoch;
      final now = alarmRearmFrom(DateTime.now(), firedEpoch);
      final wake = resolveActiveWakeContext(
        alarms: _alarms,
        config: _autoWakeConfig,
        plan: _autoWakePlan,
        spentNightLabel: _autoWakeSpentNight,
        pairedRemoteId: armedFor,
        now: now,
      );
      final result = await armWakeTarget(
        engine: engine,
        target: wake.targetArmAt,
        currentArmedEpoch: armedEpoch,
        now: now,
        allowSkewGrace: firedEpoch == null,
        resend: alarmNeedsResend(prefs, armedEpoch) ||
            userSave &&
                _alarm.isUnconfirmed(DateTime.now().millisecondsSinceEpoch),
        preserveIf: (armedAt) =>
            _alarms.any((a) => a.enabled && a.matchesInstant(armedAt)) ||
            autoWakeArmedInstantIsCurrent(
              armedAt: armedAt,
              config: _autoWakeConfig,
              plan: _autoWakePlan,
              pairedRemoteId: armedFor,
              spentNightLabel: _autoWakeSpentNight,
              now: now,
            ),
      );
      if (result.failed) return false;
      final held = result.epoch == null && !result.disabled && firedEpoch == null
          ? armedEpochWithinSkewGrace(
              connected: true, armedEpoch: armedEpoch, now: now)
          : null;
      if (held != null) {
        // Left alone: the slot just passed and a slow band clock may still
        // ring it. What the user just saved is armed once that grace is over,
        // since event 57 may only come with a later sync. A sync pass in
        // between keeps the pending timer.
        if (userSave && !_resetOrDisposed(resetGen)) {
          final graceEnd = DateTime.fromMillisecondsSinceEpoch(held * 1000)
              .add(kAlarmSkewGrace);
          _cancelAlarmRetry();
          _scheduleRearm(graceEnd.difference(now), resetGen, armedFor);
        }
        await _updateAutoWakeRearmed(prefs, held, now: now);
        return true;
      }
      _cancelAlarmRetry();
      if (result.disabled) {
        // Every weekday got disabled since the last arm — the strap doesn't
        // give up its old alarm on its own (PR #329 review).
        _clearArmedAlarmState();
        _cancelHueSunrise(); // the bridge's sunrise goes with the alarm
        notifyListeners();
        await _updateAutoWakeRearmed(prefs, null, now: now);
        return true;
      }
      final epoch = result.epoch;
      if (epoch == null) {
        // Headless disarm clears the epoch without contacting the bridge.
        // Hue retains the schedule ID until cancellation succeeds.
        if (onDisk == null && !_alarms.any((a) => a.enabled)) {
          _cancelHueSunrise();
        }
        _scheduleHeldSunrise();
        await _updateAutoWakeRearmed(prefs, alarmEpoch, now: now);
        return true;
      }
      await _onArmed(DateTime.fromMillisecondsSinceEpoch(epoch * 1000), epoch,
          echoed: result.echoed, armedFor: armedFor, clears: clears);
      if (paired?.remoteId == armedFor) {
        await _updateAutoWakeRearmed(prefs, epoch, now: now);
      }
      return true;
    } catch (e) {
      _log('[alarm] weekly-schedule arm failed: $e');
      return false;
    }
  }

  /// The armed epoch the bridge was last asked to run a sunrise for.
  int? _hueSunriseEpoch;

  /// The sunrise for an alarm the band already holds: one a background sync
  /// armed never went through [_onArmed]. Once per epoch, since every sync
  /// comes here, and not once the ramp has begun, since a new schedule would
  /// restart the lights.
  void _scheduleHeldSunrise() {
    final epoch = _savedAlarm;
    if (epoch == null || epoch == _hueSunriseEpoch) return;
    final at = DateTime.fromMillisecondsSinceEpoch(epoch * 1000);
    if (at.difference(DateTime.now()) <= const Duration(minutes: 30) ||
        !_alarms.any((a) => a.enabled && a.matchesInstant(at))) {
      return;
    }
    _requestHueSunrise(at, epoch);
  }

  void _requestHueSunrise(DateTime at, int epoch) {
    _hueSunriseEpoch = epoch;
    unawaited(hueSunriseFor(at).then((ok) {
      // The bridge was not reached: the next sync asks again.
      if (!ok && _hueSunriseEpoch == epoch) _hueSunriseEpoch = null;
    }));
  }

  /// Forgets the epoch too, so the same alarm switched back on is asked for
  /// again.
  void _cancelHueSunrise() {
    _hueSunriseEpoch = null;
    unawaited(hueSunriseFor(null));
  }

  /// The armed epoch (unix sec) a Smart Wake Window early-fire already ran
  /// for, so a re-arm of the SAME occurrence on every 30 s tick does not buzz
  /// the band again on every tick once light sleep is first seen.
  /// Persisted as `smart_wake_fired_epoch` (loaded in [_init], cleared in
  /// [_clearArmedAlarmState]) so a process relaunch mid-window — iOS kills
  /// the app between BG tasks — cannot re-buzz an occurrence that already
  /// fired.
  int? _smartWakeFiredForEpoch;

  /// The journal-derived confounder profile for the current wake window,
  /// computed once when the window opens and cached for its duration.
  /// Re-reading the journal on every 30 s tick would be wasteful — the
  /// user logs the previous day, which does not change mid-window.
  ///
  /// SAFETY/ETHICS: this profile is internal only. It is never surfaced to
  /// the user (no UI, no notification naming the confounder), per the
  /// guardrail in lib/ui2/screens/rough_night.dart: "a wrong 'looks like a
  /// drinking night' is an accusation on a phone somebody else can see."
  ConfounderProfile? _smartWakeProfile;

  /// The day label the cached [_smartWakeProfile] was computed for, so a
  /// new calendar day (DST change, midnight rollover mid-window) triggers
  /// a re-read instead of serving a stale profile.
  String? _smartWakeProfileDay;

  /// Median HR over [samples] — the tertiary baseline fallback (shipped
  /// v1 behavior). Defined here rather than exported from smart_wake.dart
  /// because it operates on the same SmartWakeSample list but is only
  /// needed on this fallback path.
  /// Build (or return the cached) confounder profile for [now]'s wake
  /// window. Reads the journal for the calendar day BEFORE the window —
  /// alcohol, caffeine, stress and workout are consumed during the day
  /// and affect the night that follows.
  ///
  /// On any failure (DB error, missing tables) this returns the identity
  /// profile — no adjustment, never a penalty. A failed journal read must
  /// not disable smart wake; it only means the detector runs with default
  /// thresholds, exactly as v1 did.
  Future<ConfounderProfile> _smartWakeConfounderProfile(
      DateTime windowEnd) async {
    // The local calendar day before the window's own wake day, by calendar
    // arithmetic: subtracting 24 elapsed hours lands on the wrong date around
    // a DST change, and a window that crosses midnight belongs to the day it
    // ends on, not the day the tick happens to fall on.
    final day = dayLabelOf(
        DateTime(windowEnd.year, windowEnd.month, windowEnd.day - 1));
    if (_smartWakeProfile != null && _smartWakeProfileDay == day) {
      return _smartWakeProfile!;
    }
    try {
      final journalRows = await LocalDb.journalRows(sinceDaysEpoch: day);
      final tags = <String>{};
      for (final r in journalRows) {
        if (r['date'] == day) {
          final raw = r['tags_json'];
          if (raw is String) {
            // tags_json is a JSON-encoded list of strings.
            try {
              final decoded = jsonDecode(raw);
              if (decoded is List) {
                for (final t in decoded) {
                  if (t is String && t.isNotEmpty) tags.add(t);
                }
              }
            } catch (_) {
              // Malformed tags_json — skip, never crash the check.
            }
          }
        }
      }
      final metrics = await LocalDb.journalMetricsForDay(day);
      final profile = confounderProfile(tags: tags, metrics: metrics);
      _smartWakeProfile = profile;
      _smartWakeProfileDay = day;
      // Nothing derived from the journal goes in the log: thresholds would
      // let a reader of a shared report work the tags back out.
      _log('[smart-wake] journal profile read');
      return profile;
    } catch (e) {
      _log('[smart-wake] confounder profile read failed (defaults): $e');
      return ConfounderProfile.identity;
    }
  }

  /// Smart Wake Window's periodic check, run from [BleEngine.onKeepAlive] —
  /// the engine's existing 30 s keep-alive tick, not a new timer.
  ///
  /// DATA PATH for the 3h baseline: while the smart-wake plan is enabled, the
  /// band is programmed (applyHighFreqWakeWindow, extended lease from
  /// preSyncAt = targetWake − 135 min) to send HIGH_FREQ_SYNC_PROMPT every
  /// 61 s; each prompt event triggers a one-shot historical offload
  /// (EventId.highFreqSyncPrompt → _startHistoricalRefresh, floored at 90 s
  /// by BackfillPolicy so the 61 s prompts coalesce with the 15-min periodic
  /// backfill instead of doubling up). That backfill is what fills
  /// decoded_onehz with the last ~3h of nocturnal data the baseline query
  /// reads. Detection itself still only runs inside the actual window.
  ///
  /// SAFETY: this method can only ever cause an EARLY extra buzz
  /// (`engine.runAlarm()`, RUN_ALARM — haptics only, it does not touch
  /// SET_ALARM). It never calls `setAlarm`, `disableAlarm`, or anything else
  /// that could change or clear the armed fallback epoch, in any branch,
  /// including every early `return` below and the catch clause. The band's
  /// own already-armed SET_ALARM is what actually guarantees the wake — it
  /// keeps firing at [alarmEpoch] exactly as scheduled, on the band's own
  /// clock, whether this method ever runs, throws, or finds nothing at all.
  Future<void> _checkSmartWake() async {
    try {
      if (!isConnected) return;
      final epoch = alarmEpoch;
      if (epoch == null || epoch == _smartWakeFiredForEpoch) return;
      final now = DateTime.now();
      final wake = resolveActiveWakeContext(
        alarms: _alarms,
        config: _autoWakeConfig,
        plan: _autoWakePlan,
        spentNightLabel: _autoWakeSpentNight,
        pairedRemoteId: paired?.remoteId,
        now: now,
      );
      // The band must actually hold the resolved target; an Auto Wake plan
      // whose re-arm failed still has the emergency fallback on the strap and
      // must not buzz for a deadline that was never armed.
      final targetAt = wake.targetArmAt;
      final targetEpoch =
          targetAt == null ? null : targetAt.millisecondsSinceEpoch ~/ 1000;
      if (targetEpoch == null || targetEpoch != epoch) return;
      if (wake.smartWindowMinutes <= 0 ||
          wake.smartWindowStart == null ||
          wake.smartWindowEnd == null) {
        return;
      }
      final windowEnd = wake.smartWindowEnd!;
      // The arm this detection belongs to. Every asynchronous step below can
      // outlive it (alarm cleared or re-armed, app torn down), so the buzz is
      // gated on it still being current right before it goes out.
      final armGen = _armGen;
      bool stillCurrent() => smartWakeStillCurrent(
            armedGen: armGen,
            currentGen: _armGen,
            epoch: epoch,
            currentEpoch: alarmEpoch,
            disposed: _disposed,
            connected: isConnected,
          );
      if (!wake.smartWakeOpenAt(now)) return;

      // Q2: journal-aware confounder profile (cached per day). If the
      // alcohol+stress combo is active, early buzz is disabled entirely
      // for this night — the fallback SET_ALARM at window end fires as
      // usual. This is an early return that never touches the fallback.
      final profile = await _smartWakeConfounderProfile(windowEnd);
      if (profile.earlyBuzzDisabled) return;

      // The recent window is as long as the journal's trend window asks for
      // (5 min on alcohol/workout nights, 3 min otherwise) so the movement
      // trend has something to smooth over. `likelyLightSleep` re-slices the
      // trailing 3 minutes for HR arousal and the mean-motion ceiling, so a
      // longer fetch cannot move those two checks.
      final recentWindowMinutes = profile.trendWindowMinutes > 3
          ? profile.trendWindowMinutes
          : 3;
      final recentRows = await LocalDb.onehzHrAccelBetween(
        now.subtract(Duration(minutes: recentWindowMinutes))
            .millisecondsSinceEpoch ~/
            1000,
        now.millisecondsSinceEpoch ~/ 1000,
      );

      // Q2: 10th-percentile nightly HR baseline over the last ~3h (primary),
      // falling back to the shipped 90-min median.
      //
      // The 3h window needs the preSyncAt backfill to have data when the band
      // was offline earlier in the night. Without it, the query returns fewer
      // rows and percentileHr returns null — the median fallback handles that.
      final baselineWindowStart = now.subtract(const Duration(hours: 3));
      final baselineWindowEnd = now.subtract(const Duration(minutes: 3));
      final recentSamples = [
        for (final r in recentRows) SmartWakeSample.fromRow(r),
      ];
      // Most ticks end here: too little recent data, or no HR rise over the
      // night's floor. The floor comes from a count per HR value, so those
      // ticks do not pull three hours of 1 Hz rows across every 30 s.
      if (smartWakeRuledOut(
        recent: recentSamples,
        baselineHr: percentileHrFromCounts(
          await LocalDb.onehzHrCountsBetween(
            baselineWindowStart.millisecondsSinceEpoch ~/ 1000,
            baselineWindowEnd.millisecondsSinceEpoch ~/ 1000,
          ),
          0.10,
        ),
        arousalBpm: profile.hrArousalBpm,
        now: now,
      )) {
        return;
      }
      final baselineRows = await LocalDb.onehzHrAccelBetween(
        baselineWindowStart.millisecondsSinceEpoch ~/ 1000,
        baselineWindowEnd.millisecondsSinceEpoch ~/ 1000,
      );
      final baselineSamples = [
        for (final r in baselineRows) SmartWakeSample.fromRow(r),
      ];

      // Primary: 10th percentile of last 3h (the person's own deep-sleep
      // HR floor — F6: HR is lowest in deep sleep). Relies on the preSyncAt
      // backfill (band prompts every 61 s from 45 min before the window, each
      // prompt triggers a historical offload — see applyHighFreqWakeWindow /
      // EventId.highFreqSyncPrompt in ble_engine.dart).
      double? baselineHr = percentileHr(baselineSamples, 0.10);

      // Fallback: 90-min median (shipped v1 behavior — never worse than
      // before this feature). Deliberately NO stored hr_min_night read here:
      // nothing writes that column (PR #628 dropped it), so reading it would
      // always yield null — a dead fallback that only pretends to exist.
      if (baselineHr == null) {
        // The shipped fallback is the median of the 90 minutes before the
        // recent window, not of the whole 3 h the percentile just refused.
        final fallbackRows = await LocalDb.onehzHrAccelBetween(
          now.subtract(const Duration(minutes: 90)).millisecondsSinceEpoch ~/
              1000,
          baselineWindowEnd.millisecondsSinceEpoch ~/ 1000,
        );
        baselineHr = medianValidHr([
          for (final r in fallbackRows) SmartWakeSample.fromRow(r),
        ]);
      }

      // If we still have no baseline, we cannot make a confident call —
      // no early buzz. The fallback fires at window end regardless.
      if (baselineHr == null) return;

      final detected = likelyLightSleep(
        baseline: baselineSamples,
        recent: recentSamples,
        profile: profile,
        baselineHrOverride: baselineHr,
        windowEnd: windowEnd,
        now: now,
      );
      if (!detected) return;
      // Re-read the latch: ticks are not single-flight, and an overlapping
      // run may have fired this occurrence during the awaits above.
      if (!stillCurrent() || _smartWakeFiredForEpoch == epoch) return;
      _smartWakeFiredForEpoch = epoch; // set BEFORE the write — see below
      // Marked fired before the write goes out on purpose: a write that
      // throws must not retry every 30 s for the rest of the window (that
      // would just be repeated buzzing), and the untouched fallback arm
      // still covers a write that genuinely failed. Persisted too, so a
      // relaunch mid-window does not re-buzz (PR #630 review).
      // The write completes BEFORE the buzz goes out, so a process that dies
      // right after the band buzzes still finds the latch on relaunch. A
      // failed write is logged and the buzz still goes (the in-memory latch
      // holds for this process).
      try {
        final p = await SharedPreferences.getInstance();
        await p.setInt('smart_wake_fired_epoch', epoch);
      } catch (e) {
        _log('[smart-wake] persisting the fired latch failed: $e');
      }
      if (!stillCurrent()) {
        // Cleared or re-armed while the latch was being written: no buzz, and
        // the latch for an occurrence that no longer exists goes too (unless a
        // newer arm has since written its own).
        if (_smartWakeFiredForEpoch == epoch) _smartWakeFiredForEpoch = null;
        try {
          final p = await SharedPreferences.getInstance();
          if (p.getInt('smart_wake_fired_epoch') == epoch) {
            await p.remove('smart_wake_fired_epoch');
          }
        } catch (_) {/* best-effort */}
        _log('[smart-wake] early buzz dropped: the alarm changed underneath.');
        return;
      }
      await engine.runAlarm();
      _log('[smart-wake] light sleep detected inside the window — early buzz.');
    } catch (e) {
      _log('[smart-wake] check failed (fallback alarm is unaffected): $e');
    }
  }

  /// Whether the currently-armed alarm — from either source, the schedule
  /// engine or a still-live manual arm — fires during tonight's upcoming
  /// overnight sleep. Feeds the 7pm "no alarm set for tonight" check
  /// (Feature 2.2): the honest, real armed state, not merely that today's
  /// schedule row happens to be enabled — a slot that never latched is not
  /// something this may claim is armed. Delegates to the pure
  /// [alarmArmsTonight], whose window is "after now, before noon tomorrow" —
  /// a wake alarm armed tonight for tomorrow morning still counts, unlike a
  /// same-calendar-date check would (see PR #329).
  bool get _alarmArmedTonight {
    final epoch = alarmEpoch;
    if (!alarmArmsTonight(epoch, DateTime.now())) return false;
    // The window match alone isn't enough — an epoch that was WRITTEN but
    // never actually latched (headless failure, or the write is still inside
    // its grace window with no confirmation yet) must not suppress the 7pm
    // check; that gap is exactly what this check exists to catch (CodeRabbit
    // review, PR #329).
    if (_alarm.targetEpoch != epoch) return false;
    return _alarm.confirmed ||
        _alarm.isPending(DateTime.now().millisecondsSinceEpoch);
  }

  // ── alarm confirmation state machine ────────────────────────────────────────
  // The strap CONFIRMS an alarm actually latched via event 56 (ALARM_SET) and
  // reports firing via 57/58 (+60). This replaces the parked GET_ALARM readback
  // as display truth: we no longer guess from an unconfirmed readback — we know.
  // The transitions live in the pure, unit-testable [AlarmConfirmation]; AppState
  // just wires the strap event stream + persistence + the fired notification.
  final AlarmConfirmation _alarm = AlarmConfirmation();
  Timer? _alarmGraceTimer;
  // Event 56 is a one-shot BLE notification — if that single packet gets
  // dropped by an ordinary momentary disconnect right after the write (the
  // band DID latch the alarm), there is no retry/re-poll for it and the
  // GET_ALARM readback fallback is parked (unconfirmed format), so the app had
  // no way to ever clear the "unconfirmed" warning short of the user
  // re-sending the whole alarm. One silent, automatic re-arm covers that
  // common case; only a still-unconfirmed retry falls through to the warning.
  bool _alarmAutoRetried = false;
  // Grace windows extended because an offload was running (the strap holds
  // its events back while the link is busy); capped so a wedged flag can't
  // postpone the warning forever.
  int _alarmGraceExtensions = 0;
  static const int _maxAlarmGraceExtensions = 2;

  /// The strap emitted ALARM_SET (event 56) — the alarm is confirmed armed.
  bool get alarmConfirmed => _alarm.confirmed;

  /// When the strap last reported firing the alarm (event 57). The
  /// fired alarm is cleared and the next one armed straight away, so without
  /// this the screen just swaps times and a real fire reads like a fault.
  DateTime? get alarmFiredAt => _alarmFiredAt;
  DateTime? _alarmFiredAt;

  /// A SET was written but not yet confirmed, still inside the grace window —
  /// the UI shows a neutral "Setting alarm…" state.
  bool get alarmPending =>
      _alarm.isPending(DateTime.now().millisecondsSinceEpoch);

  Future<void> setAlarm(DateTime when) async {
    if (!isConnected) throw Exception('Connect to your strap first');
    // Pass the DateTime through so the engine computes REAL sub-seconds for the
    // rich 20-byte firing form (a hardcoded 0 subsec would still fire, but the
    // engine owns the exact on-wire layout). Persist the wall instant the
    // engine reports armed (null = write never reached the band).
    final armedFor = paired?.remoteId;
    final clears = _alarmClears;
    final (:armed, :echoed) = await engine.armAlarm(when);
    if (armed == null) {
      // Do NOT persist or start the confirmation machine, or we'd strand a
      // phantom alarm "waiting for the strap to confirm" that can never fire.
      // Null now covers two cases: the write never left the phone, and the
      // strap answered and REFUSED the alarm. Both mean the band holds no alarm, so both
      // must stay out of persistence; the engine log says which one it was.
      _log('[alarm] the band did not take the alarm — not persisting.');
      // Neutral on purpose: null covers both a write that never left the
      // phone and an explicit refusal — the engine log says which.
      throw Exception('Alarm not set');
    }
    await _onArmed(armed, armed.millisecondsSinceEpoch ~/ 1000,
        echoed: echoed, armedFor: armedFor, clears: clears);
  }

  /// Shared bookkeeping for anything that just armed the band: optimistic
  /// display, the confirmation machine, the persisted epoch, and the grace
  /// timer. [setAlarm] (an explicit write) and [_armNextAlarmOccurrence] (the
  /// schedule engine) both funnel through here so the two can never drift
  /// apart on what "armed" means.
  ///
  /// [echoed]: the strap's reply already reported this exact wake time, so the
  /// arm is confirmed now; event 56 stays as later corroboration.
  ///
  /// [armedFor] is the band that received the SET, captured BEFORE the write.
  /// If it is no longer the paired band (a forget or replacement finished while
  /// the reply was pending), this arm is dropped: persisting it would save an
  /// ownerless epoch that any later band reads as its own and is then never
  /// armed. [clears] is [_alarmClears] from the same moment.
  Future<void> _onArmed(DateTime when, int epoch,
      {bool echoed = false,
      required String? armedFor,
      required int clears}) async {
    if (clears != _alarmClears) {
      _log('[alarm] cleared while this arm was waiting for its reply; '
          'not recording it.');
      return;
    }
    // Lights follow the alarm only once a band holds it; best effort.
    if (armedFor == paired?.remoteId) {
      _requestHueSunrise(when, epoch);
    }
    if (armedFor != paired?.remoteId) {
      _log('[alarm] the band that took this alarm is no longer paired; '
          'not recording it.');
      return;
    }
    final gen = ++_armGen;
    _savedAlarm = epoch;
    device.alarmEpoch = epoch; // optimistic display
    final setAtMs = DateTime.now().millisecondsSinceEpoch;
    _alarm.set(epoch, setAtMs); // await event 56
    if (echoed) _alarm.confirmed = true;
    _alarmAutoRetried = false; // a fresh arm gets its one retry
    _alarmGraceExtensions = 0;
    final prefs = await SharedPreferences.getInstance();
    // A newer arm (or a clear) during the await owns what is persisted now.
    if (_disposed || _armGen != gen) return;
    // Asked again right before the epoch write: the helper awaits, and a clear
    // or newer arm in those gaps must not be overwritten by this older epoch.
    if (!await saveArmedAlarmEpoch(prefs, epoch, armedFor,
        stillCurrent: () => !_disposed && _armGen == gen)) {
      return;
    }
    if (_disposed || _armGen != gen) return;
    await prefs.setInt('alarm_set_at_ms', setAtMs);
    if (_disposed || _armGen != gen) return;
    // Not confirmed yet — event 56 (below, in _handleAlarmEvent) flips this.
    await prefs.setBool('alarm_epoch_confirmed', echoed);
    if (_disposed || _armGen != gen) return;
    await prefs.remove('alarm_fired_for_epoch');
    if (_disposed || _armGen != gen) return;
    if (echoed) {
      await _finishEchoConfirmed(prefs, gen);
      return;
    }
    // The alert timers below live in memory only; this lets a relaunch
    // still send the critical alert if the process dies before it goes out.
    await prefs.remove('alarm_pending_until');
    if (_disposed || _armGen != gen) return;
    await prefs.setStringList('alarm_latch_alert', [
      '$epoch',
      '${alarmLatchAlertAtMs(DateTime.now().millisecondsSinceEpoch, _alarm.graceMs)}',
    ]);
    if (_disposed || _armGen != gen) return;
    // Nudge the UI once the grace window elapses so an unconfirmed alarm flips to
    // its soft warning even if no event ever arrives.
    _armAlarmGraceTimer(when);
    notifyListeners();
  }

  /// The strap's reply echoed the armed wake time: drop the pending-warning
  /// state and re-decide the 7pm "no alarm tonight" reminder, which was
  /// scheduled before this arm (event 56 does the same when it lands).
  ///
  /// [gen] scopes it to the arm that was echoed: a newer arm that took over
  /// during the awaits above owns the timer and the pending alert now.
  Future<void> _finishEchoConfirmed(SharedPreferences prefs, int gen) async {
    if (_disposed || _armGen != gen) return;
    await prefs.remove('alarm_latch_alert');
    if (_disposed || _armGen != gen) return;
    await prefs.remove('alarm_pending_until');
    if (_disposed || _armGen != gen) return;
    _alarmGraceTimer?.cancel();
    unawaited(_ensureRemindersScheduled());
    notifyListeners();
  }

  /// (Re)arm the "grace window elapsed" timer. One helper so the grace
  /// duration and the retry wiring can't drift between the two call sites.
  void _armAlarmGraceTimer(DateTime when) {
    _alarmGraceTimer?.cancel();
    _alarmGraceTimer = Timer(
      alarmGraceTimerDelay(_alarm.graceMs, retryLeft: !_alarmAutoRetried),
      () => unawaited(_onAlarmGraceElapsed(when)),
    );
  }

  /// Every retry is spent and 56 still hasn't come. While connected a slow
  /// strap can still confirm, so the critical alert waits; [_handleAlarmEvent]
  /// cancels this timer when 56 lands, and the alert re-checks confirmation.
  void _escalateAlarmLatchFailed(int epoch) {
    // A retry that resumes after a newer arm must not cancel that arm's timer.
    if (_savedAlarm != epoch) return;
    _alarmGraceTimer?.cancel();
    _alarmGraceTimer = Timer(alarmLatchAlertDelay(connected: isConnected), () {
      if (!_disposed) unawaited(_notifyAlarmLatchFailed(epoch));
    });
  }

  /// Grace window elapsed with no event 56. Before showing the soft warning,
  /// try ONE silent re-arm — if the strap really did latch it and only the
  /// confirmation notification was dropped, this re-send gives it a second
  /// chance to confirm without the user having to notice or do anything.
  Future<void> _onAlarmGraceElapsed(DateTime when) async {
    if (_disposed || _alarm.confirmed) return;
    final epoch = when.millisecondsSinceEpoch ~/ 1000;
    // A newer alarm was armed while this timer was pending — that set owns the
    // confirmation machine now; retrying the stale time would clobber it.
    if (_savedAlarm != epoch) return;
    // A running offload holds the strap's events back, so silence now says
    // nothing about whether the arm latched, and a re-send would only add
    // traffic to the busy link. Wait another window instead.
    if (isConnected &&
        engine.offloadActive &&
        _alarmGraceExtensions < _maxAlarmGraceExtensions) {
      _alarmGraceExtensions++;
      // The persisted deadline must move with the window, or a relaunch inside
      // it resumes the old one and warns during the extension.
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      _alarm.set(epoch, nowMs);
      final gen = _armGen;
      // A newer arm (even of the same epoch) or a confirmation may land
      // during any await below; a re-arm restamps `setAtMs`.
      bool stale() =>
          _disposed ||
          _armGen != gen ||
          _savedAlarm != epoch ||
          _alarm.confirmed ||
          _alarm.setAtMs != nowMs;
      unawaited(SharedPreferences.getInstance().then((p) async {
        if (stale()) return;
        await p.setStringList('alarm_latch_alert',
            ['$epoch', '${alarmLatchAlertAtMs(nowMs, _alarm.graceMs)}']);
        if (stale()) return;
        await p.setStringList(
            'alarm_pending_until', ['$epoch', '${nowMs + _alarm.graceMs}']);
      }));
      _armAlarmGraceTimer(when);
      notifyListeners();
      return;
    }
    if (_alarmAutoRetried || !isConnected) {
      // Offline, the first window is also the last, but its timer fired just
      // before it closes; end it so this rebuild lands on the warning.
      _alarm.setAtMs = null;
      notifyListeners();
      _escalateAlarmLatchFailed(epoch);
      return;
    }
    _alarmAutoRetried = true;
    // Keep showing "waiting" while the re-send is in flight instead of
    // flashing the warning between the two windows.
    _alarm.set(epoch, DateTime.now().millisecondsSinceEpoch);
    var rearmed = false;
    var echoed = false;
    final gen = _armGen;
    try {
      // gen5 made setAlarm return the armed instant (null = the write never
      // reached the band) where it used to return a bool. Same signal, so the
      // retry bookkeeping below is unchanged.
      final r = await engine.armAlarm(when);
      rearmed = r.armed != null;
      echoed = r.echoed;
    } catch (e) {
      _log('[alarm] auto-retry re-arm failed: $e');
    }
    // A newer arm, a clear or an adopted headless arm during the write owns
    // the window, the retry budget and the timer now; this result is stale.
    if (_disposed || _armGen != gen) return;
    // The write itself never landed, so the one retry was not actually spent —
    // give it back rather than latching this alarm out of any future retry.
    if (!rearmed) {
      _alarmAutoRetried = false;
      // End the window opened above so the warning shows now.
      if (_savedAlarm == epoch && !_alarm.confirmed) _alarm.setAtMs = null;
    }
    // dispose() ran while the write was in flight — do NOT create a timer it
    // no longer has any chance to cancel (it would keep poking a torn-down
    // engine on every fire).
    if (_disposed) return;
    // Re-check staleness after the await for the same reason as above.
    if (echoed && _armGen == gen && _savedAlarm == epoch && !_alarm.confirmed) {
      // The retry's reply named this wake time: confirmed, no second window.
      _alarm.confirmed = true;
      final prefs = await SharedPreferences.getInstance();
      // A newer arm during the await owns the persisted flag now.
      if (_disposed || _armGen != gen || _savedAlarm != epoch) return;
      await prefs.setBool('alarm_epoch_confirmed', true);
      await _finishEchoConfirmed(prefs, gen);
      return;
    }
    if (rearmed && _savedAlarm == epoch && !_alarm.confirmed) {
      _alarm.set(epoch, DateTime.now().millisecondsSinceEpoch);
      _armAlarmGraceTimer(when);
      return;
    }
    notifyListeners();
    _escalateAlarmLatchFailed(epoch);
  }

  /// The "alarm not confirmed" safety notification (Feature 2.1): fires once
  /// per armed epoch, only once every retry this grace window can offer is
  /// exhausted and the strap still never confirmed. Respects its own toggle
  /// (default ON). Category device + critical priority rides the same
  /// quiet-hours exemption as the band's other own-failure alerts (flat
  /// battery, gone quiet) — a wake alarm that silently didn't latch is
  /// exactly the kind of thing quiet hours must not swallow.
  Future<void> _notifyAlarmLatchFailed(int epoch) async {
    try {
      final prefs = await NotificationPrefs.load();
      if (!alarmLatchFailed(_alarm, epoch,
          enabled: prefs.alarmLatchFailedEnabled)) {
        return;
      }
      await NotificationCenter.instance.emit(NotificationEvent(
        dedupeKey: 'alarm_latch_failed:$epoch',
        category: NotifCategory.device,
        priority: NotifPriority.critical,
        title: 'Alarm not confirmed',
        body: 'The band did not confirm this alarm — check the strap.',
        date: todayLabel(),
        route: kRouteAlarm,
        osId: NotificationService.idAlarmLatchFailed,
      ));
    } catch (e) {
      _log('[alarm] latch-failure notification skipped: $e');
    }
  }

  /// Fire the strap's alarm haptics immediately — a "test buzz" so the user can
  /// confirm the band actually fires before trusting the scheduled wake.
  Future<void> testAlarmBuzz() async {
    if (!isConnected) throw Exception('Connect to your strap first');
    if (!await engine.runAlarm()) {
      throw Exception('The band did not get the buzz command — try again');
    }
  }

  Timer? _stayAwakeTimer;

  /// Whether Stay awake mode is armed.
  bool get stayAwakeOn => _stayAwakeTimer != null;

  /// Arms or disarms Stay awake. In memory only: a relaunch disarms it, so a
  /// forgotten switch can never buzz someone days later.
  void setStayAwake(bool on) {
    _disarmStayAwake();
    if (on) {
      final watch = StayAwakeWatch(
          armedAt: DateTime.now(), restingHr: _liveRestingHr?.round());
      var pending = 0;
      _liveStreamController.retainHrHold();
      _stayAwakeHeld = true;
      _stayAwakeTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        final level = watch.onTick(DateTime.now(), liveHrFresh);
        // A level the band was not there to hear waits for the link instead
        // of being lost; the ladder has already moved past it. A recovery
        // that reset the ladder drops it.
        if (level > pending) pending = level;
        if (watch.level == 0) pending = 0;
        if (pending > 0 && isConnected) {
          final l = pending;
          pending = 0;
          unawaited(_stayAwakeBuzz(l).then((ok) {
            if (!ok && watch.level >= l && l > pending) pending = l;
          }));
        }
      });
    }
    notifyListeners();
  }

  bool _stayAwakeHeld = false;

  void _disarmStayAwake() {
    _stayAwakeTimer?.cancel();
    _stayAwakeTimer = null;
    if (_stayAwakeHeld) {
      _stayAwakeHeld = false;
      _liveStreamController.releaseHrHold();
    }
  }

  @visibleForTesting
  Future<bool> debugStayAwakeBuzz(int level) => _stayAwakeBuzz(level);

  /// Short double, then a long pulse, then the alarm haptic. A gen5 band
  /// ignores the pattern number and sends one waveform, so there the first two
  /// steps feel the same.
  Future<bool> _stayAwakeBuzz(int level) async {
    try {
      if (level >= 3) return await engine.runAlarm();
      return await engine.buzzPatternDelivered(level == 1 ? 2 : 1);
    } catch (_) {
      return false; // the caller keeps the level pending and tries again
    }
  }

  /// Buzz the band when the heart rate stays raised well after the usual
  /// bedtime. Read on every keep-alive tick.
  bool get bedtimeGuardEnabled =>
      Prefs.getBool(Prefs.bedtimeGuardEnabled, false);

  Future<void> setBedtimeGuardEnabled(bool on) async {
    Prefs.setBool(Prefs.bedtimeGuardEnabled, on);
    if (!on) _setBedtimeHold(false);
    notifyListeners();
  }

  final BedtimeGuardWatch _bedtimeGuard = BedtimeGuardWatch();
  double? _bedtimeMinCached;
  String? _bedtimeMinDay;

  /// Run from the engine's 30 s keep-alive tick. Best-effort: it can only
  /// buzz the band, and any failure just skips the tick.
  bool _bedtimeHeld = false;
  bool _bedtimeBudgetLoaded = false;

  void _setBedtimeHold(bool want) {
    if (want == _bedtimeHeld) return;
    _bedtimeHeld = want;
    want
        ? _liveStreamController.retainHrHold()
        : _liveStreamController.releaseHrHold();
  }

  Future<void> _checkBedtimeGuard() async {
    try {
      if (!bedtimeGuardEnabled) {
        _setBedtimeHold(false);
        return;
      }
      final day = todayLabel();
      if (_bedtimeMinDay != day) {
        _bedtimeMinCached = (await _readCrossdaySummary()).bedtimeMin;
        // No baseline yet is asked again on the next tick, not cached all day.
        if (_bedtimeMinCached != null) _bedtimeMinDay = day;
        // The guard may have been switched off while the read was in flight.
        if (!bedtimeGuardEnabled) {
          _setBedtimeHold(false);
          return;
        }
      }
      if (!_bedtimeBudgetLoaded) {
        final saved = (await SharedPreferences.getInstance())
            .getString('bedtime_guard_budget')
            ?.split(':');
        final ms = int.tryParse(saved?.first ?? '');
        final lv = int.tryParse(saved?.last ?? '');
        if (ms != null && lv != null) {
          _bedtimeGuard.restore(DateTime.fromMillisecondsSinceEpoch(ms), lv);
        }
        // Only after the read succeeded: a throw retries on the next tick.
        _bedtimeBudgetLoaded = true;
        if (!bedtimeGuardEnabled) return;
      }
      // The live stream is held only inside the guarded window, so the guard
      // costs no battery the rest of the day.
      final inWindow = _bedtimeGuard.inWindow(DateTime.now(), _bedtimeMinCached);
      _setBedtimeHold(inWindow);
      if (!inWindow || !isConnected) return;
      final level = _bedtimeGuard.onTick(DateTime.now(),
          hr: liveHr,
          restingHr: _liveRestingHr?.round(),
          bedtimeMin: _bedtimeMinCached,
          busy: activeWorkout != null);
      if (level == 0) return;
      final nightMs = _bedtimeGuard.night?.millisecondsSinceEpoch;
      if (nightMs != null) {
        // Saved before the buzz, so a kill between two alerts cannot lose one.
        await (await SharedPreferences.getInstance())
            .setString('bedtime_guard_budget', '$nightMs:$level');
      }
      // Switched off while the write was pending: no buzz.
      if (!bedtimeGuardEnabled) return;
      await engine.buzz();
      if (level >= 2) {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        if (!bedtimeGuardEnabled) return;
        await engine.buzz();
      }
    } catch (_) {
      // Best-effort: the next tick tries again.
    }
  }

  /// Pulse the strap so it can be heard/felt during a find-my-strap hunt.
  /// Unlike [testAlarmBuzz] this NEVER throws — the hunt screen fires it on a
  /// timer and a momentary disconnect must not surface as an error dialog.
  Future<void> buzzBand() async {
    if (!isConnected) return;
    try {
      await engine.buzz();
    } catch (_) {
      // Best-effort by design: the next tick will try again.
    }
  }

  /// The UI's "Cancel-all": DISABLE_ALARM on the band, and clear the whole
  /// weekly schedule — not just the currently-armed instant — so nothing left
  /// in `alarm_schedule` can silently re-arm this on the next connect/sync.
  Future<void> disableAlarm() async {
    if (!isConnected) throw Exception('Connect to your strap first');
    // Same queue as every other alarm mutation, so cancel and saves settle in
    // call order: a save requested after the cancel runs after the clear, and
    // one requested before it finishes first.
    await _onceSerial((gen) async {
      if (_resetOrDisposed(gen)) return;
      final done = Completer<void>();
      _disableInFlight = done.future;
      try {
        await _disableAlarmNow();
        _cancelHueSunrise();
      } finally {
        if (identical(_disableInFlight, done.future)) _disableInFlight = null;
        done.complete();
      }
    });
  }

  Future<void> _disableAlarmNow() async {
    // A timed-out or dropped write leaves the alarm armed on the strap. Keep
    // the schedule and epoch so the app still shows it (and the next sync can
    // retry) instead of reporting a cancel the band never received.
    if (!await engine.disableAlarm()) {
      throw Exception("Couldn't reach your strap, so the alarm is still set");
    }
    _savedAlarm = null;
    _smartWakeFiredForEpoch = null;
    _alarmClears++;
    final gen = ++_armGen;
    device.alarmEpoch = null;
    _alarm.disable();
    _alarmGraceTimer?.cancel();
    final prefs = await SharedPreferences.getInstance();
    // An arm that landed during the await owns the persisted epoch now.
    if (_armGen == gen) await prefs.remove('alarm_epoch');
    if (_armGen == gen) await prefs.remove('alarm_epoch_confirmed');
    if (_armGen == gen) await prefs.remove('alarm_fired_for_epoch');
    if (_armGen == gen) await prefs.remove('smart_wake_fired_epoch');
    if (_armGen == gen) {
      // Cancel-all also turns Auto Wake off (keeping its chosen rule fields so
      // it can be switched back on) and clears any tonight plan.
      final next = _autoWakeConfig.copyWith(enabled: false);
      await writeAutoWakeConfig(prefs, next);
      await clearAutoWakeActivePlan(prefs);
      _autoWakeConfig = next;
      _autoWakePlan = null;
    }
    // 'alarm_schedule_cleared' tells an import that an empty schedule means
    // "cancelled", not "never set". Marked BEFORE the rows go: a crash
    // between the two leaves a marker over rows (harmless), never an empty
    // table an import could refill.
    await prefs.setBool('alarm_schedule_cleared', true);
    await LocalDb.clearAlarms();
    _cancelAlarmRetry();
    _schedule = fillDefaultAlarmSchedule(const []);
    _alarms = const [];
    // A removal that did not persist would bring the one-time alarms back on
    // the next launch; say so instead of reporting a cancel that did not hold.
    if (!await prefs.remove(kOnceAlarmsKey)) {
      notifyListeners();
      throw Exception("Couldn't clear the one-time alarms, try again");
    }
    notifyListeners();
    // Nothing is scheduled now, so the 7pm "no alarm set for tonight" check
    // armed earlier today must go too.
    unawaited(_ensureRemindersScheduled());
  }

  @visibleForTesting
  void debugFeedAlarmEvent(int id, int ts) => _handleAlarmEvent(id, ts);

  /// Strap alarm-lifecycle events (56 set / 57 fired / 58 buzz / 59 disabled). This is
  /// the authoritative confirmation the SET write actually took. The edge DOES see
  /// the protocol EventId names (strapDrivenAlarmSet == 56, …); the pure state
  /// machine matches the raw ids so it stays dependency-free.
  void _handleAlarmEvent(int id, int ts,
      {String? hex, bool bodyVerified = true}) {
    // The strap stamps events on its own RTC; the alarm was armed at
    // `when - driftSec` in that frame, so map back the same way. The fire time
    // shown and persisted below must use this mapped value too, or a strap
    // whose RTC never latched reports the alarm firing early/late by the drift.
    final drift = engine.clockRef?.driftSec ?? 0;
    final wallTs = ts + drift;
    // The body layout is only verified on gen4; elsewhere fall back to the
    // timestamp check rather than trusting 4 bytes of an unknown field.
    final bodyEpoch = hex == null || !bodyVerified
        ? null
        : AlarmConfirmation.setEventEpoch(hex);
    final effect = _alarm.onEvent(id, DateTime.now().millisecondsSinceEpoch,
        tsSec: wallTs,
        rawTsSec: ts,
        payloadEpoch: bodyEpoch == null ? null : bodyEpoch + drift);
    if (effect == null) return;
    switch (effect) {
      case AlarmEffect.confirmed:
        _alarmGraceTimer?.cancel();
        // A re-arm from a sync (tomorrow's schedule slot) never passes through
        // the foreground reminder pass, so the 7pm "no alarm tonight" check
        // armed at this morning's open would still go off. Re-decide it now.
        unawaited(_ensureRemindersScheduled());
        // Diagnostic: ALARM_SET (event 56) means the arm LATCHED on the band.
        // Its absence after a SET is the tell that the write never took.
        _log('[alarm] strap CONFIRMED arm — ALARM_SET (event $id) received.');
        final gen = _armGen;
        unawaited(() async {
          try {
            final prefs = await SharedPreferences.getInstance();
            // A newer arm during the await is not the one 56 confirmed.
            if (_armGen != gen) return;
            await prefs.setBool('alarm_epoch_confirmed', true);
          } catch (e) {
            _log('[alarm] persisting confirmation failed: $e');
          }
        }());
        // the 7pm "no alarm set for tonight" one-shot was decided before this
        // alarm latched; re-decide it now or it fires over a real alarm.
        unawaited(_ensureRemindersScheduled());
        break;
      case AlarmEffect.fired:
        _log('[alarm] strap FIRED — EXECUTED (event $id) received.');
        _alarmFiredAt = DateTime.fromMillisecondsSinceEpoch(wallTs * 1000);
        unawaited(SharedPreferences.getInstance()
            .then((p) => p.setInt('alarm_fired_at', wallTs))
            .catchError((Object e) {
          _log('[alarm] persisting the fire time failed: $e');
          return false;
        }));
        unawaited(_notifyAlarmFired());
        _startBackToSleep(_alarmFiredAt!);
        // A one-shot alarm is SPENT the moment it fires. This used to only log
        // + notify, so `alarmEpoch` kept returning the past epoch across
        // relaunches (_init reloads `alarm_epoch`) and Profile's "Smart alarm"
        // row went on advertising e.g. "06:30 (7/25)" as the CURRENT alarm
        // indefinitely — with live "Test buzz"/"Clear" affordances for an alarm
        // that is no longer armed. Clear state AND the persisted epoch.
        final firedEpoch = _savedAlarm ?? device.alarmEpoch;
        final firedSlot = firedEpoch != null
            ? DateTime.fromMillisecondsSinceEpoch(firedEpoch * 1000)
            : DateTime.fromMillisecondsSinceEpoch(wallTs * 1000);
        _clearArmedAlarmState(byBand: true);
        // ...and arm the schedule's next occurrence now (after auto-disabling
        // any one-time alarm that just fired). Otherwise nothing re-arms until
        // the next reconnect, so a link that stays up all day leaves tomorrow
        // unarmed and Home saying "Set an alarm". Computed past the slot that
        // just fired (see [alarmRearmFrom]) so a strap running slightly fast
        // doesn't re-arm the spent slot.
        unawaited(_onAlarmFiredRearm(firedEpoch, firedAt: firedSlot));
        break;
      case AlarmEffect.buzzed:
        _log('[alarm] RUN_ALARM buzz (event $id), armed slot unchanged.');
        break;
      case AlarmEffect.cleared:
        // Same persistence gap on the strap-driven clear (event 59): state was
        // nulled but `alarm_epoch` stayed on disk and came back on next launch.
        _clearArmedAlarmState(byBand: true);
        unawaited(_clearAutoWakePlan());
        _log('[alarm] cleared (event $id).');
        break;
    }
    notifyListeners();
  }

  /// Drop the armed-alarm state (in-memory + persisted). [AlarmConfirmation]'s
  /// `firedAt` deliberately survives `disable()`, so the fired-notification's
  /// dedupeKey still resolves after this runs.
  /// [byBand] for a clear the band reported: that can be an old event, and
  /// must not discard an arm still waiting for its reply.
  Future<void> _clearArmedAlarmState({bool byBand = false}) async {
    if (!byBand) _alarmClears++;
    _savedAlarm = null;
    _hueSunriseEpoch = null;
    // A re-arm of the same occurrence in this process must be able to buzz
    // again; the persisted latch goes below, the in-memory one goes now.
    _smartWakeFiredForEpoch = null;
    final gen = ++_armGen;
    device.alarmEpoch = null;
    _alarm.disable();
    _alarmGraceTimer?.cancel();
    try {
      final prefs = await SharedPreferences.getInstance();
      // An arm that landed during the await owns the persisted epoch now.
      if (_armGen != gen) return;
      await prefs.remove('alarm_epoch');
      if (_armGen != gen) return;
      await prefs.remove('alarm_epoch_confirmed');
      if (_armGen != gen) return;
      await prefs.remove('alarm_fired_for_epoch');
      // A newer arm may have latched its own early buzz while the removes
      // above were in flight; its latch is not ours to clear.
      if (_armGen != gen) return;
      await prefs.remove('smart_wake_fired_epoch');
    } catch (e) {
      _log('[alarm] clearing the persisted epoch failed: $e');
    }
  }

  Future<void> _notifyAlarmFired() async {
    if (!_alarm.firedJustNow(DateTime.now().millisecondsSinceEpoch)) {
      _log('[alarm] fire delivered late (stamped ${_alarm.firedTsSec}), '
          'not notifying.');
      return;
    }
    try {
      await NotificationCenter.instance.emit(NotificationEvent(
        dedupeKey: _alarm.firedNoticeKey,
        category: NotifCategory.reminders,
        priority: NotifPriority.critical,
        title: 'Alarm',
        body: 'Your strap alarm just fired.',
        date: todayLabel(),
        route: kRouteAlarm,
      ));
    } catch (e) {
      _log('[alarm] fired-notification skipped: $e');
    }
  }

  Future<void> renameStrap(String name) async {
    if (!isConnected) throw Exception('Connect to your strap first');
    if (!await engine.setStrapName(name)) {
      throw Exception('The write did not reach the strap');
    }
    device.strapName = name; // optimistic
    await engine.getStrapName();
    notifyListeners();
  }

  // ── session: drain history, go live, stay connected ──────────────────────────
  Future<void> openSession({bool foreground = true}) {
    final opened = _sync.openSession(foreground: foreground);
    // A process the OS started in the background skipped this at launch. The
    // call above has already lifted the background flag.
    if (foreground) unawaited(_rescoreHeldImports());
    return opened;
  }
  Future<void> forceResync() => _sync.forceResync();
  Future<void> foregroundCatchUp() => _sync.foregroundCatchUp();
  Future<void> syncNow() => _sync.syncNow();
  Future<SyncReport> syncForShortcut(ShortcutSyncTask task) =>
      _sync.syncForShortcut(task);

  /// The ONE place the band's HIGH_FREQ_SYNC prompt is programmed. Two
  /// requesters, one decision (`BandPromptPolicy`): the smart-wake window
  /// (61 s, ahead of an alarm) and, on iOS while backgrounded, the 15-min
  /// keep-alive prompt that replaced the 1 Hz HR stream as the thing that
  /// wakes a suspended process. Called on connect, after the backlog drains,
  /// on every background (re)connect, from the 25-min background tick (lease
  /// renewal), on backgrounding and on foreground reclaim.
  ///
  /// SERIALIZED and COALESCING, same shape as the engine's live reconciler:
  /// a call that lands while a pass is running marks it stale and shares its
  /// future; the pass loops until a run sees no newer request. Without this,
  /// a background pass whose ENTER write was still in flight when the user
  /// foregrounded could outlive the foreground pass's EXIT (which, seeing
  /// nothing requested yet, would not even be written), leaving the band
  /// prompting in the foreground with the engine believing it asked for it.
  Future<void> _refreshHighFreqWakeWindow() {
    final running = _bandPromptRun;
    if (running != null) {
      _bandPromptRestale = true;
      return running;
    }
    final run = _bandPromptRun = () async {
      try {
        do {
          _bandPromptRestale = false;
          await _refreshHighFreqWakeWindowOnce();
        } while (_bandPromptRestale);
      } finally {
        _bandPromptRun = null;
      }
    }();
    return run;
  }

  Future<void>? _bandPromptRun;
  bool _bandPromptRestale = false;

  Future<void> _refreshHighFreqWakeWindowOnce() async {
    if (!engine.isConnected) return;
    try {
      final now = DateTime.now();
      final wake = resolveActiveWakeContext(
        alarms: _alarms,
        config: _autoWakeConfig,
        plan: _autoWakePlan,
        spentNightLabel: _autoWakeSpentNight,
        pairedRemoteId: paired?.remoteId,
        now: now,
      );
      final armed = armedSmartWakeWindowForAlarms(
          epoch: alarmEpoch, alarms: _alarms);
      DateTime? scheduledEnd;
      var scheduledMinutes = 0;
      if (wake.smartWindowMinutes > 0 &&
          wake.smartWindowStart != null &&
          wake.smartWindowEnd != null) {
        scheduledEnd = wake.smartWindowEnd;
        final span = wake.smartWindowEnd!
            .difference(wake.smartWindowStart!)
            .inMinutes;
        scheduledMinutes = span > 0 ? span : wake.smartWindowMinutes;
      } else if (armed != null) {
        scheduledEnd = armed.windowEnd;
        scheduledMinutes = armed.minutes;
      }
      final plan = await HighFreqWakeWindow.planNow(
        scheduledWindowEnd: scheduledEnd,
        scheduledWindowMinutes: scheduledMinutes,
      );
      final target = plan.targetWake;
      final iosBackgrounded = _background && Platform.isIOS;
      final req = BandPromptPolicy.plan(
        smartWake: plan.shouldEnable && target != null
            ? BandPromptRequest.smartWake(
                target: target,
                // Use the extended lease (preSyncAt → targetWake) so the band
                // prompts from preSyncAt onward, backfilling decoded_onehz
                // with the last ~3h of nocturnal data before the smart-wake
                // window opens. Falls back to the shipped 90-min lease when
                // preSyncAt is null (no plan / outside extended window).
                lease: plan.leaseFrom(now) ?? HighFreqWakeWindow.lease,
                source: plan.source,
              )
            : null,
        autoWakeOnset: wake.needsOnsetWatch,
        iosBackgrounded: iosBackgrounded,
        currentReason: engine.highFreqReason,
        currentUntil: engine.highFreqUntil,
        now: now,
      );
      if (req == null) {
        await engine.applyHighFreqWakeWindow(
          enabled: false,
          targetWake: null,
          reason: plan.source,
        );
      } else {
        await engine.applyHighFreqWakeWindow(
          enabled: true,
          targetWake: req.until,
          duration: req.duration,
          intervalSeconds: req.intervalSeconds,
          reason: req.reason,
        );
      }
      _log(
        '[SYNC] Band prompt: smartWake=${plan.shouldEnable} '
        '(source=${plan.source} samples=${plan.sampleCount}) '
        'autoWakeWatch=${wake.needsOnsetWatch} '
        'iosBackground=$iosBackgrounded → ${req ?? 'off'}',
      );
    } catch (e) {
      _log('[SYNC] Band prompt refresh skipped: $e');
    }
  }

  Future<void> endSession() => _sync.endSession();
  String get status => _sync.status;
  DateTime? get lastDataAt => _sync.lastDataAt;
  bool get syncingNow => _sync.syncingNow;
  int get completedSyncs => _sync.completedSyncs;

  /// A wearable's session banked something to derive. With no band paired
  /// Home's Sync is the wearable's, so this also ends an earlier failed one;
  /// with a band it says nothing about the band's.
  @visibleForTesting
  void wearableStored() {
    if (!isPaired) {
      _sync.completedSyncs++;
      notifyListeners();
    }
    _deriveScheduler.requestHeavy();
  }

  DateTime? get lastRecordAt => _sync.lastRecordAt;

  /// The raw record frontier (`rec_ts_hw`), including a sub-floor value from a
  /// strap whose RTC was never set. [lastRecordAt] drops that for display;
  /// diagnostics (the support report) keep it, since it is what tells support
  /// the strap's clock state.
  int? get recordFrontierTs => _sync.lastRecTs;

  /// Records were banked but their timestamp is unusable (a never-set strap
  /// RTC), so "last data" is neither a date nor "nothing banked yet". Two
  /// shapes: a sub-floor `rec_ts_hw` left by older builds, or (today) records
  /// the gate archived without ever moving the frontier.
  bool get bandRecordTimeUnknown =>
      lastRecordAt == null &&
      (recordTimestampUntrusted(recordFrontierTs) || _bandUntimedArchive);

  /// A derive job is running RIGHT NOW — the backlog just landed and the
  /// pipeline is computing what it means. Surfaced so a screen sitting on
  /// "nothing yet" can say it is being worked on rather than looking dead.
  /// Thin reads of [_deriveScheduler]'s own state; `onChanged: notifyListeners`
  /// already ticks on every transition, so nothing new to wire.
  bool get deriving => _deriveScheduler.running;

  /// A job is queued behind its settle window (the offload/workout just
  /// ended) — about to run, not running yet. Kept distinct from [deriving]
  /// only because a caller may want to say "about to" rather than "is".
  bool get derivePending =>
      _deriveScheduler.pendingLight || _deriveScheduler.pendingHeavy;

  /// Days the running derive pass has worked through, and how many it
  /// planned; null when no pass is counting days. A listenable of its own (see
  /// [DeriveCoordinator.dayProgress]), not part of this notifier's state.
  ValueListenable<({int done, int total})?> get deriveDayProgress =>
      _deriveCoordinator.dayProgress;

  /// What the sync progress bar is built from: the window the band said it
  /// holds in answer to the latest GET_DATA_RANGE request, and the newest
  /// record the phone has banked, all on the band's clock. A window that does
  /// not answer the latest request (one is in flight, or its reply was
  /// rejected) is an earlier session's and is withheld, so the bar never
  /// measures this drain against it. Turned into a fraction by
  /// [downloadProgress]; raw here so a `select` on it rebuilds only when one
  /// of the three moves.
  ({int? oldest, int? newest, int? frontier}) get downloadWindow {
    final d = device;
    final fresh = d.dataRangeFresh;
    return (
      oldest: fresh ? d.dataRangeOldest : null,
      newest: fresh ? d.dataRangeNewest : null,
      frontier: _lastRecTs,
    );
  }

  Future<bool> bluetoothReady() async {
    if (!await FlutterBluePlus.isSupported) return false;
    // CoreBluetooth boots in `unknown` before settling — `.first` loses that
    // race and misreads a powered-on adapter as off. Wait for a determinate
    // state (bounded, in case it never settles).
    final state = await FlutterBluePlus.adapterState
        .firstWhere((s) => s != BluetoothAdapterState.unknown)
        .timeout(
          const Duration(seconds: 3),
          onTimeout: () => BluetoothAdapterState.unknown,
        );
    return state == BluetoothAdapterState.on;
  }

  // The live HRV spot-check that used to live here is GONE. It was fully
  // implemented — 60 s of RR-bearing frames handed to the repository seam —
  // and no screen ever started one, so `spotActive` was a permanently-false
  // term in the old live-consumer gate and a dead branch on every live frame. The
  // LocalRepository seam (`spotCheck`) is still there for whoever builds the
  // screen; the half-wired state machine is not.

  // ── guided breathing ───────────────────────────────────────────────────────
  bool get breathingActive => _breathingController.breathingActive;
  set breathingActive(bool value) => _breathingController.breathingActive = value;

  /// The clock a breathing session is timed by. Tests only — the app never
  /// replaces it.
  @visibleForTesting
  DateTime Function() get breathingNow => _breathingController.breathingNow;
  @visibleForTesting
  set breathingNow(DateTime Function() value) =>
      _breathingController.breathingNow = value;

  BreathPattern get breathingPattern => _breathingController.breathingPattern;
  set breathingPattern(BreathPattern value) =>
      _breathingController.breathingPattern = value;

  DateTime? get breathingStartedAt => _breathingController.breathingStartedAt;
  Duration? get breathingTarget => _breathingController.breathingTarget;

  Map<String, dynamic>? get breathingResult =>
      _breathingController.breathingResult;
  set breathingResult(Map<String, dynamic>? value) =>
      _breathingController.breathingResult = value;

  String? get breathingError => _breathingController.breathingError;
  set breathingError(String? value) => _breathingController.breathingError = value;

  // ── quiet windows either side of the paced block ───────────────────────────
  //
  // The lifecycle, not the statistics, is what blocked this. The live streams
  // were enabled by [startBreathingSession] and torn down by
  // [stopBreathingSession], and the frame buffer was cleared at start — so the
  // two minutes BEFORE the pacing had no streams and the two minutes AFTER it
  // had neither streams nor a buffer. A window therefore brackets the session
  // rather than living inside it: it owns the stream enable, survives the
  // paced block's start and stop, and hands the buffer over at each boundary.
  //
  // Only the two quiet windows are stored. The paced block's own RMSSD is not
  // computed here and has nowhere to go — see `lib/stress/session_effect.dart`.

  /// True while a quiet window is capturing outside the paced block.
  bool get breathingWindowOpen => _breathingController.breathingWindowOpen;
  set breathingWindowOpen(bool value) =>
      _breathingController.breathingWindowOpen = value;

  /// Open the quiet window: HR stream on, frames buffering, no pacing yet.
  /// The window is an HR owner in its own right (see [_liveOwners]), so the
  /// paced block's stop cannot turn off a stream the post window still reads.
  Future<void> openBreathingWindow() =>
      _breathingController.openBreathingWindow();

  /// Close the window, measure both quiet stretches and attach them to the
  /// banked session. Safe to call when no window is open.
  ///
  /// RMSSD comes from the SAME seam the live spot-check uses, so the two
  /// windows are cleaned and estimated identically — a pre window scored one
  /// way and a post window another would produce a difference that is entirely
  /// method.
  Future<void> closeBreathingWindow() =>
      _breathingController.closeBreathingWindow();

  /// Begin a guided-breathing session. Requires a connected band.
  Future<void> startBreathingSession({
    BreathPattern? pattern,
    Duration? target,
  }) =>
      _breathingController.startBreathingSession(pattern: pattern, target: target);

  /// End the guided-breathing session and bank it.
  ///
  /// A session shorter than a minute is NOT recorded. Opening the screen and
  /// closing it again is not a breathing session, and a history full of
  /// 4-second entries would bury the real ones.
  Future<void> stopBreathingSession() =>
      _breathingController.stopBreathingSession();

  /// Past sessions, newest first.
  Future<List<Map<String, dynamic>>> breathingHistory({int limit = 30}) =>
      _breathingController.breathingHistory(limit: limit);

  /// Buzz the strap at a breathing or interval phase boundary.
  ///
  /// Distinct patterns per phase so the cue is legible without looking: a
  /// longer buzz to breathe in, a shorter one to breathe out, a double for a
  /// hold. Never throws and never awaits the caller — this fires from a frame
  /// callback, and a momentary disconnect must not interrupt the session or
  /// stall the animation.
  void buzzBreathPhase(BreathPhaseKind kind) =>
      _breathingController.buzzBreathPhase(kind);

  /// The whole session is over, as opposed to one phase of it.
  ///
  /// Its own pattern rather than a repeat of the phase cue: repeated
  /// `runHapticsPattern` frames serialize on the BLE write chain and arrive
  /// milliseconds apart, re-triggering the firmware's haptic engine while it
  /// is still playing — so N of them are felt as one, and the user cannot tell
  /// "round over" from "session over".
  void buzzSessionComplete() => _breathingController.buzzSessionComplete();

  // GUIDED STEP CALIBRATION REMOVED (v56).
  //
  // A short live walk used to teach a personal `refEnmo` + cadence, which was
  // consumed by ONE caller: the 1 Hz `dailyStepEstimate`. That estimator is
  // gone (1 Hz cannot resolve gait — see the kAlgoVersion v55 note), so the
  // calibration had no reader left. It kept a "Calibrate steps" row on the
  // Steps screen that told the user their walk had taught the app something
  // when nothing read the result. The Tier-A 100 Hz AN-2554 pedometer is
  // threshold-based and never needed it.

  // ── live session coach ───────────────────────────────────────────────────────
  LiveWorkoutState? get activeWorkout => _workoutController.activeWorkout;
  set activeWorkout(LiveWorkoutState? value) =>
      _workoutController.activeWorkout = value;

  RouteTracker? get routeTracker => _workoutController.routeTracker;

  GpsPermissionStatus? get routeLocationIssue =>
      _workoutController.routeLocationIssue;
  set routeLocationIssue(GpsPermissionStatus? value) =>
      _workoutController.routeLocationIssue = value;

  int? get liveZone => _workoutController.liveZone;

  /// Heart rate stayed high after the last workout; Home shows a card.
  bool get recoveryStallActive => _workoutController.recoveryStallActive;
  double? get liveDistanceKm => _workoutController.liveDistanceKm;
  bool get routeTracking => _workoutController.routeTracking;
  @visibleForTesting
  bool get workoutTicking => _workoutController.isTicking;

  int get _restingHr => (user?['resting_hr'] as num?)?.round() ?? 60;

  /// Latest MEASURED nightly resting HR (`metric_series` key 'rhr'), or null
  /// before the first night has been derived. Refreshed on init and whenever a
  /// workout starts, since RHR moves on the scale of weeks.
  double? _nightlyRhr;

  /// The resting-HR anchor for SCORING a live session: the measured nightly
  /// value, else a user-supplied one, else nothing.
  ///
  /// Deliberately not [_restingHr], which falls back to 60 bpm. That default is
  /// fine for display copy, but as a term inside the Banister formula it would
  /// turn an absent input into a confident-looking strain number — exactly the
  /// fabrication the honesty contract forbids. No anchor, no score.
  double? get _liveRestingHr =>
      _nightlyRhr ?? (user?['resting_hr'] as num?)?.toDouble();

  /// TS-03 — the highest heart rate the band has ever OBSERVED, and the last
  /// 28 nightly resting values. The two anchors [trainingZones] bands on; both
  /// are cross-day reads, so they are cached here rather than queried when a
  /// user taps start. Absent is the ordinary case and yields the age estimate.
  double? _observedCeilingBpm;
  List<double> _rhr28 = const [];

  Future<void> _refreshNightlyRhr() async {
    try {
      _observedCeilingBpm = (await LocalDb.observedHrCeiling())?.bpm;
      // BEFORE the resting-HR early return below: a user with no nightly
      // series still has a quiet level once three days are measured.
      final live = activeWorkout;
      if (live != null) {
        // Its own guard: a failed fill leaves the gauge at "—" but must not
        // skip the resting-HR refresh below.
        try {
          await _workoutController.fillLiveQuietLevel(live);
        } catch (_) {}
      }
      _rhr28 = await LocalDb.trailingSeriesValues('rhr', 28);
      final vals = await LocalDb.trailingSeriesValues('rhr', 7);
      // An emptied series (reset, deleted days) drops the old anchor too.
      _nightlyRhr = vals.isEmpty ? null : steadyLiveRhr(_rhr28, vals.last);
      if (vals.isEmpty) return;
      // Adopt it into a session that started before this read completed, but
      // only to FILL A GAP — overwriting an anchor a running session was
      // already scored against would move its number mid-workout.
      final w = activeWorkout;
      if (w != null && w.restingHr == null) {
        w.restingHr = _liveRestingHr;
        notifyListeners();
      }
    } catch (_) {
      /* best effort — falls back to the user-supplied RHR, or abstains */
    }
  }

  void startWorkout({
    double targetKcal = 300,
    String? workoutId,
    String type = 'other',
  }) =>
      _workoutController.startWorkout(
        targetKcal: targetKcal,
        workoutId: workoutId,
        type: type,
      );

  Future<void> retryRouteTracking() => _workoutController.retryRouteTracking();

  Future<void> retryRouteAfterSettings() =>
      _workoutController.retryRouteAfterSettings();

  Future<void> maybeFinishFromLiveActivity() =>
      _workoutController.maybeFinishFromLiveActivity();

  /// Same idea as [maybeFinishFromLiveActivity] but for the breathing
  /// session's own Live Activity stop button (EndBreathingIntent sets
  /// `end_breathing_session` — a separate flag so the two Live Activities'
  /// stop buttons never collide). Call on app resume.
  Future<void> maybeStopBreathingFromLiveActivity() =>
      _breathingController.maybeStopBreathingFromLiveActivity();

  Future<void> _reconcileOrphanedLiveWorkout() =>
      _workoutController.reconcileOrphanedLiveWorkout();

  /// Retire the auto-detected suggestion(s) a just-finalized session covers,
  /// mirroring `_writeManualSession`'s cleanup so a live-tracked "Start
  /// Workout" finish (or an orphaned-session reconcile) doesn't leave a
  /// "did you work out?" prompt for something already logged. Best-effort —
  /// a cleanup failure never undoes the already-saved session.
  Future<void> _dismissSupersededSuggestions({
    required int startSec,
    required int endSec,
  }) async {
    try {
      final sug = await LocalDb.activeWorkoutSuggestions();
      for (final id in supersededSuggestionIds(
        sug,
        startSec: startSec,
        endSec: endSec,
      )) {
        await LocalDb.dismissWorkoutSuggestion(id);
      }
    } catch (_) {
      /* suggestion cleanup is best-effort — the session is already saved */
    }
  }

  Future<void> stopWorkout({DateTime? endedAt}) =>
      _workoutController.stopWorkout(endedAt: endedAt);

  /// The last session a stop dropped as under a minute with nothing typed.
  String? get droppedSessionId => _workoutController.droppedSessionId;
  bool wasDropped(String id) => _workoutController.wasDropped(id);

  Future<void> deleteWorkout(String id) => _workoutController.deleteWorkout(id);

  // ── band-gesture actions (in-app) ─────────────────────────────────────────────
  // Driven by the double-tap dispatcher (lib/gestures).

  /// Double-tap → start a workout if none is live, else end the active one.
  /// CLOUD EXCISED: the workout now lives purely in-app (the local live engine).
  /// The repo seam start/end calls will be re-wired to local persistence later.
  Future<void> _toggleWorkoutFromGesture() async {
    try {
      if (activeWorkout != null) {
        // stopWorkout already saves (or drops) the session at the stop time;
        // a second endWorkout would re-stamp end_ts to now, after the flush.
        await stopWorkout();
      } else {
        String? id;
        try {
          final w = await repo?.startWorkout('other');
          id = w?['workout_id'] as String?;
        } catch (_) {
          /* seam not implemented yet; still start locally */
        }
        startWorkout(workoutId: id, type: 'other');
      }
      await HapticFeedback.mediumImpact();
    } catch (e) {
      _log('[gesture] workout toggle failed: $e');
    }
  }

  /// One water write at a time. `_logWaterFromGesture` reads the day, awaits, then
  /// writes the whole map back, and `postJournalMetrics` REPLACES the day — so two
  /// taps overlapping that await both read the same total and the second write eats
  /// the first glass. Same guard the nutrition screen's `+` already uses. This is not
  /// a second debounce (the dispatcher owns that); it is the read-modify-write lock.
  bool _writingWaterFromGesture = false;

  /// Double-tap → add one glass to today's water. Step and ceiling come from the
  /// journal field spec, so a wrist tap and the on-screen `+` always agree.
  Future<void> _logWaterFromGesture() async {
    final r = repo;
    if (r == null || _writingWaterFromGesture) return;
    _writingWaterFromGesture = true;
    try {
      final spec = kJournalFieldsByKey['water_ml']!;
      // Calendar day, not the log day: Nutrition reads and `+` writes water
      // under the calendar date, and the two paths must hit the same row.
      final date = todayLabel();
      // Inside the try: the READ can throw too, and a guard set before it would
      // stay set forever. Through editJournalMetrics, not get-then-post: the
      // tap can land while a screen or the coach is writing the same day, and
      // whichever replaced the day second would erase the other's field.
      await r.editJournalMetrics(date, (fields) {
        final now = fields['water_ml']?.value ?? 0;
        fields['water_ml'] = JournalMetricValue(
          (now + spec.step).clamp(0, spec.max).toDouble(),
        );
      });
      // An open Nutrition screen shows the glass.
      if (!_disposed) bumpInsights();
      _log('[gesture] water logged (+${spec.step.round()} ${spec.unit})');
      await HapticFeedback.mediumImpact();
    } catch (e) {
      _log('[gesture] log water failed: $e');
    } finally {
      _writingWaterFromGesture = false;
    }
  }

  /// Double-tap → stamp a timestamped tag onto today's journal (read-modify-write so
  /// existing tags/note survive). "Remember this" for a spike, a set, a feeling.
  Future<void> _markMomentFromGesture() async {
    final r = repo;
    if (r == null) return;
    try {
      final now = DateTime.now();
      // The log day, like the journal screen and markJournalDone.
      final date = logDayLabel(now, Prefs.logDayRollover);
      final hhmm =
          '${now.hour.toString().padLeft(2, '0')}:'
          '${now.minute.toString().padLeft(2, '0')}';
      List<String> tags = [];
      String note = '';
      try {
        final journal = await r.getJournal(range: '7d');
        final today = journal.firstWhere(
          (e) => e['date'] == date,
          orElse: () => <String, dynamic>{},
        );
        tags =
            (today['tags'] as List?)?.map((e) => e.toString()).toList() ?? [];
        note = (today['note'] as String?) ?? '';
      } catch (_) {
        /* fresh day / seam not implemented — start clean */
      }
      tags.add('moment $hhmm');
      await r.postJournal(date, tags, note);
      BriefingStore.markJournalDone(date);
      unawaited(refreshAiReminders());
      if (!_disposed) bumpInsights();
      _log('[gesture] moment marked at $hhmm');
      await HapticFeedback.mediumImpact();
    } catch (e) {
      _log('[gesture] mark moment failed: $e');
    }
  }
}

/// A sleep correction no re-derive can apply, so nothing was written: the
/// day's substrate has been pruned, or ([eveningPruned]) the day is the oldest
/// one kept and the night asked for starts before the midnight prune cut.
class SleepCorrectionUnavailable implements Exception {
  SleepCorrectionUnavailable(this.day,
      {this.eveningPruned = false, this.napOverlap = false});
  final String day;

  /// A nap the user logged or confirmed covers part of the window.
  final bool napOverlap;
  final bool eveningPruned;
  @override
  String toString() => napOverlap
      ? 'a nap on $day covers part of that window'
      : eveningPruned
      ? 'the evening before $day is no longer recorded'
      : 'no recordings left to re-analyse $day';
}

/// What one phone step read has stored so far, shared with the timeout that
/// may retire it.
class _PhoneReadProgress {
  int days = 0;
  bool pastDayChanged = false;
  bool retired = false;
}

/// The band picked to replace the paired one IS the paired one. Nothing was
/// touched. Said out loud because returning quietly made the pairing screen
/// report "Paired" for a replacement that never happened.
class SameBandSelectedException implements Exception {
  const SameBandSelectedException();
  @override
  String toString() =>
      'That band is already paired. Choose a different band to replace it.';
}

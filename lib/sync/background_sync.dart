// Headless LOCAL drain — runs the connect → drain → store-locally flow with NO UI,
// NO Provider, and (since the cloud excision) NO upload. "Comes, does its job, goes."
// Invoked by the iOS CoreBluetooth-restoration RECOVERY path (ios_ble_restore.dart)
// when the band reappears after the live connection dropped.
//
// There is NO OS periodic scheduler on Android (the old WorkManager tasks were
// removed — background_derivation.dart is a tombstone; main.dart still cancels
// their persisted registrations by name). iOS registers opportunistic BGTasks
// (ios_bg_task.dart) that are never guaranteed. Continuous capture is the
// kept-alive live connection in AppState. This is purely the relaunch-recovery
// fallback that pulls the band's offline flash backlog into the local SQLite
// store (lib/data/db.dart), the system of record. A missed run is harmless;
// the next reconnect catches up from the non-destructive cursor.

import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;
import 'package:shared_preferences/shared_preferences.dart';

import '../ble/adapters/_registry.dart';
import '../ble/adapters/host.dart' show BandHost;
import '../ble/adapters/whoop_gen4.dart' show WhoopFramedAdapter;
import '../ble/ble_engine.dart';
import '../ble/ble_state.dart' show AlarmConfirmation;
import '../ble/colmi_link.dart';
import '../ble/helio_strap_link.dart';
import '../ble/session_link.dart';
import '../ble/coros_link.dart';
import '../ble/garmin_link.dart';
import '../ble/miband_link.dart';
import '../ble/oura_link.dart';
import '../ble/pebble_link.dart';
import '../ble/polar_loop_link.dart';
import '../ble/ultrahuman_link.dart';
import '../compute/derivation_engine.dart';
import '../compute/profile.dart';
import '../data/db.dart';
import '../ecg/ecg_guard_store.dart';
import '../ecg/ecg_recovery.dart';
import '../ecg/ecg_transport.dart';
import '../notify/notification_center.dart';
import '../notify/notification_event.dart';
import '../state/alarm_schedule.dart';
import '../state/auto_wake.dart';
import '../state/auto_wake_runtime.dart';
import '../state/wake_context.dart';
import 'band_ownership.dart';
import 'high_freq_wake_window.dart';
import 'legacy_alarm_sync.dart';
import 'reset_gate.dart';
import 'paired_device.dart';
import 'sync_policy.dart';

/// Headless mirror of the foreground `AlarmConfirmation` self-heal: an
/// ALARM_SET event (56) means the strap has this arm latched, independent of
/// whatever `armNextScheduledOccurrence` decided this cycle (its same-epoch
/// dedupe returns `epoch: null` and skips the re-arm/poll block entirely, so
/// this is the only place headless ever sees a live confirmation). Extracted
/// so the write can be unit-tested without the full drain harness.
///
/// [tsSec] is the event's own timestamp mapped to wall seconds. The strap
/// re-sends already-delivered events after a reconnect, so a 56 from an
/// earlier arm must not confirm the current one: the same replay floor as
/// `AlarmConfirmation.onEvent` (this arm's `alarm_set_at_ms` minus
/// `replaySlackSec`) applies. Null or an unset-RTC stamp can't be told apart
/// and is taken as current, as in the foreground.
@visibleForTesting
Future<void> handleHeadlessAlarmEvent(
  int id, {
  int? tsSec,
  String? remoteId,
}) async {
  final isSet = id == proto.EventId.strapDrivenAlarmSet;
  final isFired = id == AlarmConfirmation.kEvtStrapExecuted;
  if (!isSet && !isFired) return;
  final prefs = await SharedPreferences.getInstance();
  if (remoteId != null) {
    // Another isolate may have replaced or unbound the paired band mid-drain.
    await prefs.reload();
    final owner = prefs.getString(kAlarmRemoteId);
    if (owner != null && owner != remoteId) return;
  }
  final knownTs = tsSec != null && tsSec >= kMinPlausibleUnix;
  if (isSet) {
    final setAtMs = prefs.getInt('alarm_set_at_ms');
    if (knownTs &&
        setAtMs != null &&
        tsSec < setAtMs ~/ 1000 - AlarmConfirmation.replaySlackSec) {
      return;
    }
    await prefs.setBool('alarm_epoch_confirmed', true);
    return;
  }
  // Event 57 (STRAP_DRIVEN_ALARM_EXECUTED): match against the armed wake slot
  // (mirroring AlarmConfirmation.onEvent in ble_state.dart — a fire cannot
  // predate the wake time it fires for) before recording it as spent.
  final armed = remoteId == null ? prefs.getInt('alarm_epoch') : persistedAlarmEpoch(prefs, remoteId);
  if (armed == null) return;
  // payloadSlackSec, not replaySlackSec: a delayed fire from the alarm one
  // minute earlier must not mark an adjacent-minute armed slot as spent.
  if (knownTs && tsSec < armed - AlarmConfirmation.payloadSlackSec) {
    return;
  }
  await prefs.setInt('alarm_fired_for_epoch', armed);
  // Any wake alarm firing spends that noon-to-noon morning for Auto Wake so a
  // later fallback/plan cannot re-arm a second alarm for the same morning.
  await prefs.setString(
    kAutoWakeSpentNightKey,
    autoWakeSpentNightLabel(DateTime.fromMillisecondsSinceEpoch(armed * 1000)),
  );
  await clearAutoWakeActivePlan(prefs);
}

/// Event writes the engine fired and forgot (its sink is void). The end of a
/// headless drain joins them so an event 57 that arrived this wake is
/// recorded before the schedule is read for the final re-arm.
final Set<Future<void>> _pendingAlarmEvents = {};

@visibleForTesting
Future<void> trackAlarmEvent(Future<void> work) {
  final guarded = work.catchError((Object e) {
    debugPrint('[bgsync] event handling failed: $e');
  });
  _pendingAlarmEvents.add(guarded);
  guarded.whenComplete(() => _pendingAlarmEvents.remove(guarded));
  return guarded;
}

/// Wait for in-flight event writes, bounded so a stuck write can't hold the
/// headless wake open.
@visibleForTesting
Future<void> settleAlarmEvents() async {
  if (_pendingAlarmEvents.isEmpty) return;
  await Future.wait(_pendingAlarmEvents.toList())
      .timeout(const Duration(seconds: 5), onTimeout: () => <void>[]);
}

/// Headless re-arm + latch wait. No live AppState here to catch a late
/// ALARM_SET (event 56) the way the foreground grace timer does, so wait for
/// it inline, the same grace window as AlarmConfirmation, before this
/// headless connection closes. The window opens BEFORE the write: setAlarm
/// can sit up to 5s on a reply the strap never echoes, and a 56 landing in
/// that wait is still this arm's latch. Not confirmed within the window still
/// persists the epoch (optimistic, matching the foreground write) but as
/// unconfirmed, so the 7pm safety check (AppState._alarmArmedTonight) won't
/// wrongly treat an un-latched headless arm as covering tonight. If the wake
/// is cut short mid-wait nothing is persisted, so the next connect re-arms
/// instead of deduping on a stale epoch.
@visibleForTesting
Future<AlarmArmResult> headlessArmAndConfirm(Future<AlarmArmResult> Function() arm,
    Future<bool> Function(int sinceMs) latchedSince, {String? remoteId}) async {
  final armedAtMs = DateTime.now().millisecondsSinceEpoch;
  final result = await arm();
  final prefs = await SharedPreferences.getInstance();
  if (result.disabled) {
    await prefs.remove('alarm_epoch');
    await prefs.remove('alarm_epoch_confirmed');
    await prefs.remove('alarm_fired_for_epoch');
    await prefs.remove('alarm_latch_alert');
  } else if (result.epoch != null) {
    // The strap's own reply already named this wake time: no wait needed.
    final confirmed = result.echoed ||
        await awaitAlarmLatch(() => latchedSince(armedAtMs));
    await saveArmedAlarmEpoch(prefs, result.epoch!, remoteId);
    await prefs.setInt('alarm_set_at_ms', armedAtMs);
    await prefs.setBool('alarm_epoch_confirmed', confirmed);
    await prefs.remove('alarm_fired_for_epoch');
    // Later connects skip an epoch that is already armed, so the next app
    // launch is what sends the "not confirmed" alert for this one.
    if (confirmed) {
      await prefs.remove('alarm_latch_alert');
    } else {
      await prefs.setStringList('alarm_latch_alert', [
        '${result.epoch}',
        '${alarmLatchAlertAtMs(armedAtMs, AlarmConfirmation.kDefaultGraceMs)}',
      ]);
    }
  }
  return result;
}

/// Load the local profile (no Provider in the headless isolate).
Future<Profile> loadHeadlessProfile() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('local_profile_json');
    if (raw == null) return const Profile();
    return Profile.fromMap((jsonDecode(raw) as Map).cast<String, dynamic>());
  } catch (_) {
    return const Profile();
  }
}

/// Every headless caller must use the same commit-before-ACK persistence path.
BleEngine createHeadlessSyncEngine({
  required PairedDevice paired,
  void Function(int records)? onCommitted,
  void Function(Object error)? onCommitError,
}) {
  late final BandHost bandHost;
  // EVERY write below is gated on [ResetGate]: a reset can begin at any
  // point during a drain, and these callbacks are the reason it is not
  // enough for AppState to guard only its own. Refusing loses nothing —
  // none of it has been ACKed, so it is all still on the band.
  //
  // Against the generation this engine was built under, not just the live
  // flag: nothing ends a headless drain when a reset starts, so one still
  // running after the reset finished would otherwise write the band's
  // events and records into the store the reset just emptied.
  final resetGen = ResetGate.generation;
  bool stale() => ResetGate.changedSince(resetGen);
  late final BleEngine engine;
  engine = BleEngine(
    onRecord: (sample, raw) async {
      if (stale()) return;
      await LocalDb.insertRecord(raw, sample);
    },
    onState: (_) {},
    // This path drains exactly the one paired band (PairedDevice.load()),
    // so kPrimaryDeviceId is the correct value here, not a placeholder.
    // EventSink is void, so the engine never awaits this: track the work so
    // the final re-arm can join it (see [settleAlarmEvents]).
    onEvent: (id, ts, hex, profile) async => trackAlarmEvent(() async {
      if (stale()) return;
      await LocalDb.insertEvent(id, ts, hex,
          deviceId: LocalDb.kPrimaryDeviceId, profile: profile);
      // The strap stamps events on its own RTC; map to wall seconds the
      // same way the foreground does before the replay check.
      await handleHeadlessAlarmEvent(
        id,
        tsSec: ts + (engine.clockRef?.driftSec ?? 0),
        remoteId: paired.remoteId,
      );
    }()),
    log: (l) => debugPrint('[bgsync] $l'),
    onRecordsBatch: (raws, samples) async {
      if (stale()) return;
      await LocalDb.insertRecordsBatch(raws, samples);
    },
    // Routed through BandHost (M1a) rather than calling
    // LocalDb.commitSyncBatch directly — same durable commit, same
    // arguments, one extra await frame, and the SAME failure contract:
    // `commitNativeBatch` rethrows so `DrainController.commit` still reads
    // durability from a throw and `TrimAckPolicy` still blocks the ACK.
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
        if (stale()) {
          throw StateError('data reset in progress — refusing to commit');
        }
        await bandHost.commitNativeBatch(raws, samples, trimTokenHex,
            archives: archives,
            ecgRawPackets: ecgRawPackets,
            deviceFamily: deviceFamily);
      } catch (e) {
        onCommitError?.call(e);
        rethrow;
      }
      onCommitted?.call(samples.length);
    },
    onArchiveRecord: (raw) async {
      if (stale()) return;
      await LocalDb.archiveRawRecord(raw);
    },
    // A WHOOP MG left generating by a dead process must be cleaned up
    // BEFORE this drainer claims history — same rule as the foreground
    // engine, controller-free.
    onReadyEcgRecovery: (e) => ecgRecoverRetainedGuard(
      guard: PrefsEcgGuardStore(),
      serial: paired.serial,
      cleanup: () async {
        final out = await e.ecgRecoveryCleanup();
        return EcgCommandListResult([
          for (final o in out)
            EcgMemberOutcome(o.label,
                written: o.written, succeeded: o.succeeded),
        ]);
      },
      log: (l) => debugPrint('[bgsync] $l'),
    ),
    cursorReader: (base) =>
        LocalDb.getCursorInt(LocalDb.cursorKeyFor(base, LocalDb.kPrimaryDeviceId)),
    // Mark this as the background drainer: if the foreground app engine already
    // owns the band (same process — iOS restore-wake OR Android headless boot /
    // foreground service), this engine YIELDS instead of opening a second drain
    // that would double-ACK the same offload and stall the trim cursor.
    isBackgroundDrainer: true,
  );
  bandHost = BandHost(
    resetGeneration: resetGen,
    adapter: WhoopFramedAdapter(engine, kWhoopGen4),
    deviceId: LocalDb.kPrimaryDeviceId,
    onLog: (msg) => debugPrint('[bgsync][COMMIT] $msg'),
  );
  return engine;
}

/// Post-connect work every headless connect owes the band, whichever entry
/// point made it: pin the discovered generation, then program the HighFreq
/// Load all unified [AlarmItem]s from `alarms`, performing a one-time atomic
/// migration from legacy `alarm_schedule` + SharedPreferences `alarm_once` if
/// `alarms_migrated_v1` has not yet been recorded and legacy data exists.
/// Also auto-disables any enabled one-time alarms whose scheduled time has
/// already passed so foreground UI and headless sync share one source of truth.
Future<List<AlarmItem>> loadPersistedAlarms(
  SharedPreferences prefs, {
  DateTime? now,
  int? preserveArmedEpoch,
  int? resetGeneration,
  bool ignoreMirrorError = false,
}) async {
  final gen = resetGeneration ?? ResetGate.generation;
  final t = now ?? DateTime.now();
  final migrated = await LocalDb.getCursor('alarms_migrated_v1') != null;
  if (!migrated) {
    final existing = await LocalDb.alarmRows();
    final legacySchedule = [
      for (final r in await LocalDb.alarmScheduleRows())
        AlarmScheduleEntry.fromRow(r),
    ];
    final legacyOnce = parseOnceAlarms(prefs.getString(kOnceAlarmsKey), t);
    if (existing.isNotEmpty ||
        legacySchedule.isNotEmpty ||
        legacyOnce.isNotEmpty) {
      final converted = migrateLegacyAlarms(
        legacySchedule,
        legacyOnce,
        t,
        updatedAtMs: t.millisecondsSinceEpoch,
      );
      await LocalDb.commitMigratedAlarms(
        [for (final a in converted) a.toRow()],
        resetGeneration: gen,
      );
    }
  }
  // Atomic conditional UPDATE in SQLite so a concurrent edit or deletion from
  // another isolate is never overwritten or resurrected.
  await LocalDb.disableSpentOneTimeAlarms(
    t,
    preserveArmedEpoch: preserveArmedEpoch,
    resetGeneration: gen,
  );
  try {
    return await reconcileLegacyAlarms(prefs, t, gen);
  } on LegacyAlarmMirrorException {
    if (!ignoreMirrorError) rethrow;
    if (ResetGate.changedSince(gen)) {
      throw StateError('alarm load cancelled by reset');
    }
    final rows = await LocalDb.alarmRows();
    if (ResetGate.changedSince(gen)) {
      throw StateError('alarm load cancelled by reset');
    }
    return [for (final r in rows) AlarmItem.fromRow(r)];
  }
}

/// wake window for the imminent alarm.
Future<void> prepareHeadlessLink(BleEngine engine, PairedDevice paired) async {
  // Pin the discovered generation onto the pairing record, exactly like the
  // foreground engine-state heal does — a headless-only phone would
  // otherwise re-probe the connect route on every wake forever.
  final gen = engine.state.generation;
  if ((gen == 'gen4' || gen == 'gen5') && gen != paired.generation) {
    // `paired` was loaded before the connect: if the user forgot the band
    // meanwhile, this must not pair it again.
    await PairedDevice.save(paired.remoteId, paired.serial,
        generation: gen, onlyIfPaired: true);
  }
  // Read the alarms + currently-armed epoch for the HighFreq window
  // check ONLY — HighFreqWakeWindow needs the window of the alarm that's
  // imminent right now, before the (possibly long) sync runs. This
  // read is NOT reused by [rearmHeadlessAlarm]: `runSync()` can
  // take a while, and re-reading fresh there (as the old code did) avoids
  // arming a stale schedule if the user edits it mid-sync (see PR #403).
  final preSyncResetGen = ResetGate.generation;
  final preSyncPrefs = await SharedPreferences.getInstance();
  // This isolate keeps its own copy of the preferences; the app may have saved
  // or removed a one-time alarm since it was last read.
  await preSyncPrefs.reload();
  final preSyncArmedEpoch = persistedAlarmEpoch(preSyncPrefs, paired.remoteId);
  final preSyncNow = DateTime.now();
  final preSyncAlarms = await loadPersistedAlarms(
    preSyncPrefs,
    now: preSyncNow,
    preserveArmedEpoch: armedEpochWithinSkewGrace(
      connected: true,
      armedEpoch: preSyncArmedEpoch,
      now: preSyncNow,
    ),
    resetGeneration: preSyncResetGen,
    ignoreMirrorError: true,
  );
  final armedWindow = armedSmartWakeWindowForAlarms(
    epoch: preSyncArmedEpoch,
    alarms: preSyncAlarms,
  );
  final preSyncConfig = readAutoWakeConfig(preSyncPrefs);
  final preSyncSpent = readAutoWakeSpentNight(preSyncPrefs);
  final preSyncAutoPlan = sanitizeAutoWakeActivePlan(
    plan: readAutoWakeActivePlan(preSyncPrefs),
    config: preSyncConfig,
    pairedRemoteId: paired.remoteId,
    now: preSyncNow,
  );
  final wake = resolveActiveWakeContext(
    alarms: preSyncAlarms,
    config: preSyncConfig,
    plan: preSyncAutoPlan,
    spentNightLabel: preSyncSpent,
    pairedRemoteId: paired.remoteId,
    now: preSyncNow,
  );
  DateTime? scheduledEnd;
  var scheduledMinutes = 0;
  if (wake.smartWindowMinutes > 0 &&
      wake.smartWindowStart != null &&
      wake.smartWindowEnd != null) {
    scheduledEnd = wake.smartWindowEnd;
    final span =
        wake.smartWindowEnd!.difference(wake.smartWindowStart!).inMinutes;
    scheduledMinutes = span > 0 ? span : wake.smartWindowMinutes;
  } else if (armedWindow != null) {
    scheduledEnd = armedWindow.windowEnd;
    scheduledMinutes = armedWindow.minutes;
  }
  final plan = await HighFreqWakeWindow.planNow(
    scheduledWindowEnd: scheduledEnd,
    scheduledWindowMinutes: scheduledMinutes,
  );
  final target = plan.targetWake;
  final req = BandPromptPolicy.plan(
    smartWake: plan.shouldEnable && target != null
        ? BandPromptRequest.smartWake(
            target: target,
            lease: plan.leaseFrom(preSyncNow) ?? HighFreqWakeWindow.lease,
            source: plan.source,
          )
        : null,
    autoWakeOnset: wake.needsOnsetWatch,
    iosBackgrounded: false,
    currentReason: engine.highFreqReason,
    currentUntil: engine.highFreqUntil,
    now: preSyncNow,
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
  debugPrint(
    '[bgsync] HighFreq wake window: source=${plan.source} '
    'samples=${plan.sampleCount} enabled=${plan.shouldEnable} '
    'autoWakeWatch=${wake.needsOnsetWatch} '
    'target=${req?.until.toIso8601String()}',
  );
}

/// Reconcile Auto Wake for the headless re-arm without letting a read failure
/// abort fixed-alarm arming. On failure keeps the persisted Auto Wake state
/// (sanitized) so the resolver can still arm the next target.
@visibleForTesting
Future<({AutoWakeConfig config, AutoWakeActivePlan? plan, String? spentNight})>
    reconcileHeadlessAutoWake({
  required SharedPreferences prefs,
  required String remoteId,
  required DateTime now,
  required int resetGeneration,
}) async {
  try {
    final result = await reconcileAutoWakeNight(
      prefs: prefs,
      pairedRemoteId: remoteId,
      now: now,
      resetGeneration: resetGeneration,
    );
    return (
      config: result.config,
      plan: result.plan,
      spentNight: result.spentNight,
    );
  } catch (e) {
    // A failed Auto Wake read must never skip arming fixed alarms. Keep the
    // persisted Auto Wake state (sanitized) and let the resolver pick the
    // next target, exactly as the foreground reconcile does.
    debugPrint('[bgsync] auto-wake reconcile skipped: $e');
    final config = readAutoWakeConfig(prefs);
    return (
      config: config,
      plan: sanitizeAutoWakeActivePlan(
        plan: readAutoWakeActivePlan(prefs),
        config: config,
        pairedRemoteId: remoteId,
        now: now,
      ),
      spentNight: readAutoWakeSpentNight(prefs),
    );
  }
}

/// Arms the next weekly-schedule occurrence on a headless connection. The band
/// holds one armed epoch, so every connect path has to re-arm or the day after
/// a fired alarm stays unarmed. Never throws.
/// [paired] is the band THIS headless session connected to. Never reload the
/// current pairing here: a foreground replacement can commit another band while
/// the sync runs, and SET_ALARM went to the session's band, so the epoch must be
/// recorded under that band.
Future<void> rearmHeadlessAlarm(BleEngine engine, PairedDevice paired) async {
  // Feature 1's arming engine, headless half: "on every successful
  // connect AND after each headless sync". No AppState here, so the
  // schedule read and the `alarm_epoch` persistence go straight through
  // LocalDb/SharedPreferences — the same store the foreground path uses,
  // so whichever side runs next sees a consistent value. Re-read fresh
  // here (not [prepareHeadlessLink]'s copies) in case the user changed the
  // schedule while `runSync()` was draining.
  try {
    final resetGen = ResetGate.generation;
    final prefs = await SharedPreferences.getInstance();
    // A one-time alarm saved or removed while the sync ran must be seen here.
    await prefs.reload();
    final remoteId = paired.remoteId;
    final currentArmed = persistedAlarmEpoch(prefs, remoteId);
    final firedForEpoch = prefs.getInt('alarm_fired_for_epoch');
    final alreadyFired = currentArmed != null && firedForEpoch == currentArmed;
    final now = DateTime.now();
    final rearmNow = alreadyFired ? alarmRearmFrom(now, currentArmed) : now;
    final alarms = await loadPersistedAlarms(
      prefs,
      now: rearmNow,
      preserveArmedEpoch: alreadyFired
          ? null
          : armedEpochWithinSkewGrace(
              connected: true,
              armedEpoch: currentArmed,
              now: now,
            ),
      resetGeneration: resetGen,
      ignoreMirrorError: true,
    );
    final postLoadNow = DateTime.now();
    final finalNow =
        alreadyFired ? alarmRearmFrom(postLoadNow, currentArmed) : postLoadNow;
    final auto = await reconcileHeadlessAutoWake(
      prefs: prefs,
      remoteId: remoteId,
      now: finalNow,
      resetGeneration: resetGen,
    );
    if (ResetGate.changedSince(resetGen)) return;
    final autoConfig = auto.config;
    final autoPlan = auto.plan;
    final autoSpent = auto.spentNight;
    final wake = resolveActiveWakeContext(
      alarms: alarms,
      config: autoConfig,
      plan: autoPlan,
      spentNightLabel: autoSpent,
      pairedRemoteId: remoteId,
      now: finalNow,
    );
    final result = await headlessArmAndConfirm(
      () => armWakeTarget(
        engine: engine,
        target: wake.targetArmAt,
        currentArmedEpoch: currentArmed,
        now: finalNow,
        allowSkewGrace: !alreadyFired,
        resend: alarmNeedsResend(prefs, currentArmed),
        preserveIf: (armedAt) =>
            alarms.any((a) => a.enabled && a.matchesInstant(armedAt)) ||
            autoWakeArmedInstantIsCurrent(
              armedAt: armedAt,
              config: autoConfig,
              plan: autoPlan,
              pairedRemoteId: remoteId,
              spentNightLabel: autoSpent,
              now: finalNow,
            ),
      ),
      LocalDb.alarmSetConfirmedSince,
      remoteId: remoteId,
    );
    if (autoPlan != null) {
      final armedEpoch =
          result.disabled ? null : (result.epoch ?? currentArmed);
      await updateAutoWakePlanRearmed(prefs, armedEpoch, now: finalNow);
    }
  } catch (e) {
    debugPrint('[bgsync] alarm re-arm skipped: $e');
  }
}

/// One headless LOCAL drain pass. Safe to call from a background isolate. Never
/// throws. Connects-by-id if reachable, drains whatever the band buffered to
/// flash into local storage (non-destructive cursor — catches up everything since
/// last time), and disconnects. No network.
Future<bool> runHeadlessSync({BandLease? lease}) async {
  WidgetsFlutterBinding.ensureInitialized();
  final ownedLease = lease ?? BandOwnership.tryAcquireHeadless();
  if (ownedLease == null) {
    debugPrint(
      '[bgsync] skipped — foreground or another headless session owns the band '
      '(${BandOwnership.debugState}).',
    );
    return true;
  }
  debugPrint(
    '[bgsync] acquired headless lease=${ownedLease.token} '
    '(${BandOwnership.debugState})',
  );
  // A reset that starts while this run is in flight ends everything after
  // the drain too: the derive and the paired-sensor piggyback below would
  // otherwise run against the store it emptied.
  final runGen = ResetGate.generation;
  try {
    // "Delete everything" is running in this same process — see [ResetGate].
    // Checked BEFORE PairedDevice.load(), which is the only thing standing
    // between a reset and a fresh drain today, and only by accident: the reset
    // calls `prefs.clear()`, so a LATER run reads no paired device and bails
    // here. That is incidental protection for future runs and none at all for
    // a drain already in flight.
    if (ResetGate.active) {
      debugPrint('[bgsync] a data reset is running — not starting a drain.');
      return true;
    }
    final paired = await PairedDevice.load();
    if (paired == null) {
      debugPrint('[bgsync] not paired — nothing to do.');
      return true;
    }

    final engine = createHeadlessSyncEngine(paired: paired);

    // connect() subscribes → SET_CLOCK → INIT, so the historical offload is already
    // streaming when this returns. We then await it reaching HISTORY_COMPLETE.
    final connected = await connectHeadless(
      engine,
      () => engine.connectToRemoteId(paired.remoteId,
          generationHint: paired.generation),
    );
    if (!connected) {
      debugPrint(
        '[bgsync] strap not reachable this cycle — will catch up next time.',
      );
      await checkSyncStaleness();
      return true;
    }
    try {
      await prepareHeadlessLink(engine, paired);
      // Await the full backlog (default timeout): a phone-free run/sleep can leave a
      // large offline backlog on the band's flash. The wait itself never aborts —
      // if iOS cuts the background window short, the offload persists what it got
      // (flush-before-ACK) and the next wake resumes from the (now-advanced)
      // cursor. Only once the wait is over does [finishHeadlessDrain] end a task
      // still running, before the alarm writes. No live streams (battery):
      // connect → listen → store → ACK → derive → disconnect.
      await engine.runSync();
      await finishHeadlessDrain(engine, paired);
    } finally {
      await disconnectHeadless(engine);
    }
    // Within the SAME background wake slot: capture raw AND derive the fresh
    // window (bounded LIGHT pass — newest affected day only — so we stay inside
    // the short iOS execution budget). Best-effort; if the slot ends first, the
    // light pass on the next drain or the foreground finalize catches up.
    if (ResetGate.changedSince(runGen)) {
      debugPrint('[bgsync] a data reset ran during this drain — stopping.');
      return true;
    }
    try {
      await DerivationEngine(
        log: (l) => debugPrint('[bgsync-derive] $l'),
        background: true,
      ).run(await loadHeadlessProfile());
    } catch (e) {
      debugPrint('[bgsync] derive skipped: $e');
    }
    debugPrint('[bgsync] done (local drain + light derive).');
    await checkSyncStaleness();
    return true;
  } catch (e) {
    debugPrint('[bgsync] error (ignored): $e');
    return true;
  } finally {
    debugPrint(
      '[bgsync] releasing headless lease=${ownedLease.token} '
      '(${BandOwnership.debugState})',
    );
    BandOwnership.release(ownedLease);
    // Not during "delete everything": a secondary sync started now would
    // bank a device the reset is removing into the store it just emptied.
    if (!ResetGate.changedSince(runGen)) await syncPairedSensors();
  }
}

/// The paired sensors' piggyback on a headless wake. Runs after the band work
/// is fully done so it can never delay or interfere with WHOOP's own timing.
/// Also Home's sync on an install whose only source is a wearable: every link
/// here no-ops when its device is not paired, so it is the one generic "sync
/// what is paired" there is. Returns the adapter ids that synced, or whose
/// sync was already running; the headless callers ignore it.
Future<Set<String>> syncPairedSensors() async {
  final synced = await syncPairedWearables();
  // Thermometer and scales: same piggyback; each no-ops when unpaired and
  // only reaches a device that happens to be awake and nearby.
  // One call per paired row: a bare sync() only reaches the active/first row
  // of an adapter, so a second scale never synced.
  final rows = await LocalDb.deviceRows();
  for (final link in SessionLink.all) {
    try {
      final ids = [
        for (final r in rows)
          if (r['adapter_id'] == link.entry.id &&
              r['remote_id'] is String &&
              (r['remote_id'] as String).isNotEmpty)
            r['remote_id'] as String,
      ];
      if (ids.isEmpty) {
        await link.sync();
      } else {
        for (final id in ids) {
          await link.sync(remoteId: id);
        }
      }
    } catch (e) {
      debugPrint('[bgsync] ${link.entry.id} sync skipped: $e');
    }
  }
  return synced;
}

/// The rings and watches of [syncPairedSensors], without the thermometer and
/// the scales: opening the app is no reason to go looking for those.
Future<Set<String>> syncPairedWearables() async {
  final synced = <String>{};
  // Piggyback paired sensors on the same OS wake window, after the band
  // work is fully done so neither can ever delay or interfere with WHOOP's
  // own timing. Both `sync()` calls already no-op when nothing is paired
  // and never throw, but this is the one shared headless entry point (every
  // wake source funnels through runHeadlessSync via HeadlessSyncGate) so a
  // failure in either must not be allowed to escape and mark the WHOOP
  // cycle as errored.
  try {
    if (await OuraLink.instance.sync()) synced.add(kOura.id);
  } catch (e) {
    debugPrint('[bgsync] oura sync skipped: $e');
  }
  // Same piggyback, same reasoning: CorosLink.sync() no-ops when nothing is
  // paired and never throws, but this is the one shared headless entry
  // point, so a failure here must not escape either.
  try {
    if (await CorosLink.instance.sync()) synced.add(kCoros.id);
  } catch (e) {
    debugPrint('[bgsync] coros sync skipped: $e');
  }
  // Same piggyback, same reasoning: GarminLink.sync() no-ops when nothing
  // is paired and never throws, but this is the one shared headless entry
  // point, so a failure here must not escape either.
  try {
    // Refused while one is already fetching, which is not a failure.
    if (GarminLink.instance.fetching || await GarminLink.instance.sync()) {
      synced.add(kGarmin.id);
    }
  } catch (e) {
    debugPrint('[bgsync] garmin sync skipped: $e');
  }
  // Same piggyback, same reasoning: UltrahumanLink.sync() no-ops when
  // nothing is paired and never throws, but this call must not be allowed
  // to escape and mark the WHOOP cycle as errored either way.
  try {
    if (await UltrahumanLink.instance.sync()) synced.add(kUltrahuman.id);
  } catch (e) {
    debugPrint('[bgsync] ultrahuman sync skipped: $e');
  }
  // Same reasoning, same slot, for a paired Mi Band: MiBand234Link.sync()
  // also no-ops when nothing is paired and never throws, but guard it
  // anyway so a surprise failure here still can't mark the WHOOP cycle
  // errored.
  try {
    if (await MiBand234Link.instance.sync()) synced.add(kMiBand234.id);
  } catch (e) {
    debugPrint('[bgsync] miband234 sync skipped: $e');
  }
  // Same piggyback, same reasoning: a bounded connect-drain window that
  // no-ops when nothing is paired and must never mark the WHOOP cycle
  // errored on its own failure.
  try {
    if (await PebbleLink.instance.sync()) synced.add(kPebble.id);
  } catch (e) {
    debugPrint('[bgsync] pebble sync skipped: $e');
  }
  // Same piggyback: a Polar Loop sync no-ops when unpaired and must never mark
  // the WHOOP cycle errored on its own failure.
  try {
    if (await PolarLoopLink.instance.sync()) synced.add(kPolarLoop.id);
  } catch (e) {
    debugPrint('[bgsync] polar_loop sync skipped: $e');
  }
  // Same piggyback, same reasoning: no-ops when unpaired, must never let a
  // failure here mark the WHOOP cycle as errored.
  try {
    if (await ColmiLink.instance.sync()) synced.add(kColmi.id);
  } catch (e) {
    debugPrint('[bgsync] colmi sync skipped: $e');
  }
  // Same piggyback, same reasoning: no-ops when unpaired (and also when no
  // auth key is stored yet — see `HelioStrapLink.sync`'s own doc), must
  // never let a failure here mark the WHOOP cycle as errored.
  try {
    // Refused while one is already fetching, which is not a failure.
    if (HelioStrapLink.instance.fetching || await HelioStrapLink.instance.sync()) {
      synced.add(kHelioStrap.id);
    }
  } catch (e) {
    debugPrint('[bgsync] helio_strap sync skipped: $e');
  }
  return synced;
}

// ── staleness escalation (meta-layer over the whole reconnect/sync ladder) ──
// See sync_policy.dart's stalenessTierFor doc. Evaluated at the end of every
// headless cycle (success OR a failed connect attempt — both are meaningful
// signals here), independent of THIS cycle's outcome: it reads the durable
// `rec_ts_hw` cursor, which reflects the full sync history, not just this run.
const String _kLastStalenessNotifiedMs = 'last_staleness_notified_ms';

/// The tail of a headless drain: settle the link's history, THEN write the
/// alarm (gen5: SET_CLOCK + SET_ALARM). runSync() only stopped WAITING; the
/// band may still be transmitting, and a retry armed by an earlier terminal,
/// an auto-continue or a periodic/prompt trigger could put opcode 22 between
/// those writes. So the running task is ended (one abort; the band keeps its
/// checkpoint, nothing un-ACKed is lost) and history is held on this link
/// until it closes — unconditionally, since no offload in flight does not
/// mean no retry pending. The `finally` in [runHeadlessSync] disconnects,
/// which ends the hold. [rearm] is a seam for tests.
///
/// Only this path settles. A Shortcut sync re-arms right after connect and
/// then keeps draining on the same link, so holding history there would stop
/// its own drain; its connect-time writes overlap the INIT drain like the
/// foreground app's do.
@visibleForTesting
Future<void> finishHeadlessDrain(
  BleEngine engine,
  PairedDevice paired, {
  Future<void> Function(BleEngine, PairedDevice) rearm = rearmHeadlessAlarm,
}) async {
  if (engine.offloadActive) {
    debugPrint('[bgsync] drain still active after the wait — ending the '
        'history task before configuration writes.');
  }
  await engine.endHistoryForLink(reason: 'headless_config_writes');
  await settleAlarmEvents();
  await rearm(engine, paired);
}

/// Connect a headless engine. A connect that FAILS can still have taken in
/// another client's records before the step that failed (setup subscribes
/// to notifications first), and the failed link's final bank of them runs
/// detached — so before the run gives up, wait for it exactly as
/// [disconnectHeadless] does. [connect] is the connect attempt itself.
Future<bool> connectHeadless(
  BleEngine engine,
  Future<bool> Function() connect, {
  Duration bound = const Duration(seconds: 12),
}) async {
  var connected = false;
  try {
    connected = await connect();
    return connected;
  } finally {
    if (!connected) await engine.settleShutdownBanks(bound: bound);
  }
}

/// Close a headless link and wait — bounded — for the rows another client's
/// transfer left on it to be stored: disconnect does not wait for that final
/// bank (a reconnect must not), but a headless run is done when it returns
/// and its process may be suspended right after, before rows that are not
/// durable yet could be. Used by every headless entry point (the
/// background sync and the Shortcut sync).
Future<void> disconnectHeadless(
  BleEngine engine, {
  Duration bound = const Duration(seconds: 12),
}) async {
  try {
    await engine.disconnect();
  } finally {
    await engine.settleShutdownBanks(bound: bound);
  }
}

/// Stale-sync notification body. Shared with the l10n test so a wording
/// change here is caught if the translation matcher stops recognising it.
String staleSyncBody(int hours) =>
    'No new data for about $hours hours. Open OpenStrap to '
    'reconnect — background sync may have stalled.';

/// [allowPermissionPrompt] defaults to `false` because this function's
/// PRIMARY callers (below, inside [runHeadlessSync]) run headless — see
/// NotificationCenter.emit's doc on why a background context must never
/// trigger the OS's interactive authorization prompt. app_state.dart's
/// foreground call (via runCadenceChecks, a genuinely contextual moment)
/// passes `true` explicitly.
Future<void> checkSyncStaleness({bool allowPermissionPrompt = false}) async {
  try {
    // Forgetting a band keeps its cursor (the measurements stay), so with no
    // band paired there is nothing to reconnect and the old cursor is not
    // staleness.
    if (await PairedDevice.load() == null) return;
    final recTsHw = await LocalDb.getCursorInt('rec_ts_hw');
    // Never synced at all (e.g. freshly paired, first drain still pending) —
    // nothing to escalate; that's a distinct, already-visible onboarding
    // state, not silent staleness.
    if (recTsHw == null || recTsHw <= 0) return;
    final prefs = await SharedPreferences.getInstance();
    // The cursor can still be the previous band's: a band is not silent for
    // longer than it has been paired.
    final pairedSec = (prefs.getInt(PairedDevice.kPairedAtMs) ?? 0) ~/ 1000;
    final lastSec = recTsHw > pairedSec ? recTsHw : pairedSec;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final tier = stalenessTierFor(nowSec - lastSec);
    if (tier != StalenessTier.notify) return;

    final lastMs = prefs.getInt(_kLastStalenessNotifiedMs);
    final lastAt =
        lastMs == null ? null : DateTime.fromMillisecondsSinceEpoch(lastMs);
    final now = DateTime.now();
    if (!shouldRenotifyStaleness(lastAt, now)) return;

    final hoursStale = (nowSec - lastSec) ~/ 3600;
    final shown = await NotificationCenter.instance.emit(
      NotificationEvent(
        // Date-bucketed so a legitimate re-fire after the cooldown isn't
        // blocked by putNotification's INSERT-OR-IGNORE dedupe.
        dedupeKey: '${now.toIso8601String().substring(0, 10)}:sync_stale',
        category: NotifCategory.device,
        // Quiet hours DROP a normal-priority event; nothing queues it for the
        // morning. The 48-hour cooldown below is therefore only spent when the
        // event was actually presented.
        priority: NotifPriority.normal,
        title: "Your band hasn't synced in a while",
        body: staleSyncBody(hoursStale),
        date: now.toIso8601String().substring(0, 10),
        // Home: its day card carries the synced-through line and the sync
        // button this body points at. Profile shows neither.
        route: '/today',
      ),
      allowPermissionPrompt: allowPermissionPrompt,
    );
    if (!shown) {
      // The gate refused it (quiet hours on an overnight wake is the common
      // case). Burning the cooldown here silenced the backstop for another 48
      // hours over a notification nobody ever saw.
      debugPrint('[bgsync] staleness notification dropped by the gate.');
      return;
    }
    await prefs.setInt(_kLastStalenessNotifiedMs, now.millisecondsSinceEpoch);
    debugPrint(
      '[bgsync] staleness notification fired (hours_stale=$hoursStale).',
    );
  } catch (e) {
    debugPrint('[bgsync] staleness check skipped: $e');
  }
}

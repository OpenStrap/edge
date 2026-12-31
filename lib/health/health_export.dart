// health_export.dart — write each day's derived metrics to the platform health
// store: Apple Health (HealthKit) on iOS, Google Health Connect on Android.
//
// Honesty rule (same as the rest of the app): only export what the band/our
// pipeline measures or derives for real — sleep stages, resting HR, HRV
// (SDNN on iOS, plus RMSSD on iOS 27+ / RMSSD on Android), respiratory rate,
// active energy, workouts.
// NOT the proprietary scores (recovery/strain/readiness) or relative-only signals
// (SpO₂ / skin-temp) — no native type, would be fabricated.
//
// Continuous + idempotent: a day is exported AS SOON AS it's derived (no waiting
// for finalization). Because a recent day can re-derive, every export DELETES our
// prior samples for that day's window before writing fresh ones — so re-running
// never duplicates. Days in the contiguous FINALIZED prefix are immutable, so once
// exported they're skipped (tracked by the `health_export_through` cursor); the
// recent tail is re-written each pass until it finalizes.
//
// Nothing here throws — a missing/locked health store yields a HealthLinkState or
// a 0 count, never an exception.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/foundation.dart';
import 'package:health/health.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:shared_preferences/shared_preferences.dart';

import '../compute/profile.dart' show Profile, workoutSex;
import '../data/day_label.dart';
import '../data/db.dart';
import '../sync/background_sync.dart' show loadHeadlessProfile;
import 'health_heart_rate_batch.dart';
import 'health_nap_export.dart';
import 'health_permission_status.dart';
import 'health_rmssd_export.dart';
import 'health_sleep_session.dart';
import 'health_weight_export.dart';

/// What we can do with the health store right now.
enum HealthLinkState {
  unknown,
  ready, // permission granted, can write
  needsPermission, // store available, user hasn't granted write access
  notInstalled, // Android: Health Connect not installed
  needsUpdate, // Android: Health Connect needs a Play update
  unsupported, // no health store on this device (iPad / simulator)
}

/// The user's "sync to Apple Health / Health Connect" switch. `AppState` owns
/// the toggle; the key lives here so an export seam reached without an
/// AppState can honour the same answer instead of keeping a second copy of the
/// string.
const String kHealthSyncPref = 'health_sync';

const _sleepHealthTypes = <HealthDataType>{
  HealthDataType.SLEEP_DEEP,
  HealthDataType.SLEEP_REM,
  HealthDataType.SLEEP_LIGHT,
  HealthDataType.SLEEP_AWAKE,
  // The night's envelope. Health Connect models it as a SleepSessionRecord
  // parent; HealthKit has no session record, so the enclosing bar is an
  // `inBed` sleepAnalysis sample. Only one of the two is ever asked for —
  // see `_types`. Native writers own delete+write on both stores; this set is
  // the authorization scope, not the plugin rewrite loop.
  HealthDataType.SLEEP_SESSION,
  HealthDataType.SLEEP_IN_BED,
};

/// The envelope type the OTHER store uses, which this one must never be sent.
///
/// SLEEP_SESSION is Health-Connect-only. Handing it to HealthKit is not a
/// harmless no-op: the plugin resolves an unknown key to bodyMass and runs a
/// sample query for a type we never asked permission for, which errors — and
/// the error path never calls back, so `delete()` never completes. That hangs
/// the day's export, which is the stall (#239/#225) this whole seam exists to
/// stop, re-entered through the delete side.
HealthDataType _foreignSleepEnvelope(bool isApplePlatform) => isApplePlatform
    ? HealthDataType.SLEEP_SESSION
    : HealthDataType.SLEEP_IN_BED;

List<HealthDataType> healthDeleteTypes({required bool isApplePlatform}) {
  // Sleep and (on Android) minute HR are owned by native replace writers.
  // Keeping sleep on the plugin delete list re-opens the HealthKit hang:
  // unknown keys map to bodyMass and `delete()` never callbacks.
  final types = <HealthDataType>[
    HealthDataType.RESTING_HEART_RATE,
    isApplePlatform
        ? HealthDataType.HEART_RATE_VARIABILITY_SDNN
        : HealthDataType.HEART_RATE_VARIABILITY_RMSSD,
    HealthDataType.RESPIRATORY_RATE,
    HealthDataType.HEART_RATE,
    HealthDataType.ACTIVE_ENERGY_BURNED,
    HealthDataType.BASAL_ENERGY_BURNED,
    HealthDataType.STEPS,
    HealthDataType.WORKOUT,
  ];
  return isApplePlatform
      ? types
      : types.where((type) => type != HealthDataType.HEART_RATE).toList();
}

/// The kcal a workout sample carries, or null when it carries none.
///
/// Health Connect stores a workout's energy as a separate
/// TotalCaloriesBurnedRecord inserted in the same atomic batch, so without that
/// write permission the whole workout write fails. On both platforms the
/// session's kcal also stays in the day's hourly active energy, which is what
/// the store's daily active-energy total is built from.
@visibleForTesting
int? healthWorkoutEnergyKcal(
  Map<String, Object?> r, {
  required bool isApplePlatform,
}) => isApplePlatform ? (r['calories'] as num?)?.round() : null;

/// Does a `delete()` answer mean the window is now clear of OUR samples — i.e.
/// is it safe to write the replacement?
///
/// The two stores answer the EMPTY range differently, so the raw bool cannot be
/// read the same way on both, and reading it wrong breaks the delete-then-write
/// idempotency in opposite directions:
///
///   * Health Connect (`HealthPlugin.deleteData`) calls `deleteRecords` over a
///     time range and reports success unless it THREW. A zero-match range is a
///     normal success. So `false` there is always a genuine failure — a denied
///     permission, an unmapped type, a store error — and the samples we meant
///     to replace may well still be sitting there.
///
///   * HealthKit (`SwiftHealthPlugin.delete`) queries our own samples
///     (`HKSource.default()`) and hands whatever came back to
///     `HKHealthStore.delete`, which Apple documents as: "Deleting an empty
///     array fails with an `errorInvalidArgument` error." So on Apple `false`
///     is the NORMAL answer for a window we have never written — every FIRST
///     export of every day and every workout sees it — and it says nothing
///     about whether a real sample survived.
///
/// Hence: gate the write on Android, never on Apple. Trusting Apple's `false`
/// is not optimism, it is the only reading the platform supports; and the
/// HealthKit failures that CAN leave one of our samples behind (share
/// permission never requested, or denied) suppress the following write for the
/// same reason, so they cannot produce the duplicate this gate exists to stop.
///
/// Parameterised on [ios] rather than reading `Platform` for the same reason
/// [healthActivityForType] is — so a host-VM test can exercise both branches.
@visibleForTesting
bool healthDeleteClearedRange({required bool deleted, required bool ios}) =>
    deleted || ios;

/// Where a day's nightly RHR/HRV/resp samples go: the sleep midpoint, kept
/// inside [dayStart, dayEnd). The day's delete only covers its own window, so a
/// midpoint before midnight (a night mostly spent the evening before) would sit
/// in the previous day, where nothing clears it once that day is finalized, and
/// every rewrite of this day would stack another copy. Falls back to wake, then
/// noon.
@visibleForTesting
DateTime healthNightlyScalarTime({
  required num? onsetMs,
  required num? offsetMs,
  required DateTime dayStart,
  required DateTime dayEnd,
}) {
  bool inDay(DateTime t) => !t.isBefore(dayStart) && t.isBefore(dayEnd);
  if (onsetMs != null && offsetMs != null) {
    final mid = DateTime.fromMillisecondsSinceEpoch(
      ((onsetMs + offsetMs) / 2).round(),
    );
    if (inDay(mid)) return mid;
    final wake = DateTime.fromMillisecondsSinceEpoch(offsetMs.round());
    if (inDay(wake)) return wake;
  }
  return dayStart.add(const Duration(hours: 12));
}

/// The nightly HRV sample for the platform store: Health Connect's RMSSD is
/// the headline `rmssd`; HealthKit's SDNN is the short-window SDNN
/// (`sdnn_window`, mean of 5-min-window SDNNs). Never the whole-night `sdnn`:
/// hours of HR drift roughly double it against what Apple Health and other
/// apps write as HRV SDNN (#315). A bundle derived before `sdnn_window`
/// existed (no `sdnn_window` key) falls back to its stored SDNN index, the
/// same statistic without the per-window beat floor.
@visibleForTesting
num? healthHrvExportValue(Map<String, dynamic> b, {required bool apple}) {
  final scalars = b['scalars'] is Map ? b['scalars'] as Map : const {};
  num? sc(String k) => scalars[k] is num ? scalars[k] as num : null;
  if (!apple) return sc('rmssd');
  // A bundle that carries the key is authoritative even when null: that
  // null is the deriver's refusal, never a cue to fall back.
  if (scalars.containsKey('sdnn_window')) return sc('sdnn_window');
  final clinical = b['clinical'];
  final time = clinical is Map ? clinical['hrv_time'] : null;
  final value = time is Map ? time['value'] : null;
  final index = value is Map ? value['sdnn_index_ms'] : null;
  return index is num ? index : null;
}

/// The step samples to write for a day: the strap's on-chip counter spans,
/// and only when that counter is the day's answer (`source: strap_counter`).
/// Any day the phone counted gets nothing, because the phone already writes
/// its own steps to the store and ours would double them.
@visibleForTesting
List<({DateTime start, DateTime end, int steps})> healthStepSpans(
  Map<String, dynamic> b,
) {
  final steps = b['steps'];
  if (steps is! Map || steps['source'] != 'strap_counter') return const [];
  final spans = steps['spans'];
  if (spans is! List) return const [];
  return [
    for (final s in spans)
      if (s is Map &&
          s['start_ts'] is int &&
          s['end_ts'] is int &&
          s['steps'] is int &&
          (s['steps'] as int) > 0 &&
          (s['end_ts'] as int) > (s['start_ts'] as int))
        (
          start: DateTime.fromMillisecondsSinceEpoch(
              (s['start_ts'] as int) * 1000),
          end: DateTime.fromMillisecondsSinceEpoch((s['end_ts'] as int) * 1000),
          steps: s['steps'] as int,
        ),
  ];
}

/// Cursor for the one-shot Apple Health sleep rewrite. Bump when the writer
/// changes enough that nights already sitting in HealthKit should be replaced
/// (plugin Core/in-bed misses, leftover 11pm fragments). Does not bump
/// `kAlgoVersion` — derived metrics are unchanged. `apple-native-2` (#315):
/// replay so every night's HRV SDNN already in HealthKit is replaced by the
/// short-window value ([healthHrvExportValue]).
const kHealthSleepExportEpoch = 'apple-native-2';
const kHealthSleepExportEpochCursor = 'health_sleep_export_epoch';

Future<void> ensureHealthSleepExportEpoch({
  required Future<String?> Function(String name) getCursor,
  required Future<void> Function(String name, String value) setCursor,
  String epoch = kHealthSleepExportEpoch,
  required bool isApplePlatform,
}) async {
  // APPLE ONLY. The cursor clear forces a full replay (up to 400 day
  // bundles: type deletes, hourly energy, the minute-HR batch) so nights
  // already in HealthKit get rewritten by the native writer. Nothing about
  // the HEALTH CONNECT writer changed with this epoch — clearing on Android
  // would replay every bundle for zero benefit. The caller passes the same
  // platform flag it already computes for the delete types.
  if (!isApplePlatform) return;
  if (await getCursor(kHealthSleepExportEpochCursor) == epoch) return;
  await setCursor('health_export_through', '');
  await setCursor('health_export_retry_state', '');
  await setCursor(kHealthSleepExportEpochCursor, epoch);
}

/// Set once the export cursor was cleared so days behind it get their basal
/// rate rewritten: Health Connect held a rate scaled down by the hours the
/// band was off, and before that ('1') each hour's kcal as a kcal/day rate
/// (see [healthBasalEnergySamples]).
const kHealthBasalRateRewriteCursor = 'health_basal_rate_rewritten';

/// Health Connect only: Apple's basal samples were always right.
Future<void> ensureHealthBasalRateRewrite({
  required Future<String?> Function(String name) getCursor,
  required Future<void> Function(String name, String value) setCursor,
  required bool isApplePlatform,
}) async {
  if (isApplePlatform) return;
  if (await getCursor(kHealthBasalRateRewriteCursor) == '2') return;
  await setCursor('health_export_through', '');
  await setCursor('health_export_retry_state', '');
  await setCursor(kHealthBasalRateRewriteCursor, '2');
}

/// The per-day types (their [HealthPermType.key]s) last seen without write
/// access, comma separated.
const kHealthUngrantedCursor = 'health_export_ungranted';

/// Clears the export cursor once when a type that had no write access gets it.
/// Days tried without the grant were given up and sit behind the cursor, where
/// nothing exports them again. An unreadable status changes nothing.
Future<void> ensureHealthGrantReplay({
  required Future<String?> Function(String name) getCursor,
  required Future<void> Function(String name, String value) setCursor,
  required Map<String, HealthWriteAuth> statuses,
}) async {
  final stored = await getCursor(kHealthUngrantedCursor) ?? '';
  final before = stored.split(',').toSet()..remove('');
  final now = {
    for (final k in before)
      if (statuses[k] != HealthWriteAuth.authorized) k,
    for (final e in statuses.entries)
      if (e.value == HealthWriteAuth.denied ||
          e.value == HealthWriteAuth.notDetermined)
        e.key,
  };
  if (before.any((k) => statuses[k] == HealthWriteAuth.authorized)) {
    await setCursor('health_export_through', '');
    await setCursor('health_export_retry_state', '');
  }
  final next = now.join(',');
  if (next != stored) await setCursor(kHealthUngrantedCursor, next);
}

/// The day's [basal] kcal as the store wants it. HealthKit's type is
/// cumulative energy, so it goes out per hourly bucket. The plugin maps the
/// same type to Health Connect's BasalMetabolicRateRecord, an instantaneous
/// kcal/day RATE that ignores the end time, so there it is one record of
/// [bmrKcalDay]. [basal] cannot be scaled up to it: it covers only the minutes
/// the band was worn. No [bmrKcalDay], no record.
@visibleForTesting
List<({DateTime start, DateTime end, double value})> healthBasalEnergySamples(
  List<DateTime> bounds,
  double basal, {
  required bool isApplePlatform,
  double? bmrKcalDay,
}) {
  final count = bounds.length - 1;
  if (count < 1) return const [];
  if (isApplePlatform) {
    return [
      for (var i = 0; i < count; i++)
        (start: bounds[i], end: bounds[i + 1], value: basal / count),
    ];
  }
  if (bmrKcalDay == null || bmrKcalDay <= 0) return const [];
  return [(start: bounds.first, end: bounds.first, value: bmrKcalDay)];
}

/// The daily basal rate the derived day's basal is billed at, or null when
/// [p] lacks an anchor the formula reads.
@visibleForTesting
double? healthBmrKcalDay(Profile p) => p.isComplete
    ? ana.Calories.mifflinBmrKcalDay(
        p.weightKg!, p.heightCm!, p.ageYears!.toDouble(), workoutSex(p.sex))
    : null;

/// Hourly buckets spanning [dayStart, dayEnd), shared by the active/basal
/// energy writers. Each bucket is a real elapsed clock-hour (not 1/24th of the
/// day's span — that would give 57.5min/62.5min "hours" on DST-transition
/// days); the day's actual length (23/24/25 real hours) instead changes the
/// bucket count, with the final bucket clipped to dayEnd so it never spills
/// into the next calendar day. Today stops at [now]: its energy so far belongs
/// in the hours that have happened, not spread into ones that haven't.
@visibleForTesting
List<DateTime> healthEnergyBucketBounds(
  DateTime dayStart,
  DateTime dayEnd,
  DateTime now,
) {
  final end = now.isBefore(dayEnd) ? now : dayEnd;
  final bounds = <DateTime>[dayStart];
  while (bounds.last.isBefore(end)) {
    final next = bounds.last.add(const Duration(hours: 1));
    bounds.add(next.isAfter(end) ? end : next);
  }
  return bounds;
}

const kHealthStepsPrefixPurgeCursor = 'health_steps_prefix_purged';

/// One-shot purge of the legacy STEPS samples on days behind the export
/// [cursor]. The per-day purge only runs for days exportAll still exports, and
/// days already behind the cursor are never exported again, so on a store that
/// never had its cursor cleared those samples would stay forever.
///
/// Returns whether the purge is done. Until it is, nothing may write steps:
/// a purge that finishes later, behind an advanced cursor, deletes those and
/// nothing rewrites them. [deleteSteps] answers "is the range clear", already
/// read per platform (see [healthDeleteClearedRange]).
Future<bool> purgeLegacyStepsBehindCursor({
  required String cursor,
  required Future<String?> Function(String name) getCursor,
  required Future<void> Function(String name, String value) setCursor,
  required Future<bool> Function(DateTime start, DateTime end) deleteSteps,
}) async {
  if ((await getCursor(kHealthStepsPrefixPurgeCursor) ?? '').isNotEmpty) {
    return true;
  }
  // An empty cursor (first export, or a reset) still has to finish the purge
  // now, before this pass writes strap-counter steps.
  final d = DateTime.tryParse(cursor) ?? DateTime.now();
  try {
    // HealthKit and Health Connect only delete this app's own samples.
    final cleared = await deleteSteps(
      DateTime.fromMillisecondsSinceEpoch(0),
      DateTime(d.year, d.month, d.day + 1),
    );
    if (!cleared) return false;
    await setCursor(
        kHealthStepsPrefixPurgeCursor, cursor.isEmpty ? 'initial' : cursor);
    return true;
  } catch (e) {
    debugPrint('[health] purge legacy steps behind $cursor: $e');
    return false;
  }
}

bool shouldAttemptHealthExport({
  required int attempts,
  required int maxAttempts,
  required DateTime now,
  required DateTime? lastAttempt,
  required Duration backoff,
  DateTime? lastSuccess,
  Duration minRewriteInterval = Duration.zero,
  bool force = false,
}) {
  if (force) return true;
  // Success-side throttle for the re-written recent tail: a NON-finalized day
  // that just exported cleanly is byte-identical minutes later, but exportAll
  // runs on every drain/derive pass, so without this the full delete+rewrite
  // (hourly buckets + minute HR) hit the health store every ~10 min around the
  // clock. Finalized days pass Duration.zero and are unaffected; forceRetry
  // and finalization (which resets the retry entry) still bypass.
  // A future stamp (clock corrected backwards) counts as elapsed.
  if (lastSuccess != null) {
    final since = now.difference(lastSuccess);
    if (!since.isNegative && since < minRewriteInterval) return false;
  }
  if (attempts >= maxAttempts) return false;
  if (lastAttempt == null) return true;
  final waited = now.difference(lastAttempt);
  return waited.isNegative || waited >= backoff;
}

bool shouldAttemptHealthBulkExport({
  required int attempts,
  required int maxAttempts,
  required DateTime now,
  required DateTime? lastAttempt,
  required Duration backoff,
  required bool prioritySleepAlreadyWritten,
  DateTime? lastSuccess,
  Duration minRewriteInterval = Duration.zero,
  bool force = false,
}) {
  // A non-zero rewrite interval means the mutable recent tail (today and the
  // not-yet-finalized days). Its failures retry on that same cadence, with no
  // escalating backoff and no cap: it is delete-then-write anyway, and one
  // failing write (a type the user denied, a store that errors while the phone
  // is locked during background syncs) fails every pass, so the 2h/6h/24h
  // tiers and then the cap froze today's minute HR in Health until the day
  // finalized, days later. A failing tail day never moves the cursor, so there
  // is nothing for a cap to unwedge here.
  final tail = minRewriteInterval > Duration.zero;
  return shouldAttemptHealthExport(
    attempts: tail ? 0 : attempts,
    maxAttempts: maxAttempts,
    now: now,
    lastAttempt: lastAttempt,
    backoff: tail ? minRewriteInterval : backoff,
    lastSuccess: lastSuccess,
    minRewriteInterval: minRewriteInterval,
    force: force || prioritySleepAlreadyWritten,
  );
}

class PrioritySleepExportResult {
  const PrioritySleepExportResult({
    required this.date,
    required this.succeeded,
  });

  final String? date;
  final bool succeeded;
}

Future<PrioritySleepExportResult> exportNewestPrioritySleep({
  required Iterable<MapEntry<String, Map<String, dynamic>>> newestFirstDays,
  required Future<bool> Function(Map<String, dynamic>) write,
}) async {
  for (final day in newestFirstDays) {
    if (normalizeHealthSleepSession(day.value) == null) continue;
    return PrioritySleepExportResult(
      date: day.key,
      succeeded: await write(day.value),
    );
  }
  return const PrioritySleepExportResult(date: null, succeeded: true);
}

Future<PrioritySleepExportResult> exportPrioritySleepBeforeBulk({
  required Iterable<MapEntry<String, Map<String, dynamic>>> newestFirstDays,
  required Future<bool> Function(Map<String, dynamic>) write,
  required Future<void> Function(String? androidSleepAlreadyWritten) exportBulk,
}) async {
  PrioritySleepExportResult priorityResult;
  try {
    priorityResult = await exportNewestPrioritySleep(
      newestFirstDays: newestFirstDays,
      write: write,
    );
  } catch (e) {
    debugPrint('[health] write priority Android sleep session: $e');
    priorityResult = PrioritySleepExportResult(
      date: newestFirstDays
          .where((d) => normalizeHealthSleepSession(d.value) != null)
          .firstOrNull
          ?.key,
      succeeded: false,
    );
  }
  // A failed sleep write must not hold the rest of the export. Health Connect
  // grants each type separately, so a user who leaves Sleep off (another app
  // owns it) fails this write on every pass; holding bulk behind it meant no
  // heart rate, RHR, HRV, energy or workouts ever reached the store. Bulk is
  // told nothing was written, so it retries the sleep as part of that day and
  // the day stays out of the cursor until the whole day lands.
  await exportBulk(priorityResult.succeeded ? priorityResult.date : null);
  return priorityResult;
}

/// The newest due day carrying a sleep session. Each day is gated BEFORE it is
/// decoded: today is never finalized and is re-gated on every ~10 min pass, so
/// decoding first threw the bundle away on most passes.
Future<MapEntry<T, Map<String, dynamic>>?> findDuePrioritySleepDay<T>({
  required Iterable<T> newestFirstDays,
  required bool Function(T day) isDue,
  required Future<Map<String, dynamic>?> Function(T day) load,
}) async {
  for (final day in newestFirstDays) {
    if (!isDue(day)) continue;
    final bundle = await load(day);
    if (bundle == null || bundle['skipped'] == true) continue;
    if (normalizeHealthSleepSession(bundle) != null) {
      return MapEntry(day, bundle);
    }
  }
  return null;
}

/// The export cursor that puts [date] back in front of it, or null when [date]
/// is already ahead (an empty cursor means nothing has been skipped yet).
/// exportAll skips every day at or before the cursor, so an edit to a day
/// behind it would otherwise never be written again.
String? healthExportCursorBefore(String cursor, String date) {
  if (cursor.isEmpty || cursor.compareTo(date) < 0) return null;
  final d = DateTime.parse(date);
  return dayLabelOf(DateTime(d.year, d.month, d.day - 1));
}

/// Drops the success stamps for [date] and every day after it, so an edit to
/// a day sitting above the cursor (an older day still retrying) is written
/// again instead of being skipped as already exported. Failure entries keep
/// their backoff. True when anything was removed.
bool dropHealthExportStampsFrom(Map<String, dynamic> retryState, String date) {
  final before = retryState.length;
  retryState.removeWhere(
    (d, v) => d.compareTo(date) >= 0 && v is Map && v['ok_ms'] != null,
  );
  return retryState.length != before;
}

class HealthExportSingleFlight {
  Future<int>? _inFlight;
  bool _inFlightForced = false;
  Future<int>? _forcedNext;

  /// [force] is a caller that needs a forced pass (Sync now). Handing it a
  /// running non-forced pass skips the backing-off and given-up days only a
  /// forced pass revives, so it gets its own pass once that one ends.
  Future<int> run(Future<int> Function() export, {bool force = false}) {
    final current = _inFlight;
    if (current != null) {
      if (!force || _inFlightForced) return current;
      return _forcedNext ??= current
          .then<void>((_) {}, onError: (Object _) {})
          .then((_) {
            _forcedNext = null;
            return run(export, force: true);
          });
    }

    late final Future<int> operation;
    operation = Future<int>.sync(export).whenComplete(() {
      if (identical(_inFlight, operation)) _inFlight = null;
    });
    _inFlight = operation;
    _inFlightForced = force;
    return operation;
  }
}

/// Serializes calls through a chained tail Future so overlapping ops run one
/// at a time instead of interleaving. Unlike [HealthExportSingleFlight]
/// (which coalesces concurrent IDENTICAL calls into one shared result), every
/// call here still runs — just never concurrently with another.
///
/// [HealthExporter] uses one of these to close the exportAll-vs-exportWorkout
/// race on `HealthDataType.WORKOUT`: both do their own delete-then-write on
/// the same singleton, and `healthDeleteClearedRange`'s Apple semantics can't
/// tell "delete found nothing yet" apart from "delete cleared a survivor", so
/// two interleaved passes can both proceed to write and double the workout.
// ponytail: one global lock, not a per-day/per-session keyed lock map — each
// guarded op is a short bounded delete+write. Upgrade to keyed locks only if
// profiling shows real contention (e.g. many sessions exporting at once).
class _AsyncMutex {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() op) {
    final previous = _tail;
    final completer = Completer<void>();
    _tail = completer.future;
    return previous.then((_) => op()).whenComplete(completer.complete);
  }
}

class HealthExporter {
  final _health = Health();
  final _workoutLock = _AsyncMutex();
  final _androidSleep = HealthConnectSleepSessionExporter(
    writer: MethodChannelHealthConnectSleepSessionWriter(),
  );
  final _appleSleep = HealthKitSleepSessionExporter(
    writer: MethodChannelHealthKitSleepSessionWriter(),
  );
  final HealthConnectHeartRateWriter _androidHeartRate;
  final HealthAuthReader _authReader;
  final HealthKitRmssdWriter _appleRmssd;
  bool _configured = false;

  /// Upper bound on one plugin `delete()`. HealthKit's delete runs a sample
  /// query first, and when that query errors (the store is locked while the
  /// phone is, which is exactly when a background drain exports) the plugin
  /// returns without ever calling back. Every workout write and every
  /// exportAll runs under [_workoutLock], so one hung delete used to freeze
  /// all health export until the app was killed. A timed-out delete reads as
  /// "not cleared", so nothing is written beside a possible survivor and the
  /// next pass retries.
  final Duration _deleteTimeout;

  /// Set when a delete timed out during the current lock hold. A store that
  /// hangs one delete hangs every one after it (the locked-phone case), so
  /// the rest of the hold skips the native call instead of burning another
  /// [_deleteTimeout] per type per day, and exportAll stops walking days.
  /// Cleared at the start of every [_workoutLock] hold.
  bool _storeHung = false;

  /// Native deletes still running. [Future.timeout] doesn't cancel the
  /// plugin call, so a delete that timed out can still land after a later
  /// pass wrote into its range and take those samples with it.
  final _pendingDeletes =
      <({HealthDataType type, DateTime start, DateTime end, Stopwatch age})>[];

  // ponytail: a hung native call may never call back, so the hold is capped;
  // a delete landing after the cap can still remove a newer sample.
  static const _kPendingDeleteHold = Duration(minutes: 30);

  /// Age is a monotonic [Stopwatch], so wall-clock changes in either
  /// direction can't shorten or stretch the hold.
  @visibleForTesting
  static bool pendingDeleteExpired(Duration age) => age >= _kPendingDeleteHold;

  /// Every native delete goes through here. One that overlaps a delete of the
  /// same type still running reads as a busy store (a timeout): nothing gets
  /// written into that range and the pass ends without spending an attempt.
  Future<bool> _nativeDelete(
    HealthDataType type,
    DateTime start,
    DateTime end,
  ) {
    _pendingDeletes.removeWhere((d) => pendingDeleteExpired(d.age.elapsed));
    if (_pendingDeletes.any((d) =>
        d.type == type && d.start.isBefore(end) && start.isBefore(d.end))) {
      return Future.error(
          TimeoutException('an earlier ${type.name} delete is still running'));
    }
    final entry = (type: type, start: start, end: end, age: Stopwatch()..start());
    _pendingDeletes.add(entry);
    final f = _health.delete(type: type, startTime: start, endTime: end);
    f.whenComplete(() => _pendingDeletes.remove(entry)).ignore();
    return f.timeout(_deleteTimeout);
  }

  /// Set when the legacy steps prefix purge hasn't finished: step writes wait
  /// for it (see [purgeLegacyStepsBehindCursor]).
  bool _stepWritesHeld = false;

  /// Health Connect says Steps write access is off. Its deletes are refused
  /// too, so steps are left out of the day instead of holding it: a hold would
  /// rewrite every other type on every pass for as long as Steps stays off.
  /// The purge cursors stay put, so a later grant still purges.
  bool _stepsDenied = false;

  /// Set by [_exportDay] when the day failed only because its steps were held
  /// behind the purge: exportAll keeps it pending without spending an attempt.
  bool _dayHeldForPurge = false;

  /// Set when saving a day's purge retry intent fails in the current pass so
  /// a later day's confirmed delete cannot advance `_stepsPurgedThrough` past
  /// the unrecorded day.
  bool _stepsPurgeCursorHeld = false;

  final bool? _isAppleOverride;

  HealthExporter({
    HealthConnectHeartRateWriter? androidHeartRate,
    HealthAuthReader? authReader,
    @visibleForTesting HealthKitRmssdWriter? appleRmssd,
    @visibleForTesting Duration deleteTimeout = const Duration(seconds: 30),
    @visibleForTesting bool? isApple,
  }) : _isAppleOverride = isApple,
       _androidHeartRate =
           androidHeartRate ?? MethodChannelHealthConnectHeartRateWriter(),
       _authReader = authReader ?? MethodChannelHealthAuthReader(),
       _appleRmssd = appleRmssd ?? HealthKitRmssdWriter(),
       _deleteTimeout = deleteTimeout;

  /// The process-wide exporter. `AppState` holds this one, and so does every
  /// seam that lands a session without a widget tree to read AppState from —
  /// the coach's `add_completed_workout` tool has only a [LocalRepository].
  /// Lazily built, so importing this file starts no platform channels.
  static final HealthExporter shared = HealthExporter();

  /// [exportWorkout] for a caller that holds the ID it just wrote rather than
  /// the row: `logManualWorkout` returns `workout_id`, not the session. This
  /// is the seam issue #130 is actually about — a workout logged from the
  /// coach (or any non-UI path) otherwise reaches the health store only if a
  /// full-day export happens to run afterwards, which needs a `day_result`
  /// row AND a derive pass, so a hand-logged session can sit unexported for
  /// hours.
  ///
  /// GATED ON [kHealthSyncPref], because unlike `AppState.stopWorkout` these
  /// callers have no `healthSyncEnabled` to check first — and writing to the
  /// platform store with the switch off is exactly the thing the switch is
  /// for. Best-effort: never throws, false when nothing was written.
  static Future<bool> exportWorkoutId(String? id) async {
    if (id == null || id.isEmpty) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kHealthSyncPref) != true) return false;
      // The row is read INSIDE the workout lock, not before queueing for it:
      // callers fire this without awaiting it, so a retime can land while it
      // waits. A snapshot taken before the wait would then write the old
      // window after the retime's own delete had cleared it, leaving a stale
      // workout beside the new one (#1174 review).
      return await shared._workoutLock.run(() async {
        final row = await LocalDb.session(id);
        if (row == null) return false;
        // Rule R6: a flag-off sensor's score is not exported either.
        return shared._exportWorkoutLocked(
            (await LocalDb.withoutFlagOffScores([row])).first);
      });
    } catch (e) {
      debugPrint('[health] exportWorkoutId $id: $e');
      return false;
    }
  }

  @visibleForTesting
  Future<T> debugRunLocked<T>(Future<T> Function() op) => _workoutLock.run(op);

  /// Rewind the export cursor so the next [exportAll] re-writes [date] and
  /// every day after it. Under the same lock as [exportAll], so a pass already
  /// running can't advance the cursor back over it. Never throws.
  static Future<void> reexportFrom(String date) async {
    try {
      await shared._workoutLock.run(() async {
        final cursor = await LocalDb.getCursor('health_export_through') ?? '';
        final next = healthExportCursorBefore(cursor, date);
        if (next != null) {
          await LocalDb.setCursor('health_export_through', next);
        }
        final retryState = await shared._loadRetryState();
        if (dropHealthExportStampsFrom(retryState, date)) {
          await LocalDb.setCursor(_kRetryCursor, jsonEncode(retryState));
        }
      });
    } catch (e) {
      debugPrint('[health] reexportFrom $date: $e');
    }
  }

  /// [deleteWorkoutWindow] then [write], under ONE hold of the workout lock.
  /// Releasing the lock between the two let a queued [exportWorkoutId] read the
  /// still-old row and write the old sample back after the delete, where
  /// nothing would ever clear it (#1174 review). [write] runs even when the
  /// Health sync is off or the store is unavailable, just without the lock.
  static Future<T> retimeWorkout<T>(
      int oldStart, int oldEnd, Future<T> Function() write) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kHealthSyncPref) != true) return write();
      await shared._ensureConfigured();
      if (await shared._androidUnavailable() != null) return write();
    } catch (e) {
      debugPrint('[health] retimeWorkout: $e');
      return write();
    }
    return shared._workoutLock.run(() async {
      shared._storeHung = false;
      try {
        await shared._deleteOwnSamples(
          HealthDataType.WORKOUT,
          DateTime.fromMillisecondsSinceEpoch(oldStart * 1000),
          DateTime.fromMillisecondsSinceEpoch(oldEnd * 1000),
        );
      } catch (e) {
        debugPrint('[health] retimeWorkout delete: $e');
      }
      return write();
    });
  }

  /// Clear a stale workout's OLD window before the caller writes its retimed
  /// replacement. [exportWorkout] only ever deletes inside the row's CURRENT
  /// `[start,end]` — fine for a same-window re-export, but `setWorkoutWindow`
  /// narrowing or moving a session leaves its previous Health sample outside
  /// that window, so it survives untouched. Call this with the row's window
  /// as it stood BEFORE the retime, then let the normal exportWorkoutId path
  /// write the new one. Best-effort; never throws.
  static Future<void> deleteWorkoutWindow(int startTs, int endTs) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kHealthSyncPref) != true) return;
      await shared._ensureConfigured();
      if (await shared._androidUnavailable() != null) return;
      await shared._workoutLock.run(() {
        shared._storeHung = false;
        return shared._deleteOwnSamples(
          HealthDataType.WORKOUT,
          DateTime.fromMillisecondsSinceEpoch(startTs * 1000),
          DateTime.fromMillisecondsSinceEpoch(endTs * 1000),
        );
      });
    } catch (e) {
      debugPrint('[health] deleteWorkoutWindow: $e');
    }
  }

  /// True on iOS/macOS (Apple Health); false on Android (Health Connect).
  static bool get isApple => Platform.isIOS || Platform.isMacOS;

  /// [isApple], or what a test pinned through the constructor. The host VM is
  /// macOS on a Mac and Linux in CI, so a test of one store's behaviour
  /// otherwise passes or fails depending on whose machine runs it.
  bool get _apple => _isAppleOverride ?? isApple;

  /// Display name of the platform health store.
  static String get storeName => isApple ? 'Apple Health' : 'Health Connect';

  /// The authorization scope, in request order — what the settings screen
  /// lists as permission rows.
  List<HealthDataType> get requestedHealthTypes => _types;

  /// Per-type WRITE authorization as the store reports it, keyed by
  /// [HealthPermType.key]. Apple: read over the native `openstrap/health_auth`
  /// channel, because HealthKit answers `authorizationStatus` for the share
  /// side (only read denial is withheld) and the plugin cannot see write auth.
  /// Android: all `unknown` — Health Connect's hasPermissions(WRITE) is
  /// unreliable (see the gate comment above), so the UI sends the user to
  /// Health Connect's own permission screen instead of showing a possibly
  /// wrong list. Never throws; unreadable stays `unknown`.
  /// [HealthPermType.hrvRmssd] is present only where the OS has that type.
  Future<Map<String, HealthWriteAuth>> permissionStatuses() async {
    final keys = [for (final t in healthPermTypesFor(_types)) t.key];
    if (!_apple || keys.isEmpty) {
      return {for (final k in keys) k: HealthWriteAuth.unknown};
    }
    final out = await _authReader.read(keys);
    final rmssd = await _appleRmssd.status();
    if (rmssd != 'unsupported') {
      out[HealthPermType.hrvRmssd.key] = healthWriteAuthFromNative(rmssd);
    }
    return out;
  }

  /// Write access for the types the per-day pass writes, on both stores. Weight
  /// and iOS 27's RMSSD are left out: each has its own replay. Never throws;
  /// unreadable is `unknown`.
  Future<Map<String, HealthWriteAuth>> _dayWriteGrants() => _authReader
      .read([
        for (final t in healthPermTypesFor(_types))
          if (t != HealthPermType.weight) t.key,
      ])
      .timeout(_deleteTimeout, onTimeout: () => const {});

  /// The plugin's HRV type: SDNN on HealthKit, RMSSD on Health Connect (both
  /// real, from cleaned RR). iOS 27's RMSSD type goes through
  /// [HealthKitRmssdWriter] instead; the plugin cannot write it.
  HealthDataType get _hrvType => _apple
      ? HealthDataType.HEART_RATE_VARIABILITY_SDNN
      : HealthDataType.HEART_RATE_VARIABILITY_RMSSD;


  List<HealthDataType> get _types => [
    HealthDataType.RESTING_HEART_RATE,
    _hrvType,
    HealthDataType.RESPIRATORY_RATE,
    HealthDataType.HEART_RATE,
    HealthDataType.ACTIVE_ENERGY_BURNED,
    HealthDataType.BASAL_ENERGY_BURNED,
    // STEPS: only strap-counter days are written ([healthStepSpans]); the
    // permission also covers the purge of the fabricated step samples
    // earlier versions put into Apple Health / Health Connect. That purge is a ONE-SHOT migration and does not
    // belong in the per-day rewrite loop — see [_purgeLegacyStepsIfNeeded]
    // and [_rewriteTypes].
    HealthDataType.STEPS,
    for (final t in _sleepHealthTypes)
      if (t != _foreignSleepEnvelope(_apple)) t,
    HealthDataType.WORKOUT,
    // Scale weighings (health_weight_export.dart). Authorization scope only:
    // deliberately NOT in healthDeleteTypes / _rewriteTypes, because the
    // per-day pass would delete weights it has no day_result to rewrite.
    HealthDataType.WEIGHT,
  ];

  /// The types the per-day delete-then-write pass touches.
  ///
  /// STEPS is deliberately excluded. It is in [_types] only so `request()` asks
  /// for the scope the legacy purge needs; including it here would run a delete
  /// for a type nothing writes on every re-export of the recent (not-yet-
  /// finalized) tail, forever, and would let that delete's failure flip a day's
  /// export to unsuccessful.
  /// Composes both intents on this seam:
  ///   * `healthDeleteTypes` (platform-aware) drops sleep on both stores and
  ///     HEART_RATE on Android, because the native sleep replace writers and
  ///     the minute-HR batch own their own cleanup there.
  ///   * STEPS is then removed on top: only strap-counter days write steps,
  ///     and [_exportDay] clears those itself. Deleting a type we don't write would run on every re-export of the
  ///     not-yet-finalized tail forever, and — since a false `delete()` flips
  ///     `success` — could permanently stall a day's export cursor. The
  ///     historical fabricated samples are handled once by
  ///     [_purgeLegacyStepsIfNeeded] instead, outside the success accounting.
  ///   * HEART_RATE is removed on Apple too: the minute-HR block clears it
  ///     itself, only over the minutes it still has rows for.
  List<HealthDataType> get _rewriteTypes => [
    for (final t in healthDeleteTypes(isApplePlatform: _apple))
      if (t != HealthDataType.STEPS && t != HealthDataType.HEART_RATE) t,
  ];

  /// Cursor for the one-shot legacy-STEPS purge: the newest day CONFIRMED
  /// purged.
  ///
  /// A cursor written by an older release is taken at face value: that release
  /// advanced it even when the store refused the delete, but it kept no per-day
  /// evidence. Re-purging behind it would delete valid strap-counter samples
  /// for days this pass does not rewrite, so the safe choice is to leave those
  /// days alone rather than trade one data defect for a worse one.
  static const _kStepsPurgeCursor = 'health_steps_purged_through';
  String? _stepsPurgedThrough;

  /// Per-day retries for a legacy-STEPS delete the store did NOT confirm.
  ///
  /// `{day: (startMs, endMs)}`, captured when the delete was first refused.
  /// A MAP, not one earliest day: widening a later day's delete over an earlier
  /// one would remove that earlier day's valid strap steps, and only the day
  /// being exported has its steps rewritten afterwards. Each entry is its own
  /// day's absolute bounds, so a timezone change cannot move the retry range
  /// and leave a gap. Written BEFORE the delete is issued and removed only
  /// when that same day's delete is confirmed.
  static const _kStepsPurgePending = 'health_steps_purge_pending';
  Map<String, ({int startMs, int endMs})>? _stepsPurgePending;

  Future<Map<String, ({int startMs, int endMs})>> _loadPendingPurges() async {
    final raw = await LocalDb.getCursor(_kStepsPurgePending) ?? '';
    if (raw.isEmpty) return <String, ({int startMs, int endMs})>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <String, ({int startMs, int endMs})>{};
      return {
        for (final entry in decoded.whereType<Map>())
          if (entry['day'] is String &&
              entry['start_ms'] is num &&
              entry['end_ms'] is num)
            entry['day'] as String: (
              startMs: (entry['start_ms'] as num).toInt(),
              endMs: (entry['end_ms'] as num).toInt(),
            ),
      };
    } catch (e) {
      debugPrint('[health] steps purge pending: $e');
      return <String, ({int startMs, int endMs})>{};
    }
  }

  Future<void> _savePendingPurges() async {
    final pending = _stepsPurgePending!;
    await LocalDb.setCursor(
      _kStepsPurgePending,
      pending.isEmpty
          ? ''
          : jsonEncode([
              for (final entry in pending.entries)
                {
                  'day': entry.key,
                  'start_ms': entry.value.startMs,
                  'end_ms': entry.value.endMs,
                },
            ]),
    );
  }

  /// Delete the fabricated STEPS samples earlier versions wrote for [date].
  ///
  /// Returns true when [date] is confirmed purged (or already behind the
  /// cursor with no pending retry) and false when the purge could not be
  /// confirmed. Callers treat false like a purge hold (`_dayHeldForPurge`)
  /// so `health_export_through` does not advance past [date] and an ordinary
  /// later pass retries it (delete-then-write) without spending an attempt.
  ///
  /// STRICTLY ONE DAY PER DELETE. A retry keeps that day's own absolute bounds
  /// and runs only while that day is being exported again, which rewrites its
  /// steps immediately afterwards. Widening a delete over earlier days would
  /// erase valid strap-counter samples that nothing rewrites.
  Future<bool> _purgeLegacyStepsIfNeeded(
    String date,
    DateTime dayStart,
    DateTime dayEnd,
  ) async {
    if (_stepsDenied) return true;
    _stepsPurgedThrough ??= await LocalDb.getCursor(_kStepsPurgeCursor) ?? '';
    _stepsPurgePending ??= await _loadPendingPurges();
    final through = _stepsPurgedThrough!;
    final pending = _stepsPurgePending!;
    final retry = pending[date];
    // A day with a persisted retry is being written right now, so its purge
    // runs before its new steps. Days at or before the confirmed cursor
    // without a retry are done.
    if (retry == null && through.isNotEmpty && date.compareTo(through) <= 0) {
      return true;
    }
    if (_storeHung || _stepsPurgeCursorHeld) return false;
    // Steps are held while the prefix purge has not finished. A purge now would
    // delete the current day's valid samples and the held write would not put
    // them back, so leave both the marker and the day for a later pass.
    if (_stepWritesHeld) return false;
    final today = (
      startMs: dayStart.millisecondsSinceEpoch,
      endMs: dayEnd.millisecondsSinceEpoch,
    );
    // A retry keeps the range of the first attempt, but only the part of it
    // that is still THIS day. If the timezone has moved since, the stored range
    // can reach into a neighbouring day that is not being exported now, and
    // that day's valid strap steps would be deleted and never rewritten. A
    // clipped retry can leave a few fabricated samples behind; that is the
    // lesser defect.
    final stored = retry;
    final clipped = stored == null
        ? today
        : (
            startMs: stored.startMs > today.startMs ? stored.startMs : today.startMs,
            endMs: stored.endMs < today.endMs ? stored.endMs : today.endMs,
          );
    final range = clipped.endMs > clipped.startMs ? clipped : today;
    // Retry intent BEFORE the delete: a crash after a refused delete must
    // leave the day recoverable.
    try {
      if (retry == null) {
        pending[date] = range;
        try {
          await _savePendingPurges();
        } catch (_) {
          // The delete below is not issued, so an unrecorded attempt cannot be
          // lost to a crash: take the entry back out of memory and hold the
          // purge cursor so a later day in this pass cannot jump over this one.
          pending.remove(date);
          _stepsPurgeCursorHeld = true;
          rethrow;
        }
      }
      // A false from the store is a genuine failure on Health Connect — the
      // same rule every other delete here reads through this helper — so an
      // unconfirmed purge must not be recorded as done. On Apple a false means
      // "found nothing", which the helper translates back to cleared.
      final cleared = healthDeleteClearedRange(
        deleted: await _nativeDelete(
          HealthDataType.STEPS,
          DateTime.fromMillisecondsSinceEpoch(range.startMs),
          DateTime.fromMillisecondsSinceEpoch(range.endMs),
        ),
        ios: _apple,
      );
      if (!cleared) {
        debugPrint('[health] purge legacy steps $date: the store did not '
            'confirm the delete');
        return false;
      }
      // ONLY this day. This delete did not cover another pending day's range,
      // so that marker must survive for its own re-export.
      pending.remove(date);
      await _savePendingPurges();
      if (!_stepsPurgeCursorHeld &&
          (through.isEmpty || date.compareTo(through) > 0)) {
        _stepsPurgedThrough = date;
        await LocalDb.setCursor(_kStepsPurgeCursor, date);
      }
      return true;
    } catch (e) {
      if (e is TimeoutException) _storeHung = true;
      // Either the retry intent is on disk already, or no delete was issued.
      // Both leave the day retryable and the cursor aiming at it. The entry is
      // NOT taken out of memory here: a delete that threw after the intent was
      // saved must keep it, or the next save for another day would rewrite the
      // file from the map and drop it.
      debugPrint('[health] purge legacy steps $date: $e');
      return false;
    }
  }

  /// Delete OUR [type] samples in [start,end) and report whether the window is
  /// now safe to write into — see [healthDeleteClearedRange] for why the two
  /// stores' `false` cannot be read the same way.
  ///
  /// A THROW is a genuine failure on both stores (and on Apple the only signal
  /// there is), so it is the one case that reports "not cleared" everywhere.
  Future<bool> _deleteOwnSamples(
    HealthDataType type,
    DateTime start,
    DateTime end,
  ) async {
    if (_storeHung) return false;
    try {
      return healthDeleteClearedRange(
        deleted: await _nativeDelete(type, start, end),
        ios: _apple,
      );
    } catch (e) {
      if (e is TimeoutException) _storeHung = true;
      debugPrint('[health] delete ${type.name}: $e');
      return false;
    }
  }

  /// WEIGHT write permission, for the weight export only. Existing users were
  /// authorized before WEIGHT joined [_types] and are never re-prompted by
  /// [request], so a plain attempt would no-op forever. HealthKit hides write
  /// auth, so the one-time request runs there too (idempotent; shows the sheet
  /// only for undetermined types); asked for at most once per install. The per-day pass keeps its
  /// attempt-everything behaviour (see below).
  Future<bool> _weightWriteAllowed() async {
    final types = [HealthDataType.WEIGHT];
    const access = [HealthDataAccess.WRITE];
    final prefs = await SharedPreferences.getInstance();
    return weightWritePermitted(
      check: () async =>
          await _health
              .hasPermissions(types, permissions: access)
              .timeout(_deleteTimeout) ==
          true,
      request: () async {
        try {
          await _health
              .requestAuthorization(types, permissions: access)
              .timeout(_deleteTimeout);
        } catch (e) {
          if (e is TimeoutException) _storeHung = true;
          rethrow;
        }
      },
      asked: () async => prefs.getBool(kHealthWeightPermAskedPref) == true,
      markAsked: () => prefs.setBool(kHealthWeightPermAskedPref, true),
    );
  }

  /// Current WEIGHT grant for the cap-reset transition; null = unknown.
  Future<bool?> _weightGranted() async {
    try {
      return await _health
          .hasPermissions(
            [HealthDataType.WEIGHT],
            permissions: [HealthDataAccess.WRITE],
          )
          .timeout(_deleteTimeout);
    } catch (e) {
      debugPrint('[health] weight grant read: $e');
      return null;
    }
  }

  // We do NOT gate on a write-permission check: HealthKit hides write-auth by
  // design, and Health Connect's hasPermissions(WRITE) frequently returns
  // null/false even after the user grants everything — which would leave the UI
  // stuck on "Grant access" forever. Instead we ATTEMPT every write and let the
  // platform enforce (ungranted writes silently no-op). The only hard gate is
  // store AVAILABILITY (Health Connect installed/updated on Android).

  Future<void> _ensureConfigured() async {
    if (_configured) return;
    try {
      await _health.configure();
      _configured = true;
    } catch (e) {
      debugPrint('[health] configure: $e');
    }
  }

  Future<HealthLinkState?> _androidUnavailable() async {
    if (!Platform.isAndroid) return null;
    try {
      final s = await _health.getHealthConnectSdkStatus();
      if (s == HealthConnectSdkStatus.sdkUnavailable) {
        return HealthLinkState.notInstalled;
      }
      if (s == HealthConnectSdkStatus.sdkUnavailableProviderUpdateRequired) {
        return HealthLinkState.needsUpdate;
      }
    } catch (e) {
      debugPrint('[health] sdkStatus: $e');
    }
    return null;
  }

  /// Store availability (no permission prompt). `ready` = installed/updated &
  /// writable-in-principle; we can't reliably know the per-type grant, so the
  /// app attempts writes regardless. Never throws.
  Future<HealthLinkState> check() async {
    await _ensureConfigured();
    try {
      return await _androidUnavailable() ?? HealthLinkState.ready;
    } catch (e) {
      debugPrint('[health] check: $e');
      return HealthLinkState.unsupported;
    }
  }

  /// Open the system grant flow (HealthKit sheet / Health Connect permission UI).
  /// Call from a user gesture. Returns availability; we never block on the
  /// (unreliable) post-grant permission read.
  Future<HealthLinkState> request() async {
    await _ensureConfigured();
    final un = await _androidUnavailable();
    if (un != null) return un;
    try {
      final granted = await _health.requestAuthorization(
        _types,
        permissions: _types.map((_) => HealthDataAccess.WRITE).toList(),
      );
      // The plugin has no iOS RMSSD type; the native writer asks for it.
      if (_apple) await _appleRmssd.requestAuthorization();
      // WEIGHT is in _types: the scale path need not ask a second time.
      await (await SharedPreferences.getInstance()).setBool(
        kHealthWeightPermAskedPref,
        true,
      );
      // Android answers false only when nothing at all was granted. iOS
      // never tells, so its answer is ignored.
      if (!_apple && !granted) return HealthLinkState.needsPermission;
    } catch (e) {
      debugPrint('[health] requestAuthorization: $e');
    }
    return HealthLinkState.ready;
  }

  /// iOS 27+: show the HealthKit sheet for the RMSSD type if the user has not
  /// answered it yet. For users whose Health sync was on before the type
  /// existed: [request] only runs from the toggle or Request permissions, so
  /// nothing else would ever ask them. HealthKit cannot dismiss the sheet
  /// without an answer, so this asks at most once. True when it asked.
  Future<bool> requestRmssdIfUndecided() async {
    if (!_apple || await _appleRmssd.status() != 'notDetermined') return false;
    await _appleRmssd.requestAuthorization();
    return true;
  }

  /// Send the user to the Play Store to install Health Connect (Android only).
  Future<void> install() async {
    if (!Platform.isAndroid) return;
    try {
      await _health.installHealthConnect();
    } catch (e) {
      debugPrint('[health] installHealthConnect: $e');
    }
  }

  /// Open the Health Connect app / settings so the user can enable OpenStrap's
  /// access manually — the reliable path when the in-app request dialog is locked
  /// out. Android-only. API 34+ folds HC into system settings; older uses the HC
  /// app, so try the modern action first then fall back.
  Future<void> openSettings() async {
    if (!Platform.isAndroid) return;
    for (final action in const [
      'android.health.connect.action.HEALTH_HOME_SETTINGS',
      'androidx.health.ACTION_HEALTH_CONNECT_SETTINGS',
    ]) {
      try {
        await AndroidIntent(action: action).launch();
        return;
      } catch (e) {
        debugPrint('[health] open settings ($action): $e');
      }
    }
  }

  // ── export ────────────────────────────────────────────────────────────────

  /// Export every day not in the immutable finalized prefix — including TODAY and
  /// other not-yet-finalized days — DELETING our prior samples for each first so a
  /// re-derive never duplicates. The cursor (`health_export_through`) advances only
  /// over the contiguous finalized-and-exported prefix; the recent tail is
  /// re-written on each call. [reset] re-exports the whole retained window.
  /// [stillEnabled] is read before each day: switching Health sync off mid-pass
  /// stops it there. Returns the number of days written. Never throws.
  // Per-day export retry state, keyed by date, persisted as JSON in the same
  // sync_cursor key-value table exportAll() already uses for its cursor (no
  // schema migration needed): {date: {attempts, last_ms}}.
  //
  // Design rationale (why bounded retry-with-backoff, not indefinite block):
  // exportAll() runs on EVERY drain/derive pass (light + heavy — see
  // AppState), so a naive "retry every call until it succeeds" would hammer
  // HealthKit/Health Connect many times an hour. And blocking the cursor
  // indefinitely on one bad day would freeze every later day's export too,
  // forever, over one persistently-failing write. This codebase already has
  // precedent against indefinite blocking for exactly this class of problem:
  // derivation_engine.dart marks a pathological day with a skip marker
  // "so it isn't retried forever" and caps per-day compute so "the sweep
  // always makes progress"; the BLE layer's BondRefusalGiveUp does the same
  // (give up after N refusals rather than retry forever). We follow that
  // convention: back off with growing spacing, and after _kMaxExportAttempts
  // give up on that specific day (log it, let the cursor advance past it)
  // rather than wedge the pipeline. Note this only matters for genuine
  // thrown errors or false results from the health-store APIs. A returned
  // false is not success and must keep the day out of the exported prefix.
  static const _kRetryCursor = 'health_export_retry_state';
  static const _kMaxExportAttempts = 6;

  /// Success-side floor for re-writing a NON-finalized day (the mutable recent
  /// tail). exportAll runs on every drain/derive pass — every ~10 min while
  /// connected — and each pass re-deletes and re-writes the whole current day
  /// (hourly buckets + minute HR) into the health store; almost all of it
  /// identical. New minutes reach Health Connect/HealthKit within this window;
  /// finalization and forceRetry bypass it entirely, so the finalized prefix
  /// and user-initiated exports are unaffected. Tracked per day as `ok_ms` in
  /// the same retry-state JSON.
  static const _kNonFinalizedRewriteInterval = Duration(minutes: 30);
  static const _kRetryBackoff = [
    Duration(minutes: 5),
    Duration(minutes: 30),
    Duration(hours: 2),
    Duration(hours: 6),
    Duration(hours: 24),
  ];
  // Entries start at attempts==1 (recorded right after the first failure), so
  // index by attempts-1: the first failure gets the first (shortest) tier.
  Duration _backoffFor(int attempts) =>
      _kRetryBackoff[(attempts - 1).clamp(0, _kRetryBackoff.length - 1)];

  Future<Map<String, dynamic>> _loadRetryState() async {
    final raw = await LocalDb.getCursor(_kRetryCursor);
    if (raw == null || raw.isEmpty) return {};
    try {
      return (jsonDecode(raw) as Map).cast<String, dynamic>();
    } catch (_) {
      return {};
    }
  }

  Future<int> exportAll({
    bool reset = false,
    bool forceRetry = false,
    void Function(int days)? onProgress,
    bool Function()? stillEnabled,
  }) async {
    await _ensureConfigured();
    if (await _androidUnavailable() != null) return 0; // HC missing/outdated
    return _workoutLock.run(() async {
    _storeHung = false;
    _stepsPurgeCursorHeld = false;
    var days = 0;
    try {
      await ensureHealthSleepExportEpoch(
        getCursor: LocalDb.getCursor,
        setCursor: (name, value) => LocalDb.setCursor(name, value),
        // Same platform flag the delete types use — the epoch rewrite is an
        // Apple-HealthKit concern only.
        isApplePlatform: _apple,
      );
      await ensureHealthBasalRateRewrite(
        getCursor: LocalDb.getCursor,
        setCursor: (name, value) => LocalDb.setCursor(name, value),
        isApplePlatform: _apple,
      );
      if (_apple) {
        await ensureHealthRmssdBackfill(
          getCursor: LocalDb.getCursor,
          setCursor: (name, value) => LocalDb.setCursor(name, value),
          status: _appleRmssd.status,
        );
      }
      final grants = await _dayWriteGrants();
      await ensureHealthGrantReplay(
        getCursor: LocalDb.getCursor,
        setCursor: (name, value) => LocalDb.setCursor(name, value),
        statuses: grants,
      );
      _stepsDenied = !_apple &&
          grants[HealthPermType.steps.key] == HealthWriteAuth.denied;
      if (reset) {
        await LocalDb.setCursor('health_export_through', '');
        await LocalDb.setCursor(_kRetryCursor, '');
      }
      final cursor = await LocalDb.getCursor('health_export_through') ?? '';
      _stepWritesHeld = !_stepsDenied && !await purgeLegacyStepsBehindCursor(
        cursor: cursor,
        getCursor: LocalDb.getCursor,
        setCursor: (name, value) => LocalDb.setCursor(name, value),
        // Bounded like every other delete: a locked store ends the pass
        // here instead of hanging it.
        deleteSteps: (start, end) async {
          if (_storeHung) return false;
          try {
            return healthDeleteClearedRange(
              deleted: await _nativeDelete(HealthDataType.STEPS, start, end),
              ios: _apple,
            );
          } on TimeoutException {
            _storeHung = true;
            rethrow;
          }
        },
      );
      final retryState = await _loadRetryState();
      var retryStateDirty = false;
      // METADATA ONLY — 400 days of payload is ~300 MB resident, measured, and
      // this runs on a first export or a settings reset, which are precisely
      // the moments the user is watching. The bundles are fetched one at a time
      // inside the loops below, so only one is ever live.
      final rows = await LocalDb.recentDayResultsMeta(400); // newest-first
      final pendingDays = <({String date, bool finalized, bool skipped})>[];
      for (final row in rows) {
        final date = (row['day_id'] ?? row['date'])?.toString();
        if (date == null || date.isEmpty) continue;
        if (cursor.isNotEmpty && date.compareTo(cursor) <= 0) continue;
        pendingDays.add((
          date: date,
          finalized: (row['finalized'] as num?)?.toInt() == 1,
          // The stored column, not a probe into the decoded payload.
          skipped: (row['skipped'] as num?)?.toInt() == 1,
        ));
      }

      /// One day's bundle, or null if it is missing or undecodable. Never hold
      /// two of these at once.
      Future<Map<String, dynamic>?> bundleFor(String date) async =>
          _decode((await LocalDb.dayResult(date))?['payload_json']);

      late final Future<int> Function(String? androidSleepAlreadyWritten)
      exportBulk;
      // The Android priority day's bundle, handed to bulk so the same day is
      // not decoded twice in one pass.
      MapEntry<String, Map<String, dynamic>>? priorityBundle;
      Future<int> exportPriorityOrBulk() async {
        if (Platform.isAndroid) {
          // The same gate bulk applies to each day, so a day that is due here
          // is due there too: when the sleep write fails, bulk retries the
          // whole day and its retry entry is the one accounting for it. A day
          // that is not due (backoff, cap, or exported cleanly moments ago) is
          // skipped without decoding it, and the other pending days still go
          // out: holding them behind one day's backoff is what kept every
          // metric out of Health Connect whenever the sleep write alone failed.
          bool due(({String date, bool finalized, bool skipped}) day) {
            final entry = (retryState[day.date] as Map?)
                ?.cast<String, dynamic>();
            var attempts = (entry?['attempts'] as num?)?.toInt() ?? 0;
            var lastAttemptMs = (entry?['last_ms'] as num?)?.toInt();
            final okMs = (entry?['ok_ms'] as num?)?.toInt();
            final wasFinalized = entry?['finalized'] as bool? ?? false;
            // A finalized day that already exported cleanly is done; picking
            // it here would rewrite it and could hold bulk behind its backoff.
            if (day.finalized && wasFinalized && okMs != null) return false;
            if (day.finalized && !wasFinalized && attempts > 0) {
              attempts = 0;
              lastAttemptMs = null;
            }
            return shouldAttemptHealthBulkExport(
              attempts: attempts,
              maxAttempts: _kMaxExportAttempts,
              now: DateTime.now(),
              lastAttempt: lastAttemptMs == null
                  ? null
                  : DateTime.fromMillisecondsSinceEpoch(lastAttemptMs),
              backoff: _backoffFor(attempts),
              prioritySleepAlreadyWritten: false,
              lastSuccess: okMs == null
                  ? null
                  : DateTime.fromMillisecondsSinceEpoch(okMs),
              minRewriteInterval: day.finalized
                  ? Duration.zero
                  : _kNonFinalizedRewriteInterval,
              force: forceRetry,
            );
          }

          // One bundle at a time, stopping at the first with a sleep session.
          final found = await findDuePrioritySleepDay(
            newestFirstDays: pendingDays.where((d) => !d.skipped),
            isDue: due,
            load: (d) => bundleFor(d.date),
          );
          // Sync can be switched off while this pass waited or scanned.
          if (found != null && (stillEnabled == null || stillEnabled())) {
            final priorityDay = MapEntry(found.key.date, found.value);
            priorityBundle = priorityDay;
            var bulkDone = 0;
            await exportPrioritySleepBeforeBulk(
              // `exportNewestPrioritySleep` returns the first day carrying a
              // sleep session, and the scan above already found exactly that
              // day — so one entry is equivalent to the whole list, without
              // holding 400 decoded bundles to re-derive the same answer.
              newestFirstDays: [priorityDay],
              write: (b) async => _androidSleep.replace(
                b,
                previousWake: await _previousWake(
                  _localMidnight(priorityDay.key) ?? DateTime.now(),
                ),
                nextOnset: await _nextOnset(
                  _localMidnight(priorityDay.key) ?? DateTime.now(),
                  b,
                ),
              ),
              exportBulk: (androidSleepAlreadyWritten) async {
                bulkDone = await exportBulk(androidSleepAlreadyWritten);
              },
            );
            return bulkDone;
          }
        }
        return exportBulk(null);
      }

      exportBulk = (String? androidSleepAlreadyWritten) async {
        var done = 0;
        var newCursor = cursor;
        var prefixContiguous = true; // still extending the finalized prefix?
        for (final day in pendingDays.reversed) {
          // A hung store fails every later day too; stop before they burn an
          // attempt each. Unvisited days stay pending for the next pass.
          if (_storeHung) break;
          if (stillEnabled != null && !stillEnabled()) break;
          final date = day.date;
          final finalized = day.finalized;
          if (day.skipped) {
            if (!finalized) prefixContiguous = false;
            continue;
          }

          final entry = (retryState[date] as Map?)?.cast<String, dynamic>();
          var attempts = (entry?['attempts'] as num?)?.toInt() ?? 0;
          var lastAttemptMs = (entry?['last_ms'] as num?)?.toInt();
          final okMs = (entry?['ok_ms'] as num?)?.toInt();
          final wasFinalized = entry?['finalized'] as bool? ?? false;
          if (finalized && !wasFinalized && attempts > 0) {
            // The day just transitioned non-finalized -> finalized: a
            // materially different (complete, now-immutable) payload than
            // whatever was still re-deriving during the "recent tail" attempts
            // that accrued this cap/backoff. Give it a clean attempt budget so
            // a newly-finalized day is never skipped because of a cap earned
            // against the old mutable version.
            attempts = 0;
            lastAttemptMs = null;
          }
          final nowMs = DateTime.now().millisecondsSinceEpoch;

          var ok = false;
          var giveUp = false;
          // A finalized day that already exported cleanly is done: its payload
          // no longer changes. It only sits above the cursor because an older
          // day is still retrying, and rewriting it on every pass meanwhile is
          // pure churn (and deletes again from the store).
          final alreadyExported = finalized && wasFinalized && okMs != null;
          final shouldAttempt = shouldAttemptHealthBulkExport(
            attempts: attempts,
            maxAttempts: _kMaxExportAttempts,
            now: DateTime.fromMillisecondsSinceEpoch(nowMs),
            lastAttempt: lastAttemptMs == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(lastAttemptMs),
            backoff: _backoffFor(attempts),
            prioritySleepAlreadyWritten: date == androidSleepAlreadyWritten,
            lastSuccess: okMs == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(okMs),
            minRewriteInterval:
                finalized ? Duration.zero : _kNonFinalizedRewriteInterval,
            force: forceRetry,
          );
          if (alreadyExported) {
            giveUp = true; // counts toward the cursor, not toward `done`
          } else if (!shouldAttempt && attempts >= _kMaxExportAttempts) {
            giveUp = true;
          } else if (!shouldAttempt) {
            // Not due for retry yet — don't hammer the health store on every
            // drain/derive pass; counts as "not done" for the cursor below.
          } else {
            // Decoded only once the day is actually due: an already-exported
            // or backing-off day would otherwise be decoded on the main
            // isolate on every pass just to be thrown away.
            final held = priorityBundle;
            final bundle = held != null && held.key == date
                ? held.value
                : await bundleFor(date);
            if (held?.key == date) priorityBundle = null;
            if (bundle == null || bundle['skipped'] == true) {
              if (!finalized) prefixContiguous = false;
              continue;
            }
            _dayHeldForPurge = false;
            ok = await _exportDay(
              date,
              bundle,
              androidSleepAlreadyWritten: date == androidSleepAlreadyWritten,
            ); // delete-then-write (idempotent)
            if (ok) {
              if (finalized) {
                // Stamped so a pass that can't move the cursor past it yet
                // (an older day still retrying) doesn't rewrite it again; the
                // entry is dropped once the cursor passes it.
                retryState[date] = {'ok_ms': nowMs, 'finalized': true};
                retryStateDirty = true;
              } else {
                // Non-finalized success: stamp ok_ms so the next passes skip
                // the identical rewrite until _kNonFinalizedRewriteInterval
                // elapses. Replacing the entry also resets any failure budget,
                // exactly as the old remove-on-success did.
                retryState[date] = {'ok_ms': nowMs};
                retryStateDirty = true;
              }
            } else if (_storeHung || _dayHeldForPurge) {
              // Store timed out (locked phone), or the day's steps are waiting
              // on the legacy purge: transient, not a failed export. Leave the
              // day pending without spending an attempt, or the cap gives it
              // up and the cursor skips its steps for good.
              debugPrint('[health] day $date not exported, store unavailable');
            } else {
              final nextAttempts = attempts + 1;
              retryState[date] = {
                'attempts': nextAttempts,
                'last_ms': nowMs,
                'finalized': finalized,
              };
              retryStateDirty = true;
              debugPrint(
                '[health] day $date export incomplete (attempt $nextAttempts/$_kMaxExportAttempts)',
              );
              // Only a finalized day is ever given up; the tail just retries.
              if (finalized && nextAttempts >= _kMaxExportAttempts) {
                debugPrint(
                  '[health] day $date exceeded $_kMaxExportAttempts export attempts — giving up, will stop blocking newer days',
                );
              }
            }
          }

          if (ok) {
            done++;
            onProgress?.call(done);
          }
          // Advance the cursor only while the finalized prefix stays unbroken —
          // a non-finalized day, a still-backing-off retry, or a day still
          // under the attempt cap all stop it (re-checked next pass); a
          // given-up day counts alongside a genuine success so it can't wedge
          // every later day's cursor forever.
          if (prefixContiguous && finalized && (ok || giveUp)) {
            newCursor = date;
          } else {
            prefixContiguous = false;
          }
        }
        if (newCursor != cursor) {
          await LocalDb.setCursor('health_export_through', newCursor);
          final before = retryState.length;
          retryState.removeWhere((d, _) => d.compareTo(newCursor) <= 0);
          if (retryState.length != before) retryStateDirty = true;
        }
        if (retryStateDirty) {
          await LocalDb.setCursor(_kRetryCursor, jsonEncode(retryState));
        }
        debugPrint(
          '[health] exported $done day(s); finalized-cursor=$newCursor',
        );
        return done;
      };

      days = await exportPriorityOrBulk();
    } catch (e) {
      // Weighings do not depend on the day results: log and carry on.
      debugPrint('[health] exportAll: $e');
    }
    try {
      if (!_storeHung) {
        await exportScaleWeighings(
          reset: reset,
          forceRetry: forceRetry,
          stopped: () => _storeHung,
          permitted: _weightWriteAllowed,
          weightGranted: _weightGranted,
          syncEnabled: () async =>
              (await SharedPreferences.getInstance()).getBool(kHealthSyncPref) ==
              true,
          deleteOwn: (a, b) => _deleteOwnSamples(HealthDataType.WEIGHT, a, b),
          write: (kg, at) async {
            if (_storeHung) return false;
            try {
              // A timeout is rethrown: the weighing export records the instant
              // as possibly written (persisted) and clears it, safely, before
              // the retry.
              return await _health
                  .writeHealthData(
                    value: kg,
                    type: HealthDataType.WEIGHT,
                    startTime: at,
                    endTime: at,
                    unit: HealthDataUnit.KILOGRAM,
                  )
                  .timeout(_deleteTimeout);
            } catch (e) {
              debugPrint('[health] write WEIGHT: $e');
              if (e is TimeoutException) {
                _storeHung = true;
                rethrow;
              }
              return false;
            }
          },
        );
      }
    } catch (e) {
      debugPrint('[health] exportAll weighings: $e');
    }
    return days;
    });
  }

  /// When the day before's night woke; null when unknown. Best-effort: a failed
  /// lookup must not block the sleep write it only clamps.
  Future<DateTime?> _previousWake(DateTime dayStart) async {
    try {
      final prev = DateTime(dayStart.year, dayStart.month, dayStart.day - 1);
      final pb = _decode(
        (await LocalDb.dayResult(dayLabelOf(prev)))?['payload_json'],
      );
      return pb == null ? null : normalizeHealthSleepSession(pb)?.end;
    } catch (e) {
      debugPrint('[health] previous wake lookup: $e');
      return null;
    }
  }

  /// When the next day's night began, looked up only when this day's night
  /// ([bundle]) woke after noon: no other cleanup window reaches it. Null when
  /// unknown; best-effort like [_previousWake].
  Future<DateTime?> _nextOnset(
    DateTime dayStart,
    Map<String, dynamic> bundle,
  ) async {
    try {
      final wake = normalizeHealthSleepSession(bundle)?.end;
      if (wake == null || wake.hour < 12) return null;
      final next = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);
      final nb = _decode(
        (await LocalDb.dayResult(dayLabelOf(next)))?['payload_json'],
      );
      return nb == null ? null : normalizeHealthSleepSession(nb)?.start;
    } catch (e) {
      debugPrint('[health] next onset lookup: $e');
      return null;
    }
  }

  /// Write one day's metrics. DELETES our prior samples for the day window first
  /// (so a re-derive overwrites instead of duplicating). Best-effort; never throws.
  Future<bool> _exportDay(
    String date,
    Map<String, dynamic> b, {
    bool androidSleepAlreadyWritten = false,
  }) async {
    final dayStart = _localMidnight(date);
    if (dayStart == null) return false;
    // DST-safe next local midnight (calendar-field construction, NOT +24h of
    // absolute Duration — the latter overshoots/undershoots by an hour on the
    // two DST-transition days/year, spilling hourly buckets into the wrong day).
    final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);

    // Aggregate success across every write below: a day is only "exported" if
    // everything we attempted actually landed. Any per-write/per-query failure
    // flips this to false so exportAll()'s cursor won't mark the day done —
    // see the retry/backoff logic there. We still attempt every remaining
    // write on failure (best-effort, idempotent re-export corrects it later).
    var success = true;

    // Sleep is the smallest, highest-value write. Native replace owns cleanup
    // on both stores (Health Connect SleepSessionRecord; HealthKit inBed+Core).
    // Both the clear on a no-night day and HealthKit's replace on a day with
    // a night must stop short of yesterday's night if that one woke after
    // noon. Health Connect passes it to the native replace too, which clamps
    // its own noon-to-noon window with it.
    Future<DateTime?> previousWake() => _previousWake(dayStart);

    if (Platform.isAndroid && !androidSleepAlreadyWritten) {
      try {
        if (!await _androidSleep.replace(
          b,
          dayStart: dayStart,
          previousWake: await previousWake(),
          nextOnset: await _nextOnset(dayStart, b),
        )) {
          debugPrint('[health] write Android sleep session returned false');
          success = false;
        }
      } catch (e) {
        debugPrint('[health] write Android sleep session: $e');
        success = false;
      }
    }
    if (_apple) {
      try {
        if (!await _appleSleep.replace(
          bundle: b,
          dayStart: dayStart,
          previousWake: await previousWake(),
          nextOnset: await _nextOnset(dayStart, b),
        )) {
          debugPrint('[health] write Apple sleep session returned false');
          success = false;
        }
      } catch (e) {
        debugPrint('[health] write Apple sleep session: $e');
        success = false;
      }
      // The sleep replace's noon-to-noon cleanup window covers the wake day's
      // afternoon AND can reach into the previous calendar day, so it deletes
      // OUR nap samples there. Re-write the confirmed naps of BOTH days after
      // it on every pass (delete-then-write, so idempotent) — otherwise the
      // next re-derive of a non-finalized day would silently remove a nap the
      // user confirmed.
      final prevDate = dayLabelOf(
        DateTime(dayStart.year, dayStart.month, dayStart.day - 1),
      );
      try {
        // Both days independently: a failure on one must not skip the other —
        // the cleanup may already have deleted that day's nap samples.
        final todayOk = await HealthNapExporter.shared.exportDayNaps(date);
        final prevOk = await HealthNapExporter.shared.exportDayNaps(prevDate);
        if (!todayOk || !prevOk) {
          debugPrint('[health] write Apple naps returned false');
          success = false;
        }
      } on TimeoutException {
        // A hung nap write means the store is busy/locked — same handling as
        // the other native deletes: stop the pass instead of burning the
        // day's retry budget (and holding the lock) for 30 s per nap.
        _storeHung = true;
        success = false;
      }
    }

    // One-shot cleanup of the fabricated step samples earlier versions wrote.
    // A refused purge holds the day out of the clean-export set (like a steps
    // hold) so the cursor does not skip it and an ordinary pass retries it.
    if (!await _purgeLegacyStepsIfNeeded(date, dayStart, dayEnd)) {
      success = false;
      _dayHeldForPurge = true;
    }

    // Continuous Heart Rate (minute-by-minute average).
    List<Map<String, Object?>>? hrRows;
    try {
      final db = await LocalDb.instance;
      final startTs = dayStart.millisecondsSinceEpoch ~/ 1000;
      final endTs = dayEnd.millisecondsSinceEpoch ~/ 1000;
      // Group by minute to downsample
      hrRows = await db.rawQuery(
        'SELECT (rec_ts / 60) * 60 AS minute_ts, AVG(hr) as avg_hr '
        'FROM decoded_onehz '
        // THE BAND'S OWN SECONDS, AND DELIBERATELY NOT `derivableSourceSql()`.
        //
        // This is the one read in the app where a wider predicate would be
        // wrong even for a VERIFIED sensor, and it is the same argument the
        // steps block below makes: a sample that lands in Apple Health or
        // Health Connect carries no qualifier, no source seam and no way for
        // the user to unpick it later. Every other app on the device then
        // treats it as one continuous series measured one way.
        //
        // A chest strap's HR under the same identity as the wrist's is exactly
        // the systematic-difference blending this project refuses everywhere
        // else (ASSUMPTIONS D2) — except that here the blend happens inside a
        // system store we do not own and cannot correct. Deleting our prior
        // samples for the window (which this exporter already does on every
        // re-derive) is the only reversal available, and it is ours to run, not
        // the user's.
        //
        // So: no external sensor's HR is written to the OS health store, ever,
        // whatever its verification tier. If a sensor's readings should reach
        // HealthKit, that sensor's own app is the honest writer of them. A
        // separate per-source export identity is the only thing that would
        // change this call, and it needs a decision (F5-shaped) rather than a
        // predicate.
        'WHERE rec_ts >= ? AND rec_ts < ? AND hr > 0 AND $kPrimaryBandSourceSql '
        'GROUP BY minute_ts',
        [startTs, endTs],
      );
    } catch (e) {
      debugPrint('[health] query continuous hr: $e');
      success = false;
    }
    // Minute HR is rebuilt from decoded_onehz, which is pruned
    // rawRetentionDays behind the data edge, mid-day. Only the span it still
    // covers may be cleared, or re-exporting an older day deletes HR it can
    // never write back.
    final hrFrom = healthHeartRateRewriteFrom(
      normalizeHealthHeartRateSamples(hrRows ?? const [], dayStart, dayEnd),
    );

    // Idempotency: remove OUR previously-written samples for this day (HealthKit /
    // Health Connect only let an app delete its own data), then re-write fresh.
    // Sleep is not in this list — native replace already deleted it.
    //
    // A type whose delete did NOT clear the window must not be re-written on
    // top of the survivor — that is how a retry turns one stale sample into
    // two, then three, or how a delete still running from an earlier pass
    // lands after the write and takes the new sample with it. Every type that
    // didn't clear skips its write this pass and the day stays pending.
    //
    // This day-wide WORKOUT delete runs before the per-session loop below
    // skips any end_ts_fabricated row (see _writeOneWorkout) — that is safe
    // ONLY because a fabricated row can never have a prior Health entry to
    // lose: the flag is set exclusively by _reconcileOrphanedLiveWorkout on a
    // row that was status=='live' up to that point, and every export path
    // (this one and exportWorkout) already skips 'live' rows outright. If a
    // second end_ts_fabricated writer is ever added on an already-exported
    // row, that invariant breaks and this delete would need to become
    // per-session instead of day-wide.
    var workoutCleared = true;
    final uncleared = <HealthDataType>{};
    for (final t in _rewriteTypes) {
      final from = t == HealthDataType.HEART_RATE ? hrFrom : dayStart;
      if (from == null) continue;
      if (await _deleteOwnSamples(t, from, dayEnd)) continue;
      debugPrint('[health] delete ${t.name} did not clear the day');
      success = false;
      uncleared.add(t);
      if (t == HealthDataType.WORKOUT) workoutCleared = false;
    }

    final scalars = (b['scalars'] as Map?)?.cast<String, dynamic>() ?? const {};
    num? sc(String k) => scalars[k] is num ? scalars[k] as num : null;

    // Sleep window → a representative instant for the nightly scalars.
    final win = _sub(b, 'sleep.window.value');
    final mid = healthNightlyScalarTime(
      onsetMs: win?['onset_ms'] as num?,
      offsetMs: win?['offset_ms'] as num?,
      dayStart: dayStart,
      dayEnd: dayEnd,
    );

    Future<void> writeAt(
      HealthDataType type,
      num? v,
      HealthDataUnit unit,
      DateTime t,
    ) async {
      if (v == null || v <= 0) return; // absent input, not a failure
      if (uncleared.contains(type)) return; // day already failed above
      try {
        final wrote = await _health.writeHealthData(
          value: v.toDouble(),
          type: type,
          startTime: t,
          endTime: t,
          unit: unit,
        );
        if (!wrote) {
          debugPrint('[health] write ${type.name} returned false');
          success = false;
        }
      } catch (e) {
        debugPrint('[health] write ${type.name}: $e');
        success = false;
      }
    }

    // Nightly cardiac/respiratory scalars (single sample at the sleep midpoint).
    await writeAt(
      HealthDataType.RESTING_HEART_RATE,
      sc('rhr'),
      HealthDataUnit.BEATS_PER_MINUTE,
      mid,
    );
    await writeAt(
      _hrvType,
      healthHrvExportValue(b, apple: _apple),
      HealthDataUnit.MILLISECOND,
      mid,
    );
    // iOS 27+: the same nightly RMSSD Health Connect gets, next to the SDNN.
    // Replaces our sample for the day, so an absent value clears it.
    if (_apple) {
      final reply = await _appleRmssd.replaceReply(
        start: dayStart,
        end: dayEnd,
        at: mid,
        valueMs: healthHrvExportValue(b, apple: false),
      );
      if (reply == 'failed') {
        debugPrint('[health] write RMSSD did not land');
        success = false;
      } else if (reply == 'notAuthorized') {
        // Access went away after this pass read the grant: the day moves on
        // without RMSSD, so the next grant must replay it.
        await LocalDb.setCursor(kHealthRmssdBackfillCursor, '');
      }
    }
    await writeAt(
      HealthDataType.RESPIRATORY_RATE,
      sc('resp_rate'),
      HealthDataUnit.RESPIRATIONS_PER_MINUTE,
      mid,
    );

    final bucketBounds = healthEnergyBucketBounds(
      dayStart,
      dayEnd,
      DateTime.now(),
    );
    final bucketCount = bucketBounds.length - 1;

    // Active energy: chunked into hourly buckets over the day, workouts
    // included. The WORKOUT sample's totalEnergyBurned is not counted by
    // HealthKit's Active Energy total or the Move ring (those sum
    // activeEnergyBurned samples only, and the plugin saves a bare HKWorkout
    // with none attached), so taking workout kcal out of these buckets made
    // them vanish from the day instead of preventing a double count.
    final cal = sc('calories')?.toDouble() ?? 0.0;

    if (cal > 0 &&
        bucketCount > 0 &&
        !uncleared.contains(HealthDataType.ACTIVE_ENERGY_BURNED)) {
      final calPerHour = cal / bucketCount;
      for (int i = 0; i < bucketCount; i++) {
        try {
          final wrote = await _health.writeHealthData(
            value: calPerHour,
            type: HealthDataType.ACTIVE_ENERGY_BURNED,
            startTime: bucketBounds[i],
            endTime: bucketBounds[i + 1],
            unit: HealthDataUnit.KILOCALORIE,
          );
          if (!wrote) {
            debugPrint('[health] write active energy bucket $i returned false');
            success = false;
          }
        } catch (e) {
          debugPrint('[health] write energy bucket $i: $e');
          success = false;
        }
      }
    }

    // Basal energy = total daily energy (TDEE) − active.
    final calTotal = sc('calories_total');
    final rawCal = sc('calories');
    if (calTotal != null &&
        rawCal != null &&
        calTotal > rawCal &&
        !uncleared.contains(HealthDataType.BASAL_ENERGY_BURNED)) {
      final basal = (calTotal - rawCal).toDouble();
      for (final s in healthBasalEnergySamples(
        bucketBounds,
        basal,
        isApplePlatform: _apple,
        bmrKcalDay:
            _apple ? null : healthBmrKcalDay(await loadHeadlessProfile()),
      )) {
        try {
          final wrote = await _health.writeHealthData(
            value: s.value,
            type: HealthDataType.BASAL_ENERGY_BURNED,
            startTime: s.start,
            endTime: s.end,
            unit: HealthDataUnit.KILOCALORIE,
          );
          if (!wrote) {
            debugPrint('[health] write basal energy ${s.start} returned false');
            success = false;
          }
        } catch (e) {
          debugPrint('[health] write basal energy ${s.start}: $e');
          success = false;
        }
      }
    }

    if (hrRows != null) {
      final wroteHeartRate = await exportContinuousHeartRateDay(
        rows: hrRows,
        start: dayStart,
        end: dayEnd,
        useAndroidBatch: Platform.isAndroid,
        androidWriter: _androidHeartRate,
        writeApple: saveHealthKitHeartRate,
        clearGeneric: (from, to) =>
            _deleteOwnSamples(HealthDataType.HEART_RATE, from, to),
      );
      if (!wroteHeartRate) {
        debugPrint('[health] write continuous heart rate returned false');
        success = false;
      }
    }

    // Steps: only the strap's on-chip counter spans (see [healthStepSpans]).
    // Delete-then-write over our own samples, and only on days we write, so a
    // phone-counted day never runs a delete for a type nothing writes.
    final stepSpans = healthStepSpans(_stepsDenied ? const {} : b);
    final stepsMap = b['steps'];
    if (!_stepsDenied &&
        stepSpans.isEmpty &&
        stepsMap is Map &&
        stepsMap['band_measured'] != null) {
      // A counter day the counter lost (a not-yet-final day it won on an
      // earlier pass) must not keep the samples written then. A failed clear
      // fails the day, so the next pass tries again.
      if (!await _deleteOwnSamples(HealthDataType.STEPS, dayStart, dayEnd)) {
        success = false;
      }
    }
    if (stepSpans.isNotEmpty) {
      if (_stepWritesHeld) {
        success = false;
        _dayHeldForPurge = true;
      } else if (!await _deleteOwnSamples(
          HealthDataType.STEPS, dayStart, dayEnd)) {
        success = false;
      } else {
        for (final s in stepSpans) {
          try {
            final wrote = await _health.writeHealthData(
              value: s.steps.toDouble(),
              type: HealthDataType.STEPS,
              startTime: s.start,
              endTime: s.end,
              unit: HealthDataUnit.COUNT,
            );
            if (!wrote) success = false;
          } catch (e) {
            debugPrint('[health] write steps: $e');
            success = false;
          }
        }
      }
    }

    // NO OTHER STEPS ARE EXPORTED.
    //
    // We used to write `scalars.steps` here as a plain HealthDataType.STEPS
    // sample. Two reasons that had to stop:
    //
    //   1. The value was a 1 Hz fabrication (active minutes x an assumed
    //      cadence) — measured at 2,645 against a true count under 400.
    //   2. Even now that `steps` is real-pedometer-only, exporting it is
    //      wrong: on iOS the phone ALREADY writes its own pedometer steps to
    //      HealthKit, and we now READ those (see PhonePedometer). Writing our
    //      derived copy back would double-count into the system store and
    //      then feed our own number back to us on the next read.
    //
    // The "estimate" qualifier every in-app surface carries is also lost the
    // moment a sample lands in Apple Health as a bare STEPS count, so a wrong
    // number here contaminates every other app on the device.
    //
    // Sleep is written natively at the top of this method (Health Connect
    // SleepSessionRecord on Android; HealthKit inBed + asleepCore/Deep/REM
    // on Apple). The plugin per-stage writer is not used: on HealthKit it
    // dropped Core, skipped in-bed, and left 11pm fragments outside the
    // detected window (#225/#239/#249).

    // Workouts (manual/live/detected) finalized in this calendar day. Upper
    // bound is exclusive (dayEnd - 1s) for the same midnight-boundary reason
    // as the active-energy query above — otherwise a workout starting exactly
    // at midnight gets written into both this day and the next.
    {
      List<Map<String, Object?>>? rows;
      try {
        rows = await LocalDb.sessionsInRange(
          dayStart.millisecondsSinceEpoch ~/ 1000,
          (dayEnd.millisecondsSinceEpoch ~/ 1000) - 1,
        );
      } catch (e) {
        debugPrint('[health] query workouts: $e');
        success = false;
      }
      // `workoutCleared` is false only when the day's WORKOUT delete genuinely
      // failed (see the rewrite loop above), in which case every row here would
      // land beside a survivor. `success` is already false, so the day retries
      // and re-attempts the delete first; skipping only this block keeps that
      // failure from touching the day's unrelated exports.
      if (rows != null && workoutCleared) {
        for (final r in rows) {
          if (await _writeOneWorkout(r) == false) {
            debugPrint('[health] write workout returned false');
            success = false;
          }
        }
      }
    }
    return success;
  }

  /// The actual `writeWorkoutData` call, shared by [_exportDay]'s per-day loop
  /// and [exportWorkout] below — one source of truth for "what counts as a
  /// writable session row". Returns null (no-op, NOT a failure — a still-live
  /// or malformed row) / true (wrote) / false (a genuine write error). CodeRabbit
  /// caught this as a real bug: this used to collapse "skip" and "failed" onto
  /// the same `false`, so an in-progress workout could repeatedly trip
  /// `_exportDay`'s attempts/backoff/give-up machinery (reserved for genuine
  /// thrown errors per the `_kRetryCursor` doc) on every drain/derive pass,
  /// eventually "giving up" on — and silently pausing — that WHOLE day's real
  /// health export (RHR/HRV/steps/sleep), not just the still-live workout.
  Future<bool?> _writeOneWorkout(Map<String, Object?> r) async {
    if ((r['status']?.toString() ?? '') == 'live') {
      return null; // skip, not a failure
    }
    // Set by `_reconcileOrphanedLiveWorkout` on a crash-orphaned session it
    // finalized without ever seeing the real finish — `end_ts` there is
    // reconcile-time, not a measurement, so this must never reach Health.
    if ((r['end_ts_fabricated'] as num?)?.toInt() == 1) {
      return null; // skip, not a failure
    }
    // "Private session" is hidden from exports, and Health is one.
    if ((r['private'] as num?)?.toInt() == 1) {
      return null; // skip, not a failure
    }
    if (r['source'] == kScoredImportSessionSource) {
      return null; // skip, not a failure
    }
    final st = (r['start_ts'] as num?)?.toInt();
    final en = (r['end_ts'] as num?)?.toInt();
    if (st == null || en == null || en <= st) {
      return null; // skip, not a failure
    }
    try {
      return await _health.writeWorkoutData(
        activityType: _activity(r['type']?.toString()),
        start: DateTime.fromMillisecondsSinceEpoch(st * 1000),
        end: DateTime.fromMillisecondsSinceEpoch(en * 1000),
        totalEnergyBurned: healthWorkoutEnergyKcal(r, isApplePlatform: _apple),
        title: healthWorkoutTitleForType(r['type']?.toString()),
      );
    } catch (e) {
      debugPrint('[health] write workout @$st: $e');
      return false;
    }
  }

  /// Write ONE just-finished workout to the platform health store immediately,
  /// independent of day_result/derive timing (issue #130: previously a
  /// workout only reached Apple Health/Health Connect as a side effect of
  /// [_exportDay] running for that calendar day via [exportAll], which
  /// requires a `day_result` row to already exist for today AND a BLE-derive
  /// pass to have run afterward — a manual/live workout finished with the
  /// band disconnected, or between derive passes, could sit unexported in
  /// `sessions` for hours, or indefinitely if no further sync happened that
  /// day). Call this directly from wherever a session's final row lands
  /// (stopWorkout, an auto-detected-workout confirm, …) instead of waiting on
  /// the next full-day export.
  ///
  /// Idempotent, but SCOPED: only deletes-then-rewrites WORKOUT-type samples
  /// inside this workout's own [start,end] window, so it can't clobber a
  /// same-day sibling workout or the rest of that day's health data (unlike
  /// [_exportDay], which owns the whole-day delete). Best-effort — never
  /// throws; no-op if the health store isn't configured/available/permitted
  /// (mirrors [_exportDay]'s silent-no-op-on-missing-permission contract).
  ///
  /// The idempotency is only as good as the delete, so the write is GATED on
  /// it: a delete that did not clear the window returns false without writing,
  /// because writing beside a survivor is what turns a retry into a duplicate.
  /// See [healthDeleteClearedRange] for what "did not clear" means per store.
  Future<bool> exportWorkout(Map<String, Object?> session) =>
      _workoutLock.run(() => _exportWorkoutLocked(session));

  /// [exportWorkout]'s body; the caller holds [_workoutLock].
  Future<bool> _exportWorkoutLocked(Map<String, Object?> session) async {
    if ((session['status']?.toString() ?? '') == 'live') return false;
    // Same fabricated-end_ts skip as _writeOneWorkout, but checked BEFORE any
    // delete: this session's window may still hold a real, previously
    // exported workout, and deleting it here — only to have _writeOneWorkout
    // refuse to write the replacement — would erase it for nothing.
    if ((session['end_ts_fabricated'] as num?)?.toInt() == 1) return false;
    if (session['source'] == kScoredImportSessionSource) return false;
    final st = (session['start_ts'] as num?)?.toInt();
    final en = (session['end_ts'] as num?)?.toInt();
    if (st == null || en == null || en <= st) return false;
    _storeHung = false;
    try {
      await _ensureConfigured();
      if (await _androidUnavailable() != null) return false;
      final start = DateTime.fromMillisecondsSinceEpoch(st * 1000);
      final end = DateTime.fromMillisecondsSinceEpoch(en * 1000);
      if (!await _deleteOwnSamples(HealthDataType.WORKOUT, start, end)) {
        // The window still holds a copy we could not remove, so writing now
        // would leave TWO of this workout in the store — and returning false
        // hands the caller a retry, which would write a third. Bail instead:
        // the same false still asks for a retry, but the retry re-attempts the
        // delete FIRST and only writes once it actually clears.
        debugPrint('[health] delete workout @$st did not clear the window');
        return false;
      }
      return (await _writeOneWorkout(session)) ?? false;
    } catch (e) {
      debugPrint('[health] exportWorkout: $e');
      return false;
    }
  }

  // `isApple`, not `Platform.isIOS`: every other platform decision in this file
  // (the HRV type, the delete list, the store name) keys off the same getter,
  // and a divergence here would hand macOS the Health Connect spellings.
  HealthWorkoutActivityType _activity(String? type) =>
      healthActivityForType(type, ios: _apple);

  /// Decode a stored day bundle WITHOUT expanding its compact curves. The
  /// export reads only scalars, sleep.window, series.hypnogram (never
  /// encoded), steps and clinical, and expanding every curve into ~10k {t,v}
  /// maps per day stalled the UI isolate across a 400-day replay. A future
  /// reader of a curve must run it through SeriesCodec.decodeCurve.
  static Map<String, dynamic>? _decode(Object? json) {
    if (json is! String || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      return decoded is Map ? decoded.cast<String, dynamic>() : null;
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic>? _sub(Map<String, dynamic>? b, String path) {
    var cur = b;
    for (final p in path.split('.')) {
      final n = cur?[p];
      cur = n is Map ? n.cast<String, dynamic>() : null;
      if (cur == null) return null;
    }
    return cur;
  }

  static DateTime? _localMidnight(String ymd) {
    final p = ymd.split('-');
    if (p.length != 3) return null;
    final y = int.tryParse(p[0]),
        m = int.tryParse(p[1]),
        d = int.tryParse(p[2]);
    if (y == null || m == null || d == null) return null;
    return DateTime(y, m, d);
  }
}

/// The Health Connect record title for a stored `sessions.type`.
///
/// Health Connect titles the record with the ACTIVITY TYPE NAME when the write
/// carries no title of its own — `HealthPlugin.kt` does
/// `call.argument("title") ?: type` — so every session landing on `OTHER`
/// appeared in the user's health app named "OTHER". That is most of the
/// catalogue, and NOT because the store lacks the types: Health Connect
/// accepts `TABLE_TENNIS`, `CRICKET`, `VOLLEYBALL` and more that
/// [healthActivityForType] below simply does not map yet. `OTHER` is this
/// app's fallback, not a platform limit, and widening the map is its own
/// audit — the title is what stops the gap from being user-visible meanwhile.
///
/// iOS ignores the field: `HKWorkout` has no title, and the activity type IS
/// the label there. One unconditional argument rather than a platform branch,
/// because a value the other store discards is not a platform difference.
///
/// FUTURE WRITES ONLY. `exportAll` skips dates at or before
/// `health_export_through`, so sessions already finalized on Android keep the
/// label they were written with. Relabelling them would need a bounded replay
/// of the finalized prefix; a wrong name on old rows is not worth that.
///
/// ponytail: this de-slugs the type key instead of reading the catalogue's
/// display name, so the three acronym-cased entries come back title-cased —
/// "Crossfit", "Hiit", "Diy". The upgrade is one import, and it is not worth
/// taking: `lib/health` reaching into `lib/ui2` to spell three words is the
/// wrong dependency, and every one of them already beats "OTHER".
@visibleForTesting
String? healthWorkoutTitleForType(String? type) {
  // Underscores BEFORE the trim, or a type of `_` survives as a one-space
  // title — non-null, so it suppresses the platform default and writes a
  // blank name where "OTHER" at least said something.
  final t = (type ?? '')
      .replaceAll('_', ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (t.isEmpty) return null;
  return t
      .split(' ')
      .map((w) => w[0].toUpperCase() + w.substring(1))
      .join(' ');
}

/// `sessions.source` of a session scored from an imported workout's window.
/// The import came from the health store and the original is still there, so
/// writing this one as well would list the same workout twice.
const String kScoredImportSessionSource = 'scored_import';

/// Parameterised by [ios] rather than reading `Platform` directly so a unit
/// test can exercise BOTH platform branches on a host VM (where `Platform.isIOS`
/// and `Platform.isAndroid` are both false) — see
/// `test/workout_health_mapping_test.dart`.
///
/// Why the platform branches exist at all: `health`'s `writeWorkoutData` rejects
/// (throws `HealthException`, before the platform channel) any activity type
/// absent from that platform's own supported set, and the two platforms spell
/// the strength and swim families differently:
///
/// | app key    | iOS                            | Android          |
/// |------------|--------------------------------|------------------|
/// | `strength` | TRADITIONAL_STRENGTH_TRAINING  | STRENGTH_TRAINING|
/// | `swim`     | SWIMMING                       | SWIMMING_POOL    |
///
/// iOS has no bare `STRENGTH_TRAINING`; Android has neither `TRADITIONAL_`/
/// `FUNCTIONAL_STRENGTH_TRAINING` nor bare `SWIMMING`. Using one spelling for
/// both platforms silently drops every workout of that type on the other one —
/// that is issue #184 (no strength workout ever reached Apple Health) and the
/// same latent bug existed for swims on Android.
///
/// Anything unmapped falls back to `OTHER`, which both platforms accept, so an
/// unrecognised or autodetected type still lands in the health store.
@visibleForTesting
HealthWorkoutActivityType healthActivityForType(
  String? type, {
  required bool ios,
}) {
  // Spaces as underscores: rows imported from a WHOOP export before the
  // importer normalised its activity names are stored as 'mountain biking',
  // and the importer never rewrites a row it already holds.
  switch ((type ?? '').trim().toLowerCase().replaceAll(RegExp(r'\s+'), '_')) {
    case 'run':
    case 'running':
    case 'treadmill':
    case 'sprinting':
      return HealthWorkoutActivityType.RUNNING;
    case 'cycle':
    case 'cycling':
    case 'bike':
    case 'biking':
    case 'indoor_bike':
    case 'mountain_biking':
    case 'spin': // WHOOP's name, on rows imported before the alias existed
      return HealthWorkoutActivityType.BIKING;
    case 'walk':
    case 'walking':
    case 'dog_walking':
    case 'nordic_walking':
    // Not a hike: there is no trail. A loaded walk on a belt.
    case 'treadmill_ruck':
      return HealthWorkoutActivityType.WALKING;
    case 'swim':
    case 'swimming':
      return ios
          ? HealthWorkoutActivityType.SWIMMING
          : HealthWorkoutActivityType.SWIMMING_POOL;
    case 'strength':
    case 'weights':
    case 'lifting':
    // The catalogue's stored keys (`Activity.typeKey`). Without them a
    // 'Weight training' session landed in Apple Health as Other, #184 again.
    case 'weight_training':
    case 'powerlifting':
    case 'kettlebell':
    // WHOOP's names, on rows imported before the importer mapped them.
    case 'weightlifting':
    case 'strength_trainer':
      return ios
          ? HealthWorkoutActivityType.TRADITIONAL_STRENGTH_TRAINING
          : HealthWorkoutActivityType.STRENGTH_TRAINING;
    case 'yoga':
      return HealthWorkoutActivityType.YOGA;
    case 'hiit':
      return HealthWorkoutActivityType.HIGH_INTENSITY_INTERVAL_TRAINING;
    case 'boxing':
      return HealthWorkoutActivityType.BOXING;
    case 'rowing':
    case 'row':
      return HealthWorkoutActivityType.ROWING;
    case 'hike':
    case 'hiking':
    case 'hiking/rucking':
    // Neither store has a rucking type; a ruck is a hike with a load.
    case 'rucking':
      return HealthWorkoutActivityType.HIKING;
    case 'climb':
    case 'climbing':
    case 'rock_climbing':
      // Bare `CLIMBING` is iOS-only; `ROCK_CLIMBING` is the one spelling both
      // stores accept, which is the #184 lesson applied ahead of the bug.
      return HealthWorkoutActivityType.ROCK_CLIMBING;
    case 'ski':
    case 'skiing':
      // `SKIING` is Android-only; `DOWNHILL_SKIING` exists on both.
      return HealthWorkoutActivityType.DOWNHILL_SKIING;
    case 'snowboard':
    case 'snowboarding':
      return HealthWorkoutActivityType.SNOWBOARDING;
    case 'skating':
    case 'skateboarding':
      // `SKATING` is on both stores (iOS `.skatingSports`).
      return HealthWorkoutActivityType.SKATING;
    case 'stairs':
    case 'stair':
      // `STAIRS` is iOS-only; `STAIR_CLIMBING` exists on both.
      return HealthWorkoutActivityType.STAIR_CLIMBING;
    case 'pilates':
      return HealthWorkoutActivityType.PILATES;
    case 'tennis':
    case 'racquet':
    case 'squash':
    case 'padel':
    case 'badminton':
      return HealthWorkoutActivityType.TENNIS;
    case 'pickleball':
      // iOS has its own type; Health Connect has none, so it files with the
      // other racquet sports.
      return ios
          ? HealthWorkoutActivityType.PICKLEBALL
          : HealthWorkoutActivityType.TENNIS;
    case 'basketball':
      return HealthWorkoutActivityType.BASKETBALL;
    case 'soccer':
    case 'football':
      // `SOCCER` passes the plugin's Dart-side guard but is COMMENTED OUT of
      // Health Connect's Kotlin write map (HealthPlugin.kt, "TODO: add
      // soccer"), so the call reaches the channel and comes back
      // `success(false)` rather than throwing. This file treats a false as a
      // genuine write failure and counts it toward the day's give-up budget —
      // so one soccer workout would silently pause that day's ENTIRE export,
      // resting HR and sleep included. Worse than #184, which at least failed
      // only itself. OTHER is accepted on Android, so the workout lands
      // unlabelled instead of taking the day down with it.
      return ios
          ? HealthWorkoutActivityType.SOCCER
          : HealthWorkoutActivityType.OTHER;
    case 'golf':
      return HealthWorkoutActivityType.GOLF;
    case 'bowling':
      // Android has no bowling: Health Connect's exercise types stop at the
      // sports it knows, and `BOWLING` is absent from the plugin's Android
      // set, so the call throws `HealthException` before the channel and the
      // session never lands. iOS maps it to a real `HKWorkoutActivityType
      // .bowling`. Same #184 shape as strength and swim, caught before the
      // bug rather than after it.
      return ios
          ? HealthWorkoutActivityType.BOWLING
          : HealthWorkoutActivityType.OTHER;
    default:
      return HealthWorkoutActivityType.OTHER;
  }
}

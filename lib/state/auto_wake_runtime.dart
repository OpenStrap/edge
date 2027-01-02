// Runtime glue for Auto Wake: SharedPreferences persistence, reading the
// 1-minute `decoded_onehz` aggregates, and reconciling tonight's plan.
//
// Shared by AppState (foreground) and background_sync.dart (headless isolate)
// so both sides compute and clear the same plan from the same inputs. The pure
// math lives in auto_wake.dart; the wake-target resolver lives in
// wake_context.dart.

import 'package:shared_preferences/shared_preferences.dart';

import '../data/db.dart';
import 'auto_wake.dart';

/// Load the backed-up Auto Wake rule (malformed/absent → strict defaults off).
AutoWakeConfig readAutoWakeConfig(SharedPreferences prefs) =>
    AutoWakeConfig.tryParse(prefs.getString(kAutoWakeConfigKey)) ??
    AutoWakeConfig.defaults;

Future<void> writeAutoWakeConfig(
  SharedPreferences prefs,
  AutoWakeConfig config,
) async {
  if (!await prefs.setString(kAutoWakeConfigKey, config.encode())) {
    throw StateError('Could not save Auto Wake settings.');
  }
}

AutoWakeActivePlan? readAutoWakeActivePlan(SharedPreferences prefs) =>
    AutoWakeActivePlan.tryParse(prefs.getString(kAutoWakeActivePlanKey));

Future<void> writeAutoWakeActivePlan(
  SharedPreferences prefs,
  AutoWakeActivePlan plan,
) async {
  if (!await prefs.setString(kAutoWakeActivePlanKey, plan.encode())) {
    throw StateError('Could not save the Auto Wake plan.');
  }
}

Future<void> clearAutoWakeActivePlan(SharedPreferences prefs) async {
  if (prefs.containsKey(kAutoWakeActivePlanKey)) {
    await prefs.remove(kAutoWakeActivePlanKey);
  }
}

String? readAutoWakeSpentNight(SharedPreferences prefs) {
  final raw = prefs.getString(kAutoWakeSpentNightKey);
  return autoWakeParseDayLabel(raw) != null ? raw : null;
}

/// Mark the noon-to-noon night of a fired alarm as spent so Auto Wake never
/// arms a second alarm for the same morning (e.g. fallback after the planned
/// deadline or an earlier fixed alarm already woke the user).
Future<void> markAutoWakeNightSpent(
  SharedPreferences prefs,
  DateTime firedAt,
) async {
  await prefs.setString(
    kAutoWakeSpentNightKey,
    autoWakeAlarmNightLabel(firedAt),
  );
}

/// Keep only a plan that still belongs to the current night's rule and band.
/// Any other stored plan is stale and must be cleared/recomputed.
AutoWakeActivePlan? sanitizeAutoWakeActivePlan({
  required AutoWakeActivePlan? plan,
  required AutoWakeConfig config,
  required String? pairedRemoteId,
  required DateTime now,
}) {
  if (plan == null) return null;
  if (!config.isEffective) return null;
  if (plan.armedRemoteId != null && plan.armedRemoteId != pairedRemoteId) {
    return null;
  }
  if (!plan.trusted) return null;
  final wakeDate = autoWakeMorningOf(now);
  if (plan.nightDayLabel != autoWakeNightLabel(wakeDate)) return null;
  if (!config.isActiveOnWeekday(wakeDate.weekday)) return null;
  final expectedEmergency = autoWakeEmergencyInstant(config, wakeDate);
  if (expectedEmergency.millisecondsSinceEpoch ~/ 1000 != plan.emergencyEpoch) {
    return null;
  }
  return plan;
}

/// One night's observed detector input and computed plan inputs.
class AutoWakeNightObservation {
  final String nightDayLabel;
  final DateTime eveningStart;
  final DateTime emergencyAt;
  final AutoWakeOnset? onset;
  final AutoWakeSleepNeed sleepNeed;
  final double? personalRhr;
  final int bucketCount;

  const AutoWakeNightObservation({
    required this.nightDayLabel,
    required this.eveningStart,
    required this.emergencyAt,
    required this.onset,
    required this.sleepNeed,
    required this.personalRhr,
    required this.bucketCount,
  });
}

/// Read the 1-minute buckets, trailing RHR and learned sleep need, then run
/// the pure onset detector for the night that ends on the current wake morning.
Future<AutoWakeNightObservation> observeAutoWakeNight({
  required AutoWakeConfig config,
  required DateTime now,
}) async {
  final wakeDate = autoWakeMorningOf(now);
  final eveningStart = autoWakeEveningStartFor(wakeDate);
  final emergencyAt = autoWakeEmergencyInstant(config, wakeDate);
  final nowSec = now.millisecondsSinceEpoch ~/ 1000;
  final eveningSec = eveningStart.millisecondsSinceEpoch ~/ 1000;

  final rawBuckets = await LocalDb.onehzMinuteBucketsBetween(
    eveningSec,
    nowSec,
  );
  final buckets = <AutoWakeMinuteBucket>[
    for (final row in rawBuckets) ?AutoWakeMinuteBucket.tryFromRow(row),
  ];

  final rhrValues = await LocalDb.trailingSeriesValues('rhr', 14);
  final personalRhr = autoWakePersonalRhr(rhrValues);

  final needValues = await LocalDb.trailingSeriesValues('sleep_need_min', 1);
  final sleepNeed = resolveAutoWakeSleepNeed(
    needValues.isEmpty ? null : needValues.last,
  );

  final onset = detectSleepOnset(
    buckets,
    personalRhr: personalRhr,
    eveningStart: eveningStart,
    now: now,
  );

  return AutoWakeNightObservation(
    nightDayLabel: autoWakeNightLabel(wakeDate),
    eveningStart: eveningStart,
    emergencyAt: emergencyAt,
    onset: onset,
    sleepNeed: sleepNeed,
    personalRhr: personalRhr,
    bucketCount: buckets.length,
  );
}

/// The pure plan math for a trusted observation (null when no onset).
AutoWakeComputedPlan? autoWakeComputedPlanFromObservation({
  required AutoWakeConfig config,
  required AutoWakeNightObservation observation,
}) {
  final onset = observation.onset;
  if (onset == null || !config.isEffective) return null;
  return computeAutoWakePlan(
    onset: onset.onset,
    trusted: onset.trusted,
    sleepNeedMin: observation.sleepNeed.minutes,
    sleepNeedIsEstimate: observation.sleepNeed.isEstimate,
    emergencyAt: observation.emergencyAt,
    maxSleepMinutes: config.maxSleepMinutes!,
    smartWindowMinutes: config.smartWindowMinutes!,
  );
}

class AutoWakeReconcileResult {
  final AutoWakeConfig config;
  final AutoWakeActivePlan? plan;
  final String? spentNight;
  final bool planChanged;

  const AutoWakeReconcileResult({
    required this.config,
    required this.plan,
    required this.spentNight,
    required this.planChanged,
  });
}

/// Reconcile tonight's Auto Wake plan from Preferences + stored data.
///
/// - Disabled/incomplete config, an inactive weekday, a spent morning, a stale
///   or wrong-band plan → plan cleared.
/// - Within the evening window [20:00, emergencyAt), and not already past the
///   90-minute false-onset guard, run the detector.
/// - Trusted onset → compute and persist the plan (`rearmedToDeadline: false`),
///   preserving an identical plan's bookkeeping; the caller re-arms the band.
/// - Lost/false onset before the 90-minute guard → clear the plan so the
///   caller restores the emergency fallback.
/// - Untrusted onset/thin data → abstain, leave the current plan/fallback.
///
/// [pairedRemoteId] is the band THIS caller is paired to (or the headless
/// session's band). Never throws on bad plan JSON; DB errors propagate so the
/// caller keeps the existing plan untouched.
Future<AutoWakeReconcileResult> reconcileAutoWakeNight({
  required SharedPreferences prefs,
  required String? pairedRemoteId,
  required DateTime now,
}) async {
  final config = readAutoWakeConfig(prefs);
  final storedPlan = readAutoWakeActivePlan(prefs);
  final spentNight = readAutoWakeSpentNight(prefs);
  var plan = sanitizeAutoWakeActivePlan(
    plan: storedPlan,
    config: config,
    pairedRemoteId: pairedRemoteId,
    now: now,
  );
  var planChanged = false;
  if (storedPlan != null && plan == null) {
    await clearAutoWakeActivePlan(prefs);
    planChanged = true;
  }

  if (!config.isEffective) {
    return AutoWakeReconcileResult(
      config: config,
      plan: null,
      spentNight: spentNight,
      planChanged: planChanged,
    );
  }

  final wakeDate = autoWakeMorningOf(now);
  final nightLabel = autoWakeNightLabel(wakeDate);
  final activeDay = config.isActiveOnWeekday(wakeDate.weekday);
  final eveningStart = autoWakeEveningStartFor(wakeDate);
  final emergencyAt = autoWakeEmergencyInstant(config, wakeDate);
  final spentTonight = spentNight == nightLabel;

  if (!activeDay || spentTonight) {
    if (plan != null) {
      await clearAutoWakeActivePlan(prefs);
      plan = null;
      planChanged = true;
    }
    return AutoWakeReconcileResult(
      config: config,
      plan: plan,
      spentNight: spentNight,
      planChanged: planChanged,
    );
  }

  final withinWatch = !now.isBefore(eveningStart) && now.isBefore(emergencyAt);
  final withinFalseOnsetGuard =
      plan != null &&
      plan.trusted &&
      now.isBefore(plan.onset.add(kAutoWakeKeepPlanAfter));
  final shouldDetect = withinWatch && (plan == null || withinFalseOnsetGuard);

  if (shouldDetect) {
    // A DB/observation error propagates before touching the stored plan.
    final observation = await observeAutoWakeNight(config: config, now: now);
    final onset = observation.onset;
    if (onset != null && onset.trusted) {
      final computed = autoWakeComputedPlanFromObservation(
        config: config,
        observation: observation,
      )!;
      if (autoWakeDeadlineIsArmable(computed.deadline, now)) {
        final candidate = AutoWakeActivePlan(
          nightDayLabel: nightLabel,
          onsetTsSec: onset.onset.millisecondsSinceEpoch ~/ 1000,
          trusted: true,
          windowStartEpoch: computed.windowStart.millisecondsSinceEpoch ~/ 1000,
          deadlineEpoch: computed.deadline.millisecondsSinceEpoch ~/ 1000,
          emergencyEpoch: emergencyAt.millisecondsSinceEpoch ~/ 1000,
          sleepNeedMin: computed.sleepNeedMin,
          sleepNeedIsEstimate: computed.sleepNeedIsEstimate,
          armedRemoteId: pairedRemoteId,
          rearmedToDeadline: false,
        );
        if (plan == null || !plan.sameWindowAs(candidate)) {
          plan = candidate;
          await writeAutoWakeActivePlan(prefs, plan);
          planChanged = true;
        }
      }
      // Deadline at/imminent (<= now + 5 min): never send a past SET_ALARM.
      // Keep an existing plan (it may already be armed and about to fire),
      // otherwise leave the emergency fallback in place.
    } else if (plan != null) {
      // False onset (got back up before 90 min) or the qualifying window is
      // gone: discard the plan so the caller puts the fallback back on the band.
      await clearAutoWakeActivePlan(prefs);
      plan = null;
      planChanged = true;
    }
  }

  return AutoWakeReconcileResult(
    config: config,
    plan: plan,
    spentNight: spentNight,
    planChanged: planChanged,
  );
}

/// Update the plan's `rearmedToDeadline` flag from the epoch the strap
/// actually holds. Returns the updated stored plan (or null when none).
Future<AutoWakeActivePlan?> updateAutoWakePlanRearmed(
  SharedPreferences prefs,
  int? armedEpoch,
) async {
  final plan = readAutoWakeActivePlan(prefs);
  if (plan == null) return null;
  final rearmed = armedEpoch != null && plan.deadlineEpoch == armedEpoch;
  if (plan.rearmedToDeadline == rearmed) return plan;
  final updated = plan.copyWith(rearmedToDeadline: rearmed);
  await writeAutoWakeActivePlan(prefs, updated);
  return updated;
}

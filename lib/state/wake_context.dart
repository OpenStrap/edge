// One source of truth for "what is the next wake alarm?" across fixed alarms
// and the opt-in Auto Wake rule.
//
// Pure: no Flutter, BLE, SQLite or prefs. AppState, background_sync,
// HighFreqWakeWindow, _checkSmartWake and the Alarm screen all resolve through
// here so their readouts and arming decisions cannot disagree.

import 'alarm_schedule.dart';
import 'auto_wake.dart';

enum WakeSource { none, fixed, autoEmergency, autoPlanned }

/// A fixed alarm and Auto Wake falling on the same morning (same noon-to-noon
/// night). The earlier one wins; both times stay visible in the UI.
class WakeCollision {
  final DateTime fixedAt;
  final DateTime autoAt;
  final bool fixedWins;
  final String fixedLabel;
  final String fixedAlarmId;

  const WakeCollision({
    required this.fixedAt,
    required this.autoAt,
    required this.fixedWins,
    required this.fixedLabel,
    required this.fixedAlarmId,
  });

  DateTime get winnerAt => fixedWins ? fixedAt : autoAt;

  @override
  bool operator ==(Object other) =>
      other is WakeCollision &&
      other.fixedAt == fixedAt &&
      other.autoAt == autoAt &&
      other.fixedWins == fixedWins &&
      other.fixedLabel == fixedLabel &&
      other.fixedAlarmId == fixedAlarmId;

  @override
  int get hashCode =>
      Object.hash(fixedAt, autoAt, fixedWins, fixedLabel, fixedAlarmId);
}

/// Resolved next wake context. [targetArmAt] is the instant the strap should
/// hold (the arming target). Actual confirmation/armed time still comes from
/// AppState.alarmEpoch and AlarmArmState — this context never claims the band
/// latched a write.
class ActiveWakeContext {
  final WakeSource source;
  final DateTime? targetArmAt;

  /// Light-sleep window for an early buzz, only when smart wake is active on
  /// the chosen target. Null when smart wake is off or before onset.
  final DateTime? smartWindowStart;
  final DateTime? smartWindowEnd;
  final int smartWindowMinutes;

  /// Non-null when the winning source is the Auto Wake planned deadline.
  final AutoWakeActivePlan? autoPlan;

  /// Non-null when a fixed alarm and Auto Wake share the same morning.
  final WakeCollision? collision;

  /// True during the evening/overnight window while waiting for onset (from
  /// 20:00 local until onset locks or the emergency fallback time).
  final bool needsOnsetWatch;

  const ActiveWakeContext({
    required this.source,
    required this.targetArmAt,
    required this.smartWindowStart,
    required this.smartWindowEnd,
    required this.smartWindowMinutes,
    required this.autoPlan,
    required this.collision,
    required this.needsOnsetWatch,
  });

  static const none = ActiveWakeContext(
    source: WakeSource.none,
    targetArmAt: null,
    smartWindowStart: null,
    smartWindowEnd: null,
    smartWindowMinutes: 0,
    autoPlan: null,
    collision: null,
    needsOnsetWatch: false,
  );

  /// Whether the resolved early-buzz window is open at [now]. Uses the
  /// resolved [smartWindowStart]/[smartWindowEnd] span so a capped Auto Wake
  /// window (e.g. 30 min although 60 were requested) never opens early.
  bool smartWakeOpenAt(DateTime now) {
    final start = smartWindowStart;
    final end = smartWindowEnd;
    if (smartWindowMinutes <= 0 || start == null || end == null) return false;
    return !now.isBefore(start) && now.isBefore(end);
  }

  @override
  String toString() =>
      'ActiveWakeContext($source, target: $targetArmAt, '
      'smart: $smartWindowMinutes min, watch: $needsOnsetWatch, '
      'collision: ${collision?.fixedWins})';
}

/// Resolve the next wake target from fixed [alarms] and the opt-in Auto Wake
/// [config] + tonight's [plan]. [spentNightLabel] is the noon-to-noon night
/// label of a morning whose alarm already fired; Auto Wake never re-arms a
/// second alarm for that same morning. [pairedRemoteId] keeps a plan bound to
/// the band it was computed for.
ActiveWakeContext resolveActiveWakeContext({
  required List<AlarmItem> alarms,
  AutoWakeConfig? config,
  AutoWakeActivePlan? plan,
  String? spentNightLabel,
  String? pairedRemoteId,
  required DateTime now,
}) {
  final configOk = config != null && config.isEffective;
  AutoWakeActivePlan? validPlan = plan;
  if (validPlan != null &&
      validPlan.armedRemoteId != null &&
      validPlan.armedRemoteId != pairedRemoteId) {
    validPlan = null;
  }

  final fixedHit = nextAlarmHit(alarms, now);

  DateTime? autoCandidate;
  bool autoCandidatePlanned = false;
  AutoWakeActivePlan? autoPlanForCandidate;
  if (configOk) {
    final base = DateTime(now.year, now.month, now.day);
    // The next configured wake morning within the coming week. Loop offsets
    // ascending; the first future candidate is the earliest instant because
    // wake instants on an earlier calendar date always precede later dates.
    for (var offset = 0; offset <= 7; offset++) {
      final wakeDate = DateTime(base.year, base.month, base.day + offset);
      if (!config.isActiveOnWeekday(wakeDate.weekday)) continue;
      final nightLabel = autoWakeNightLabel(wakeDate);
      if (spentNightLabel != null && spentNightLabel == nightLabel) {
        continue;
      }
      final emergencyAt = autoWakeEmergencyInstant(config, wakeDate);
      final matchingPlan =
          validPlan != null && validPlan.nightDayLabel == nightLabel
          ? validPlan
          : null;

      if (matchingPlan != null && matchingPlan.trusted) {
        final deadline = matchingPlan.deadline;
        if (deadline.isAfter(now)) {
          if (matchingPlan.rearmedToDeadline ||
              autoWakeDeadlineIsArmable(deadline, now)) {
            autoCandidate = deadline;
            autoCandidatePlanned = true;
            autoPlanForCandidate = matchingPlan;
            break;
          }
          // Imminent/past deadline that was never re-armed: do not send a past
          // or last-second SET_ALARM; the emergency fallback stays the target.
          if (emergencyAt.isAfter(now)) {
            autoCandidate = emergencyAt;
            autoCandidatePlanned = false;
            break;
          }
          continue;
        }
        // The computed deadline already passed. If it was never re-armed, the
        // band still holds the emergency fallback until that passes too; a
        // successfully re-armed deadline means this morning's wake is spent.
        if (!matchingPlan.rearmedToDeadline && emergencyAt.isAfter(now)) {
          autoCandidate = emergencyAt;
          autoCandidatePlanned = false;
          break;
        }
        continue;
      }

      // No plan yet (or an untrusted one): the strap holds the emergency
      // fallback. If that fallback time already passed, this morning is done.
      if (emergencyAt.isAfter(now)) {
        autoCandidate = emergencyAt;
        autoCandidatePlanned = false;
        break;
      }
    }
  }

  WakeCollision? collision;
  var autoWins = false;
  if (fixedHit != null && autoCandidate != null) {
    final sameMorning =
        autoWakeAlarmNightLabel(fixedHit.at) ==
        autoWakeAlarmNightLabel(autoCandidate);
    if (sameMorning) {
      final fixedWins = !fixedHit.at.isAfter(autoCandidate);
      collision = WakeCollision(
        fixedAt: fixedHit.at,
        autoAt: autoCandidate,
        fixedWins: fixedWins,
        fixedLabel: fixedHit.label,
        fixedAlarmId: fixedHit.alarmId,
      );
      autoWins = !fixedWins;
    } else {
      autoWins = autoCandidate.isBefore(fixedHit.at);
    }
  } else if (autoCandidate != null) {
    autoWins = true;
  }

  WakeSource source = WakeSource.none;
  DateTime? target;
  DateTime? smartStart;
  DateTime? smartEnd;
  var smartMin = 0;
  AutoWakeActivePlan? autoPlan;

  if (autoWins && autoCandidate != null) {
    target = autoCandidate;
    if (autoCandidatePlanned && autoPlanForCandidate != null) {
      source = WakeSource.autoPlanned;
      autoPlan = autoPlanForCandidate;
      smartMin = config!.smartWindowMinutes ?? 0;
      if (smartMin > 0) {
        smartStart = autoPlanForCandidate.windowStart;
        smartEnd = autoPlanForCandidate.deadline;
      }
    } else {
      source = WakeSource.autoEmergency;
      // Pre-onset emergency fallback carries no early-buzz window: the app
      // updates the arm only after a trusted onset.
    }
  } else if (fixedHit != null) {
    source = WakeSource.fixed;
    target = fixedHit.at;
    smartMin = fixedHit.smartWindowMinutes;
    if (smartMin > 0) {
      smartEnd = fixedHit.at;
      smartStart = fixedHit.at.subtract(Duration(minutes: smartMin));
    }
  }

  var needsOnsetWatch = false;
  if (configOk) {
    final wakeDate = autoWakeMorningOf(now);
    final nightLabel = autoWakeNightLabel(wakeDate);
    final spent = spentNightLabel == nightLabel;
    if (!spent && config.isActiveOnWeekday(wakeDate.weekday)) {
      final eveningStart = autoWakeEveningStartFor(wakeDate);
      final emergencyAt = autoWakeEmergencyInstant(config, wakeDate);
      final matchingPlan =
          validPlan != null && validPlan.nightDayLabel == nightLabel
          ? validPlan
          : null;
      final locked = matchingPlan != null && matchingPlan.trusted;
      needsOnsetWatch =
          !now.isBefore(eveningStart) && now.isBefore(emergencyAt) && !locked;
    }
  }

  return ActiveWakeContext(
    source: source,
    targetArmAt: target,
    smartWindowStart: smartStart,
    smartWindowEnd: smartEnd,
    smartWindowMinutes: smartMin,
    autoPlan: autoPlan,
    collision: collision,
    needsOnsetWatch: needsOnsetWatch,
  );
}

/// Whether [armedAt] is a known valid band arm under the current Auto Wake
/// config/plan (used by the Alarm UI to avoid calling the strap's emergency
/// fallback or planned deadline "old").
bool autoWakeArmedInstantIsCurrent({
  required DateTime armedAt,
  AutoWakeConfig? config,
  AutoWakeActivePlan? plan,
  String? pairedRemoteId,
  String? spentNightLabel,
  required DateTime now,
}) {
  if (config == null || !config.isEffective) return false;
  final armedSec = armedAt.millisecondsSinceEpoch ~/ 1000;
  final nightLabel = autoWakeSpentNightLabel(armedAt);
  if (spentNightLabel == nightLabel) return false;
  final validPlan =
      plan != null &&
          (plan.armedRemoteId == null || plan.armedRemoteId == pairedRemoteId)
      ? plan
      : null;
  if (validPlan != null &&
      validPlan.nightDayLabel == nightLabel &&
      (validPlan.deadlineEpoch == armedSec ||
          validPlan.emergencyEpoch == armedSec)) {
    return true;
  }
  final wakeDate = autoWakeParseDayLabel(nightLabel);
  if (wakeDate == null) return false;
  if (!config.isActiveOnWeekday(wakeDate.weekday)) return false;
  final emergency = autoWakeEmergencyInstant(config, wakeDate);
  return emergency.millisecondsSinceEpoch ~/ 1000 == armedSec;
}

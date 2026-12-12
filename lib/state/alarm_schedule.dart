// The weekly alarm schedule — pure occurrence math plus the thin engine
// orchestration that arms it, shared between AppState (foreground connect/
// sync) and background_sync.dart's headless drain, which has no AppState.
//
// [AlarmScheduleEntry.weekday] is 0=Mon..6=Sun — the same 0-indexed convention
// `workout_screen.dart` already uses for weekday array positions. This is a
// storage/UI indexing choice, not a replacement for `DateTime.weekday`
// (1=Mon..7=Sun), which every conversion below still goes through explicitly.

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../ble/ble_engine.dart';
import '../ble/ble_state.dart' show AlarmConfirmation;

/// The physical band that received the persisted SET_ALARM.
const kAlarmRemoteId = 'alarm_remote_id';

/// CLAIM(alarm-band-ownership): a tagged arm is usable only by its band.
/// Legacy arms are bound before replacement commits [replacement alarm tests].
int? persistedAlarmEpoch(SharedPreferences prefs, String? remoteId) {
  final owner = prefs.getString(kAlarmRemoteId);
  return owner == null || owner == remoteId ? prefs.getInt('alarm_epoch') : null;
}

/// CLAIM(alarm-band-ownership): tag an untagged (legacy) or this band's own
/// armed epoch with [remoteId] before that band's identity is replaced or
/// forgotten, so a later, different band can never read it as its own arm.
/// True when there is nothing to bind or the write landed.
Future<bool> bindAlarmEpochToBand(SharedPreferences prefs, String remoteId) async {
  if (prefs.getInt('alarm_epoch') == null) return true;
  final owner = prefs.getString(kAlarmRemoteId);
  if (owner != null && owner != remoteId) return true;
  return prefs.setString(kAlarmRemoteId, remoteId);
}

/// Persist the armed [epoch] under its owner, in an order that never leaves a
/// window where the epoch reads as another band's arm: a previous owner's
/// epoch is removed first, then the owner is written, then the new epoch.
/// Every write is checked; on a failure this throws and no new epoch is saved.
/// Both the foreground and the headless writer use it.
///
/// [stillCurrent] answers "has a newer arm or a clear superseded this one?".
/// It is asked before anything is written and again, synchronously, right
/// before the epoch write: the removes/writes above await, and a clear or a
/// newer arm that ran in those gaps must not have its result overwritten by
/// this older epoch. Returns false when superseded (nothing more is written).
Future<bool> saveArmedAlarmEpoch(
    SharedPreferences prefs, int epoch, String? remoteId,
    {bool Function()? stillCurrent}) async {
  if (stillCurrent != null && !stillCurrent()) return false;
  if (remoteId != null && prefs.getString(kAlarmRemoteId) != remoteId) {
    if (prefs.getInt('alarm_epoch') != null &&
        !await prefs.remove('alarm_epoch')) {
      throw StateError('Could not clear the previous alarm.');
    }
    if (!await prefs.setString(kAlarmRemoteId, remoteId)) {
      throw StateError('Could not record which band holds the alarm.');
    }
  }
  if (stillCurrent != null && !stillCurrent()) return false;
  if (!await prefs.setInt('alarm_epoch', epoch)) {
    throw StateError('Could not save the armed alarm.');
  }
  return true;
}

/// SharedPreferences key for the one-time alarms: a JSON list of unix-second
/// epochs, each one wake time on one calendar day that fires once and is then
/// gone. They sit beside the weekly schedule rather than inside it: a weekday
/// slot is one time that repeats, so a one-off on a weekday that already has an
/// alarm would have to replace that alarm (and a fired one would have to
/// switch the weekly one off with it). The strap holds a single armed alarm
/// either way, so [nextAlarmOccurrence] simply takes the earliest of both, and
/// once a one-time alarm has fired the next re-arm picks up the weekly one.
const kOnceAlarmsKey = 'alarm_once';

/// The one-time alarms still ahead of [now], ascending, read from their stored
/// JSON. Anything malformed or already past is dropped: a stored value can
/// only ever shorten the list, never make the alarm screen or the arm throw.
List<int> parseOnceAlarms(String? raw, DateTime now) {
  if (raw == null || raw.isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    final nowSec = now.millisecondsSinceEpoch ~/ 1000;
    return [
      for (final v in decoded)
        if (v is int && v > nowSec) v,
    ]..sort();
  } catch (_) {
    return const [];
  }
}

/// [once] with [epoch] added (kept ascending, no duplicates).
List<int> withOnceAlarm(List<int> once, int epoch) =>
    {...once, epoch}.toList()..sort();

/// Persist the one-time alarms. Returns false when the write did not land, so
/// a caller never tells the user an alarm is set that nothing stored.
Future<bool> saveOnceAlarms(SharedPreferences prefs, List<int> once) =>
    prefs.setString(kOnceAlarmsKey, jsonEncode(once));

/// One weekday's slot in the schedule. Immutable — callers build a new one to
/// change a field.
class AlarmScheduleEntry {
  final int weekday; // 0=Mon..6=Sun
  final int hour;
  final int minute;
  final bool enabled;

  /// Smart Wake Window, minutes. 0 = off (the default — plain fixed-time
  /// alarm, unchanged behaviour). When > 0, `hour`:`minute` stays exactly what
  /// it always was — the band's own armed SET_ALARM, the hard fallback — and
  /// this is how much EARLIER than that the app may try an early buzz once it
  /// detects light sleep. It never moves, shortens, or cancels the fallback
  /// arm; see smart_wake.dart.
  final int smartWindowMinutes;

  const AlarmScheduleEntry({
    required this.weekday,
    required this.hour,
    required this.minute,
    this.enabled = true,
    this.smartWindowMinutes = 0,
  });

  AlarmScheduleEntry copyWith({
    int? hour,
    int? minute,
    bool? enabled,
    int? smartWindowMinutes,
  }) =>
      AlarmScheduleEntry(
        weekday: weekday,
        hour: hour ?? this.hour,
        minute: minute ?? this.minute,
        enabled: enabled ?? this.enabled,
        smartWindowMinutes: smartWindowMinutes ?? this.smartWindowMinutes,
      );

  factory AlarmScheduleEntry.fromRow(Map<String, Object?> row) =>
      AlarmScheduleEntry(
        weekday: row['weekday'] as int,
        hour: row['hour'] as int,
        minute: row['minute'] as int,
        enabled: (row['enabled'] as int) != 0,
        smartWindowMinutes: (row['smart_window_minutes'] as int?) ?? 0,
      );

  @override
  bool operator ==(Object other) =>
      other is AlarmScheduleEntry &&
      other.weekday == weekday &&
      other.hour == hour &&
      other.minute == minute &&
      other.enabled == enabled &&
      other.smartWindowMinutes == smartWindowMinutes;

  @override
  int get hashCode =>
      Object.hash(weekday, hour, minute, enabled, smartWindowMinutes);

  @override
  String toString() =>
      'AlarmScheduleEntry(weekday: $weekday, hour: $hour, minute: $minute, '
      'enabled: $enabled, smartWindowMinutes: $smartWindowMinutes)';
}

/// Whether a smart-wake early-fire attempt should happen right now.
///
/// [windowEnd] is always the strap's own already-armed fallback alarm epoch —
/// this function only ever decides whether to TRY an early buzz inside
/// `[windowEnd - minutes, windowEnd)`. The fallback arm itself is never
/// touched by this decision, in either branch: true means "try now", false
/// means "not yet / already past / smart wake is off", and in every case the
/// band fires the real SET_ALARM at [windowEnd] regardless. That is the whole
/// safety guarantee — it is a property of what this function does NOT do.
bool inSmartWakeWindow({
  required DateTime windowEnd,
  required int minutes,
  required DateTime now,
}) {
  if (minutes <= 0) return false;
  final start = windowEnd.subtract(Duration(minutes: minutes));
  return !now.isBefore(start) && now.isBefore(windowEnd);
}

/// The currently-armed alarm's smart-wake window, or null when there's no
/// armed [epoch] or that weekday's slot has smart wake off
/// (`smartWindowMinutes <= 0`) — both cases mean "no window" to every caller,
/// same as [inSmartWakeWindow] returning false for `minutes <= 0`.
///
/// Extracted so `AppState._checkSmartWake` and
/// `HighFreqWakeWindow`'s callers share one lookup instead of each doing
/// their own weekday-entry matching.
({DateTime windowEnd, int minutes})? armedSmartWakeWindow({
  required int? epoch,
  required List<AlarmScheduleEntry> schedule,
  List<int> once = const [],
}) {
  // A one-time alarm is a plain fixed-time wake: the smart window belongs to
  // a weekday's slot, and the weekday the one-time alarm happens to land on
  // must not lend it its own.
  if (epoch == null || once.contains(epoch)) return null;
  final windowEnd = DateTime.fromMillisecondsSinceEpoch(epoch * 1000);
  final entry = schedule.firstWhere(
    (e) => e.weekday == windowEnd.weekday - 1,
    orElse: () =>
        AlarmScheduleEntry(weekday: 0, hour: 0, minute: 0, enabled: false),
  );
  if (entry.smartWindowMinutes <= 0) return null;
  return (windowEnd: windowEnd, minutes: entry.smartWindowMinutes);
}

/// The default slot for a weekday nobody has configured yet: 07:00, off. A
/// made-up ON default would arm a wake alarm nobody asked for; the honest
/// default is silence with a sensible time already dialled in.
const int defaultAlarmHour = 7;
const int defaultAlarmMinute = 0;

/// Exactly 7 entries, one per weekday, in weekday order (index == weekday). A
/// weekday absent from [stored] gets [defaultAlarmHour]:[defaultAlarmMinute],
/// disabled. This is the ONE place "unconfigured" and "configured but off"
/// are made to look the same to every caller (the UI always renders 7 rows;
/// [nextAlarmOccurrence] only ever sees a fully-populated list).
List<AlarmScheduleEntry> fillDefaultAlarmSchedule(
  List<AlarmScheduleEntry> stored,
) {
  final byWeekday = {for (final e in stored) e.weekday: e};
  return [
    for (var w = 0; w < 7; w++)
      byWeekday[w] ??
          AlarmScheduleEntry(
            weekday: w,
            hour: defaultAlarmHour,
            minute: defaultAlarmMinute,
            enabled: false,
          ),
  ];
}

/// Every weekday's row with [hour]:[minute] as its wake time, leaving each
/// day's enabled state and smart-wake window exactly as they were (so a
/// weekdays-only schedule stays weekdays-only). Backs the "copy this time to
/// every day" shortcut (AppState.setWakeTimeAllDays): most people wake at one
/// time, and the weekly UI otherwise makes them set it a day at a time.
/// Order and length (always 7) are preserved.
List<AlarmScheduleEntry> applyWakeTimeToAllDays(
  List<AlarmScheduleEntry> schedule,
  int hour,
  int minute,
) =>
    [for (final e in schedule) e.copyWith(hour: hour, minute: minute)];

/// The next enabled occurrence strictly after [now], or null when every
/// weekday is disabled (or [schedule] is empty). Wraps to next week when this
/// week's occurrence for a weekday has already passed.
///
/// CALENDAR arithmetic throughout (`DateTime(y, m, d + n, h, min)`), not
/// `Duration` multiples of a day — the same reasoning as
/// `AlarmScreenView.nextAt`: a `Duration(days: 7)` add is 168 ELAPSED hours,
/// which is a different wall-clock time across a DST change.
DateTime? nextAlarmOccurrence(
  List<AlarmScheduleEntry> schedule,
  DateTime now, {
  List<int> once = const [],
}) {
  DateTime? best;
  for (final epoch in once) {
    final at = DateTime.fromMillisecondsSinceEpoch(epoch * 1000);
    if (at.isAfter(now) && (best == null || at.isBefore(best))) best = at;
  }
  for (final e in schedule) {
    if (!e.enabled) continue;
    final entryDow = e.weekday + 1; // DateTime.monday(1)..sunday(7)
    var daysAhead = (entryDow - now.weekday) % 7;
    if (daysAhead < 0) daysAhead += 7; // Dart's % can return negative
    var candidate =
        DateTime(now.year, now.month, now.day + daysAhead, e.hour, e.minute);
    // Strictly after `now` — the same instant is treated as past, so an
    // alarm never arms for "right now" (mirrors AlarmScreenView.nextAt).
    if (!candidate.isAfter(now)) {
      candidate =
          DateTime(now.year, now.month, now.day + daysAhead + 7, e.hour, e.minute);
    }
    if (best == null || candidate.isBefore(best)) best = candidate;
  }
  return best;
}

/// The schedule column (0=Mon..6=Sun) a Siri "enable tomorrow's alarm"
/// request made at [requestedAt] (local time) means.
///
/// Normally the next calendar day's. The exception is a request made before
/// local noon while today's slot is still ahead: asked at 00:40 on a Tuesday
/// with a 07:00 Tuesday slot, the user is going to bed and the morning they
/// mean is Tuesday's. Once today's slot time has passed (09:00, already up),
/// "tomorrow" is the next calendar day again. A fixed hour cut-off gets one of
/// those two windows wrong; the slot time itself is the boundary. Noon still
/// bounds it so an evening slot ahead (asked at 15:00 about a 22:00 one) never
/// reads as "tomorrow". A weekday with no row uses the same default time
/// [setScheduleDay] would give it.
int siriTomorrowAlarmWeekday(
    List<AlarmScheduleEntry> schedule, DateTime requestedAt) {
  final todayCol = requestedAt.weekday - 1;
  if (requestedAt.hour < 12) {
    final today = schedule.firstWhere(
      (e) => e.weekday == todayCol,
      orElse: () => AlarmScheduleEntry(
          weekday: todayCol,
          hour: defaultAlarmHour,
          minute: defaultAlarmMinute,
          enabled: false),
    );
    final slot = DateTime(requestedAt.year, requestedAt.month,
        requestedAt.day, today.hour, today.minute);
    if (slot.isAfter(requestedAt)) return todayCol;
  }
  return DateTime(requestedAt.year, requestedAt.month, requestedAt.day + 1)
          .weekday -
      1;
}

/// The instant to compute the re-arm from right after the alarm armed for
/// [firedEpoch] (unix sec) fired. The strap fires on its own RTC, which can
/// run a second or more ahead of the phone (whole-second drift, sub-tolerance
/// skew, crystal drift over a link that stays up all day), so the fire event
/// can land just BEFORE the slot on the phone's clock. Computing from plain
/// `now` then re-picks the slot that just fired and leaves the next day
/// unarmed. A fire within 30 s of the armed slot is that slot, so floor past
/// it. A fire well before the slot isn't that slot, so `now` stands. (A
/// RUN_ALARM buzz is event 58, which never reaches here: it doesn't consume
/// the armed slot.)
DateTime alarmRearmFrom(DateTime now, int? firedEpoch) {
  if (firedEpoch == null) return now;
  final slot = DateTime.fromMillisecondsSinceEpoch(firedEpoch * 1000);
  if (slot.difference(now) > const Duration(seconds: 30)) return now;
  final after = slot.add(const Duration(seconds: 1));
  return after.isAfter(now) ? after : now;
}

/// Result of [armNextScheduledOccurrence]. [epoch] is the newly-armed unix
/// instant, or null when nothing changed on the strap (no enabled day and
/// already unarmed, the target already matches what's armed, or the write
/// was refused/failed). [disabled] is true only when this call delivered
/// DISABLE_ALARM because the schedule now has nothing enabled but the strap
/// still held a live arm — the case a caller must clear its own
/// persisted/optimistic epoch for. [failed] is true when a write was needed
/// and did not reach the band or the band rejected it: a null [epoch] alone
/// can't tell "already armed" from "never armed", and a screen that just
/// changed the schedule must not report the old arm as the new one. [echoed]
/// is true when the strap's reply already named the exact wake time sent.
typedef AlarmArmResult = ({
  int? epoch,
  bool disabled,
  bool failed,
  bool echoed
});

/// Arms [engine] with the next scheduled occurrence, if one exists and it
/// differs from [currentArmedEpoch] (unix seconds) — the "don't hammer the
/// strap on every sync" rule. See [AlarmArmResult] for what's returned.
///
/// Pure I/O orchestration only: the occurrence math is [nextAlarmOccurrence],
/// tested independently with no engine, and the wire form is whatever
/// `engine.setAlarm` already sends (rev1 gen4 / gen5 rich — unchanged here).
Future<AlarmArmResult> armNextScheduledOccurrence({
  required BleEngine engine,
  required List<AlarmScheduleEntry> schedule,
  required int? currentArmedEpoch,
  DateTime? now,
  List<int> once = const [],
}) async {
  final next = nextAlarmOccurrence(schedule, now ?? DateTime.now(), once: once);
  if (next == null) {
    // Nothing enabled. Toggling every weekday off individually (rather than
    // an explicit cancel-all) must not leave the strap holding its last arm
    // forever — nothing else in this flow ever tells the band to give it up.
    if (currentArmedEpoch == null) {
      return (epoch: null, disabled: false, failed: false, echoed: false);
    }
    // Only report the disable once it reached the band: the caller clears
    // the armed epoch on `disabled`, and with it gone this branch never
    // runs again, so a failed write would leave the strap armed for good.
    if (!await engine.disableAlarm()) {
      return (epoch: null, disabled: false, failed: true, echoed: false);
    }
    return (epoch: null, disabled: true, failed: false, echoed: false);
  }
  final epoch = next.millisecondsSinceEpoch ~/ 1000;
  if (epoch == currentArmedEpoch) {
    return (epoch: null, disabled: false, failed: false, echoed: false);
  }
  final r = await engine.armAlarm(next);
  final armed = r.armed;
  if (armed == null) {
    return (epoch: null, disabled: false, failed: true, echoed: false);
  }
  return (
    epoch: armed.millisecondsSinceEpoch ~/ 1000,
    disabled: false,
    failed: false,
    echoed: r.echoed,
  );
}

/// The weekday/hour/minute a legacy single-alarm epoch maps onto, for the
/// one-time 49→50 seed (see AppState._seedAlarmScheduleFromLegacyEpoch).
/// [epoch] is unix seconds, LOCAL wall-clock time is what the user saw when
/// they set it, so this reads `DateTime.fromMillisecondsSinceEpoch` in local
/// time (not UTC) and maps `DateTime.weekday` (1=Mon..7=Sun) to the 0-indexed
/// column via `- 1`.
AlarmScheduleEntry seedEntryFromLegacyEpoch(int epoch) {
  final at = DateTime.fromMillisecondsSinceEpoch(epoch * 1000);
  return AlarmScheduleEntry(
    weekday: at.weekday - 1,
    hour: at.hour,
    minute: at.minute,
    enabled: true,
  );
}

/// Whether the alarm armed for [armedEpochSec] fires during tonight's
/// upcoming overnight sleep, as measured from [now]. TRUE iff the epoch is
/// non-null, strictly after [now], not before noon of [now]'s date, AND
/// strictly before noon of the day after [now]'s calendar date — the window covering the whole overnight sleep
/// ahead, whether the arm lands later tonight or in the small hours of
/// tomorrow morning. An epoch already past, or one two-or-more nights out, is
/// not "tonight". Calendar-date comparison of the two DateTimes is
/// deliberately not used: a wake alarm armed for tomorrow morning is tonight's
/// alarm even though its date differs from today's.
///
/// Pure — no AppState/DB/engine deps — so the 7pm "no alarm tonight" check can
/// be unit-tested without a clock or a strap.
///
/// CALENDAR arithmetic for the window boundary (`DateTime(y, m, d + 1, 12, 0)`),
/// not a `Duration` of hours — the same DST reasoning as [nextAlarmOccurrence]
/// above: noon tomorrow is a wall-clock instant, not 36 elapsed hours.
bool alarmArmsTonight(int? armedEpochSec, DateTime now) {
  if (armedEpochSec == null) return false;
  final at = DateTime.fromMillisecondsSinceEpoch(armedEpochSec * 1000);
  if (!at.isAfter(now)) return false;
  // Before noon the alarm still ahead is THIS morning's, not tonight's: opened
  // at 06:30, a 07:00 alarm would otherwise cancel the 7pm check for a night
  // that may have none.
  if (at.isBefore(DateTime(now.year, now.month, now.day, 12))) return false;
  final endOfTonight = DateTime(now.year, now.month, now.day + 1, 12, 0);
  return at.isBefore(endOfTonight);
}

/// Whether the user's own weekly schedule has a wake alarm due tonight — an
/// enabled slot whose next occurrence lands in the same "tonight" window
/// [alarmArmsTonight] uses. False for someone who never set an alarm (every
/// slot defaults to off) and for a night deliberately left off, e.g. Friday
/// for a weekdays-only schedule. The 7pm "no alarm set for tonight" check is
/// only meaningful when this is true: without it, it went off every evening
/// for everyone who does not use the band alarm at all.
///
/// Searched from noon when [now] is earlier, so a still-ahead alarm THIS
/// morning cannot shadow tomorrow morning's slot.
bool scheduleExpectsAlarmTonight(
  List<AlarmScheduleEntry> schedule,
  DateTime now, {
  List<int> once = const [],
}) {
  final noon = DateTime(now.year, now.month, now.day, 12);
  final from = now.isBefore(noon) ? noon : now;
  final next = nextAlarmOccurrence(schedule, from, once: once);
  if (next == null) return false;
  return alarmArmsTonight(next.millisecondsSinceEpoch ~/ 1000, now);
}

/// Whether the latch-failure safety notification should fire for [epoch]: the
/// toggle is on, [epoch] is STILL the confirmation machine's current target (a
/// newer arm, or a cancel, superseded it), and the strap never confirmed it.
/// Pure — no notification plumbing, no clock reads — so the decision itself is
/// unit-testable without a fake OS notification sink.
bool alarmLatchFailed(AlarmConfirmation a, int epoch, {required bool enabled}) =>
    enabled && a.targetEpoch == epoch && !a.confirmed;

/// When the grace timer fires after a SET. With the auto-retry still to come it
/// fires just BEFORE the window closes, so the retry reopens "waiting" without
/// the row flashing "not confirmed" in between; the last window fires just
/// after it closes, so the UI rebuild lands on the warning.
Duration alarmGraceTimerDelay(int graceMs, {required bool retryLeft}) =>
    Duration(milliseconds: retryLeft ? graceMs - 250 : graceMs + 250);

/// Headless half of the grace window: no AppState timer to catch a late
/// ALARM_SET (56), so poll [latched] once a second for as long as the
/// foreground would wait. True as soon as it latches, false once the window
/// closes.
Future<bool> awaitAlarmLatch(Future<bool> Function() latched,
    {int graceMs = AlarmConfirmation.kDefaultGraceMs}) async {
  for (var waited = 0; waited < graceMs; waited += 1000) {
    await Future.delayed(const Duration(seconds: 1));
    if (await latched()) return true;
  }
  return false;
}

/// How long after the last grace window before the critical "alarm not
/// confirmed" alert goes out. Still connected = the strap may just be slow
/// (event 56 can lag by minutes, and a late one still confirms), so hold the
/// alert back; disconnected = nothing more can arrive, alert now.
Duration alarmLatchAlertDelay({required bool connected}) =>
    connected ? const Duration(minutes: 5) : Duration.zero;

/// When the critical "alarm not confirmed" alert is due for an arm made at
/// [armedAtMs]: both grace windows (first try + the one retry) plus the
/// connected hold. Persisted at arm time so a relaunch can still send it.
int alarmLatchAlertAtMs(int armedAtMs, int graceMs) =>
    armedAtMs +
    2 * graceMs +
    alarmLatchAlertDelay(connected: true).inMilliseconds;

/// After a relaunch, how long until the alert the dead process was holding
/// for [savedEpoch] goes out. [stored] is the persisted `[epoch, alertAtMs]`.
/// Null when there is nothing to resume: no stored hold, a different alarm,
/// already confirmed, or the alarm time itself has passed.
Duration? alarmLatchAlertResumeDelay(List<String>? stored,
    {required int? savedEpoch, required bool confirmed, required int nowMs}) {
  if (stored == null || stored.length != 2 || savedEpoch == null) return null;
  if (confirmed || int.tryParse(stored[0]) != savedEpoch) return null;
  if (savedEpoch * 1000 <= nowMs) return null;
  final alertAtMs = int.tryParse(stored[1]);
  if (alertAtMs == null) return null;
  return Duration(milliseconds: alertAtMs > nowMs ? alertAtMs - nowMs : 0);
}

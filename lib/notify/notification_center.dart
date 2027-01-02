// notification_center.dart — the single emitter.
//
// Every insight and alert goes through emit(). OS-level notifications are the
// ONLY surface now — the in-app notifications feed/screen was removed (it
// duplicated the OS notification with no independent value).
//
// emit() is the PRESENT path. The standing schedules further down
// (scheduleStandingReminders, scheduleAiReminders) are the SCHEDULE path, which
// never passes through emit at all: the OS fires those with no Dart running.
// They are gated by NotificationService.schedulableIds instead.
//
// Whether an emitted event fires an OS notification is decided by
// NotificationPrefs:
//   • it must be one of the four sanctioned NotifClasses (see classOf), AND
//   • its category must be enabled, AND
//   • either we're outside quiet hours, or the event is critical and the user
//     allowed critical-overrides-quiet.
// The alarm is exempt from the last two: the user armed it for a time that is
// usually inside their own quiet window.
//
// Emit sites that are no longer one of the three (recovery-ready, step goal,
// posture, "did you work out?") still call emit() and are dropped HERE rather
// than at each site — one gate is how the rule stays true when the next emit
// site is added.

import '../state/vitals_only.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;

import '../ai/ai_prefs.dart';
import '../ai/reminder_plan.dart';
import '../compute/findings.dart' show isPossibleIllness;
import '../data/day_label.dart';
import '../data/journal_fields.dart';
import '../data/med_store.dart';
import '../state/clock_format.dart' show formatClockMinute;
import 'fired_keys.dart';
import 'notification_event.dart';
import 'notification_prefs.dart';
import '../integrations/hue.dart' show hueWindDownAt;
import 'notification_service.dart';
import 'tap_router.dart';

class NotificationCenter {
  NotificationCenter._();
  static final NotificationCenter instance = NotificationCenter._();

  /// The persistent "already fired this dedupeKey" guard. See [FiredKeyStore].
  final FiredKeyStore _fired = const FiredKeyStore();

  /// Tail of a chained-Future lock that serialises the claim-present-release
  /// critical section in [emit]. It keeps two overlapping emits in THIS isolate
  /// from interleaving their presents — more likely now the UI-thread stress
  /// alert can race the background derive loop.
  ///
  /// It is not what enforces fire-once. This lock can only order emits WITHIN
  /// this isolate; derivation also runs in the WorkManager isolate, which it
  /// cannot see. Fire-once across both is enforced by the atomic
  /// [FiredKeyStore.claim] below — one SQLite INSERT OR IGNORE, one winner.
  Future<void> _lock = Future<void>.value();

  /// Run [action] after any in-flight critical section completes, exclusively.
  Future<void> _synchronized(Future<void> Function() action) async {
    final prev = _lock;
    final done = Completer<void>();
    _lock = done.future; // installed synchronously — orders concurrent callers
    await prev;
    try {
      await action();
    } finally {
      done.complete();
    }
  }

  /// The OS presentation sink. Returns true when the event was actually shown
  /// (permission granted, no error). Overridable in tests to assert call counts
  /// without a device; defaults to the real service.
  @visibleForTesting
  Future<bool> Function(NotificationEvent e, {bool allowPermissionPrompt})
      presentSink = NotificationService.instance.presentEvent;

  /// Present to the OS (if allowed). Never throws.
  ///
  /// [allowPermissionPrompt]: Apple's notification docs document that
  /// authorization must be requested IN CONTEXT, from an active foreground
  /// scene — never from a background execution context (a headless
  /// BGTaskScheduler run or Dart background isolate has none to present
  /// from). Callers that know they're running headless (see
  /// background_sync.dart's checkSyncStaleness) MUST pass `false`, so a
  /// not-yet-decided permission is checked, not requested, and never gets
  /// permanently mis-cached as "denied" by a background attempt.
  ///
  /// Returns TRUE only when the event actually reached the OS. Callers that
  /// keep their own "already fired today" guard (see [emitOncePerDay]) MUST key
  /// it off this, never off the mere fact that emit was called: the event is
  /// dropped outright when [NotificationPrefs.shouldFireOs] says no (quiet
  /// hours, category muted) or when the OS present fails.
  Future<bool> emit(
    NotificationEvent e, {
    bool allowPermissionPrompt = true,
    FutureOr<bool> Function()? stillWanted,
  }) async {
    var presented = false;
    try {
      final prefs = await NotificationPrefs.load();
      final now = DateTime.now();
      final minuteOfDay = now.hour * 60 + now.minute;
      if (!prefs.shouldFireOs(e, minuteOfDay)) return false;
      // Enforce the dedupeKey's "fires at most once" contract (issue #136).
      // The OS id only REPLACES a prior post of the same key — it still
      // re-alerts — and derivation re-runs on every BLE sync, so an insight
      // whose condition holds all day would otherwise buzz over and over. The
      // guard resets itself per new day via the date-prefixed keys.
      //
      // CLAIM, don't check. A check-then-record pair is not atomic: the two
      // derivation isolates can both read "not fired" before either records and
      // both alert. [FiredKeyStore.claim] decides ownership in ONE atomic
      // operation, so exactly one caller — in either isolate — ever proceeds.
      //
      // A claim we don't spend is given straight back: a permission-denied
      // no-op or a throwing present must NOT consume the key, or that insight
      // stays silent for the rest of the day. Release on every non-present path
      // (hence the finally), which restores the pre-existing
      // "record only after a real present" semantics.
      await _synchronized(() async {
        // A caller whose event waited on the lock above can withdraw it here,
        // right before the claim, if what justified it has changed.
        if (stillWanted != null && !await stillWanted()) return;
        if (!await _fired.claim(e.dedupeKey)) return;
        var shown = false;
        try {
          // Withdrawn while the claim was taken: the finally releases it.
          if (stillWanted != null && !await stillWanted()) return;
          shown = await presentSink(
            e,
            allowPermissionPrompt: allowPermissionPrompt,
          );
        } finally {
          if (!shown) await _fired.release(e.dedupeKey);
        }
        presented = shown;
      });
    } catch (_) {/* OS present best-effort */}
    return presented;
  }

  /// Fire [e] at most once per [dayId], with the persisted day-guard at
  /// [prefsKey] consumed ONLY when the notification was actually presented.
  /// Returns true iff it fired.
  ///
  /// The callers of this (recovery-ready, step-goal) used to write the guard
  /// FIRST and then emit. [emit] drops the event outright when
  /// [NotificationPrefs.shouldFireOs] is false, so a band that syncs at 06:40 —
  /// inside the DEFAULT 22:00–07:00 quiet window — computed the new day's
  /// recovery, burned the guard, got suppressed, and then had every retry that
  /// day blocked by the guard it never earned: "Your recovery is ready" simply
  /// never fired. Claiming the guard only on a real present makes the retry
  /// (the next derive pass, after 07:00) work.
  ///
  /// That fix left the other half open: [dayId] is the day the DATA is from,
  /// and a suppressed event deliberately leaves the guard unspent, so the
  /// caller re-reads the SAME last row on every later foreground open. Deny
  /// notifications, walk 12k steps, leave the band in a drawer for a week, then
  /// turn notifications back on: "step goal reached" fired about a day the user
  /// wore nothing. Yesterday's news is not news — a past day never fires, and
  /// that gate belongs here, not in each caller.
  Future<bool> emitOncePerDay({
    required String prefsKey,
    required String dayId,
    required NotificationEvent e,
    bool allowPermissionPrompt = true,
    FutureOr<bool> Function()? stillWanted,
  }) async {
    if (dayId.compareTo(todayLabel()) < 0) return false;
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (_) {
      prefs = null; // no store — [emit]'s own FiredKeyStore still dedupes
    }
    if (prefs != null && prefs.getString(prefsKey) == dayId) return false;
    final shown = await emit(e,
        allowPermissionPrompt: allowPermissionPrompt, stillWanted: stillWanted);
    if (shown && prefs != null) {
      try {
        await prefs.setString(prefsKey, dayId);
      } catch (_) {/* guard is an optimisation; FiredKeyStore is the truth */}
    }
    return shown;
  }

  static const int recapWeekday = DateTime.sunday;
  static const int recapHour = 18; // Sunday 18:00
  static const int recapMinute = 0;

  /// Bring the OS scheduler in line with the user's prefs.
  ///
  /// This used to arm a wind-down nudge and an UNCONDITIONAL weekly recap on
  /// every foreground resume. What is armed now is only what the user asked for
  /// by name: the weekly lookback for a week that actually contained something
  /// ([weeklyFinding] is the whole condition — null means it isn't armed), and
  /// the hydration slots while the water reminder is on.
  ///
  /// The cancels are what clears whatever an older build — or the user's own
  /// switch, a moment ago — left standing. The one thing they spare is a
  /// one-shot already past its time today whose reason still holds. They also
  /// run BEFORE the permission check, deliberately — see the note in [_armWeeklyLookback] for why the check moved down there.
  ///
  /// [bedtimeMinOfDay] is no longer read: it timed the wind-down nudge. Kept so
  /// the existing caller compiles unchanged; drop both together.
  /// [checkInDoneToday] — whether the day's self-report is already written
  /// (see [checkInDone]). The prompt is not armed for a day that is already
  /// answered, which is the whole reason the caller reads it. NULL means the
  /// caller could not tell, and the check-in is then left exactly as it is.
  ///
  /// [medDefs] / [medDosesToday] come straight from `MedDb` and are only read
  /// when `prefs.medsEnabled` is on. NULL means the caller did not read the
  /// schedule at all — the notifications screen re-asserting after an
  /// unrelated toggle, or a read that threw — and the armed doses are then
  /// left exactly as they are. An EMPTY list is an answer: there are no
  /// medications, and the old slots go. They stay parameters rather than a query
  /// in here for the same reason [weeklyFinding] does: this method is the
  /// policy, and a policy that opens the database cannot be tested without
  /// one.
  ///
  /// [armedTonight]: whether the REAL armed alarm (AppState.alarmEpoch, not
  /// merely an enabled schedule row) falls on today's calendar date — see
  /// [alarmNightCheckSlot]. Always a real answer (never null): unlike
  /// `checkInDoneToday`/`medDefs`, it costs no extra read (AppState already
  /// holds the armed epoch), so there is no "caller doesn't know" case to
  /// preserve through.
  ///
  /// [alarmExpectedTonight]: whether the weekly schedule has an enabled slot
  /// due tonight (`scheduleExpectsAlarmTonight`). Defaults to false so a
  /// caller that does not know never arms the check.
  /// Public entry point — serialized through [_synchronized] so two
  /// overlapping callers (e.g. a foreground resume racing a sync-completion
  /// callback) can't interleave their cancel/re-arm passes and have a stale
  /// call clobber a newer one's result.
  Future<void> scheduleStandingReminders(
    NotificationPrefs prefs, {
    double? bedtimeMinOfDay,
    String? weeklyFinding,
    bool? checkInDoneToday,
    List<MedDef>? medDefs,
    Map<String, Map<int, Map<String, Object?>>> medDosesToday = const {},
    bool armedTonight = false,
    bool alarmExpectedTonight = false,
  }) =>
      _synchronized(() => _scheduleStandingReminders(
            prefs,
            bedtimeMinOfDay: bedtimeMinOfDay,
            weeklyFinding: weeklyFinding,
            checkInDoneToday: checkInDoneToday,
            medDefs: medDefs,
            medDosesToday: medDosesToday,
            armedTonight: armedTonight,
            alarmExpectedTonight: alarmExpectedTonight,
          ));

  Future<void> _scheduleStandingReminders(
    NotificationPrefs prefs, {
    double? bedtimeMinOfDay,
    String? weeklyFinding,
    bool? checkInDoneToday,
    List<MedDef>? medDefs,
    Map<String, Map<int, Map<String, Object?>>> medDosesToday = const {},
    bool armedTonight = false,
    bool alarmExpectedTonight = false,
  }) async {
    final svc = NotificationService.instance;
    // The habit band goes first and is armed again right after this pass
    // (AppState.armHabitReminders), sized to what the other bands then leave
    // under iOS's 64 pending requests. Left standing, it would sit on top of
    // water and medication slots this pass is about to re-arm, possibly more
    // of them than before, and the total could pass the limit in between.
    // One already past its time stays: only that later pass knows whether the
    // habit is ticked.
    final habitNow = DateTime.now();
    await svc.cancelBand(
        NotificationService.idHabitsBase, NotificationService.maxHabitSlots,
        keep: {
          for (final e in (await _readArmedHabits()).entries)
            if (!e.value.at.isAfter(habitNow)) e.key,
        });
    // A one-shot whose time has passed today is either shown and unanswered or
    // still waiting on Android's inexact alarm. This runs after every sync, so
    // cancelling it lost it: it stays while its reason holds.
    final passNow = DateTime.now();
    final passMin = passNow.hour * 60 + passNow.minute;
    final wantWeekly = prefs.remindersEnabled && weeklyFinding != null;
    final weeklyPast = wantWeekly &&
        passNow.weekday == recapWeekday &&
        passMin >= recapHour * 60 + recapMinute;
    final checkInMin = checkInMinute(prefs, bedtimeMinOfDay);
    // The one registered can be for another minute than the plan's: moved
    // earlier by new quiet hours, tonight's old one is still ahead and must go.
    // Yesterday's is stale and must not hold up tomorrow's.
    final checkInDue = (await _readArmed())[NotificationService.idCheckIn];
    final checkInPast = checkInDoneToday == false &&
        checkInMin != null &&
        checkInMin <= passMin &&
        checkInCameToday(checkInDue, passNow);
    // Re-arms for a later day under the same id, which would replace one
    // that is still pending. An unreadable list counts as pending.
    final pending = checkInPast ? await svc.pendingIds() : null;
    bool stillPending(int id) => pending == null || pending.contains(id);
    if (!weeklyPast) await svc.cancel(NotificationService.idWeeklyRecap);
    // The night-check is decided fresh on every call (armedTonight is always a
    // real answer, unlike checkInDoneToday) — cancel, then re-arm below.
    final nightCheckPast = prefs.alarmNightCheckEnabled &&
        !armedTonight &&
        alarmExpectedTonight &&
        passMin >= alarmNightCheckHour * 60;
    if (!nightCheckPast) {
      await svc.cancel(NotificationService.idAlarmNightCheck);
    }
    // Wind-down follows the standing rule — cancel what this call cannot put
    // back, and only that. A null slot (switch off, or no LEARNED bedtime yet)
    // cancels; a real slot is armed below.
    final windDownMin = windDownSlot(prefs, bedtimeMinOfDay);
    if (windDownMin == null) {
      await svc.cancel(NotificationService.idWindDown);
      await _noteArmed(NotificationService.idWindDown, null);
      // The bridge holds its own copy of the wind-down: cancel that too.
      unawaited(hueWindDownAt(null));
    }
    // The check-in and the medication band follow the same rule as the
    // movement nudge below: cancel what the user just switched off, and
    // otherwise only what THIS call can put back.
    //
    // `checkInDoneToday` null means the caller does not know whether today is
    // already written — the notifications screen re-asserting after an
    // unrelated toggle. Cancelling then would drop tonight's prompt, and
    // re-arming would risk asking for a day already answered, so neither
    // happens and the next foreground pass (which does know) decides.
    if (!prefs.checkInEnabled ||
        (checkInDoneToday != null && !checkInPast)) {
      await svc.cancel(NotificationService.idCheckIn);
    }
    // The medication band is cancelled when the switch is OFF — that is where
    // a reminder the user just turned off actually goes away — or when we were
    // handed the schedule and can therefore re-arm from it a few lines down.
    //
    // NOT unconditionally. This method also runs from the notifications screen
    // after any unrelated toggle, with no schedule passed, and an unconditional
    // cancel there would bin every armed dose for a user who came in to change
    // their quiet hours. Cancel only what this call can put back.
    //
    // NULL, NOT EMPTY, is what "no schedule passed" means — and that is the
    // whole distinction. "There are no medications" and "the medication table
    // could not be read" are different facts with opposite correct answers:
    // an EMPTY schedule must cancel, or a user who deleted their last
    // medication keeps getting reminded to take it, forever, because nothing
    // else ever cancels these. An UNAVAILABLE one must preserve, because
    // re-arming is impossible and cancelling would silently disarm doses that
    // are still real. Collapsing both into `const []` chose preserve for both,
    // so the deleted-medication case never got its cancel.
    var meds = const <int, MedSlot>{};
    if (!prefs.medsEnabled || medDefs != null) {
      final all = await _readArmed();
      bool isMed(int id) =>
          id >= NotificationService.idMedsBase &&
          id < NotificationService.idMedsBase + NotificationService.maxMedSlots;
      // An entry the OS holds nothing for (the app stopped before arming it)
      // must not keep its id from a later dose.
      final held = all.keys.any(isMed) ? await svc.heldIds() : null;
      final armed = {
        for (final e in all.entries)
          if (isMed(e.key) && (held == null || held.contains(e.key)))
            e.key: e.value,
      };
      final plan = medBandPlan(prefs, medDefs ?? const [], medDosesToday, armed,
          now: DateTime.now());
      await svc.cancelBand(
          NotificationService.idMedsBase, NotificationService.maxMedSlots,
          keep: plan.keep);
      // Written before arming: an entry with nothing behind it is let go next
      // pass, a missing one would lose the dose.
      await _writeArmed({
        for (final e in all.entries)
          if (!isMed(e.key)) e.key: e.value,
        for (final id in plan.keep) id: armed[id]!,
        for (final e in plan.arm.entries)
          e.key: medSlotInstant(e.value)!.millisecondsSinceEpoch ~/ 1000,
      });
      meds = plan.arm;
    }
    // idStillness is NOT a standing schedule and must not be cancelled with
    // them. It is a one-shot armed by live movement
    // (`AppState._rescheduleStillnessNudge`), nothing in this method re-arms
    // it, and this method runs on EVERY foreground resume — so the fix for
    // issue #123 was cancelling itself: open the app and the nudge was binned.
    // The re-arm needs a connected band streaming foreground IMU AND is
    // throttled to once per ten minutes, so it is not a gap that closes on its
    // own; with the band off the wrist it never closes at all.
    //
    // The one cancel that IS correct here is the user's own switch: this is
    // where a movement nudge that was just turned off actually goes away.
    if (!prefs.movementEnabled) {
      await svc.cancel(NotificationService.idStillness);
    }
    final allArmed = await _readArmed();
    final heldWater = allArmed.keys.any(NotificationService.isWaterSlot)
        ? await svc.heldIds()
        : null;
    final armedWater = {
      for (final e in allArmed.entries)
        if (NotificationService.isWaterSlot(e.key) &&
            (heldWater == null || heldWater.contains(e.key)))
          e.key: e.value,
    };
    final waterNow = DateTime.now();
    final waterPlan =
        waterBandPlan(waterSlotMinutes(prefs), armedWater, now: waterNow);
    await svc.cancelBand(
        NotificationService.idWaterBase, NotificationService.maxWaterSlots,
        keep: waterPlan.keep);
    await _writeArmed({
      for (final e in allArmed.entries)
        if (!NotificationService.isWaterSlot(e.key)) e.key: e.value,
      for (final id in waterPlan.keep) id: armedWater[id]!,
      for (final e in waterPlan.arm.entries)
        e.key: _nextMinuteInstant(e.value, waterNow).millisecondsSinceEpoch ~/
            1000,
    });
    final water = waterPlan.arm;
    // After Sunday's slot the next one is a week away, and this finding would
    // be last week's by then. Monday's pass arms the new week.
    final armWeekly = wantWeekly && !weeklyPast;
    final now = DateTime.now();
    final checkIn = checkInDoneToday == null ||
            (checkInPast &&
                firedToday(checkInDue, passNow) &&
                stillPending(NotificationService.idCheckIn))
        ? null
        : checkInSlot(prefs, bedtimeMinOfDay,
            doneToday: checkInDoneToday, now: now);
    final nightCheck = alarmNightCheckSlot(prefs,
        armedTonight: armedTonight,
        expectedTonight: alarmExpectedTonight,
        nowMin: now.hour * 60 + now.minute);
    if (water.isEmpty &&
        !armWeekly &&
        windDownMin == null &&
        checkIn == null &&
        meds.isEmpty &&
        nightCheck == null) {
      return;
    }
    // Re-resolve the zone first: this runs on every foreground resume, and the
    // instants below are wall-clock. A phone that flew somewhere would otherwise
    // keep arming Sunday 18:00 in the zone the app first launched in.
    await svc.ensureTimezone();
    await _armWaterSlots(svc, water);
    if (weeklyFinding != null && armWeekly) {
      await _armWeeklyLookback(svc, weeklyFinding);
    }
    if (windDownMin != null) {
      final due = (await _readArmed())[NotificationService.idWindDown];
      var keep = windDownStands(prefs, windDownMin, due, DateTime.now(),
          bedtimeMin: bedtimeMinOfDay);
      if (keep) {
        // One the OS holds nothing for is armed again.
        final held = await svc.heldIds();
        keep = held == null || held.contains(NotificationService.idWindDown);
      }
      await _armWindDown(svc, windDownMin, bedtimeMinOfDay!,
          keep: keep, due: due);
    }
    if (checkIn != null) await _armCheckIn(svc, checkIn);
    await _armMedSlots(svc, meds);
    // Recomputed fresh right before arming, not reused from the `now` this
    // call started with — the awaits above (zone resolve + every slot ahead
    // of this one) are real wall-clock time, and this is the one slot whose
    // hour boundary (19:00) a stale `nowMin` could cross mid-call.
    final freshNow = DateTime.now();
    final freshNightCheck = alarmNightCheckSlot(prefs,
        armedTonight: armedTonight,
        expectedTonight: alarmExpectedTonight,
        nowMin: freshNow.hour * 60 + freshNow.minute);
    if (freshNightCheck != null) {
      await _armAlarmNightCheck(svc, freshNightCheck);
    }
  }

  /// The hour the 7pm no-alarm-tonight check-in fires at, when armed.
  static const int alarmNightCheckHour = 19;

  /// The check-in's wall-clock minute, or null when it must not be armed: the
  /// toggle is off, an alarm IS armed for tonight (the honest gate — the whole
  /// point is to catch the GAP, not to nag someone who already has one set),
  /// no alarm is EXPECTED tonight (no enabled schedule slot falls tonight —
  /// someone who never uses the band alarm, or a night deliberately left off,
  /// has no gap to be warned about; this was firing every evening for them),
  /// or 19:00 has already passed today (a one-shot rolled to tomorrow would
  /// warn about TONIGHT a day late). No quiet-hours cap like windDown/checkIn:
  /// 19:00 is fixed and outside the default quiet window, and moving it to
  /// dodge a user-configured quiet window would just make the warning late.
  static int? alarmNightCheckSlot(
    NotificationPrefs prefs, {
    required bool armedTonight,
    required bool expectedTonight,
    required int nowMin,
  }) {
    if (!prefs.alarmNightCheckEnabled || armedTonight || !expectedTonight) {
      return null;
    }
    final t = alarmNightCheckHour * 60;
    if (nowMin >= t) return null;
    return t;
  }

  /// The focus-timer end notification. The user started it, so no quiet-hours
  /// or fired-key gate applies. True only when the OS registered it. Inexact
  /// delivery: Android may hold it back in battery saving.
  Future<bool> armFocusTimer(DateTime at) =>
      NotificationService.instance.scheduleOnce(
        id: NotificationService.idFocusTimer,
        category: NotifCategory.reminders,
        title: 'Focus timer',
        body: 'Time is up.',
        at: at,
      );

  /// True only when the cancel reached the plugin.
  Future<bool> cancelFocusTimer() =>
      NotificationService.instance.cancel(NotificationService.idFocusTimer);

  /// The 7pm one-shot itself. ONE-SHOT, not a daily repeat, for the same
  /// reason the check-in and med slots are: "armed for tonight" is a fact
  /// about today specifically, and a repeat would go on warning about a night
  /// that, by the next evening, may well have a real alarm set.
  Future<void> _armAlarmNightCheck(NotificationService svc, int minuteOfDay) async {
    await svc.scheduleOnce(
      id: NotificationService.idAlarmNightCheck,
      category: NotifCategory.reminders,
      title: 'No alarm set for tonight',
      body: 'You have no wake alarm armed for tonight.',
      at: svc.nextDailyInstant(minuteOfDay ~/ 60, minuteOfDay % 60),
      route: kRouteAlarm,
    );
  }

  /// One notification per dose still due — never one per day, never a summary.
  ///
  /// ONE-SHOT per slot, at the minute the user entered. A daily repeat cannot
  /// know whether today's dose was already taken, and a reminder for a pill
  /// already swallowed is exactly the notification people turn everything off
  /// over. The cost of the one-shot is that cover only reaches as far as
  /// [medPromptSlots] looks from the last foreground pass; the reminder
  /// re-arms on every resume, which for anyone who opens the app daily is
  /// always ahead of the doses.
  ///
  /// Quiet hours are deliberately NOT applied: this is the user's own entered
  /// time, the same reasoning that exempts the alarm. Someone who takes a pill
  /// at 23:00 typed 23:00.
  Future<void> _armMedSlots(
      NotificationService svc, Map<int, MedSlot> slots) async {
    for (final e in slots.entries) {
      final at = medSlotInstant(e.value);
      if (at == null) continue;
      final armed = await svc.scheduleOnce(
        id: e.key,
        category: NotifCategory.reminders,
        // NO MEDICATION NAME, deliberately. This lands on a lock screen, in
        // front of whoever is in the room, and "which drug" is the most
        // sensitive fact in the app. The checklist behind the tap says which —
        // one unlock away, which is where that belongs. It is also why the
        // body is not a dose or a count.
        title: 'Medication',
        // Not an adherence score, not a streak, and nothing about a dose that
        // was missed: this is the reminder, not the report.
        body: 'A dose is due.',
        at: at,
        route: kRouteMeds,
      );
      // Refused: nothing holds this id, so it must not be kept for the day.
      if (!armed) await _noteArmed(e.key, null);
    }
  }

  /// The habit reminders: one ONE-SHOT per slot, replacing whatever the habit
  /// band held. Only a habit the user gave a time to ever reaches here, so the
  /// text may name it: it is their own word for the thing they asked to be
  /// reminded of, not a fact about their health.
  ///
  /// [candidates] is every reminder wanted, soonest first. How many fit is read
  /// HERE, under the same lock the other bands are cancelled and re-armed
  /// under, so the count is never taken mid-pass with a band cancelled; the
  /// ones that fit are armed and RETURNED, so the strap buzz is armed from the
  /// very same list.
  ///
  /// [owed] says whether one armed earlier, already past its time, still has
  /// its reason (see `habitReminderOwed`); those are left alone.
  Future<List<({String key, String label, DateTime at})>> armHabitReminders(
      List<({String key, String label, DateTime at})> candidates,
      {bool Function(String key, DateTime at)? owed}) async {
    var chosen = const <({String key, String label, DateTime at})>[];
    await _synchronized(() async {
      final svc = NotificationService.instance;
      final armed = await _readArmedHabits();
      // One the user dismissed holds nothing and must not keep its id.
      final held = armed.isEmpty ? null : await svc.heldIds();
      final keep = {
        for (final e in armed.entries)
          if ((held == null || held.contains(e.key)) &&
              (owed?.call(e.value.key, e.value.at) ?? false))
            e.key,
      };
      await svc.cancelBand(
          NotificationService.idHabitsBase, NotificationService.maxHabitSlots,
          keep: keep);
      final free = [
        for (var i = 0; i < NotificationService.maxHabitSlots; i++)
          if (!keep.contains(NotificationService.idHabitsBase + i))
            NotificationService.idHabitsBase + i,
      ];
      final budget =
          math.min(await svc.habitSlotBudget(keep: keep), free.length);
      chosen = candidates.length > budget
          ? candidates.sublist(0, budget)
          : candidates;
      await _writeArmedHabits({
        for (final id in keep) id: armed[id]!,
        for (var i = 0; i < chosen.length; i++)
          free[i]: (key: chosen[i].key, at: chosen[i].at),
      });
      for (var i = 0; i < chosen.length; i++) {
        await svc.scheduleOnce(
          id: free[i],
          category: NotifCategory.reminders,
          title: 'Habit',
          body: chosen[i].label,
          userBody: true,
          at: chosen[i].at,
          route: kRouteHabits,
        );
      }
    });
    return chosen;
  }

  /// The daily check-in, as a ONE-SHOT at [at] (see [checkInSlot]).
  ///
  /// One-shot for the same reason the meds slots are: whether the day is
  /// already written changes daily, and a repeat would go on asking after the
  /// journal was filled in. Re-armed on every foreground pass, and once the day
  /// has any rating in it the caller moves it to tomorrow.
  Future<void> _armCheckIn(NotificationService svc, DateTime at) async {
    final armed = await svc.scheduleOnce(
      id: NotificationService.idCheckIn,
      category: NotifCategory.reminders,
      title: 'How was today?',
      // No guilt, no count, no reference to a day that was missed.
      body: 'Mood, energy, stress — a minute of it.',
      at: at,
      route: kRouteJournalCompose,
    );
    if (armed) {
      await _noteArmed(
          NotificationService.idCheckIn, at.millisecondsSinceEpoch ~/ 1000);
    }
  }

  /// What a pass does with the hydration band, given [armed] (id to first due
  /// epoch second). `keep`: ids whose [slots] minute already passed today, so
  /// today's is shown or still waiting on an inexact alarm. A repeat comes back
  /// tomorrow by itself. `arm`: the other slots (id to minute), on free ids.
  @visibleForTesting
  static ({Set<int> keep, Map<int, int> arm}) waterBandPlan(
    List<int> slots,
    Map<int, int> armed, {
    required DateTime now,
  }) {
    final nowMin = now.hour * 60 + now.minute;
    final kept = <int, int>{}; // minute -> id
    for (final e in armed.entries) {
      final due = DateTime.fromMillisecondsSinceEpoch(e.value * 1000);
      final min = due.hour * 60 + due.minute;
      if (!due.isAfter(now) && min <= nowMin && slots.contains(min)) {
        kept[min] = e.key;
      }
    }
    final keep = kept.values.toSet();
    final free = [
      for (var i = 0; i < NotificationService.maxWaterSlots; i++)
        if (!keep.contains(NotificationService.idWaterBase + i))
          NotificationService.idWaterBase + i,
    ];
    final rest = [
      for (final s in slots)
        if (!kept.containsKey(s)) s,
    ];
    return (keep: keep, arm: Map.fromIterables(free.take(rest.length), rest));
  }

  /// The next time the clock reads [minuteOfDay], strictly after [now].
  static DateTime _nextMinuteInstant(int minuteOfDay, DateTime now) {
    final at = DateTime(now.year, now.month, now.day, 0, minuteOfDay);
    // Calendar day, not +24h: DST.
    return at.isAfter(now)
        ? at
        : DateTime(now.year, now.month, now.day + 1, 0, minuteOfDay);
  }

  /// One daily-repeating notification per hydration slot.
  ///
  /// The strap buzz (WaterBuzzer) fires off the SAME [slots] list, so the two
  /// land at the same wall-clock minute — but the buzz needs a live BLE link
  /// and a live isolate, and a reminder that only arrives when the app happens
  /// to be running is not a reminder. Both fire. There is deliberately no
  /// "only notify if the strap didn't buzz" preference: nobody has felt the
  /// double yet.
  ///
  /// Copy rule: this may nudge you to LOG a drink and nothing more. The app
  /// measures no hydration, scores none, and this text may never imply either.
  Future<void> _armWaterSlots(
      NotificationService svc, Map<int, int> slots) async {
    for (final e in slots.entries) {
      await svc.scheduleDaily(
        id: e.key,
        category: NotifCategory.reminders,
        title: 'Water',
        body: 'Tap to log a glass.',
        hour: e.value ~/ 60,
        minute: e.value % 60,
        route: kRouteWater,
      );
    }
  }

  /// The daily wind-down nudge, as a repeating slot before the learned bedtime.
  ///
  /// A daily REPEAT is right here (unlike the weekly lookback's one-shot):
  /// the body names a TIME, not one week's facts, so it stays true every day.
  /// [keep] leaves the registered one, first due at [due], at its own time
  /// (see [windDownStands]).
  /// No skip-today: a user who opts in mid-evening should get TONIGHT's
  /// reminder if the slot is still ahead — `nextInstanceOf` already resolves
  /// to the next occurrence strictly after now, and same-id re-scheduling
  /// replaces rather than stacks.
  Future<void> _armWindDown(
    NotificationService svc,
    int minuteOfDay,
    double bedtimeMinOfDay, {
    required bool keep,
    int? due,
  }) async {
    // A kept one still ahead stays at its minute, with the current bedtime: an
    // alarm set after it was armed moves that.
    final fire = keep && due != null
        ? DateTime.fromMillisecondsSinceEpoch(due * 1000)
        : null;
    final fireMin =
        fire == null ? minuteOfDay : fire.hour * 60 + fire.minute;
    // A minute to spare: once its time passes, scheduling means tomorrow, and
    // would replace tonight's.
    final today = DateTime.now();
    if (!keep || minuteAhead(fireMin, today.hour * 60 + today.minute)) {
      await svc.scheduleDaily(
        id: NotificationService.idWindDown,
        category: NotifCategory.reminders,
        title: 'Wind down',
        // Settings › Vitals only: that bedtime is worked back from the sleep
        // need, so the note keeps the nudge and drops the time. Read off the
        // store: this also arms from background paths.
        body: windDownBody(bedtimeMinOfDay,
            scores: !await VitalsOnlyMode.stored()),
        hour: fireMin ~/ 60,
        minute: fireMin % 60,
        route: kRouteBreathing,
      );
    }
    final now = DateTime.now();
    final h = minuteOfDay ~/ 60;
    final m = minuteOfDay % 60;
    var at = DateTime(now.year, now.month, now.day, h, m);
    // Calendar day, not +24h: add(days: 1) lands an hour off across DST.
    if (!at.isAfter(now)) at = DateTime(now.year, now.month, now.day + 1, h, m);
    if (!keep) {
      await _noteArmed(
          NotificationService.idWindDown, at.millisecondsSinceEpoch ~/ 1000);
    }
    // Not awaited: a bridge that is off the network sits on its timeouts, and
    // the arms after this one must not wait for it.
    unawaited(hueWindDownAt(at));
  }

  /// Whether [min] comes more than a minute after [nowMin], across midnight
  /// too: within 12 hours it is ahead, further round it has passed.
  @visibleForTesting
  static bool minuteAhead(int min, int nowMin) {
    final ahead = (min - nowMin) % 1440;
    return ahead > 1 && ahead < 12 * 60;
  }

  /// Whether the registered wind-down, first due at [dueSec], must be left
  /// alone at [now]: [slotMin] has passed, so arming would start tomorrow and
  /// replace tonight's, which can still be waiting on an inexact alarm or on
  /// the later minute it was armed for. Not when that minute is now inside
  /// quiet hours, or still ahead but after [bedtimeMin], which an alarm can
  /// move earlier. The 12 hours let a slot past midnight be re-armed by day.
  @visibleForTesting
  static bool windDownStands(
      NotificationPrefs prefs, int slotMin, int? dueSec, DateTime now,
      {double? bedtimeMin}) {
    if (dueSec == null) return false;
    final past = now.hour * 60 + now.minute - slotMin;
    if (past < 0 || past >= 12 * 60) return false;
    final due = DateTime.fromMillisecondsSinceEpoch(dueSec * 1000);
    final dueMin = due.hour * 60 + due.minute;
    // Counted from the slot, so a time past midnight comes after one before it.
    final dueIn = (dueMin - slotMin) % 1440;
    if (bedtimeMin != null &&
        dueIn > past &&
        dueIn < 12 * 60 && // further round is one that is due already
        dueIn > (bedtimeMin - slotMin) % 1440) {
      return false;
    }
    return dayLabelOf(due).compareTo(dayLabelOf(now)) <= 0 &&
        !prefs.inQuietHours(dueMin);
  }

  /// The wind-down copy. Names the LEARNED bedtime, not the slot plus the
  /// offset: quiet hours can pull the slot earlier.
  static String windDownBody(double bedtimeMinOfDay, {bool scores = true}) =>
      scores
          ? 'Your bedtime is around ${_hhmm(bedtimeMinOfDay.round())}. '
              'Start slowing down.'
          : 'Time to start slowing down for the night.';

  /// How long before the learned bedtime the wind-down lands.
  static const int windDownBeforeBedMin = 45;

  /// How far inside the quiet window's edge the slot must stay clear of.
  static const int _windDownQuietMarginMin = 30;

  /// The wind-down's wall-clock minute, or null when it must not be armed.
  ///
  /// Requires BOTH the switch and a LEARNED bedtime ([bedtimeMinOfDay] from
  /// the Sleep Coach). A population fallback here would be a made-up time
  /// pretending to know this user's sleep — if the coach hasn't learned a
  /// bedtime yet, the nudge waits. (The check-in may fall back to a stated
  /// fixed time because its copy says "evening"; this one's whole content IS
  /// the time, so there is nothing honest to fall back to.)
  ///
  /// The offset wraps across midnight: a learned bedtime of 00:20 wants its
  /// wind-down at 23:35 the SAME evening, which `scheduleDaily`'s
  /// next-occurrence arithmetic delivers from a 23:35 minutes-of-day value.
  ///
  /// OS-scheduled notifications fire with no Dart running, so
  /// [NotificationPrefs.shouldFireOs] never sees one — quiet hours must be
  /// applied HERE. Same shape as the check-in: cap to half an hour before
  /// quiet opens, and refuse outright if the slot would still land inside
  /// the protected window.
  static int? windDownSlot(NotificationPrefs prefs, double? bedtimeMinOfDay) {
    if (!prefs.windDownEnabled || bedtimeMinOfDay == null) return null;
    // Wrap across midnight, staying non-negative (Dart % can go negative for
    // negative operands only when the modulus is... it cannot here — but the
    // +1440 makes the intent explicit and survives sign changes).
    final bed = bedtimeMinOfDay.round();
    var t = ((bed - windDownBeforeBedMin) % 1440 + 1440) % 1440;
    if (prefs.quietEnabled && prefs.quietStartMin > prefs.quietEndMin) {
      final cap = prefs.quietStartMin - _windDownQuietMarginMin;
      // A slot that wrapped past midnight is just as late as one at 23:50,
      // but it sorts BELOW the cap numerically. Without the second clause a
      // 00:40 bedtime got a 21:30 wind-down while a 01:00 bedtime got none at
      // all. Only when the bedtime itself sits inside the quiet window: a
      // day sleeper whose bedtime falls after quiet ends is refused below
      // rather than nudged half a day early.
      final wrappedLate = t < prefs.quietEndMin && prefs.inQuietHours(bed);
      if (t > cap || wrappedLate) t = cap;
    }
    if (prefs.inQuietHours(t)) return null;
    return t;
  }

  /// Minutes-past-midnight → the user's clock format (notification bodies).
  static String _hhmm(int minuteOfDay) => formatClockMinute(minuteOfDay);

  // ── the weekly lookback finding ─────────────────────────────────────────

  /// The Sunday the lookback armed at [now] fires on, which closes the week it
  /// may speak about.
  static String weeklyLookbackEnd(DateTime now) => dayLabelOf(DateTime(
      now.year, now.month, now.day + (recapWeekday - now.weekday) % 7));

  /// What Sunday's lookback says, or null when the week was quiet enough that
  /// NOTHING should interrupt the user. PURE over the crossday rollup's
  /// `recent[]` rows ({date, rhr, unsettled, illness, anomaly, temp}).
  ///
  /// The bar is deliberately high: most weeks must produce null. A weekly
  /// notification that fires every Sunday is the recap problem all over again
  /// — the reason the slot sat unwired for so long was that nothing honest
  /// could fill it. Priority: medical flags first (they are the sanctioned
  /// detections), then a plainly-stated resting-HR drift, then silence.
  static String? weeklyLookbackFinding(
      List<Map<String, dynamic>> recentDays,
      {String? today}) {
    // `recent[]` is the whole rollup window (90 days, oldest first) and holds
    // DERIVED days only, so its tail is whatever was last derived — after a
    // wear gap that can be weeks old. The copy says "this week", so the window
    // is the last 7 calendar days ending today, by date, never the last 7 rows.
    final end = today ?? todayLabel();
    final start = dayLabelBefore(end, 7);
    if (start == null) return null;
    final days = recentDays.where((d) {
      final date = d['date'];
      return date is String &&
          date.compareTo(start) > 0 &&
          date.compareTo(end) <= 0 &&
          d['unsettled'] != true;
    }).toList(growable: false);
    if (days.isEmpty) return null;

    // Medical flags, counted per kind. These reuse the same detectors the
    // daily health exception fires on — the weekly note only SUMMARIZES them.
    // A night counted as possible illness is not counted again as its parts,
    // the same as in the alert and the log.
    final possible = days.where(isPossibleIllness).length;
    final single = days.where((d) => !isPossibleIllness(d));
    final illness = single.where((d) => d['illness'] == true).length;
    final anomaly = days.where((d) => d['anomaly'] == true).length;
    final temp = single.where((d) => d['temp'] == true).length;
    final parts = <String>[];
    if (possible > 0) parts.add('possible illness signs ×$possible');
    if (illness > 0) parts.add('resting heart rate raised ×$illness');
    if (anomaly > 0) parts.add('unusual physiology ×$anomaly');
    if (temp > 0) parts.add('elevated skin temperature ×$temp');
    if (parts.isNotEmpty) {
      return 'This week flagged: ${parts.join(', ')}. Details live on Health.';
    }

    // Resting-HR drift across the week: mean of the last three nights vs the
    // first three. Plain arithmetic on stored nightly values, stated as such
    // — no trend test dressed up as science. Needs ≥5 settled nights with an
    // RHR on both ends, which is also what keeps this silent most weeks.
    final rhrs = [
      for (final d in days)
        if (d['rhr'] is num) (d['rhr'] as num).toDouble(),
    ];
    if (rhrs.length >= 5) {
      double mean(List<double> xs) => xs.reduce((a, b) => a + b) / xs.length;
      final early = mean(rhrs.sublist(0, 3));
      final late = mean(rhrs.sublist(rhrs.length - 3));
      final delta = late - early;
      if (delta >= 3) {
        return 'Resting heart rate ran about ${delta.round()} bpm higher '
            'late in the week than early.';
      }
      if (delta <= -3) {
        return 'Resting heart rate ran about ${(-delta).round()} bpm lower '
            'late in the week than early.';
      }
    }
    return null;
  }

  Future<void> _armWeeklyLookback(
      NotificationService svc, String finding) async {
    await svc.scheduleOnce(
      id: NotificationService.idWeeklyRecap,
      category: NotifCategory.reminders,
      title: 'Your week in review',
      body: finding,
      at: svc.nextWeeklyInstant(recapWeekday, recapHour, recapMinute),
      // A week of sleep, strain and recovery lives on Health.
      route: kRouteRecap,
    );
  }

  // Default waking window when quiet hours are off (so we never buzz at 3am).
  static const int _waterDayStartMin = 8 * 60; // 08:00
  static const int _waterDayEndMin = 22 * 60; // 22:00

  /// The wall-clock fire times (minutes-from-midnight, ascending) for the water
  /// reminder — one per slot across the waking window, spaced by the (clamped)
  /// interval, capped at [NotificationService.maxWaterSlots]. Empty when the
  /// reminder is off. PURE, and the ONE source both consumers read: the
  /// strap-buzz timer in AppState and [_armWaterSlots] above. That is the whole
  /// reason the buzz and the notification cannot drift apart.
  ///
  /// Gated on `waterEnabled` alone, not on `remindersEnabled` — that switch is
  /// the weekly lookback's off switch, and hanging the buzz off it is how this
  /// shipped once already with no reachable way to turn it on.
  static List<int> waterSlotMinutes(NotificationPrefs prefs) {
    if (!prefs.waterEnabled) return const [];

    final interval = prefs.waterIntervalMin.clamp(
        NotificationPrefs.waterIntervalMinAllowed,
        NotificationPrefs.waterIntervalMaxAllowed);

    // Waking window = outside quiet hours when enabled, else the daytime default.
    // quietEnd is wake-up; quietStart is bedtime. Fall back to 08:00–22:00 if the
    // window is degenerate (start <= end, or quiet hours disabled).
    var startMin = _waterDayStartMin, endMin = _waterDayEndMin;
    if (prefs.quietEnabled && prefs.quietStartMin > prefs.quietEndMin) {
      startMin = prefs.quietEndMin; // wake
      endMin = prefs.quietStartMin; // bed
    }
    if (endMin - startMin < interval) {
      // Window too short for even one spaced slot — fire once mid-window.
      startMin = (startMin + endMin) ~/ 2;
      endMin = startMin + 1;
    }

    final slots = <int>[];
    for (var t = startMin;
        t < endMin && slots.length < NotificationService.maxWaterSlots;
        t += interval) {
      // a same-day quiet window (e.g. 08:00-16:00) falls back to the default
      // daytime window above, so drop slots that land inside it.
      if (!prefs.inQuietHours(t)) slots.add(t);
    }
    return slots;
  }

  // ── the daily check-in ──────────────────────────────────────────────────
  //
  // ONE prompt for the whole self-report, not one per field. Mood, energy,
  // stress, soreness and sleep quality are all written on the same screen, so
  // five prompts would be five interruptions for one minute of typing.

  /// Fixed fallback time when nothing has learned a bedtime yet: 20:30. Late
  /// enough that the day is over, early enough to be well clear of the default
  /// quiet window.
  static const int checkInFallbackMin = 20 * 60 + 30;

  /// How long before the recommended bedtime the check-in lands.
  static const int checkInBeforeBedMin = 60;

  /// Never before this — a "how was today?" at teatime is asking about a day
  /// that has not happened.
  static const int checkInEarliestMin = 17 * 60;

  /// Whether the day's self-report is already written, from
  /// `journal_metric` for that day.
  ///
  /// RATINGS only. Water and caffeine are logged as they happen and say
  /// nothing about whether the day has been reflected on; mood, energy, stress,
  /// soreness and sleep quality are the answer the prompt is asking for. A
  /// single one of them is enough — the screen is one screen, and someone who
  /// filled in mood and stopped has been asked.
  static bool checkInDone(Map<String, JournalMetricValue> todayMetrics) {
    for (final f in kJournalFields) {
      if (f.isRating && todayMetrics.containsKey(f.key)) return true;
    }
    return false;
  }

  /// The check-in's wall-clock minute, or null when it must not be armed.
  ///
  /// TIMED OFF THE PERSON where the data supports it: an hour before the
  /// bedtime the Sleep Coach learned from their own nights, so a late
  /// chronotype is not asked about their day at what is, for them, mid-evening.
  /// [bedtimeMinOfDay] null (no recommendation yet) falls back to a fixed
  /// [checkInFallbackMin], stated rather than pretended.
  ///
  /// The window is then bounded on both sides. Quiet hours do not gate an OS
  /// schedule — the OS fires it with no Dart running — so the ceiling is
  /// applied HERE instead: half an hour before the quiet window opens, and
  /// never after it. A 01:00 bedtime must not produce a midnight prompt.
  static int? checkInMinute(NotificationPrefs prefs, double? bedtimeMinOfDay) {
    if (!prefs.checkInEnabled) return null;
    var t = checkInFallbackMin;
    if (bedtimeMinOfDay != null) {
      // The learned bedtime is a minute-of-day in [0, 1440), so a 00:30
      // bedtime arrives as 30, not 1470. Unwrapped, that went negative,
      // slipped under the quiet-hours ceiling and was raised to the 17:00
      // floor: the latest sleepers got the earliest prompt. A slot that
      // wraps into the small hours belongs to tonight, so it is carried past
      // midnight and lets the ceilings below pull it back.
      t = (bedtimeMinOfDay.round() - checkInBeforeBedMin) % (24 * 60);
      if (t < 12 * 60) t += 24 * 60;
    }
    if (prefs.quietEnabled && prefs.quietStartMin > prefs.quietEndMin) {
      final cap = prefs.quietStartMin - 30;
      if (t > cap) t = cap;
    }
    // Never past midnight either: tomorrow's 00:30 is not "how was today?".
    if (t >= 24 * 60) t = 24 * 60 - 1;
    if (t < checkInEarliestMin) t = checkInEarliestMin;
    // A degenerate quiet window (one that swallows the whole evening) leaves
    // nowhere honest to put this. Nothing is armed rather than something at
    // a time the user has already said not to interrupt.
    if (prefs.inQuietHours(t) || t >= 24 * 60) return null;
    return t;
  }

  /// [checkInMinute] as the instant to arm, with the "already answered" rule
  /// applied.
  ///
  /// Today's instance only while it is still ahead and today is unwritten;
  /// otherwise tomorrow's. A day written at 19:00 for a 20:30 slot skips
  /// tonight but still arms tomorrow — the prompt is re-armed on every
  /// foreground pass, but a user who does not open the app tomorrow would
  /// otherwise never be asked again.
  static DateTime? checkInSlot(
    NotificationPrefs prefs,
    double? bedtimeMinOfDay, {
    required bool doneToday,
    required DateTime now,
  }) {
    final t = checkInMinute(prefs, bedtimeMinOfDay);
    if (t == null) return null;
    final today = !doneToday && t > now.hour * 60 + now.minute;
    return DateTime(
        now.year, now.month, now.day + (today ? 0 : 1), t ~/ 60, t % 60);
  }

  /// When the "time to move" one-shot fires for movement seen at [now]: two
  /// hours on, or null when that lands outside the day or inside quiet hours.
  /// The OS fires it with no Dart running, so [NotificationPrefs.shouldFireOs]
  /// never sees it — quiet hours are applied here, as for [windDownSlot].
  static DateTime? stillnessNudgeAt(NotificationPrefs prefs, DateTime now) {
    final at = now.add(const Duration(hours: 2));
    if (at.hour < 9 || at.hour >= 21) return null; // outside daytime
    if (prefs.inQuietHours(at.hour * 60 + at.minute)) return null;
    return at;
  }

  // ── medication ──────────────────────────────────────────────────────────

  /// How far ahead doses are armed. Three days rather than one because these
  /// are one-shots: nothing re-arms them while the app is closed, and a
  /// weekend without opening the app should not silently drop a prescription.
  /// Not more, because a slot armed days out cannot know it was taken early.
  ///
  /// A medication with NO dose in those days gets its next single one armed,
  /// up to a week out: a once-a-week dose would otherwise be missed by anyone
  /// who did not open the app in the days before it.
  static const int medHorizonDays = 3;

  /// The doses to arm: every slot still UPCOMING across [medHorizonDays], then
  /// the next dose of any medication with none there, soonest first, capped at
  /// [NotificationService.maxMedSlots].
  ///
  /// `DoseState.upcoming` is the whole rule-4 answer and it is already
  /// computed by [slotsForDay]: a dose marked taken, a dose deliberately
  /// skipped, and a slot that has already passed are all something other than
  /// upcoming, and none of them is armed. [dosesToday] only covers today
  /// because that is the only day a dose can already have been recorded for.
  static List<MedSlot> medPromptSlots(
    NotificationPrefs prefs,
    List<MedDef> defs,
    Map<String, Map<int, Map<String, Object?>>> dosesToday, {
    DateTime? now,
  }) {
    if (!prefs.medsEnabled || defs.isEmpty) return const [];
    final at = now ?? DateTime.now();
    final out = <MedSlot>[];
    final covered = <String>{};
    // Through the same weekday next week: today's own dose may be done.
    for (var d = 0; d <= 7; d++) {
      final day = dayLabelOf(DateTime(at.year, at.month, at.day + d));
      for (final s in slotsForDay(defs, day, d == 0 ? dosesToday : const {},
          now: at)) {
        if (s.state != DoseState.upcoming || !s.remind) continue;
        // Upcoming is minute-granular (the due minute still counts), but the
        // one-shot is armed at HH:MM:00, which may already be seconds past.
        final due = medSlotInstant(s);
        if (due == null || !due.isAfter(at)) continue;
        if (!covered.add(s.def.key) && d >= medHorizonDays) continue;
        // Two pills at 08:00 are ONE interruption. The list is in time order,
        // so an instant equal to the last kept one is the same moment — and
        // the notification names nothing anyway, so a second copy of it would
        // carry no extra information and burn an id from the band.
        if (out.isNotEmpty &&
            out.last.date == s.date &&
            out.last.slotMin == s.slotMin) {
          continue;
        }
        out.add(s);
        if (out.length >= NotificationService.maxMedSlots) return out;
      }
    }
    return out;
  }

  /// What a pass does with the medication band, given [armed] (id to due
  /// epoch second, from the last pass).
  ///
  /// `keep`: ids whose dose came due earlier today and is neither taken nor
  /// skipped. Shown, or still waiting on an inexact alarm, either way the
  /// reminder is owed. `arm`: the upcoming slots, on the ids that are left, so
  /// the next dose never overwrites one of those.
  static ({Set<int> keep, Map<int, MedSlot> arm}) medBandPlan(
    NotificationPrefs prefs,
    List<MedDef> defs,
    Map<String, Map<int, Map<String, Object?>>> dosesToday,
    Map<int, int> armed, {
    required DateTime now,
  }) {
    final upcoming = medPromptSlots(prefs, defs, dosesToday, now: now);
    final nowSec = now.millisecondsSinceEpoch ~/ 1000;
    final owed = <int>{
      if (prefs.medsEnabled)
        for (final s in slotsForDay(defs, dayLabelOf(now), dosesToday, now: now))
          if (s.remind &&
              s.state != DoseState.taken &&
              s.state != DoseState.skipped)
            medSlotInstant(s)!.millisecondsSinceEpoch ~/ 1000,
    };
    final keep = {
      for (final e in armed.entries)
        if (e.value <= nowSec && owed.contains(e.value)) e.key,
    };
    final free = [
      for (var i = 0; i < NotificationService.maxMedSlots; i++)
        if (!keep.contains(NotificationService.idMedsBase + i))
          NotificationService.idMedsBase + i,
    ];
    return (keep: keep, arm: Map.fromIterables(
        free.take(upcoming.length), upcoming.take(free.length)));
  }

  /// Whether a registration's time already came today. Yesterday's is stale;
  /// one with no recorded time may be today's, so it counts.
  @visibleForTesting
  static bool firedToday(int? dueSec, DateTime now) {
    if (dueSec == null) return true;
    final due = DateTime.fromMillisecondsSinceEpoch(dueSec * 1000);
    return !due.isAfter(now) && dayLabelOf(due) == dayLabelOf(now);
  }

  /// [firedToday] for the check-in, once today's minute has passed. After it
  /// fires, the next pass arms tomorrow's under the same id, so a time on a
  /// later day means today's card may still be up, unanswered.
  @visibleForTesting
  static bool checkInCameToday(int? dueSec, DateTime now) =>
      firedToday(dueSec, now) ||
      dayLabelOf(DateTime.fromMillisecondsSinceEpoch(dueSec! * 1000))
              .compareTo(dayLabelOf(now)) >
          0;

  /// Notification id to due epoch second: the medication band, the
  /// hydration band, the wind-down, the check-in and the evening sweep. Named for the first
  /// of them.
  static const String _armedPref = 'med_slot_armed';

  /// Record that [id] is registered for [dueSec], or with null that it is not.
  Future<void> _noteArmed(int id, int? dueSec) async {
    final all = {...await _readArmed()}..remove(id);
    if (dueSec != null) all[id] = dueSec;
    await _writeArmed(all);
  }

  Future<Map<int, int>> _readArmed() async {
    try {
      final p = await SharedPreferences.getInstance();
      return {
        for (final e in p.getStringList(_armedPref) ?? const <String>[])
          if (e.split(':') case [final id, final due])
            int.parse(id): int.parse(due),
      };
    } catch (_) {
      return const {};
    }
  }

  Future<void> _writeArmed(Map<int, int> armed) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setStringList(_armedPref,
          [for (final e in armed.entries) '${e.key}:${e.value}']);
    } catch (_) {/* the next pass then keeps nothing, as before */}
  }

  /// The habit band's own record, `id:due epoch second:habit key`. The key is
  /// needed because two habits can share a time and only one be ticked.
  static const String _armedHabitsPref = 'habit_slot_armed';

  Future<Map<int, ({String key, DateTime at})>> _readArmedHabits() async {
    try {
      final p = await SharedPreferences.getInstance();
      return {
        for (final e in p.getStringList(_armedHabitsPref) ?? const <String>[])
          if (e.split(':') case [final id, final due, ...final key])
            int.parse(id): (
              key: key.join(':'),
              at: DateTime.fromMillisecondsSinceEpoch(int.parse(due) * 1000),
            ),
      };
    } catch (_) {
      return const {};
    }
  }

  Future<void> _writeArmedHabits(
      Map<int, ({String key, DateTime at})> armed) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setStringList(_armedHabitsPref, [
        for (final e in armed.entries)
          '${e.key}:${e.value.at.millisecondsSinceEpoch ~/ 1000}:${e.value.key}',
      ]);
    } catch (_) {/* the next pass then keeps nothing, as before */}
  }

  /// The absolute instant [s] is due, or null when its day cannot be resolved.
  ///
  /// Built as a calendar `DateTime(y, m, d, hour, minute)`, not
  /// `localDayStartSec + slotMin*60` — the latter treats every day as a
  /// uniform 86400s of elapsed time, which is wrong on a DST transition day
  /// (see `day_label.dart`'s `localDayEndSec` for the same class of bug).
  static DateTime? medSlotInstant(MedSlot s) {
    final parts = s.date.split('-');
    if (parts.length != 3) return null;
    final y = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    final d = int.tryParse(parts[2]);
    if (y == null || m == null || d == null) return null;
    return DateTime(y, m, d, 0, s.slotMin);
  }

  /// Whether an AI slot at [slotMin] should be armed by a pass running at
  /// [nowMin] (both local minutes of day). Every armed slot is a ONE-SHOT at
  /// the next occurrence of its time.
  ///
  /// The nightly sweep is armed only when its slot is still ahead TODAY. A
  /// daily REPEAT would re-announce tonight's finding every night for the life
  /// of the install, because the body is a fact about one specific day, and a
  /// one-shot that rolled over to tomorrow would announce today's finding
  /// about a day it did not happen on. Nothing is armed instead — this re-runs
  /// on the next foreground pass, which is where the finding is recomputed.
  ///
  /// The morning briefing is armed for TODAY's occurrence only: while its
  /// slot is still ahead, or inside the late-fire grace window just past it.
  /// A pass later in the day must NOT arm tomorrow — tomorrow's readiness is
  /// established by tomorrow's own pass, and arming ahead would let the OS
  /// fire a briefing whose overnight data never arrived. (Before the
  /// last-night-data gate, rolling to tomorrow was the fix for a user whose
  /// last foreground pass came after the slot; the data gate makes that safe
  /// to drop.)
  @visibleForTesting
  static bool aiSlotArmable(int id, int slotMin, int nowMin) {
    if (id == NotificationService.idMorningBrief) {
      return slotMin > nowMin || nowMin < slotMin + morningBriefLateGraceMin;
    }
    return slotMin > nowMin;
  }

  /// How long after its slot the morning briefing may still fire "late"
  /// instead of rolling to tomorrow — see [morningBriefLateFire]. Covers the
  /// pass that runs when the morning sync lands just after the slot time.
  static const int morningBriefLateGraceMin = 3 * 60;

  /// When a morning-briefing pass at [now] finds the slot already past today,
  /// the instant to fire at instead of rolling to tomorrow: [now] + 2 min,
  /// but only within [morningBriefLateGraceMin] of the slot. Beyond that the
  /// briefing is tomorrow's — announcing last night at 14:00 is the recap
  /// problem all over again. Null means "roll to tomorrow" as before.
  ///
  /// Only reachable when the slot was armed at all, i.e. last-night data was
  /// already there — this never fires a briefing the data cannot back.
  @visibleForTesting
  static DateTime? morningBriefLateFire(int slotMin, DateTime now) {
    final nowMin = now.hour * 60 + now.minute;
    if (slotMin <= nowMin && nowMin < slotMin + morningBriefLateGraceMin) {
      return now.add(const Duration(minutes: 2));
    }
    return null;
  }

  /// Re-assert the three AI slots (morning briefing, nightly sweep, pre-sleep
  /// journal prompt).
  ///
  /// The nightly sweep earns the interruption the same way the weekly
  /// lookback does — [sweepHeadline] is a finding that already exists,
  /// computed on-device before this is called, and it IS the notification's
  /// body. The morning briefing is armed for a BYOK user with the switch on
  /// AND last night's data actually present ([lastNightDataReady] — a briefing
  /// announced before the band has synced is a promise the deep link cannot
  /// keep); its slot follows the typical wake when that is known
  /// ([typicalWakeMinOfDay]). Its body is static. The journal prompt is a
  /// nudge with no finding behind it; [aiReminderPlan] still describes it (it
  /// is the plan, not the policy) and [NotificationService.maySchedule] still
  /// refuses it, quietly, right here.
  ///
  /// The evening and journal cancels stay unconditional: they are what clears
  /// yesterday's slot when today has nothing to say, and what clears whatever
  /// an older build left. The morning cancel is the exception — see below.
  ///
  /// Dedupe-key prefix for "today's morning-briefing occurrence is armed (or
  /// was delivered)". Date-prefixed like the emit path's fired keys, so
  /// tomorrow is a fresh key and the store prunes itself.
  static const String morningBriefAnnouncedPrefix = 'morning_brief_announced:';

  /// Dedupe-key prefix for "the morning slot armed for this minute today".
  /// `<prefix><date>:<minute>`. Only ONE slot is current at a time, so a
  /// replacement releases every slot key of the day — a stale key for an
  /// earlier minute would otherwise read as "armed for the current slot" when
  /// the user moves the time A to B and back to A, and preserve B's pending post.
  static const String morningBriefSlotPrefix = 'morning_brief_slot:';

  /// What a pass does with the morning briefing, given what it can see. Pure so
  /// the failure-mode rules are testable without the OS scheduler.
  ///
  /// [pendingKnown] false means the pending query FAILED. Then an
  /// already-announced day is left alone: with the post's state unknown it may
  /// already have been delivered, and replacing it would announce a second
  /// time. The next pass with a readable pending list picks up a moved slot.
  static MorningBriefAction morningBriefAction({
    required bool slotPlanned,
    required bool announced,
    required bool pendingKnown,
    required bool hasPending,
    required bool slotArmed,
  }) {
    if (!slotPlanned) return MorningBriefAction.cancel;
    if (announced && (!pendingKnown || !hasPending || slotArmed)) {
      return MorningBriefAction.preserve;
    }
    return MorningBriefAction.rearm;
  }

  /// Public entry point — serialized through [_synchronized] exactly like
  /// [scheduleStandingReminders]: the guard read, the cancels, the registration
  /// and the guard write must run as ONE critical section, or two overlapping
  /// passes (foreground resume racing a sync-completion callback) can both read
  /// "not announced", one cancel the other's pending registration, and leave
  /// the day without a briefing.
  Future<void> scheduleAiReminders(
    NotificationPrefs prefs,
    AiPrefs ai, {
    required bool aiConfigured,
    required bool lastNightDataReady,
    double? bedtimeMinOfDay,
    double? typicalWakeMinOfDay,
    required bool journalDoneToday,
    String? sweepHeadline,
  }) =>
      _synchronized(() => _scheduleAiReminders(
            prefs,
            ai,
            aiConfigured: aiConfigured,
            lastNightDataReady: lastNightDataReady,
            bedtimeMinOfDay: bedtimeMinOfDay,
            typicalWakeMinOfDay: typicalWakeMinOfDay,
            journalDoneToday: journalDoneToday,
            sweepHeadline: sweepHeadline,
          ));

  Future<void> _scheduleAiReminders(
    NotificationPrefs prefs,
    AiPrefs ai, {
    required bool aiConfigured,
    required bool lastNightDataReady,
    double? bedtimeMinOfDay,
    double? typicalWakeMinOfDay,
    required bool journalDoneToday,
    String? sweepHeadline,
  }) async {
    final svc = NotificationService.instance;
    final scores = !await VitalsOnlyMode.stored();
    final plan = aiReminderPlan(
      ai,
      remindersEnabled: prefs.remindersEnabled,
      aiConfigured: aiConfigured,
      lastNightDataReady: lastNightDataReady,
      bedtimeMinOfDay: bedtimeMinOfDay,
      typicalWakeMinOfDay: typicalWakeMinOfDay,
      journalDoneToday: journalDoneToday,
      sweepHeadline: sweepHeadline,
      scores: scores,
      quiet: prefs,
    ).where((s) => NotificationService.maySchedule(s.id)).toList();
    AiReminderSlot? morningSlot;
    for (final s in plan) {
      if (s.id == NotificationService.idMorningBrief) morningSlot = s;
    }
    await svc.ensureTimezone();
    final today = todayLabel(DateTime.now());
    // A morning occurrence already announced today must not be re-armed by a
    // later pass: re-showing the OS id only replaces a pending post, and a
    // one-shot that already fired is gone from the pending list, so without
    // this persistent guard every pass inside the grace window would schedule
    // another alert for the same day.
    final announcedKey = '$morningBriefAnnouncedPrefix$today';
    final morningAnnounced =
        await const FiredKeyStore().hasFired(announcedKey);
    // Pending vs delivered: a one-shot that already fired is no longer pending.
    // A FAILED query (null) is an unknown state — assume pending, so it is
    // never read as "not pending" (which would suppress the briefing) nor as
    // "delivered".
    final pending = await svc.pendingIds();
    final pendingKnown = pending != null;
    final hasPendingMorning =
        pending?.contains(NotificationService.idMorningBrief) ?? true;
    // The slot minute is encoded in the fired-store key (not a separate prefs
    // int), so a changed requested time (user setting or wake-derived)
    // replaces the pending one instead of being preserved by the anti-repeat
    // guard. Date-prefixed like the announced key, so the store prunes itself.
    final slotMin =
        morningSlot == null ? null : morningSlot.hour * 60 + morningSlot.minute;
    final slotDayPrefix = '$morningBriefSlotPrefix$today:';
    // The content mode is part of the identity too: a pending post armed with
    // recovery wording must be replaced once Vitals only turns on, not
    // preserved because its minute still matches.
    final slotKey = slotMin == null
        ? null
        : '$slotDayPrefix$slotMin${scores ? '' : ':vitals'}';
    final slotArmed =
        slotKey == null ? false : await const FiredKeyStore().hasFired(slotKey);
    var morningPreserved = false;
    final action = morningBriefAction(
      slotPlanned: morningSlot != null,
      announced: morningAnnounced,
      pendingKnown: pendingKnown,
      hasPending: hasPendingMorning,
      slotArmed: slotArmed,
    );
    if (action == MorningBriefAction.cancel) {
      // Not armed by this pass (switch off, no data, quiet hours): cancel any
      // pending one — a disabled preference wins over the anti-repeat guard —
      // but release the announced key ONLY when that registration was still
      // undelivered (pending). If the occurrence already fired (no longer
      // pending), the guard stays, so a re-enable inside the grace window
      // cannot alert a second time; and if nothing was ever armed there is no
      // key to release anyway.
      // A failed cancel leaves the stale alert armed — then the announced key
      // must NOT be released (the registration may still be pending).
      final cancelled = await svc.cancel(NotificationService.idMorningBrief);
      if (cancelled && pendingKnown && hasPendingMorning) {
        await const FiredKeyStore().release(announcedKey);
        await const FiredKeyStore().releasePrefix(slotDayPrefix);
      }
    } else if (action == MorningBriefAction.preserve) {
      // Delivery is read off the PREVIOUSLY armed occurrence, not the new plan
      // slot: announced + no longer pending means it already fired — that guard
      // stays even if the user moves the slot later today. Announced + still
      // pending + armed for the current plan slot means preserve the pending
      // one. Neither is cancelled nor re-armed.
      morningPreserved = true;
    } else {
      // Re-arm below: fresh arm, or replacing an undelivered pending whose slot
      // no longer matches the plan. Clear the guard when cancelling an
      // undelivered registration, and record it again ONLY if the replacement
      // registration succeeds — a failed replacement must stay retryable.
      // (If the cancel itself failed, the pending post is still there; the
      // re-arm below replaces it by id, so arming is still safe.)
      final cancelled = await svc.cancel(NotificationService.idMorningBrief);
      if (cancelled && morningAnnounced && pendingKnown && hasPendingMorning) {
        await const FiredKeyStore().release(announcedKey);
        // The old slot's key goes with it: only the slot armed below is current.
        await const FiredKeyStore().releasePrefix(slotDayPrefix);
      }
    }
    // Past its slot today and still planned: shown, or late on an inexact
    // alarm. Nothing below re-arms it, so cancelling would lose it.
    final sweepNow = DateTime.now();
    final sweepDue = (await _readArmed())[NotificationService.idEveningBrief];
    final sweepPast = firedToday(sweepDue, sweepNow) &&
        plan.any((s) =>
            s.id == NotificationService.idEveningBrief &&
            s.hour * 60 + s.minute <= sweepNow.hour * 60 + sweepNow.minute);
    if (!sweepPast) await svc.cancel(NotificationService.idEveningBrief);
    await svc.cancel(NotificationService.idJournalLog);
    if (plan.isEmpty) return;
    // Read the clock after the LAST await (guard reads, pending query, cancels)
    // so the armability check, the late-fire window and the occurrence
    // resolution all use one instant: a pass that captured `now` at 07:59:59
    // must not arm tomorrow's occurrence with today's readiness.
    final now = DateTime.now();
    final nowMin = now.hour * 60 + now.minute;
    for (final s in plan) {
      final slotMin = s.hour * 60 + s.minute;
      if (!aiSlotArmable(s.id, slotMin, nowMin)) continue;
      if (s.id == NotificationService.idMorningBrief && morningPreserved) {
        continue;
      }
      var at = svc.nextDailyInstant(s.hour, s.minute, now: now);
      if (s.id == NotificationService.idMorningBrief) {
        final late = morningBriefLateFire(slotMin, now);
        if (late != null) {
          // The plan checked the SLOT against quiet hours, but the late-fire
          // instant is a different minute — check it itself, and never arm a
          // catch-up that lands inside the protected window.
          if (prefs.inQuietHours(late.hour * 60 + late.minute)) continue;
          at = late;
        }
      }
      // One-shot slot: a handled day (journal already logged) arms tomorrow's.
      if (s.skipToday) {
        final t = tz.TZDateTime.from(at, tz.local);
        final n = tz.TZDateTime.from(now, tz.local);
        if (t.year == n.year && t.month == n.month && t.day == n.day) {
          at = tz.TZDateTime(t.location, t.year, t.month, t.day + 1, t.hour, t.minute);
        }
      }
      final armed = await svc.scheduleOnce(
        id: s.id,
        category: NotifCategory.reminders,
        title: s.title,
        body: s.body,
        at: at,
        route: s.route,
      );
      if (armed && s.id == NotificationService.idEveningBrief) {
        await _noteArmed(s.id, at.millisecondsSinceEpoch ~/ 1000);
      }
      // Record the daily guard only when the OS actually accepted the
      // registration — a denied permission or a failed zonedSchedule must not
      // suppress the briefing for the rest of the day.
      if (armed && s.id == NotificationService.idMorningBrief) {
        await const FiredKeyStore().recordFired(announcedKey);
        // Replace the day's slot keys even if the preceding cancel failed —
        // only the slot armed here is current; a stale slot key would make a
        // later change back to the old time preserve the wrong pending post.
        await const FiredKeyStore().replaceUnderPrefix(slotDayPrefix, slotKey!);
      }
    }
  }
}

/// See [NotificationCenter.morningBriefAction].
enum MorningBriefAction { cancel, preserve, rearm }

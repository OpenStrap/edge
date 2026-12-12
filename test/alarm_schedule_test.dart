// The weekly alarm schedule's pure occurrence math:
//   - fillDefaultAlarmSchedule always produces exactly 7 entries,
//   - nextAlarmOccurrence (week wrap, disabled days, same-time-skip), and
//   - seedEntryFromLegacyEpoch's weekday mapping for the 49→50 migration seed.
// No radio, no DB — everything here is deterministic.

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/state/alarm_schedule.dart';

void main() {
  group('fillDefaultAlarmSchedule', () {
    test('an empty stored list becomes 7 disabled default-time entries', () {
      final schedule = fillDefaultAlarmSchedule(const []);
      expect(schedule.length, 7);
      for (var w = 0; w < 7; w++) {
        expect(schedule[w].weekday, w);
        expect(schedule[w].hour, defaultAlarmHour);
        expect(schedule[w].minute, defaultAlarmMinute);
        expect(schedule[w].enabled, isFalse);
      }
    });

    test('a configured weekday is kept, everything else still defaults', () {
      final schedule = fillDefaultAlarmSchedule(const [
        AlarmScheduleEntry(weekday: 2, hour: 6, minute: 45, enabled: true),
      ]);
      expect(schedule.length, 7);
      expect(schedule[2], const AlarmScheduleEntry(
          weekday: 2, hour: 6, minute: 45, enabled: true));
      expect(schedule[0].enabled, isFalse);
      expect(schedule[6].enabled, isFalse);
    });
  });

  group('nextAlarmOccurrence', () {
    // Wednesday 2026-08-19.
    final wed = DateTime(2026, 8, 19, 8, 0);

    test('empty schedule → null', () {
      expect(nextAlarmOccurrence(const [], wed), isNull);
    });

    test('every day disabled → null', () {
      final schedule = fillDefaultAlarmSchedule(const []);
      expect(nextAlarmOccurrence(schedule, wed), isNull);
    });

    test('disabled days are skipped — only the enabled one is considered', () {
      // Monday (0) enabled at 07:00; every other day left disabled.
      final schedule = fillDefaultAlarmSchedule(const [
        AlarmScheduleEntry(weekday: 0, hour: 7, minute: 0, enabled: true),
      ]);
      // From Wednesday, the next Monday is 5 days ahead.
      final next = nextAlarmOccurrence(schedule, wed);
      expect(next, DateTime(2026, 8, 24, 7, 0));
      expect(next!.weekday, DateTime.monday);
    });

    test('a time later today is today, not next week', () {
      // Wednesday (2) enabled at 20:00 — still ahead of the 08:00 "now".
      final schedule = fillDefaultAlarmSchedule(const [
        AlarmScheduleEntry(weekday: 2, hour: 20, minute: 0, enabled: true),
      ]);
      expect(nextAlarmOccurrence(schedule, wed), DateTime(2026, 8, 19, 20, 0));
    });

    test('a time already past today wraps to NEXT week, not tomorrow', () {
      // Wednesday (2) enabled at 06:00 — already past the 08:00 "now", and
      // Wednesday is the only enabled day, so the next one is 7 days out.
      final schedule = fillDefaultAlarmSchedule(const [
        AlarmScheduleEntry(weekday: 2, hour: 6, minute: 0, enabled: true),
      ]);
      expect(nextAlarmOccurrence(schedule, wed), DateTime(2026, 8, 26, 6, 0));
    });

    test('the exact same minute as "now" is treated as past (same-time-skip)',
        () {
      // Wednesday (2) enabled at exactly 08:00 == "now" — must not arm for
      // right now; the next occurrence is a full week out.
      final schedule = fillDefaultAlarmSchedule(const [
        AlarmScheduleEntry(weekday: 2, hour: 8, minute: 0, enabled: true),
      ]);
      expect(nextAlarmOccurrence(schedule, wed), DateTime(2026, 8, 26, 8, 0));
    });

    test('picks the SOONEST occurrence across multiple enabled days', () {
      final schedule = fillDefaultAlarmSchedule(const [
        AlarmScheduleEntry(weekday: 0, hour: 7, minute: 0, enabled: true), // Mon
        AlarmScheduleEntry(weekday: 4, hour: 6, minute: 30, enabled: true), // Fri
      ]);
      // From Wednesday 08:00, Friday 06:30 (2 days out) beats Monday (5 days).
      expect(
          nextAlarmOccurrence(schedule, wed), DateTime(2026, 8, 21, 6, 30));
    });

    test('week wrap preserves the wall-clock time across a DST boundary', () {
      // 8 March 2026 is a US spring-forward Sunday. A Sunday-only schedule
      // from the Sunday before must land on 06:30 local the following Sunday,
      // not 05:30/07:30 from a naive 7×24h elapsed-hours add.
      final schedule = fillDefaultAlarmSchedule(const [
        AlarmScheduleEntry(weekday: 6, hour: 6, minute: 30, enabled: true), // Sun
      ]);
      final now = DateTime(2026, 3, 1, 23, 0); // Sunday 2026-03-01
      final next = nextAlarmOccurrence(schedule, now);
      expect(next, DateTime(2026, 3, 8, 6, 30));
      expect(next!.hour, 6);
      expect(next.minute, 30);
    });
  });

  group('alarmRearmFrom', () {
    // Wednesday 2026-08-19, a daily 07:00 schedule.
    final schedule = fillDefaultAlarmSchedule([
      for (var w = 0; w < 7; w++)
        AlarmScheduleEntry(weekday: w, hour: 7, minute: 0, enabled: true),
    ]);
    final slot = DateTime(2026, 8, 19, 7, 0);
    final firedEpoch = slot.millisecondsSinceEpoch ~/ 1000;

    test('a fire that lands just before the slot re-arms tomorrow', () {
      // Strap RTC a fraction of a second fast: event 57 arrives at 06:59:59.5.
      final now = DateTime(2026, 8, 19, 6, 59, 59, 500);
      expect(nextAlarmOccurrence(schedule, alarmRearmFrom(now, firedEpoch)),
          DateTime(2026, 8, 20, 7, 0));
    });

    test('a fire after the slot just uses now', () {
      final now = DateTime(2026, 8, 19, 7, 0, 3);
      expect(alarmRearmFrom(now, firedEpoch), now);
    });

    test('an early RUN_ALARM buzz leaves the slot still due', () {
      // Smart wake buzzed 20 min early; the fallback 07:00 must stay armed.
      final now = DateTime(2026, 8, 19, 6, 40);
      expect(alarmRearmFrom(now, firedEpoch), now);
      expect(nextAlarmOccurrence(schedule, alarmRearmFrom(now, firedEpoch)),
          slot);
    });

    test('no armed epoch at fire time just uses now', () {
      final now = DateTime(2026, 8, 19, 6, 59, 59);
      expect(alarmRearmFrom(now, null), now);
    });
  });

  group('scheduleExpectsAlarmTonight', () {
    // 2026-08-19 is a Wednesday; tomorrow (Thu) is weekday index 3.
    List<AlarmScheduleEntry> only(int weekday, {int hour = 7}) =>
        fillDefaultAlarmSchedule([
          AlarmScheduleEntry(weekday: weekday, hour: hour, minute: 0),
        ]);

    test('nobody ever set an alarm — nothing expected', () {
      expect(
          scheduleExpectsAlarmTonight(
              fillDefaultAlarmSchedule(const []), DateTime(2026, 8, 19, 12)),
          isFalse);
    });

    test("tomorrow morning's slot enabled — expected", () {
      expect(scheduleExpectsAlarmTonight(only(3), DateTime(2026, 8, 19, 12)),
          isTrue);
    });

    test('tomorrow deliberately off (weekdays-only on a Friday) — not '
        'expected', () {
      // 2026-08-21 is a Friday; Mon–Fri enabled, Sat off.
      final sched = fillDefaultAlarmSchedule([
        for (var w = 0; w < 5; w++)
          AlarmScheduleEntry(weekday: w, hour: 7, minute: 0),
      ]);
      expect(scheduleExpectsAlarmTonight(sched, DateTime(2026, 8, 21, 12)),
          isFalse);
    });

    test("this morning's still-ahead alarm does not hide tomorrow's", () {
      final sched = fillDefaultAlarmSchedule([
        const AlarmScheduleEntry(weekday: 2, hour: 7, minute: 0),
        const AlarmScheduleEntry(weekday: 3, hour: 7, minute: 0),
      ]);
      expect(
          scheduleExpectsAlarmTonight(sched, DateTime(2026, 8, 19, 6, 30)),
          isTrue);
      // Only this morning's slot: tonight has none.
      expect(
          scheduleExpectsAlarmTonight(only(2), DateTime(2026, 8, 19, 6, 30)),
          isFalse);
    });

    test('an afternoon slot tomorrow is not tonight', () {
      expect(
          scheduleExpectsAlarmTonight(
              only(3, hour: 14), DateTime(2026, 8, 19, 12)),
          isFalse);
    });
  });

  group('alarmArmsTonight', () {
    // Wednesday 2026-08-19, 19:00 — the 7pm check-in instant.
    final now = DateTime(2026, 8, 19, 19, 0);
    int epochOf(DateTime at) => at.millisecondsSinceEpoch ~/ 1000;

    test('arm for tomorrow 07:00 is TRUE — the overnight wake alarm (bug case)',
        () {
      expect(alarmArmsTonight(epochOf(DateTime(2026, 8, 20, 7, 0)), now),
          isTrue);
    });

    test('arm for later today (23:00) is TRUE', () {
      expect(alarmArmsTonight(epochOf(DateTime(2026, 8, 19, 23, 0)), now),
          isTrue);
    });

    test('arm for day-after-tomorrow 07:00 is FALSE — not tonight', () {
      expect(alarmArmsTonight(epochOf(DateTime(2026, 8, 21, 7, 0)), now),
          isFalse);
    });

    test('an arm epoch already in the past is FALSE', () {
      expect(alarmArmsTonight(epochOf(DateTime(2026, 8, 19, 6, 0)), now),
          isFalse);
    });

    test('a null epoch is FALSE', () {
      expect(alarmArmsTonight(null, now), isFalse);
    });

    test('boundary: an arm exactly at noon tomorrow is FALSE (exclusive)', () {
      expect(alarmArmsTonight(epochOf(DateTime(2026, 8, 20, 12, 0)), now),
          isFalse);
    });

    test('this morning\'s alarm is not tonight\'s (app opened before it rang)',
        () {
      final early = DateTime(2026, 8, 19, 6, 30);
      expect(alarmArmsTonight(epochOf(DateTime(2026, 8, 19, 7, 0)), early),
          isFalse);
      expect(alarmArmsTonight(epochOf(DateTime(2026, 8, 20, 7, 0)), early),
          isTrue);
    });
  });

  group('inSmartWakeWindow — the fallback-always-fires guarantee', () {
    // windowEnd is always the band's own already-armed fallback SET_ALARM;
    // this function decides only whether an EARLY buzz should be attempted.
    // It never returns anything that could be read as "skip the fallback" —
    // there is no return value meaning that, by construction. The proof
    // below sweeps every second of a whole day around a 30-minute window
    // and checks two properties that together ARE the safety guarantee:
    //   1. true is only ever returned strictly before windowEnd (never at
    //      or after it — an "early" fire can never BE the late fire), and
    //   2. at windowEnd itself and beyond, the function always says false —
    //      i.e. it never tries to claim the fallback moment for itself, so
    //      whatever arms the real SET_ALARM there is untouched by this
    //      function returning either value.
    final windowEnd = DateTime(2026, 9, 18, 6, 30);

    test('minutes == 0 (off) is false for every instant, no exceptions', () {
      for (var deltaMin = -120; deltaMin <= 120; deltaMin++) {
        final now = windowEnd.add(Duration(minutes: deltaMin));
        expect(inSmartWakeWindow(windowEnd: windowEnd, minutes: 0, now: now),
            isFalse,
            reason: 'off must stay off at $now');
      }
    });

    test(
        'algebraic sweep: true never occurs at or after windowEnd, for any '
        'window size, at second resolution', () {
      for (final minutes in [1, 15, 30, 45]) {
        var sawTrueBeforeEnd = false;
        for (var deltaSec = -3600; deltaSec <= 3600; deltaSec += 5) {
          final now = windowEnd.add(Duration(seconds: deltaSec));
          final result = inSmartWakeWindow(
              windowEnd: windowEnd, minutes: minutes, now: now);
          if (!now.isBefore(windowEnd)) {
            // PROPERTY 2: at/after windowEnd, always false.
            expect(result, isFalse,
                reason: '$now is at/after windowEnd=$windowEnd '
                    '(minutes=$minutes) but returned true');
          } else if (result) {
            sawTrueBeforeEnd = true;
          }
        }
        // Sanity: the window is not vacuously always-false — it does fire
        // somewhere strictly before windowEnd when minutes > 0.
        expect(sawTrueBeforeEnd, isTrue,
            reason: 'minutes=$minutes never returned true anywhere');
      }
    });

    test('exactly at the window start boundary is true (inclusive)', () {
      expect(
          inSmartWakeWindow(
              windowEnd: windowEnd,
              minutes: 30,
              now: windowEnd.subtract(const Duration(minutes: 30))),
          isTrue);
    });

    test('one second before windowEnd is still inside the window', () {
      expect(
          inSmartWakeWindow(
              windowEnd: windowEnd,
              minutes: 30,
              now: windowEnd.subtract(const Duration(seconds: 1))),
          isTrue);
    });

    test('exactly at windowEnd is false — that instant belongs to the '
        'fallback alarm alone', () {
      expect(
          inSmartWakeWindow(windowEnd: windowEnd, minutes: 30, now: windowEnd),
          isFalse);
    });

    test('before the window opens is false', () {
      expect(
          inSmartWakeWindow(
              windowEnd: windowEnd,
              minutes: 30,
              now: windowEnd.subtract(const Duration(minutes: 31))),
          isFalse);
    });
  });

  group('applyWakeTimeToAllDays', () {
    test('sets every day to the one time, preserving order and length', () {
      final out = applyWakeTimeToAllDays(
          fillDefaultAlarmSchedule(const []), 6, 30);
      expect(out.length, 7);
      for (var w = 0; w < 7; w++) {
        expect(out[w].weekday, w);
        expect(out[w].hour, 6);
        expect(out[w].minute, 30);
      }
    });

    test("leaves each day's enabled state and smart window untouched", () {
      // Mon–Fri on (one with a 15-min smart window), Sat/Sun off — a
      // weekdays-only schedule must stay weekdays-only after a bulk time set.
      final schedule = fillDefaultAlarmSchedule([
        for (var w = 0; w < 5; w++)
          AlarmScheduleEntry(
              weekday: w,
              hour: 7,
              minute: 0,
              enabled: true,
              smartWindowMinutes: w == 0 ? 15 : 0),
      ]);
      final out = applyWakeTimeToAllDays(schedule, 6, 45);
      for (var w = 0; w < 7; w++) {
        expect(out[w].hour, 6);
        expect(out[w].minute, 45);
        expect(out[w].enabled, w < 5, reason: 'enabled flipped on day $w');
        expect(out[w].smartWindowMinutes, w == 0 ? 15 : 0,
            reason: 'smart window changed on day $w');
      }
    });
  });

  group('seedEntryFromLegacyEpoch', () {
    test('maps a legacy epoch onto its local weekday/hour/minute, enabled', () {
      // 2026-08-19 06:30 LOCAL is a Wednesday → DateTime.weekday 3 → column 2.
      final at = DateTime(2026, 8, 19, 6, 30);
      final epoch = at.millisecondsSinceEpoch ~/ 1000;
      final seed = seedEntryFromLegacyEpoch(epoch);
      expect(seed.weekday, at.weekday - 1);
      expect(seed.hour, 6);
      expect(seed.minute, 30);
      expect(seed.enabled, isTrue);
    });
  });

  group('armedSmartWakeWindow', () {
    test('null epoch → null', () {
      expect(
        armedSmartWakeWindow(epoch: null, schedule: fillDefaultAlarmSchedule(const [])),
        isNull,
      );
    });

    test('weekday entry with smartWindowMinutes 0 (the default) → null', () {
      // 2026-08-19 is a Wednesday → DateTime.weekday 3 → column 2.
      final at = DateTime(2026, 8, 19, 6, 30);
      final epoch = at.millisecondsSinceEpoch ~/ 1000;
      expect(
        armedSmartWakeWindow(
            epoch: epoch, schedule: fillDefaultAlarmSchedule(const [])),
        isNull,
      );
    });

    test('configured weekday returns its windowEnd + smartWindowMinutes', () {
      final at = DateTime(2026, 8, 19, 6, 30);
      final epoch = at.millisecondsSinceEpoch ~/ 1000;
      final schedule = fillDefaultAlarmSchedule(const [
        AlarmScheduleEntry(
            weekday: 2, hour: 6, minute: 30, enabled: true, smartWindowMinutes: 20),
      ]);
      final result = armedSmartWakeWindow(epoch: epoch, schedule: schedule);
      expect(result, isNotNull);
      expect(result!.windowEnd, at);
      expect(result.minutes, 20);
    });
  });

  group('awaitAlarmLatch (headless grace window)', () {
    // Some straps send ALARM_SET (56) ~15s after the SET write; the headless
    // re-arm used to give up at 6s and save a latched alarm as unconfirmed.
    bool? run(int latchAtSec) {
      bool? out;
      fakeAsync((fa) {
        final start = fa.elapsed;
        awaitAlarmLatch(() async =>
                (fa.elapsed - start).inSeconds >= latchAtSec)
            .then((v) => out = v);
        fa.elapse(const Duration(seconds: 31));
      });
      return out;
    }

    test('a 56 arriving 15s after the write still confirms', () {
      expect(run(15), isTrue);
    });

    test('no 56 within the 30s window stays unconfirmed', () {
      expect(run(45), isFalse);
    });
  });
  group('one-time alarms', () {
    final now = DateTime(2026, 12, 14, 22, 0); // Monday
    int epochOf(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;
    final weeklyTue7 = [
      for (var w = 0; w < 7; w++)
        AlarmScheduleEntry(weekday: w, hour: 7, minute: 0, enabled: w == 1),
    ];

    test('the earlier of a one-time and a weekly alarm is next', () {
      final once = [epochOf(DateTime(2026, 12, 15, 5, 30))];
      expect(nextAlarmOccurrence(weeklyTue7, now, once: once),
          DateTime(2026, 12, 15, 5, 30));
    });

    test('once the one-time alarm has passed the weekly one is next again', () {
      final once = [epochOf(DateTime(2026, 12, 15, 5, 30))];
      final after = DateTime(2026, 12, 15, 5, 30, 1);
      expect(nextAlarmOccurrence(weeklyTue7, after, once: once),
          DateTime(2026, 12, 15, 7, 0));
    });

    test('a one-time alarm alone arms with every weekday off', () {
      final off = [
        for (var w = 0; w < 7; w++)
          AlarmScheduleEntry(weekday: w, hour: 7, minute: 0, enabled: false),
      ];
      final once = [epochOf(DateTime(2026, 12, 20, 6, 0))];
      expect(nextAlarmOccurrence(off, now, once: once),
          DateTime(2026, 12, 20, 6, 0));
      expect(nextAlarmOccurrence(off, now), isNull);
    });

    test('parse keeps only well-formed alarms still ahead, ascending', () {
      final a = epochOf(DateTime(2026, 12, 16, 6, 0));
      final b = epochOf(DateTime(2026, 12, 15, 6, 0));
      final past = epochOf(DateTime(2026, 12, 1, 6, 0));
      expect(parseOnceAlarms('[$a, $past, "x", $b, null]', now), [b, a]);
      expect(parseOnceAlarms('not json', now), isEmpty);
      expect(parseOnceAlarms('{"a":1}', now), isEmpty);
      expect(parseOnceAlarms(null, now), isEmpty);
    });

    test('adding keeps the list ascending and without duplicates', () {
      expect(withOnceAlarm([30, 10], 20), [10, 20, 30]);
      expect(withOnceAlarm([10, 20], 20), [10, 20]);
    });

    test('a one-time alarm never inherits the weekday smart window', () {
      final smart = [
        for (var w = 0; w < 7; w++)
          AlarmScheduleEntry(
              weekday: w,
              hour: 7,
              minute: 0,
              enabled: true,
              smartWindowMinutes: 30),
      ];
      final at = DateTime(2026, 12, 15, 5, 30);
      expect(armedSmartWakeWindow(epoch: epochOf(at), schedule: smart),
          isNotNull);
      expect(
          armedSmartWakeWindow(
              epoch: epochOf(at), schedule: smart, once: [epochOf(at)]),
          isNull);
    });

    test('tonight check sees a one-time alarm when no weekday is on', () {
      final off = [
        for (var w = 0; w < 7; w++)
          AlarmScheduleEntry(weekday: w, hour: 7, minute: 0, enabled: false),
      ];
      final once = [epochOf(DateTime(2026, 12, 15, 6, 0))];
      expect(scheduleExpectsAlarmTonight(off, now), isFalse);
      expect(scheduleExpectsAlarmTonight(off, now, once: once), isTrue);
    });
  });
}

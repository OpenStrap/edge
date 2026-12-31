import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/habit_schedule.dart';
import 'package:openstrap_edge/notify/habit_reminders.dart';
import 'package:openstrap_edge/notify/notification_service.dart';

void main() {
  final now = DateTime(2026, 12, 14, 10, 0);
  const labels = {'custom_stretch': 'Stretch', 'custom_walk': 'Walk'};

  test('parse keeps well-formed minutes and drops the rest', () {
    expect(
        parseHabitReminders('{"a":540,"b":2000,"c":"x","d":-1,"e":0}'),
        {'a': 540, 'e': 0});
    expect(parseHabitReminders('nope'), isEmpty);
    expect(parseHabitReminders('[1]'), isEmpty);
    expect(parseHabitReminders(null), isEmpty);
    expect(parseHabitReminders(encodeHabitReminders({'a': 60})), {'a': 60});
  });

  test('today is armed while ahead and not done, then the next days', () {
    final slots = habitReminderSlots(
        reminders: {'custom_stretch': 21 * 60},
        labels: labels,
        doneToday: const {},
        todayLog: logDayLabel(now),
        logDayOf: logDayLabel,
        now: now);
    expect([for (final s in slots) s.at], [
      DateTime(2026, 12, 14, 21, 0),
      DateTime(2026, 12, 15, 21, 0),
      DateTime(2026, 12, 16, 21, 0),
    ]);
    expect(slots.first.label, 'Stretch');
  });

  test('a habit already ticked today is not asked again today', () {
    final slots = habitReminderSlots(
        reminders: {'custom_stretch': 21 * 60},
        labels: labels,
        doneToday: {'custom_stretch'},
        todayLog: logDayLabel(now),
        logDayOf: logDayLabel,
        now: now);
    expect(slots.first.at, DateTime(2026, 12, 15, 21, 0));
    expect(slots, hasLength(2));
  });

  test('a time already past today starts tomorrow', () {
    final slots = habitReminderSlots(
        reminders: {'custom_walk': 8 * 60},
        labels: labels,
        doneToday: const {},
        todayLog: logDayLabel(now),
        logDayOf: logDayLabel,
        now: now);
    expect(slots.first.at, DateTime(2026, 12, 15, 8, 0));
  });

  test('a weekday-restricted habit is not armed on its off-days', () {
    // Schedule only today and the day after tomorrow; tomorrow is an off-day,
    // so its slot is skipped while the other two are armed. Derive the mask
    // from the dates themselves so the test holds whatever weekday Dec 14 is.
    final mask = habitMaskFromDays([
      now.weekday,
      now.add(const Duration(days: 2)).weekday,
    ]);
    final slots = habitReminderSlots(
        reminders: {'custom_stretch': 21 * 60},
        labels: labels,
        schedules: {'custom_stretch': mask},
        doneToday: const {},
        todayLog: logDayLabel(now),
        logDayOf: logDayLabel,
        now: now);
    expect([for (final s in slots) s.at], [
      DateTime(2026, 12, 14, 21, 0),
      DateTime(2026, 12, 16, 21, 0),
    ]);
  });

  test('a weekly habit whose only due day is past the horizon is still armed',
      () {
    // Scheduled only on the weekday three days out — past the 3-day horizon,
    // so the near window (today, +1, +2) is all off-days. It must still be
    // reached for that one occurrence rather than dropped.
    final dueDay = now.add(const Duration(days: 3)).weekday;
    final slots = habitReminderSlots(
        reminders: {'custom_stretch': 21 * 60},
        labels: labels,
        schedules: {'custom_stretch': habitMaskFromDays([dueDay])},
        doneToday: const {},
        todayLog: logDayLabel(now),
        logDayOf: logDayLabel,
        now: now);
    expect([for (final s in slots) s.at], [DateTime(2026, 12, 17, 21, 0)]);
  });

  test('every-day habits (no schedule) still arm on every day', () {
    final slots = habitReminderSlots(
        reminders: {'custom_stretch': 21 * 60},
        labels: labels,
        schedules: {'custom_stretch': kHabitEveryDay},
        doneToday: const {},
        todayLog: logDayLabel(now),
        logDayOf: logDayLabel,
        now: now);
    expect(slots, hasLength(3));
  });

  test('a removed habit is not armed, and the list is capped soonest first',
      () {
    final slots = habitReminderSlots(
        reminders: {
          'custom_gone': 11 * 60,
          'custom_stretch': 12 * 60,
          'custom_walk': 13 * 60,
        },
        labels: labels,
        doneToday: const {},
        todayLog: logDayLabel(now),
        logDayOf: logDayLabel,
        now: now,
        max: 3);
    expect(slots.any((s) => s.key == 'custom_gone'), isFalse);
    expect([for (final s in slots) s.at], [
      DateTime(2026, 12, 14, 12, 0),
      DateTime(2026, 12, 14, 13, 0),
      DateTime(2026, 12, 15, 12, 0),
    ]);
  });

  test('a tick before the day rolls over covers the small-hours slot too', () {
    // Rollover 04:00: at 23:00 the log day is still the 14th, and a 01:00
    // slot on the 15th still belongs to it, so a habit ticked today is not
    // asked about at 01:00. The 01:00 after that is a new log day.
    final late = DateTime(2026, 12, 14, 23, 0);
    String log(DateTime d) => logDayLabel(d, 240);
    final slots = habitReminderSlots(
        reminders: {'custom_stretch': 60},
        labels: labels,
        doneToday: {'custom_stretch'},
        todayLog: log(late),
        logDayOf: log,
        now: late);
    expect([for (final s in slots) s.at], [DateTime(2026, 12, 16, 1, 0)]);
  });

  test('the habit band takes the room the other bands leave under 64', () {
    expect(NotificationService.habitBudgetFor(0), 12);
    expect(NotificationService.habitBudgetFor(52), 12);
    expect(NotificationService.habitBudgetFor(60), 4);
    expect(NotificationService.habitBudgetFor(64), 0);
    expect(NotificationService.habitBudgetFor(80), 0);
  });

  test('room is held back for the one-shots that are not armed yet', () {
    final water = {for (var i = 0; i < 40; i++) NotificationService.idWaterBase + i};
    final meds = {for (var i = 0; i < 12; i++) NotificationService.idMedsBase + i};
    // Full water and medication bands, none of the 8 fixed ones pending: 52 +
    // 8 held back leaves 4, so a later focus timer still fits.
    expect(NotificationService.habitBudgetFromPending({...water, ...meds}), 4);
    // Nothing pending: only the 8 held back, the habit band gets its 12.
    expect(NotificationService.habitBudgetFromPending({}), 12);
    // A fixed one-shot already pending is counted once, not held back too.
    expect(
        NotificationService.habitBudgetFromPending(
            {...water, ...meds, NotificationService.idFocusTimer}),
        4);
  });

  test('a kept habit reminder still pending takes a slot of the budget', () {
    const kept = NotificationService.idHabitsBase;
    final others = {for (var i = 0; i < 50; i++) 2100 + i, kept, kept + 1};
    expect(NotificationService.habitBudgetFromPending(others), 6);
    expect(NotificationService.habitBudgetFromPending(others, keep: {kept}), 5);
  });

  test('a reminder that came due is owed until ticked, removed or retimed', () {
    bool owed({
      DateTime? at,
      DateTime? now,
      Map<String, int> reminders = const {'custom_walk': 21 * 60},
      Map<String, String> labels = const {'custom_walk': 'Walk'},
      Set<String> done = const {},
      Map<String, int> schedules = const {},
      int rollover = 0,
    }) {
      final n = now ?? DateTime(2026, 12, 14, 21, 2);
      return habitReminderOwed(
          key: 'custom_walk',
          at: at ?? DateTime(2026, 12, 14, 21),
          reminders: reminders,
          labels: labels,
          schedules: schedules,
          doneToday: done,
          todayLog: logDayLabel(n, rollover),
          logDayOf: (d) => logDayLabel(d, rollover),
          now: n);
    }

    expect(owed(), isTrue);
    expect(owed(done: {'custom_stretch'}), isTrue);
    expect(owed(done: {'custom_walk'}), isFalse);
    expect(owed(labels: const {}), isFalse);
    expect(owed(reminders: const {}), isFalse);
    expect(owed(reminders: const {'custom_walk': 22 * 60}), isFalse);
    expect(owed(schedules: {'custom_walk': 1 << 1}), isFalse); // Tuesday only
    expect(owed(at: DateTime(2026, 12, 15, 21)), isFalse); // still ahead
    // Past midnight it is owed only while the log day it belongs to runs on.
    final late = DateTime(2026, 12, 15, 0, 30);
    expect(owed(now: late), isFalse);
    expect(owed(now: late, rollover: 4 * 60), isTrue);
  });

  test('the habit band is its own, inside the OS allow-list', () {
    expect(NotificationService.isHabitSlot(NotificationService.idHabitsBase),
        isTrue);
    expect(
        NotificationService.isHabitSlot(NotificationService.idHabitsBase +
            NotificationService.maxHabitSlots),
        isFalse);
    expect(NotificationService.maySchedule(NotificationService.idHabitsBase),
        isTrue);
    expect(NotificationService.isMedSlot(NotificationService.idHabitsBase),
        isFalse);
    expect(NotificationService.isWaterSlot(NotificationService.idHabitsBase),
        isFalse);
  });
}

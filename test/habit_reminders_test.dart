import 'package:flutter_test/flutter_test.dart';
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
        now: now);
    expect(slots.first.at, DateTime(2026, 12, 15, 21, 0));
    expect(slots, hasLength(2));
  });

  test('a time already past today starts tomorrow', () {
    final slots = habitReminderSlots(
        reminders: {'custom_walk': 8 * 60},
        labels: labels,
        doneToday: const {},
        now: now);
    expect(slots.first.at, DateTime(2026, 12, 15, 8, 0));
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
        now: now,
        max: 3);
    expect(slots.any((s) => s.key == 'custom_gone'), isFalse);
    expect([for (final s in slots) s.at], [
      DateTime(2026, 12, 14, 12, 0),
      DateTime(2026, 12, 14, 13, 0),
      DateTime(2026, 12, 15, 12, 0),
    ]);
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

// Pure weekday-scheduling math for habits (no DB, no widgets):
//   - mask ↔ weekday-list round trips, with "every day" normalised to 0,
//   - habitScheduledOn reads a day's LOCAL weekday (1 = Mon … 7 = Sun).
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/data/habit_schedule.dart';

void main() {
  group('mask ↔ days', () {
    test('empty and all-seven both mean every day (mask 0, empty list)', () {
      expect(habitMaskFromDays(const []), kHabitEveryDay);
      expect(habitMaskFromDays(const [1, 2, 3, 4, 5, 6, 7]), kHabitEveryDay);
      expect(habitDaysFromMask(kHabitEveryDay), isEmpty);
      // All seven bits set is still "every day".
      expect(habitDaysFromMask(0x7F), isEmpty);
    });

    test('Mon/Wed/Fri round-trips', () {
      final mask = habitMaskFromDays(const [1, 3, 5]);
      expect(mask, isNot(kHabitEveryDay));
      expect(habitDaysFromMask(mask), const [1, 3, 5]);
    });

    test('weekends round-trip and order is normalised', () {
      final mask = habitMaskFromDays(const [7, 6]);
      expect(habitDaysFromMask(mask), const [6, 7]);
    });

    test('out-of-range weekdays are ignored', () {
      expect(habitMaskFromDays(const [0, 8, 3]), habitMaskFromDays(const [3]));
    });
  });

  group('scheduledOn', () {
    // 2026-12-14 is a Monday; 2026-12-16 a Wednesday; 2026-12-15 a Tuesday.
    final mon = DateTime(2026, 12, 14);
    final tue = DateTime(2026, 12, 15);
    final wed = DateTime(2026, 12, 16);

    test('every-day mask is always scheduled', () {
      for (final d in [mon, tue, wed]) {
        expect(habitScheduledOn(kHabitEveryDay, d), isTrue);
      }
    });

    test('Mon/Wed/Fri is due Mon and Wed but not Tue', () {
      final mask = habitMaskFromDays(const [1, 3, 5]);
      expect(habitScheduledOn(mask, mon), isTrue);
      expect(habitScheduledOn(mask, wed), isTrue);
      expect(habitScheduledOn(mask, tue), isFalse);
    });
  });
}

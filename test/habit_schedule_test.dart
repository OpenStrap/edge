// Pure weekday-scheduling math for habits (no DB, no widgets):
//   - mask ↔ weekday-list round trips, with "every day" normalised to 0,
//   - habitScheduledOn reads a day's LOCAL weekday (1 = Mon … 7 = Sun),
//   - habitConsistency counts only scheduled days toward done/total.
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

  group('consistency', () {
    // A week Mon..Sun, all done except Tuesday.
    final week = [
      for (var i = 0; i < 7; i++)
        (date: DateTime(2026, 12, 14).add(Duration(days: i)), done: i != 1),
    ];

    test('every-day habit: 6 of 7 (Tuesday missed)', () {
      final r = habitConsistency(kHabitEveryDay, week);
      expect(r.done, 6);
      expect(r.total, 7);
    });

    test('Mon/Wed/Fri habit counts only its own days: 3 of 3', () {
      // Mon(done) Wed(done) Fri(done) are all done; Tuesday's miss is off-schedule.
      final r = habitConsistency(habitMaskFromDays(const [1, 3, 5]), week);
      expect(r.done, 3);
      expect(r.total, 3);
    });

    test('a missed scheduled day shows in the denominator but not numerator', () {
      // Tue/Thu: Tuesday missed, Thursday done → 1 of 2.
      final r = habitConsistency(habitMaskFromDays(const [2, 4]), week);
      expect(r.done, 1);
      expect(r.total, 2);
    });
  });
}

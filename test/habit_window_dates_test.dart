// The Habits strip lets you backfill a past day, so the dates it offers MUST be
// the same trailing window `_load` reads history over — else a tap writes a day
// the strip never shows. habitWindowDates is that window; these pin its shape.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/ui2/screens/wellness_screen.dart'
    show habitWindowDates;

void main() {
  test('is N days, oldest first, ending today', () {
    final now = DateTime(2026, 6, 15, 9, 30);
    final w = habitWindowDates(now, 14);
    expect(w.length, 14);
    expect(w.last, todayLabel(now)); // today is the last cell
    expect(w.last, dayLabelOf(now));
    // Oldest is today-(N-1), matching _load's `journalMetricsByDay` since-date.
    expect(w.first, dayLabelOf(DateTime(now.year, now.month, now.day - 13)));
    // Strictly consecutive calendar days, no gaps or repeats.
    expect(w.toSet().length, 14);
    for (var i = 1; i < w.length; i++) {
      final prev = DateTime.parse(w[i - 1]);
      final cur = DateTime.parse(w[i]);
      expect(cur.difference(prev).inDays, 1, reason: '${w[i - 1]} -> ${w[i]}');
    }
  });

  test('walks real calendar dates across a month boundary', () {
    // Day arithmetic, not a subtracted Duration: the window must roll back over
    // the 1st of the month correctly.
    final w = habitWindowDates(DateTime(2026, 3, 3, 1), 7);
    expect(w, [
      '2026-02-25',
      '2026-02-26',
      '2026-02-27',
      '2026-02-28',
      '2026-03-01',
      '2026-03-02',
      '2026-03-03',
    ]);
  });
}

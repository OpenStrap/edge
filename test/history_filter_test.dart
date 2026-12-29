import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/history_filter.dart';

void main() {
  test('historyPeriodStart boundaries include today', () {
    final now = DateTime(2026, 12, 18, 15);
    expect(
      historyPeriodStart(HistoryPeriod.today, now),
      DateTime(2026, 12, 18),
    );
    expect(
      historyPeriodStart(HistoryPeriod.days7, now),
      DateTime(2026, 12, 12),
    );
    expect(
      historyPeriodStart(HistoryPeriod.days30, now),
      DateTime(2026, 11, 19),
    );
    expect(
      historyPeriodStart(HistoryPeriod.months12, now),
      DateTime(2025, 12, 18),
    );
  });

  test('months12 leap day normalises', () {
    expect(
      historyPeriodStart(HistoryPeriod.months12, DateTime(2028, 2, 29, 9)),
      DateTime(2027, 3, 1),
    );
  });

  test('days7 across DST is local midnight', () {
    final s = historyPeriodStart(
      HistoryPeriod.days7,
      DateTime(2026, 3, 31, 12),
    );
    expect(s, DateTime(2026, 3, 25));
    expect(s.hour, 0);
  });

  test('mondayOf', () {
    expect(mondayOf(DateTime(2026, 12, 20)), DateTime(2026, 12, 14));
    expect(mondayOf(DateTime(2027, 1, 1)), DateTime(2026, 12, 28));
  });

  test('groupHistoryByWeek newest first, clamps to window and today', () {
    final items = [
      DateTime(2026, 12, 15),
      DateTime(2026, 12, 16),
      DateTime(2026, 12, 21),
    ];
    final weeks = groupHistoryByWeek<DateTime>(
      items,
      (d) => d,
      windowStart: DateTime(2026, 12, 12),
      today: DateTime(2026, 12, 23),
    );
    expect(weeks.length, 2);
    expect(weeks[0].from, DateTime(2026, 12, 21));
    expect(weeks[0].to, DateTime(2026, 12, 23));
    expect(weeks[0].items.length, 1);
    expect(weeks[1].from, DateTime(2026, 12, 14));
    expect(weeks[1].to, DateTime(2026, 12, 20));
    expect(weeks[1].items.length, 2);

    final early = groupHistoryByWeek<DateTime>(
      [DateTime(2026, 12, 13)],
      (d) => d,
      windowStart: DateTime(2026, 12, 12),
      today: DateTime(2026, 12, 23),
    );
    expect(early.single.from, DateTime(2026, 12, 12));
    expect(early.single.to, DateTime(2026, 12, 13));
  });

  test('pref round-trip and unknown fallback', () {
    for (final p in HistoryPeriod.values) {
      expect(historyPeriodFromPref(p.pref), p);
    }
    expect(historyPeriodFromPref('bogus'), HistoryPeriod.days30);
    expect(HistoryPeriod.months12.needsYear, true);
    expect(HistoryPeriod.days30.needsYear, false);
  });
}

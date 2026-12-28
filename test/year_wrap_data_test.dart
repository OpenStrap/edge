import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/ui2/yearwrap/year_data.dart';
import 'package:openstrap_edge/ui2/yearwrap/year_digits.dart';

const _open = (year: 2026, open: true);
const _closed = (year: 2026, open: false);

List<YearDay> _days(DateTime from, int n,
        {double? steps = 8000, double? sleep = 440}) =>
    [
      for (var i = 0; i < n; i++)
        (
          date: dayLabelOf(DateTime(from.year, from.month, from.day + i)),
          steps: steps,
          sleepMin: sleep,
        ),
    ];

void main() {
  test('the window: 26 to 31 December, then January for the year before', () {
    expect(yearWindowOf(DateTime(2026, 12, 25, 23)), isNull);
    expect(yearWindowOf(DateTime(2026, 12, 26)), (year: 2026, open: true));
    expect(yearWindowOf(DateTime(2026, 12, 31, 23)), (year: 2026, open: true));
    expect(yearWindowOf(DateTime(2027, 1, 1)), (year: 2026, open: false));
    expect(yearWindowOf(DateTime(2027, 2, 1)), isNull);
    expect(yearInProfile(DateTime(2027, 6, 1)), (year: 2026, open: false));
  });

  test('an open year stops at yesterday, a finished one takes all of it', () {
    final days = [
      ..._days(DateTime(2025, 12, 1), 31),
      ..._days(DateTime(2026, 1, 1), 365),
      ..._days(DateTime(2027, 1, 1), 1),
    ];
    final before = buildYearWrap(
        now: DateTime(2026, 12, 29, 9), window: _open, days: days)!;
    expect(before.last, DateTime(2026, 12, 28));
    expect(before.steps, 8000 * 362);
    expect(before.daysToGo, 3);
    final after = buildYearWrap(
        now: DateTime(2027, 1, 1, 9), window: _closed, days: days)!;
    expect(after.last, DateTime(2026, 12, 31));
    expect(after.steps, 8000 * 365);
    expect(after.daysToGo, 0);
    expect(after.sleepHours, 440 * 365 ~/ 60);
    expect(after.partial, isFalse);
  });

  test('too little data, or one card only: no story', () {
    final now = DateTime(2027, 1, 2);
    expect(
        buildYearWrap(
            now: now, window: _closed, days: _days(DateTime(2026, 12, 1), 13)),
        isNull);
    expect(
        buildYearWrap(
            now: now,
            window: _closed,
            days: _days(DateTime(2026, 11, 1), 40, steps: null)),
        isNull);
  });

  test('a figure that was never recorded is absent, not zero', () {
    final w = buildYearWrap(
        now: DateTime(2027, 1, 2),
        window: _closed,
        days: _days(DateTime(2026, 10, 4), 60, sleep: null))!;
    expect(w.sleepHours, isNull);
    expect(w.liftedKg, isNull);
    expect(w.partial, isTrue);
  });

  test('the run breaks on a short day and on a day with no steps', () {
    final days = [
      ..._days(DateTime(2026, 3, 1), 10),
      ..._days(DateTime(2026, 3, 11), 1, steps: 4999),
      ..._days(DateTime(2026, 3, 12), 20),
      ..._days(DateTime(2026, 4, 1), 1, steps: null),
      ..._days(DateTime(2026, 4, 2), 5),
    ];
    final w = buildYearWrap(
        now: DateTime(2027, 1, 2), window: _closed, days: days)!;
    expect(w.run, 20);
  });

  test('lifting counts days, not sessions, and stays inside the year', () {
    final w = buildYearWrap(
        now: DateTime(2027, 1, 2),
        window: _closed,
        days: _days(DateTime(2026, 3, 1), 20),
        lifted: {'2025-12-31': 900, '2026-03-02': 1200.5, '2026-03-04': 800})!;
    expect(w.liftedKg, 2000.5);
    expect(w.liftDays, 2);
  });

  group('figures', () {
    test('six digits or more break at a separator, spaces included', () {
      expect(yearLines('2,671'), [
        ['2', ',', '6', '7', '1']
      ]);
      expect(yearLines('446,510').map((l) => l.join()), ['446,', '510']);
      expect(yearLines('3 308 775').map((l) => l.join()).join(), '3308775');
      expect(yearLines('3\u202f308\u202f775'), hasLength(2));
      expect(yearLines('33,08,775'), hasLength(2));
    });

    test('a block stays inside its measure, whatever the number', () {
      for (final n in ['7', '98', '2,671', '58,340', '446,510', '12,308,775']) {
        final b = yearBlock(yearLines(n),
            origin: const Offset(24, 62), width: 342, maxHeight: 430);
        final r = yearBounds(b);
        expect(r.left, 24, reason: n);
        expect(r.bottom, lessThanOrEqualTo(62 + 430.01), reason: n);
        for (final d in b) {
          final ink = d.path.getBounds();
          expect(ink.isEmpty, isFalse, reason: '$n ${d.char}');
          // 24 in on both sides of a 390 wide screen; a slanted top may lean
          // a little past the measure, never near the edge.
          expect(ink.left, greaterThan(12), reason: '$n ${d.char}');
          expect(ink.right, lessThan(378), reason: '$n ${d.char}');
        }
      }
    });
  });
}

// The quit tracker's windows and night-count gates.
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/quit_compare.dart';
import 'package:openstrap_edge/data/day_label.dart';

/// [n] nights ending on [last], each worth [v].
Map<String, double> _nights(String last, int n, double v) =>
    {for (var i = 0; i < n; i++) dayLabelBefore(last, i)!: v};

void main() {
  test('means the 14 days before the quit date and the last 7 days', () {
    final r = quitCompare({
      ..._nights('2026-05-31', 20, 60),
      '2026-05-17': 74, // the 15th day before: outside
      '2026-05-18': 74, // the 14th day before: inside
      ..._nights('2026-06-20', 20, 55),
      '2026-06-13': 10, // the 8th day counting back from today: outside
      '2026-06-21': 10, // after today: outside
    }, quitDate: '2026-06-01', today: '2026-06-20');
    expect(r.beforeNights, 14);
    expect(r.before, closeTo((13 * 60 + 74) / 14, 1e-9));
    expect(r.nowNights, 7);
    expect(r.now, 55);
  });

  test('the last week never reaches back past the quit date', () {
    final r = quitCompare(_nights('2026-06-03', 30, 60),
        quitDate: '2026-06-01', today: '2026-06-03');
    expect(r.nowNights, 3);
    expect(r.beforeNights, 14);
  });

  test('a side below its minimum has a count and no mean', () {
    QuitCompare at(int before, int now) => quitCompare({
          ..._nights('2026-05-31', before, 60),
          ..._nights('2026-06-20', now, 55),
        }, quitDate: '2026-06-01', today: '2026-06-20');
    final thin = at(4, 2);
    expect(thin.before, isNull);
    expect(thin.beforeNights, 4);
    expect(thin.now, isNull);
    expect(thin.nowNights, 2);
    final enough = at(5, 3);
    expect(enough.before, 60);
    expect(enough.now, 55);
  });

  test('imported days count on neither side', () {
    final r = quitCompare({
      ..._nights('2026-05-31', 5, 60),
      ..._nights('2026-06-20', 3, 55),
    }, quitDate: '2026-06-01', today: '2026-06-20',
        imported: {'2026-05-30', '2026-06-19'});
    expect(r.beforeNights, 4);
    expect(r.importedBefore, 1);
    expect(r.before, isNull);
    expect(r.nowNights, 2);
    expect(r.now, isNull);
  });

  test('a quit date before any data has no before side', () {
    final r = quitCompare(_nights('2026-06-20', 30, 55),
        quitDate: '2020-01-01', today: '2026-06-20');
    expect(r.beforeNights, 0);
    expect(r.before, isNull);
    expect(r.now, 55);
  });

  // Clocks change in this window in the US (8 March), the EU (29 March) and,
  // backwards, in both in autumn. The labels must come out the same anywhere.
  test('a short or long day does not shift a window or the day count', () {
    for (final (quit, today, from) in [
      ('2026-03-10', '2026-03-12', '2026-02-24'),
      ('2026-03-31', '2026-04-02', '2026-03-17'),
      ('2026-11-03', '2026-11-05', '2026-10-20'),
    ]) {
      final r = quitCompare({
        ..._nights(dayLabelBefore(quit, 1)!, 14, 60),
        dayLabelBefore(quit, 15)!: 999,
        ..._nights(today, 3, 55),
      }, quitDate: quit, today: today);
      expect(dayLabelBefore(quit, 14), from);
      expect(r.beforeNights, 14, reason: quit);
      expect(r.before, 60, reason: quit);
      expect(r.nowNights, 3, reason: quit);
      expect(quitDayNumber(quit, today), 3, reason: quit);
    }
  });

  test('the quit date is day 1', () {
    expect(quitDayNumber('2026-06-01', '2026-06-01'), 1);
    expect(quitDayNumber('2026-06-01', '2026-06-12'), 12);
    expect(quitDayNumber('2026-06-02', '2026-06-01'), 1);
  });
}

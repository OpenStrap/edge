import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';

void main() {
  test('off is identical to todayLabel at every hour', () {
    for (var h = 0; h < 24; h++) {
      final t = DateTime(2026, 6, 10, h, 30);
      expect(logDayLabel(t), todayLabel(t));
      expect(logDayLabel(t, 0), todayLabel(t));
    }
  });

  test('04:00 rollover: 01:30 is yesterday, 04:00 exactly is today', () {
    expect(logDayLabel(DateTime(2026, 6, 10, 1, 30), 240), '2026-06-09');
    expect(logDayLabel(DateTime(2026, 6, 10, 3, 59), 240), '2026-06-09');
    expect(logDayLabel(DateTime(2026, 6, 10, 4, 0), 240), '2026-06-10');
    expect(logDayLabel(DateTime(2026, 6, 10, 23, 59), 240), '2026-06-10');
  });

  test('month and year boundary, and the 360 max', () {
    expect(logDayLabel(DateTime(2026, 1, 1, 2, 0), 180), '2025-12-31');
    expect(logDayLabel(DateTime(2026, 3, 1, 0, 0), 180), '2026-02-28');
    expect(logDayLabel(DateTime(2026, 6, 10, 5, 59), 360), '2026-06-09');
    expect(logDayLabel(DateTime(2026, 6, 10, 6, 0), 360), '2026-06-10');
  });

  test('DST days: the cut stays on the wall clock', () {
    // US spring-forward 2026-03-08 (02:00 -> 03:00), fall-back 2026-11-01.
    // Where the zone has no DST these are plain days; the answer is the same.
    for (final d in [DateTime(2026, 3, 8), DateTime(2026, 11, 1)]) {
      final prev = dayLabelOf(DateTime(d.year, d.month, d.day - 1));
      final day = dayLabelOf(d);
      expect(logDayLabel(DateTime(d.year, d.month, d.day, 0, 30), 180), prev);
      expect(logDayLabel(DateTime(d.year, d.month, d.day, 1, 59), 180), prev);
      expect(logDayLabel(DateTime(d.year, d.month, d.day, 3, 0), 180), day);
      expect(logDayLabel(DateTime(d.year, d.month, d.day, 12, 0), 180), day);
    }
  });

  test('a UTC instant is read on the local clock', () {
    final local = DateTime(2026, 6, 10, 1, 30);
    expect(logDayLabel(local.toUtc(), 240), '2026-06-09');
  });
}

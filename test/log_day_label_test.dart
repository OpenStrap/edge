import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/ai/briefing.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/screens/wellness_screen.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/coach/coach_actions.dart';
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

  test('every day of 2026: the cut stays on the wall clock (DST included)', () {
    // Whatever zone the suite runs in, its own DST days are in here. The
    // expectation is string arithmetic on the day label, not Duration maths.
    for (var i = 0; i < 365; i++) {
      final base = DateTime(2026, 1, 1 + i);
      final day = dayLabelOf(base);
      for (final h in [0, 1, 2, 3, 4, 12]) {
        final t = DateTime(base.year, base.month, base.day, h, 30);
        // A time inside a skipped hour is normalised by DateTime; read the
        // wall clock back from the value itself.
        final before = t.hour * 60 + t.minute < 180;
        expect(logDayLabel(t, 180), before ? dayLabelBefore(day, 1) : day,
            reason: '$t');
      }
    }
  });

  test('a UTC instant is read on the local clock', () {
    // Dart cannot switch the process zone, so this holds the conversion to the
    // zone the suite runs in: the expectation is built from the instant's
    // LOCAL fields. Skipping toLocal() changes the answer in every zone that
    // is not UTC (the CI matrix runs UTC, Asia/Kolkata and America/New_York),
    // because some hour of the day has a different date on each clock.
    for (var h = 0; h < 24; h++) {
      final u = DateTime.utc(2026, 6, 10, h, 15);
      final l = u.toLocal();
      final expected = l.hour * 60 + l.minute < 240
          ? dayLabelBefore(dayLabelOf(l), 1)
          : dayLabelOf(l);
      expect(logDayLabel(u, 240), expected, reason: '$u');
      expect(logDayLabel(u), dayLabelOf(l), reason: '$u (off)');
    }
  });

  test('coach default day follows the rollover; an explicit date does not', () {
    final t = DateTime(2026, 6, 10, 1, 30);
    expect(CoachActions.day(null, now: t, rolloverMin: 240), '2026-06-09');
    expect(CoachActions.day(null, now: t), '2026-06-10');
    expect(CoachActions.day('2026-06-10', now: t, rolloverMin: 240),
        '2026-06-10');
  });

  test('journalFieldsDay: intake-only is the calendar day, mixed is the log day',
      () {
    final now = DateTime.now();
    final cal = dayLabelOf(now);
    final log = logDayLabel(now, 1440);
    expect(
        CoachActions.journalFieldsDay({
          'fields': {'water_ml': 250}
        }, 1440),
        cal);
    expect(
        CoachActions.journalFieldsDay({
          'fields': {'water_ml': 250, 'mood': 4}
        }, 1440),
        log);
    expect(
        CoachActions.journalFieldsDay({
          'date': '2026-01-02',
          'fields': {'mood': 4}
        }, 1440),
        '2026-01-02');
  });

  test('a stored rollover past the real maximum is clamped', () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    Prefs.setInt(Prefs.logDayRolloverMin, 1440);
    expect(Prefs.logDayRollover, 360);
  });

  test('journal done mark follows the log day, calendar check stays apart',
      () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    // 1440 puts the log day on yesterday at every hour
    Prefs.logDayRolloverMax = 1440;
    addTearDown(() => Prefs.logDayRolloverMax = 360);
    Prefs.setInt(Prefs.logDayRolloverMin, 1440);
    BriefingStore.markJournalDone();
    expect(BriefingStore.journalDoneToday(), isTrue);
    expect(BriefingStore.journalDoneToday(dayLabelOf(DateTime.now())), isFalse);
  });

  test('habitWindow drops days outside since..until', () {
    const v = JournalMetricValue(1);
    final h = <String, Map<String, JournalMetricValue>>{
      for (final d in ['2026-06-08', '2026-06-09', '2026-06-10']) d: {'h': v}
    };
    expect(habitWindow(h, '2026-06-08', '2026-06-09').keys,
        ['2026-06-08', '2026-06-09']);
  });
}

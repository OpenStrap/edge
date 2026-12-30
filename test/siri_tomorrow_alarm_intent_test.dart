import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';

// Siri's "Enable tomorrow's alarm" latches the instant it ran and the app
// resolves the weekday against the schedule. Taking the next calendar date
// missed the morning still ahead when asked after midnight; a fixed noon
// cut-off missed the next day when asked in the morning after the alarm had
// already gone off.
List<AlarmItem> _dailyAt(int hour, int minute) => [
      AlarmItem(
          id: 'daily',
          hour: hour,
          minute: minute,
          weekdaysMask: kAlarmEveryDayMask,
          enabled: false),
    ];

void main() {
  // 2026-10-20 is a Tuesday.
  final tue = DateTime(2026, 10, 20), wed = DateTime(2026, 10, 21);

  test('after midnight, before today\'s slot: today\'s morning', () {
    expect(
        siriTomorrowDateForAlarms(
            _dailyAt(7, 0), DateTime(2026, 10, 20, 0, 40)),
        tue);
  });

  test('exactly at today\'s slot counts as passed', () {
    expect(
        siriTomorrowDateForAlarms(_dailyAt(7, 0), DateTime(2026, 10, 20, 7)),
        wed);
  });

  test('the slot time decides, not a fixed hour', () {
    final s = _dailyAt(10, 30);
    expect(siriTomorrowDateForAlarms(s, DateTime(2026, 10, 20, 9)), tue);
    expect(siriTomorrowDateForAlarms(s, DateTime(2026, 10, 20, 10, 31)), wed);
  });

  test('evening request: the next calendar day', () {
    expect(
        siriTomorrowDateForAlarms(_dailyAt(22, 0), DateTime(2026, 10, 20, 15)),
        wed);
    expect(
        siriTomorrowDateForAlarms(_dailyAt(7, 0), DateTime(2026, 10, 20, 23)),
        wed);
  });

  test('no alarm uses the default slot time', () {
    expect(
        siriTomorrowDateForAlarms(const [], DateTime(2026, 10, 20, 0, 40)),
        tue);
    expect(siriTomorrowDateForAlarms(const [], DateTime(2026, 10, 20, 9)),
        wed);
  });

  test('the intent latches the request time, not a weekday', () {
    final swift = File('ios/OpenStrapIntents.swift').readAsStringSync();
    final start = swift.indexOf('struct EnableTomorrowAlarmIntent');
    expect(start, isNonNegative);
    final end = swift.indexOf('// MARK:', start);
    final body = swift.substring(start, end < 0 ? swift.length : end);
    expect(body, contains('"enable_tomorrow_alarm_requested_at"'));
    expect(body, isNot(contains('"enable_tomorrow_alarm_weekday"')));
  });
}

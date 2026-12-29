import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Swift has no test target in CI, so pin the source shape.
void main() {
  final swift = File('ios/OpenStrapIntents.swift').readAsStringSync();

  test('sleep wording is localized by the system and zero is no data', () {
    expect(
      swift,
      contains('guard sleepMin > 0 else { return String(localized: "no sleep data yet") }'),
    );
    expect(swift, contains('DateComponentsFormatter()'));
    expect(swift, contains('f.unitsStyle = .full'));
    expect(swift, isNot(contains('"minutes"')));
  });

  test('numbers json treats zero sleep as null', () {
    expect(swift, contains('key == "sleep_min" && v == 0'));
  });

  test('yesterday\'s strain is not spoken or exported as today\'s', () {
    expect(swift, contains('Calendar.current.isDateInToday('));
    expect(swift, contains('guard OpenStrapShared.strainIsToday else'));
    expect(swift, contains('if fresh, strainIsToday,'));
  });

  test('sleep intent reads sleep_min once', () {
    final start = swift.indexOf('struct SleepIntent');
    final body = swift.substring(start);
    expect(RegExp(r'OpenStrapShared\.sleepMin').allMatches(body).length, 1);
    expect(body, contains('sleepText(sleepMin)'));
  });
}

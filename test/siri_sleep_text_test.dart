import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Swift has no test target in CI, so pin the source shape.
void main() {
  final swift = File('ios/OpenStrapIntents.swift').readAsStringSync();

  test('minute wording is singular for 1 and zero is no data', () {
    expect(swift, contains('m == 1 ? "minute" : "minutes"'));
    expect(swift, contains('guard sleepMin > 0 else { return "no sleep data yet" }'));
  });

  test('numbers json treats zero sleep as null', () {
    expect(swift, contains('key == "sleep_min" && v == 0'));
  });

  test('sleep intent reads sleep_min once', () {
    final start = swift.indexOf('struct SleepIntent');
    final body = swift.substring(start);
    expect(RegExp(r'OpenStrapShared\.sleepMin').allMatches(body).length, 1);
    expect(body, contains('sleepText(sleepMin)'));
  });
}

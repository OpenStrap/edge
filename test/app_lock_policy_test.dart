import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/app_lock.dart';

void main() {
  final left = DateTime(2026, 12, 10, 9, 0, 0);
  bool lock(Duration away, {bool enabled = true, DateTime? leftAt}) =>
      shouldLockOnResume(
          enabled: enabled, leftAt: leftAt ?? left, now: left.add(away));

  test('locks only after more than a minute away', () {
    expect(lock(const Duration(seconds: 59)), isFalse);
    expect(lock(const Duration(minutes: 1)), isFalse);
    expect(lock(const Duration(minutes: 1, seconds: 1)), isTrue);
  });

  test('never locks when off or when the app never left', () {
    expect(lock(const Duration(hours: 5), enabled: false), isFalse);
    expect(
        shouldLockOnResume(
            enabled: true, leftAt: null, now: DateTime(2026, 12, 10)),
        isFalse);
  });

  test('a clock moved backwards counts as away', () {
    expect(lock(const Duration(minutes: -30)), isTrue);
  });

  coverTests();
}

void coverTests() {
  test('cover shows whenever the app is not active, only if lock is on', () {
    for (final s in AppLifecycleState.values) {
      expect(shouldCover(enabled: false, state: s), isFalse);
      expect(shouldCover(enabled: true, state: s),
          s != AppLifecycleState.resumed);
    }
  });
}

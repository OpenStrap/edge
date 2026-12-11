import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/app_lock.dart';

void main() {
  bool lock(Duration mono, {Duration? wall, bool enabled = true}) =>
      shouldLockOnResume(
          enabled: enabled, monoAway: mono, wallAway: wall ?? mono);

  test('locks only after more than a minute away', () {
    expect(lock(const Duration(seconds: 59)), isFalse);
    expect(lock(const Duration(minutes: 1)), isFalse);
    expect(lock(const Duration(minutes: 1, seconds: 1)), isTrue);
  });

  test('never locks when off or when the app never left', () {
    expect(lock(const Duration(hours: 5), enabled: false), isFalse);
    expect(
        shouldLockOnResume(enabled: true, monoAway: null, wallAway: null),
        isFalse);
  });

  test('wall clock moved back or forward cannot skip the monotonic reading',
      () {
    expect(lock(const Duration(minutes: 2), wall: const Duration(seconds: 30)),
        isTrue);
    expect(lock(const Duration(seconds: 5), wall: const Duration(minutes: -30)),
        isTrue);
    expect(lock(const Duration(seconds: 5), wall: const Duration(hours: 3)),
        isTrue);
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

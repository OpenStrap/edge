import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/focus_timer.dart';

void main() {
  final t0 = DateTime(2026, 12, 10, 12);

  test('remaining time counts down and never goes negative', () {
    final end = t0.add(const Duration(minutes: 5));
    expect(focusRemaining(end, t0), const Duration(minutes: 5));
    expect(focusRemaining(end, t0.add(const Duration(minutes: 2))),
        const Duration(minutes: 3));
    expect(focusRemaining(end, end), Duration.zero);
    expect(focusRemaining(end, end.add(const Duration(hours: 1))),
        Duration.zero);
  });

  group('FocusTimer', () {
    late DateTime now;
    late bool connected;
    late int buzzes;
    DateTime? scheduledAt;
    late int cancels;
    late FocusTimer timer;

    setUp(() {
      now = t0;
      connected = true;
      buzzes = 0;
      scheduledAt = null;
      cancels = 0;
      timer = FocusTimer(
        buzz: () async => buzzes++,
        isConnected: () => connected,
        schedule: (at) async => scheduledAt = at,
        cancelScheduled: () async => cancels++,
        now: () => now,
      );
    });
    tearDown(() => timer.dispose());

    test('start arms the notification for the absolute end time', () async {
      await timer.start(const Duration(hours: 1));
      expect(timer.running, isTrue);
      expect(scheduledAt, t0.add(const Duration(hours: 1)));
    });

    test('at the end it finishes and buzzes a connected band', () async {
      await timer.start(const Duration(hours: 1));
      now = t0.add(const Duration(hours: 1));
      timer.sync();
      await Future<void>.delayed(Duration.zero);
      expect(timer.finished, isTrue);
      expect(timer.running, isFalse);
      expect(buzzes, 1);
    });

    test('before the end sync does nothing', () async {
      await timer.start(const Duration(hours: 1));
      now = t0.add(const Duration(minutes: 59));
      timer.sync();
      expect(timer.running, isTrue);
      expect(buzzes, 0);
    });

    test('no band: still finishes, no buzz', () async {
      connected = false;
      await timer.start(const Duration(hours: 1));
      now = t0.add(const Duration(hours: 1));
      timer.sync();
      await Future<void>.delayed(Duration.zero);
      expect(timer.finished, isTrue);
      expect(buzzes, 0);
    });

    test('noticed long after the end: finishes, no stale buzz', () async {
      await timer.start(const Duration(hours: 1));
      now = t0.add(const Duration(hours: 3));
      timer.sync();
      await Future<void>.delayed(Duration.zero);
      expect(timer.finished, isTrue);
      expect(buzzes, 0);
    });

    test('stop cancels the notification and clears state', () async {
      await timer.start(const Duration(hours: 1));
      await timer.stop();
      expect(timer.running, isFalse);
      expect(timer.endAt, isNull);
      expect(cancels, 1);
      now = t0.add(const Duration(hours: 2));
      timer.sync();
      expect(buzzes, 0);
    });
  });
}

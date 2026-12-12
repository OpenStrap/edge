import 'dart:async';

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
    late bool scheduleOk;
    late bool cancelOk;
    late List<String> log;
    Completer<void>? scheduleGate;
    late FocusTimer timer;

    setUp(() {
      now = t0;
      connected = true;
      buzzes = 0;
      scheduledAt = null;
      cancels = 0;
      scheduleOk = true;
      cancelOk = true;
      log = [];
      scheduleGate = null;
      timer = FocusTimer(
        buzz: () async => buzzes++,
        isConnected: () => connected,
        schedule: (at) async {
          log.add('schedule-begin');
          await scheduleGate?.future;
          log.add('schedule-end');
          if (scheduleOk) scheduledAt = at;
          return scheduleOk;
        },
        cancelScheduled: () async {
          log.add('cancel');
          cancels++;
          return cancelOk;
        },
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
    test('a refused notification is reported, not assumed', () async {
      scheduleOk = false;
      await timer.start(const Duration(hours: 1));
      expect(timer.alert, FocusAlert.failed);
      expect(timer.running, isTrue); // screen countdown and buzz still work
    });

    test('a confirmed notification is reported as armed', () async {
      await timer.start(const Duration(hours: 1));
      expect(timer.alert, FocusAlert.armed);
    });

    test('a throwing schedule counts as failed', () async {
      final t = FocusTimer(
        buzz: () async {},
        isConnected: () => true,
        schedule: (_) async => throw StateError('plugin gone'),
        cancelScheduled: () async => true,
        now: () => now,
      );
      addTearDown(t.dispose);
      await t.start(const Duration(hours: 1));
      expect(t.alert, FocusAlert.failed);
    });

    test('failed schedule clears an older pending notification', () async {
      scheduleOk = false;
      await timer.start(const Duration(hours: 1));
      expect(cancels, 1);
      expect(timer.cancelFailed, isFalse);
    });

    test('failed cancel stays visible and retryable until it succeeds',
        () async {
      await timer.start(const Duration(hours: 1));
      cancelOk = false;
      expect(await timer.stop(), isFalse);
      expect(timer.cancelFailed, isTrue);
      expect(await timer.stop(), isFalse);
      expect(timer.cancelFailed, isTrue);
      cancelOk = true;
      expect(await timer.stop(), isTrue);
      expect(timer.cancelFailed, isFalse);
      expect(cancels, 3);
    });

    test('stop during a slow schedule cancels after it, not before', () async {
      scheduleGate = Completer<void>();
      final started = timer.start(const Duration(hours: 1));
      await Future<void>.delayed(Duration.zero);
      final stopped = timer.stop();
      await Future<void>.delayed(Duration.zero);
      expect(log, ['schedule-begin']); // cancel waits its turn
      scheduleGate!.complete();
      await started;
      await stopped;
      expect(log, ['schedule-begin', 'schedule-end', 'cancel']);
      expect(timer.alert, isNot(FocusAlert.armed));
    });

    test('a start superseded while queued never schedules', () async {
      scheduleGate = Completer<void>();
      final first = timer.start(const Duration(hours: 1));
      await Future<void>.delayed(Duration.zero);
      final second = timer.start(const Duration(hours: 2));
      scheduleGate!.complete();
      await first;
      await second;
      expect(scheduledAt, t0.add(const Duration(hours: 2)));
    });

    // Fake platforms below have one notification slot (same id), like the real one.
    test('stop while a registration is in flight leaves nothing pending',
        () async {
      DateTime? pending;
      final gate = Completer<void>();
      final t = FocusTimer(
        buzz: () async {},
        isConnected: () => true,
        schedule: (at) async {
          await gate.future;
          pending = at;
          return true;
        },
        cancelScheduled: () async {
          pending = null;
          return true;
        },
        now: () => now,
      );
      addTearDown(t.dispose);
      final started = t.start(const Duration(hours: 1));
      await Future<void>.delayed(Duration.zero);
      final stopped = t.stop();
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await started;
      await stopped;
      expect(pending, isNull);
    });

    test('a second start while the first registration is in flight wins',
        () async {
      DateTime? pending;
      final gates = <Completer<void>>[];
      final t = FocusTimer(
        buzz: () async {},
        isConnected: () => true,
        schedule: (at) async {
          final g = Completer<void>();
          gates.add(g);
          await g.future;
          pending = at;
          return true;
        },
        cancelScheduled: () async {
          pending = null;
          return true;
        },
        now: () => now,
      );
      addTearDown(t.dispose);
      final first = t.start(const Duration(hours: 1));
      await Future<void>.delayed(Duration.zero);
      final second = t.start(const Duration(hours: 2));
      await Future<void>.delayed(Duration.zero);
      expect(gates.length, 1); // the second waits for the first to finish
      gates[0].complete();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      gates[1].complete();
      await first;
      await second;
      expect(pending, t0.add(const Duration(hours: 2)));
      expect(t.alert, FocusAlert.armed);
    });

    test('a confirmed reset cleanup clears a stale cancelFailed', () async {
      await timer.start(const Duration(hours: 1));
      cancelOk = false;
      await timer.stop();
      expect(timer.cancelFailed, isTrue);
      var notified = 0;
      timer.addListener(() => notified++);
      timer.confirmClearedByReset();
      expect(timer.cancelFailed, isFalse);
      expect(notified, 1);
    });

    test('clock moved back: the Dart timer does not finish early', () async {
      await timer.start(const Duration(hours: 1));
      now = t0.subtract(const Duration(hours: 5));
      timer.sync();
      await Future<void>.delayed(Duration.zero);
      expect(timer.running, isTrue);
      expect(buzzes, 0);
    });
  });
}

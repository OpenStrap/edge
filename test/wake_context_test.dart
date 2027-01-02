// The single wake-context resolver: fixed alarms vs Auto Wake, collision
// transparency (earlier wins in the same noon-to-noon night), spent mornings,
// plan ownership and arming safety around the deadline.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart' show dayLabelOf;
import 'package:openstrap_edge/state/auto_wake.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/state/wake_context.dart';

AutoWakeConfig _config({int mask = 0x7F, int smart = 30}) => AutoWakeConfig(
  enabled: true,
  weekdaysMask: mask,
  emergencyHour: 10,
  emergencyMinute: 0,
  maxSleepMinutes: 600,
  smartWindowMinutes: smart,
);

AlarmItem _fixed({
  int hour = 7,
  int minute = 30,
  int mask = 0x7F,
  int smart = 0,
  String id = 'fixed',
}) => AlarmItem(
  id: id,
  hour: hour,
  minute: minute,
  weekdaysMask: mask,
  enabled: true,
  smartWindowMinutes: smart,
);

AutoWakeActivePlan _plan({
  required DateTime deadline,
  DateTime? windowStart,
  DateTime? emergency,
  bool trusted = true,
  bool rearmed = true,
  String? owner = 'BAND-A',
  int onsetSec = 0,
}) {
  final em =
      emergency ?? DateTime(deadline.year, deadline.month, deadline.day, 10);
  return AutoWakeActivePlan(
    nightDayLabel: dayLabelOf(deadline),
    onsetTsSec: onsetSec > 0
        ? onsetSec
        : deadline.subtract(const Duration(hours: 8)).millisecondsSinceEpoch ~/
              1000,
    trusted: trusted,
    windowStartEpoch:
        (windowStart ?? deadline.subtract(const Duration(minutes: 30)))
            .millisecondsSinceEpoch ~/
        1000,
    deadlineEpoch: deadline.millisecondsSinceEpoch ~/ 1000,
    emergencyEpoch: em.millisecondsSinceEpoch ~/ 1000,
    sleepNeedMin: 480,
    sleepNeedIsEstimate: false,
    armedRemoteId: owner,
    rearmedToDeadline: rearmed,
  );
}

void main() {
  group('resolveActiveWakeContext', () {
    test('nothing configured and no fixed alarms → none', () {
      final c = resolveActiveWakeContext(
        alarms: const [],
        now: DateTime(2026, 6, 1, 21),
      );
      expect(c.source, WakeSource.none);
      expect(c.targetArmAt, isNull);
      expect(c.needsOnsetWatch, isFalse);
    });

    test('Auto Wake emergency is armed before onset; watch opens at 20:00', () {
      final config = _config();
      final before = resolveActiveWakeContext(
        alarms: const [],
        config: config,
        now: DateTime(2026, 6, 1, 19, 59),
      );
      expect(before.source, WakeSource.autoEmergency);
      expect(before.targetArmAt, DateTime(2026, 6, 2, 10));
      expect(before.smartWindowMinutes, 0);
      expect(before.needsOnsetWatch, isFalse);

      final atEvening = resolveActiveWakeContext(
        alarms: const [],
        config: config,
        now: DateTime(2026, 6, 1, 20),
      );
      expect(atEvening.source, WakeSource.autoEmergency);
      expect(atEvening.needsOnsetWatch, isTrue);
    });

    test(
      'trusted plan switches the target to the computed deadline + window',
      () {
        final plan = _plan(
          deadline: DateTime(2026, 6, 2, 7, 30),
          windowStart: DateTime(2026, 6, 2, 7, 0),
          onsetSec: DateTime(2026, 6, 1, 23).millisecondsSinceEpoch ~/ 1000,
        );
        final c = resolveActiveWakeContext(
          alarms: const [],
          config: _config(),
          plan: plan,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 6),
        );
        expect(c.source, WakeSource.autoPlanned);
        expect(c.targetArmAt, DateTime(2026, 6, 2, 7, 30));
        expect(c.smartWindowMinutes, 30);
        expect(c.smartWindowStart, DateTime(2026, 6, 2, 7, 0));
        expect(c.smartWindowEnd, DateTime(2026, 6, 2, 7, 30));
        expect(c.autoPlan, same(plan));
        expect(c.needsOnsetWatch, isFalse);
      },
    );

    test('smart wake off has no early-buzz window', () {
      final plan = _plan(
        deadline: DateTime(2026, 6, 2, 7, 30),
        windowStart: DateTime(2026, 6, 2, 7, 30),
      );
      final c = resolveActiveWakeContext(
        alarms: const [],
        config: _config(smart: 0),
        plan: plan,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 2, 6),
      );
      expect(c.source, WakeSource.autoPlanned);
      expect(c.smartWindowMinutes, 0);
      expect(c.smartWindowStart, isNull);
      expect(c.smartWindowEnd, isNull);
    });

    test(
      'capped Auto Wake window opens at the resolved start, not minutes',
      () {
        // onset 23:00 + 480 min need = 07:00 earliest, capped at 480 min max
        // sleep → deadline 07:00; 60-min requested window is capped to 30 min
        // → resolved start 06:30, while smartWindowMinutes stays 60.
        final plan = AutoWakeActivePlan(
          nightDayLabel: '2026-06-02',
          onsetTsSec: DateTime(2026, 6, 1, 23).millisecondsSinceEpoch ~/ 1000,
          trusted: true,
          windowStartEpoch:
              DateTime(2026, 6, 2, 6, 30).millisecondsSinceEpoch ~/ 1000,
          deadlineEpoch: DateTime(2026, 6, 2, 7).millisecondsSinceEpoch ~/ 1000,
          emergencyEpoch:
              DateTime(2026, 6, 2, 10).millisecondsSinceEpoch ~/ 1000,
          sleepNeedMin: 480,
          sleepNeedIsEstimate: false,
          armedRemoteId: 'BAND-A',
          rearmedToDeadline: true,
        );
        final c = resolveActiveWakeContext(
          alarms: const [],
          config: _config(smart: 60),
          plan: plan,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 6),
        );
        expect(c.source, WakeSource.autoPlanned);
        expect(c.smartWindowMinutes, 60);
        expect(c.smartWindowStart, DateTime(2026, 6, 2, 6, 30));
        expect(c.smartWakeOpenAt(DateTime(2026, 6, 2, 6, 15)), isFalse);
        expect(c.smartWakeOpenAt(DateTime(2026, 6, 2, 6, 30)), isTrue);
        expect(c.smartWakeOpenAt(DateTime(2026, 6, 2, 7)), isFalse);
      },
    );

    test(
      'un-rearmed deadline inside 5 min keeps the emergency fallback target',
      () {
        final deadline = DateTime(2026, 6, 2, 7, 30);
        final now = DateTime(2026, 6, 2, 7, 28);
        final pending = _plan(deadline: deadline, rearmed: false);
        final fallback = resolveActiveWakeContext(
          alarms: const [],
          config: _config(),
          plan: pending,
          pairedRemoteId: 'BAND-A',
          now: now,
        );
        expect(fallback.source, WakeSource.autoEmergency);
        expect(fallback.targetArmAt, DateTime(2026, 6, 2, 10));

        final armed = _plan(deadline: deadline, rearmed: true);
        final planned = resolveActiveWakeContext(
          alarms: const [],
          config: _config(),
          plan: armed,
          pairedRemoteId: 'BAND-A',
          now: now,
        );
        expect(planned.source, WakeSource.autoPlanned);
        expect(planned.targetArmAt, deadline);
      },
    );

    test(
      'a spent morning is never re-armed (fallback goes to the next day)',
      () {
        final c = resolveActiveWakeContext(
          alarms: const [],
          config: _config(),
          spentNightLabel: '2026-06-02',
          now: DateTime(2026, 6, 2, 6, 30),
        );
        expect(c.source, WakeSource.autoEmergency);
        expect(c.targetArmAt, DateTime(2026, 6, 3, 10));
        expect(c.needsOnsetWatch, isFalse);
      },
    );

    test('plan owned by a different band is ignored', () {
      final plan = _plan(deadline: DateTime(2026, 6, 2, 7, 30));
      final c = resolveActiveWakeContext(
        alarms: const [],
        config: _config(),
        plan: plan,
        pairedRemoteId: 'BAND-B',
        now: DateTime(2026, 6, 2, 6),
      );
      expect(c.source, WakeSource.autoEmergency);
      expect(c.targetArmAt, DateTime(2026, 6, 2, 10));
    });

    test('weekly mask skips inactive mornings', () {
      // Monday-only rule, checked on Tuesday evening: next active morning is
      // next Monday (2026-06-08).
      final c = resolveActiveWakeContext(
        alarms: const [],
        config: _config(mask: 1 << 0),
        now: DateTime(2026, 6, 2, 21),
      );
      expect(c.source, WakeSource.autoEmergency);
      expect(c.targetArmAt, DateTime(2026, 6, 8, 10));
      // Tuesday morning is not an active day, so no onset watch tonight.
      expect(c.needsOnsetWatch, isFalse);
    });

    test(
      'fixed and auto same morning: earlier wins and collision is surfaced',
      () {
        final fixed = _fixed(hour: 7, minute: 30, smart: 20);
        final c = resolveActiveWakeContext(
          alarms: [fixed],
          config: _config(),
          now: DateTime(2026, 6, 1, 21),
        );
        expect(c.source, WakeSource.fixed);
        expect(c.targetArmAt, DateTime(2026, 6, 2, 7, 30));
        expect(c.smartWindowMinutes, 20);
        expect(c.smartWindowStart, DateTime(2026, 6, 2, 7, 10));
        expect(c.collision, isNotNull);
        expect(c.collision!.fixedAt, DateTime(2026, 6, 2, 7, 30));
        expect(c.collision!.autoAt, DateTime(2026, 6, 2, 10));
        expect(c.collision!.fixedWins, isTrue);
        expect(c.collision!.fixedAlarmId, 'fixed');
      },
    );

    test('an auto deadline earlier than a fixed alarm wins the collision', () {
      final plan = _plan(
        deadline: DateTime(2026, 6, 2, 6, 15),
        windowStart: DateTime(2026, 6, 2, 5, 45),
      );
      final c = resolveActiveWakeContext(
        alarms: [_fixed()],
        config: _config(),
        plan: plan,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 2, 5),
      );
      expect(c.source, WakeSource.autoPlanned);
      expect(c.targetArmAt, DateTime(2026, 6, 2, 6, 15));
      expect(c.collision, isNotNull);
      expect(c.collision!.fixedWins, isFalse);
      expect(c.collision!.autoAt, DateTime(2026, 6, 2, 6, 15));
      expect(c.smartWindowStart, DateTime(2026, 6, 2, 5, 45));
    });

    test('same instant: fixed alarm wins the tie', () {
      final plan = _plan(
        deadline: DateTime(2026, 6, 2, 7, 30),
        windowStart: DateTime(2026, 6, 2, 7, 0),
      );
      final c = resolveActiveWakeContext(
        alarms: [_fixed(hour: 7, minute: 30)],
        config: _config(),
        plan: plan,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 2, 5),
      );
      expect(c.source, WakeSource.fixed);
      expect(c.collision!.fixedWins, isTrue);
    });

    test('different mornings do not collide; the earlier instant wins', () {
      // Monday-only Auto Wake checked Tuesday evening → Monday 2026-06-08.
      // A fixed daily 07:30 is tomorrow (2026-06-03), which is earlier.
      final c = resolveActiveWakeContext(
        alarms: [_fixed(hour: 7, minute: 30)],
        config: _config(mask: 1 << 0),
        now: DateTime(2026, 6, 2, 21),
      );
      expect(c.source, WakeSource.fixed);
      expect(c.targetArmAt, DateTime(2026, 6, 3, 7, 30));
      expect(c.collision, isNull);
    });

    test('untrusted stored plan never replaces the emergency fallback', () {
      final plan = _plan(
        deadline: DateTime(2026, 6, 2, 7, 30),
        trusted: false,
        rearmed: false,
      );
      final c = resolveActiveWakeContext(
        alarms: const [],
        config: _config(),
        plan: plan,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 2, 6),
      );
      expect(c.source, WakeSource.autoEmergency);
      expect(c.targetArmAt, DateTime(2026, 6, 2, 10));
    });

    test('armed instant helper accepts emergency/planned arms only for the '
        'right night and band', () {
      final plan = _plan(deadline: DateTime(2026, 6, 2, 7, 30));
      expect(
        autoWakeArmedInstantIsCurrent(
          armedAt: DateTime(2026, 6, 2, 7, 30),
          config: _config(),
          plan: plan,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 6),
        ),
        isTrue,
      );
      expect(
        autoWakeArmedInstantIsCurrent(
          armedAt: DateTime(2026, 6, 2, 10),
          config: _config(),
          plan: plan,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 6),
        ),
        isTrue,
      );
      expect(
        autoWakeArmedInstantIsCurrent(
          armedAt: DateTime(2026, 6, 2, 7, 30),
          config: _config(),
          plan: plan,
          pairedRemoteId: 'BAND-B',
          now: DateTime(2026, 6, 2, 6),
        ),
        isFalse,
      );
      expect(
        autoWakeArmedInstantIsCurrent(
          armedAt: DateTime(2026, 6, 2, 10),
          config: _config(),
          spentNightLabel: '2026-06-02',
          now: DateTime(2026, 6, 2, 6),
        ),
        isFalse,
      );
      // A 13:00 emergency fallback keeps its own calendar date identity.
      final afternoon = AutoWakeConfig(
        enabled: true,
        weekdaysMask: 0x7F,
        emergencyHour: 13,
        emergencyMinute: 0,
        maxSleepMinutes: 600,
        smartWindowMinutes: 30,
      );
      expect(
        autoWakeArmedInstantIsCurrent(
          armedAt: DateTime(2026, 6, 2, 13),
          config: afternoon,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 10),
        ),
        isTrue,
      );
    });
  });
}

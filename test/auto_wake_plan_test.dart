// Pure Auto Wake policy: config/serialization, sleep-need honesty, the
// single max-sleep plan math, the arm safety guard and DST-safe local anchors.
// No Flutter, BLE, DB or prefs.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart' show dayLabelOf;
import 'package:openstrap_edge/state/auto_wake.dart';

AutoWakeConfig _config({
  bool enabled = true,
  int mask = 0x7F,
  int? eh = 10,
  int? em = 0,
  int? maxSleep = 600,
  int? smart = 30,
}) => AutoWakeConfig(
  enabled: enabled,
  weekdaysMask: mask,
  emergencyHour: eh,
  emergencyMinute: em,
  maxSleepMinutes: maxSleep,
  smartWindowMinutes: smart,
);

void main() {
  group('AutoWakeConfig', () {
    test('off and incomplete by default; incomplete can never enable', () {
      const d = AutoWakeConfig.defaults;
      expect(d.enabled, isFalse);
      expect(d.isComplete, isFalse);
      expect(d.isEffective, isFalse);
      expect(_config(mask: 0).isComplete, isFalse);
      expect(_config(eh: null).isComplete, isFalse);
      expect(_config(em: null).isComplete, isFalse);
      expect(_config(maxSleep: null).isComplete, isFalse);
      expect(_config(maxSleep: 359).isComplete, isFalse);
      expect(_config(smart: null).isComplete, isFalse);
      expect(
        _config(smart: 0).isComplete,
        isTrue,
        reason: 'explicit smart-wake Off is a valid choice',
      );
      expect(_config(enabled: false).isEffective, isFalse);
      expect(_config().isEffective, isTrue);
    });

    test('weekday mask uses bit 0=Mon..6=Sun', () {
      final c = _config(mask: 0x1F);
      expect(c.isActiveOnWeekday(DateTime.monday), isTrue);
      expect(c.isActiveOnWeekday(DateTime.friday), isTrue);
      expect(c.isActiveOnWeekday(DateTime.saturday), isFalse);
      expect(c.isActiveOnWeekday(DateTime.sunday), isFalse);
      // Out-of-range weekday values are never active.
      expect(c.isActiveOnWeekday(0), isFalse);
      expect(c.isActiveOnWeekday(8), isFalse);
    });

    test('JSON round-trip keeps the complete rule', () {
      final c = _config(mask: 0x22, eh: 9, em: 45, maxSleep: 540, smart: 15);
      final decoded = AutoWakeConfig.tryParse(c.encode())!;
      expect(decoded, c);
      expect(decoded.isEffective, isTrue);
    });

    test(
      'malformed JSON returns null; incomplete stored rule comes up off',
      () {
        expect(AutoWakeConfig.tryParse(null), isNull);
        expect(AutoWakeConfig.tryParse('not json'), isNull);
        expect(AutoWakeConfig.tryParse('[]'), isNull);
        final incompleteEnabled = AutoWakeConfig.tryParse(
          '{"version":1,"enabled":true,"weekdaysMask":127}',
        )!;
        expect(incompleteEnabled.enabled, isFalse);
        expect(incompleteEnabled.isEffective, isFalse);
        // Unknown/extra weekday bits are masked off.
        final extra = AutoWakeConfig.tryParse(
          '{"version":1,"enabled":true,"weekdaysMask":255,'
          '"emergencyHour":10,"emergencyMinute":0,'
          '"maxSleepMinutes":600,"smartWindowMinutes":30}',
        )!;
        expect(extra.weekdaysMask, 0x7F);
      },
    );

    test('unsupported serialized version is discarded', () {
      final future = _config().copyWith(version: 99);
      expect(AutoWakeConfig.tryParse(future.encode()), isNull);
      expect(AutoWakeConfig.fromJson(future.toJson()).isEffective, isFalse);
    });
  });

  group('sleep need and personal RHR', () {
    test(
      'learned need is used as-is; missing becomes flagged 8 h estimate',
      () {
        expect(
          resolveAutoWakeSleepNeed(465.0),
          const AutoWakeSleepNeed(minutes: 465, isEstimate: false),
        );
        expect(
          resolveAutoWakeSleepNeed(null),
          const AutoWakeSleepNeed(minutes: 480, isEstimate: true),
        );
        expect(
          resolveAutoWakeSleepNeed(double.nan),
          const AutoWakeSleepNeed(minutes: 480, isEstimate: true),
        );
        expect(
          resolveAutoWakeSleepNeed(0),
          const AutoWakeSleepNeed(minutes: 480, isEstimate: true),
        );
      },
    );

    test('personal RHR needs >= 3 valid nights and takes the median', () {
      expect(autoWakePersonalRhr([]), isNull);
      expect(autoWakePersonalRhr([55, 56]), isNull);
      expect(autoWakePersonalRhr([55, 0, -1, double.nan]), isNull);
      expect(autoWakePersonalRhr([60, 52, 54, 56]), 55.0);
    });
  });

  group('computeAutoWakePlan (max-sleep mode only)', () {
    final onset = DateTime(2026, 6, 1, 23, 0);
    final emergency = DateTime(2026, 6, 2, 10, 0);

    test('normal free-day plan: need + smart window, capped by max sleep', () {
      final p = computeAutoWakePlan(
        onset: onset,
        trusted: true,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        emergencyAt: emergency,
        maxSleepMinutes: 600,
        smartWindowMinutes: 30,
      );
      expect(p.earliest, DateTime(2026, 6, 2, 7, 0));
      expect(p.deadline, DateTime(2026, 6, 2, 7, 30));
      expect(p.windowStart, DateTime(2026, 6, 2, 7, 0));
      expect(p.emergencyAt, emergency);
    });

    test('max sleep caps a late bedtime; window keeps 30 min but min 5', () {
      final late = DateTime(2026, 6, 1, 2, 0);
      final p = computeAutoWakePlan(
        onset: late,
        trusted: true,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        emergencyAt: emergency,
        maxSleepMinutes: 480,
        smartWindowMinutes: 60,
      );
      // need ends 10:00, raw +60 would be 11:00, onset + 8 h caps at 10:00.
      expect(p.deadline, DateTime(2026, 6, 1, 10, 0));
      expect(p.windowStart, DateTime(2026, 6, 1, 9, 30));
    });

    test('a cap near the earliest time still opens the capped window', () {
      // earliest = 07:00, raw = 07:30; maxSleep caps the deadline at 07:03.
      // The window start is min(earliest, deadline - 30 min) = 06:33; the
      // 5-minute floor only guards a sub-5-minute smart window.
      final p = computeAutoWakePlan(
        onset: onset,
        trusted: true,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        emergencyAt: emergency,
        maxSleepMinutes: 483,
        smartWindowMinutes: 30,
      );
      expect(p.deadline, DateTime(2026, 6, 2, 7, 3));
      expect(p.windowStart, DateTime(2026, 6, 2, 6, 33));
    });

    test('smart wake off means windowStart == deadline', () {
      final p = computeAutoWakePlan(
        onset: onset,
        trusted: true,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        emergencyAt: emergency,
        maxSleepMinutes: 600,
        smartWindowMinutes: 0,
      );
      expect(p.deadline, p.earliest);
      expect(p.windowStart, p.deadline);
    });

    test(
      'a trusted free-day deadline may pass the emergency fallback time',
      () {
        final late = DateTime(2026, 6, 2, 2, 30);
        final p = computeAutoWakePlan(
          onset: late,
          trusted: true,
          sleepNeedMin: 480,
          sleepNeedIsEstimate: false,
          emergencyAt: DateTime(2026, 6, 2, 10, 0),
          maxSleepMinutes: 600,
          smartWindowMinutes: 30,
        );
        // earliest 10:30, raw 11:00, max-sleep cap 12:30 → 11:00 (> fallback).
        expect(p.deadline, DateTime(2026, 6, 2, 11, 0));
      },
    );

    test('untrusted onset holds the emergency fallback exactly', () {
      final p = computeAutoWakePlan(
        onset: onset,
        trusted: false,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        emergencyAt: emergency,
        maxSleepMinutes: 600,
        smartWindowMinutes: 30,
      );
      expect(p.deadline, emergency);
      expect(p.windowStart, emergency);
      expect(p.trusted, isFalse);
    });

    test('estimate flag and values travel through the plan', () {
      final p = computeAutoWakePlan(
        onset: onset,
        trusted: true,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: true,
        emergencyAt: emergency,
        maxSleepMinutes: 600,
        smartWindowMinutes: 15,
      );
      expect(p.sleepNeedMin, 480);
      expect(p.sleepNeedIsEstimate, isTrue);
      expect(p.onset, onset);
      expect(p.trusted, isTrue);
      expect(p.maxSleepMinutes, 600);
      expect(p.smartWindowMinutes, 15);
    });

    test('arm safety guard refuses a deadline <= now + 5 min', () {
      final now = DateTime(2026, 6, 2, 7, 0);
      expect(
        autoWakeDeadlineIsArmable(DateTime(2026, 6, 2, 7, 5), now),
        isFalse,
      );
      expect(
        autoWakeDeadlineIsArmable(DateTime(2026, 6, 2, 7, 0), now),
        isFalse,
      );
      expect(
        autoWakeDeadlineIsArmable(DateTime(2026, 6, 2, 6, 59), now),
        isFalse,
      );
      expect(
        autoWakeDeadlineIsArmable(DateTime(2026, 6, 2, 7, 5, 1), now),
        isTrue,
      );
    });
  });

  group('local calendar anchors', () {
    test('wake morning flips at local noon, not at midnight', () {
      expect(
        autoWakeMorningOf(DateTime(2026, 6, 2, 0, 1)),
        DateTime(2026, 6, 2),
      );
      expect(
        autoWakeMorningOf(DateTime(2026, 6, 2, 11, 59)),
        DateTime(2026, 6, 2),
      );
      expect(
        autoWakeMorningOf(DateTime(2026, 6, 2, 12, 0)),
        DateTime(2026, 6, 3),
      );
      expect(
        autoWakeNightLabel(DateTime(2026, 6, 3)),
        dayLabelOf(DateTime(2026, 6, 3)),
      );
    });

    test('evening start is 20:00 local on the evening before the wake', () {
      expect(
        autoWakeEveningStartFor(DateTime(2026, 1, 1)),
        DateTime(2025, 12, 31, 20, 0),
      );
    });

    test('alarm night label uses the noon-to-noon window', () {
      expect(
        autoWakeAlarmNightLabel(DateTime(2026, 6, 2, 7, 30)),
        '2026-06-02',
      );
      expect(
        autoWakeAlarmNightLabel(DateTime(2026, 6, 2, 22, 0)),
        '2026-06-03',
      );
      expect(
        autoWakeAlarmNightLabel(DateTime(2026, 6, 2, 12, 0)),
        '2026-06-03',
      );
    });

    test('spent night label uses the local calendar date of the wake', () {
      expect(
        autoWakeSpentNightLabel(DateTime(2026, 6, 2, 7, 30)),
        '2026-06-02',
      );
      expect(
        autoWakeSpentNightLabel(DateTime(2026, 6, 2, 13, 0)),
        '2026-06-02',
        reason: 'an afternoon fallback must not spend the next morning',
      );
      expect(
        autoWakeSpentNightLabel(DateTime(2026, 6, 2, 15, 0)),
        '2026-06-02',
        reason: 'an afternoon fixed alarm spends only its own day',
      );
    });

    test('DST week keeps the wall-clock emergency time', () {
      // Europe/US spring-forward days exist in local time; constructing via
      // the calendar fields preserves the wall-clock time rather than adding
      // 24 elapsed hours.
      final wake = DateTime(2026, 3, 9);
      final config = _config(eh: 10, em: 0);
      expect(
        autoWakeEmergencyInstant(config, wake),
        DateTime(2026, 3, 9, 10, 0),
      );
    });
  });

  group('AutoWakeActivePlan serialization', () {
    final plan = AutoWakeActivePlan(
      nightDayLabel: '2026-06-02',
      onsetTsSec: DateTime(2026, 6, 1, 23, 0).millisecondsSinceEpoch ~/ 1000,
      trusted: true,
      windowStartEpoch:
          DateTime(2026, 6, 2, 7, 0).millisecondsSinceEpoch ~/ 1000,
      deadlineEpoch: DateTime(2026, 6, 2, 7, 30).millisecondsSinceEpoch ~/ 1000,
      emergencyEpoch:
          DateTime(2026, 6, 2, 10, 0).millisecondsSinceEpoch ~/ 1000,
      sleepNeedMin: 480,
      sleepNeedIsEstimate: true,
      armedRemoteId: 'BAND-A',
      rearmedToDeadline: true,
    );

    test('round-trips every field', () {
      final decoded = AutoWakeActivePlan.tryParse(plan.encode())!;
      expect(decoded, plan);
      expect(decoded.onset, DateTime(2026, 6, 1, 23, 0));
      expect(decoded.deadline, DateTime(2026, 6, 2, 7, 30));
      expect(decoded.windowStart, DateTime(2026, 6, 2, 7, 0));
    });

    test('malformed or incomplete plan JSON returns null', () {
      expect(AutoWakeActivePlan.tryParse(null), isNull);
      expect(AutoWakeActivePlan.tryParse('{}'), isNull);
      expect(
        AutoWakeActivePlan.tryParse('{"nightDayLabel":"2026-02-31"}'),
        isNull,
      );
      final badOwner = plan.toJson()..['armedRemoteId'] = 7;
      expect(AutoWakeActivePlan.tryFromJson(badOwner), isNull);
      final badTrusted = plan.toJson()..['trusted'] = 'yes';
      expect(AutoWakeActivePlan.tryFromJson(badTrusted), isNull);
      expect(
        AutoWakeActivePlan.tryParse(plan.copyWith(version: 99).encode()),
        isNull,
      );
    });

    test('sameWindowAs ignores only the rearm bookkeeping flag', () {
      final notRearmed = plan.copyWith(rearmedToDeadline: false);
      expect(notRearmed.sameWindowAs(plan), isTrue);
      expect(notRearmed == plan, isFalse);
      expect(
        plan.copyWith(deadlineEpoch: plan.deadlineEpoch + 1).sameWindowAs(plan),
        isFalse,
      );
    });
  });
}

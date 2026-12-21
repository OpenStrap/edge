// A DISABLE_ALARM write that never reaches the band (write timeout, GATT
// error, link not ready) must not be reported as a cancel. The strap keeps
// its armed epoch and buzzes; if the app forgets the epoch on a failed write,
// nothing ever re-sends the disable.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';

BleEngine _engine(bool delivered, List<Uint8List> writes) {
  final engine = BleEngine(onRecord: (_, _) async {}, onState: (_) {});
  engine.debugInstallFakeLink(
    onWrite: (f) async {
      writes.add(f);
      return delivered;
    },
    listening: true,
  );
  return engine;
}

void main() {
  test('disableAlarm reports whether the write reached the band', () async {
    final failed = <Uint8List>[];
    expect(await _engine(false, failed).disableAlarm(), isFalse);
    expect(failed, isNotEmpty);

    final ok = <Uint8List>[];
    expect(await _engine(true, ok).disableAlarm(), isTrue);
  });

  test('every day off + failed disable keeps the armed epoch for a retry',
      () async {
    final writes = <Uint8List>[];
    final r = await armNextScheduledOccurrence(
      engine: _engine(false, writes),
      schedule: fillDefaultAlarmSchedule(const []),
      currentArmedEpoch: 1800000000,
    );
    expect(writes, isNotEmpty, reason: 'the disable was attempted');
    expect(r.disabled, isFalse,
        reason: 'the caller clears its armed epoch on disabled:true');
    expect(r.epoch, isNull);
    expect(r.failed, isTrue);
  });

  test('a failed arm is told apart from an arm that already matches',
      () async {
    final schedule = fillDefaultAlarmSchedule([
      for (var d = 0; d < 7; d++)
        AlarmScheduleEntry(weekday: d, hour: 7, minute: 0, enabled: true),
    ]);
    final now = DateTime(2026, 10, 20, 22);
    final writes = <Uint8List>[];
    final failed = await armNextScheduledOccurrence(
      engine: _engine(false, writes),
      schedule: schedule,
      currentArmedEpoch: null,
      now: now,
    );
    expect(writes, isNotEmpty, reason: 'the arm was attempted');
    expect(failed.epoch, isNull);
    expect(failed.failed, isTrue);

    final next = nextAlarmOccurrence(schedule, now)!;
    final same = await armNextScheduledOccurrence(
      engine: _engine(false, []),
      schedule: schedule,
      currentArmedEpoch: next.millisecondsSinceEpoch ~/ 1000,
      now: now,
    );
    expect(same.epoch, isNull);
    expect(same.failed, isFalse, reason: 'nothing to write is not a failure');
  });

  test('every day off + delivered disable reports disabled', () async {
    final r = await armNextScheduledOccurrence(
      engine: _engine(true, []),
      schedule: fillDefaultAlarmSchedule(const []),
      currentArmedEpoch: 1800000000,
    );
    expect(r.disabled, isTrue);
    expect(r.failed, isFalse);
  });

  test('armNextAlarm preserves strap arm inside skew grace until fire or expiry',
      () async {
    final armedAt = DateTime(2026, 12, 17, 11, 0);
    final armedEpoch = armedAt.millisecondsSinceEpoch ~/ 1000;
    const oneTime = AlarmItem(
      id: 'once_11',
      hour: 11,
      minute: 0,
      weekdaysMask: kAlarmOneTime,
      onceDate: '2026-12-17',
      enabled: true,
    );

    // 20 s past phone clock, alarm still enabled: no BLE write (keep strap armed).
    final graceWrites = <Uint8List>[];
    final inGrace = await armNextAlarm(
      engine: _engine(true, graceWrites),
      alarms: const [oneTime],
      currentArmedEpoch: armedEpoch,
      now: armedAt.add(const Duration(seconds: 20)),
    );
    expect(graceWrites, isEmpty);
    expect(inGrace.disabled, isFalse);
    expect(inGrace.failed, isFalse);

    // Post-fire (allowSkewGrace: false): immediately disarms when no next alarm.
    final fireWrites = <Uint8List>[];
    final afterFire = await armNextAlarm(
      engine: _engine(true, fireWrites),
      alarms: const [oneTime],
      currentArmedEpoch: armedEpoch,
      now: armedAt.add(const Duration(seconds: 20)),
      allowSkewGrace: false,
    );
    expect(fireWrites, isNotEmpty);
    expect(afterFire.disabled, isTrue);

    // User disabled the alarm during grace: disarms immediately.
    final disabledWrites = <Uint8List>[];
    final userDisabled = await armNextAlarm(
      engine: _engine(true, disabledWrites),
      alarms: [oneTime.copyWith(enabled: false)],
      currentArmedEpoch: armedEpoch,
      now: armedAt.add(const Duration(seconds: 20)),
    );
    expect(disabledWrites, isNotEmpty);
    expect(userDisabled.disabled, isTrue);

    // Grace elapsed (>= 60 s): disarms spent alarm.
    final expiredWrites = <Uint8List>[];
    final afterGrace = await armNextAlarm(
      engine: _engine(true, expiredWrites),
      alarms: const [oneTime],
      currentArmedEpoch: armedEpoch,
      now: armedAt.add(kAlarmSkewGrace),
    );
    expect(expiredWrites, isNotEmpty);
    expect(afterGrace.disabled, isTrue);
  });

  test('armNextAlarm replaces a future arm when an earlier alarm is saved',
      () async {
    final now = DateTime(2026, 12, 16, 22, 0);
    final sevenAm = DateTime(2026, 12, 17, 7, 0);
    final sixThirty = DateTime(2026, 12, 17, 6, 30);
    final writes = <Uint8List>[];
    final r = await armNextAlarm(
      engine: _engine(true, writes),
      alarms: const [
        AlarmItem(
          id: 'a7',
          hour: 7,
          minute: 0,
          weekdaysMask: kAlarmEveryDayMask,
          enabled: true,
        ),
        AlarmItem(
          id: 'a630',
          hour: 6,
          minute: 30,
          weekdaysMask: kAlarmEveryDayMask,
          enabled: true,
        ),
      ],
      currentArmedEpoch: sevenAm.millisecondsSinceEpoch ~/ 1000,
      now: now,
    );
    expect(writes, isNotEmpty);
    expect(r.epoch, sixThirty.millisecondsSinceEpoch ~/ 1000);
    expect(r.failed, isFalse);
  });
}

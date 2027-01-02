// Regression for the headless-re-arm-skips-confirmation bug: when
// armNextScheduledOccurrence's same-epoch dedupe returns epoch: null, the
// re-arm/poll block in runHeadlessSync never runs, so a live ALARM_SET (event
// 56) arriving on that same connection has to be caught by the onEvent
// callback directly, mirroring foreground's unconditional AlarmConfirmation
// self-heal. See handleHeadlessAlarmEvent's doc comment.

import 'dart:io' show sleep;

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/state/auto_wake.dart';
import 'package:openstrap_edge/sync/background_sync.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ALARM_SET flips alarm_epoch_confirmed to true even with no prior arm',
      () async {
    SharedPreferences.setMockInitialValues({
      'alarm_epoch': 1234,
      'alarm_epoch_confirmed': false,
    });

    await handleHeadlessAlarmEvent(proto.EventId.strapDrivenAlarmSet);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('alarm_epoch_confirmed'), isTrue);
  });

  test('a 56 replayed from an earlier arm does not confirm the current one',
      () async {
    // Wednesday 22:00 arm; the strap re-sends Monday 22:00's ALARM_SET.
    const wedArmMs = 1750284000000;
    const monSec = wedArmMs ~/ 1000 - 2 * 86400;
    SharedPreferences.setMockInitialValues({
      'alarm_epoch': wedArmMs ~/ 1000 + 9 * 3600,
      'alarm_set_at_ms': wedArmMs,
      'alarm_epoch_confirmed': false,
    });

    await handleHeadlessAlarmEvent(proto.EventId.strapDrivenAlarmSet,
        tsSec: monSec);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('alarm_epoch_confirmed'), isFalse);
  });

  test('a 56 stamped after this arm (or with an unset RTC) still confirms',
      () async {
    const armMs = 1750284000000;
    for (final ts in <int?>[armMs ~/ 1000 + 3, armMs ~/ 1000 - 60, 12345]) {
      SharedPreferences.setMockInitialValues({
        'alarm_epoch': armMs ~/ 1000 + 9 * 3600,
        'alarm_set_at_ms': armMs,
        'alarm_epoch_confirmed': false,
      });
      await handleHeadlessAlarmEvent(proto.EventId.strapDrivenAlarmSet,
          tsSec: ts);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('alarm_epoch_confirmed'), isTrue, reason: 'ts=$ts');
    }
  });

  test('an unrelated event id leaves the flag untouched', () async {
    SharedPreferences.setMockInitialValues({
      'alarm_epoch': 1234,
      'alarm_epoch_confirmed': false,
    });

    await handleHeadlessAlarmEvent(57); // strapDrivenAlarmExecuted, not SET

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('alarm_epoch_confirmed'), isFalse);
    expect(prefs.getInt('alarm_fired_for_epoch'), 1234);
  });

  test('event 57 must match the armed wake slot and band owner', () async {
    // Armed at 22:00 (1750000000) for tomorrow 07:00 (1750032400) on BAND-A:
    // an event 57 stamped at 22:10 (after setAtMs, but hours before armed) must
    // NOT mark 07:00 as fired.
    SharedPreferences.setMockInitialValues({
      'alarm_remote_id': 'BAND-A',
      'alarm_epoch': 1750032400,
      'alarm_set_at_ms': 1750000000 * 1000,
    });

    await handleHeadlessAlarmEvent(57, tsSec: 1750000600, remoteId: 'BAND-A');
    var prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('alarm_fired_for_epoch'), isNull);

    // Event 57 at the actual wake time from a DIFFERENT band must be ignored.
    await handleHeadlessAlarmEvent(57, tsSec: 1750032402, remoteId: 'BAND-B');
    prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('alarm_fired_for_epoch'), isNull);

    // Event 57 at the actual wake time from BAND-A records the fire.
    await handleHeadlessAlarmEvent(57, tsSec: 1750032402, remoteId: 'BAND-A');
    prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('alarm_fired_for_epoch'), 1750032400);
  });

  test('a delayed 57 from the previous minute does not spend the armed slot',
      () async {
    // 07:01 armed; a late event 57 stamped 07:00 belongs to the alarm before.
    const armed = 1750032460;
    SharedPreferences.setMockInitialValues({
      'alarm_remote_id': 'BAND-A',
      'alarm_epoch': armed,
      'alarm_set_at_ms': (armed - 50) * 1000,
    });
    await handleHeadlessAlarmEvent(57, tsSec: armed - 60, remoteId: 'BAND-A');
    var prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('alarm_fired_for_epoch'), isNull);

    // A fire a few seconds early (clock drift) still counts.
    await handleHeadlessAlarmEvent(57, tsSec: armed - 5, remoteId: 'BAND-A');
    prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('alarm_fired_for_epoch'), armed);
  });

  test('a fired alarm marks its Auto Wake night spent and clears the plan',
      () async {
    const armed = 1750032400;
    SharedPreferences.setMockInitialValues({
      'alarm_remote_id': 'BAND-A',
      'alarm_epoch': armed,
      'alarm_set_at_ms': (armed - 50) * 1000,
      kAutoWakeActivePlanKey: '{"stale":"plan"}',
    });
    await handleHeadlessAlarmEvent(57, tsSec: armed + 2, remoteId: 'BAND-A');
    final prefs = await SharedPreferences.getInstance();
    final slot =
        DateTime.fromMillisecondsSinceEpoch(armed * 1000);
    expect(prefs.getString(kAutoWakeSpentNightKey),
        autoWakeSpentNightLabel(slot));
    expect(prefs.getString(kAutoWakeActivePlanKey), isNull);
  });

  test('an afternoon fired alarm does not spend the next morning', () async {
    final afternoon = DateTime(2026, 6, 6, 15, 0);
    final armed = afternoon.millisecondsSinceEpoch ~/ 1000;
    SharedPreferences.setMockInitialValues({
      'alarm_remote_id': 'BAND-A',
      'alarm_epoch': armed,
      'alarm_set_at_ms': (armed - 50) * 1000,
    });
    await handleHeadlessAlarmEvent(57, tsSec: armed + 2, remoteId: 'BAND-A');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(kAutoWakeSpentNightKey), '2026-06-06',
        reason: 'the next morning (2026-06-07) must stay available');
  });

  test('a 56 that lands while setAlarm still awaits its reply confirms the arm',
      () {
    SharedPreferences.setMockInitialValues({});
    fakeAsync((fa) {
      int? latchAtMs;
      headlessArmAndConfirm(() async {
        // The strap latches mid-write, then the reply wait runs on.
        latchAtMs = DateTime.now().millisecondsSinceEpoch;
        sleep(const Duration(milliseconds: 5));
        await Future<void>.delayed(const Duration(seconds: 5));
        return (epoch: 1750000000, disabled: false, failed: false, echoed: false);
      }, (sinceMs) async => latchAtMs != null && latchAtMs! >= sinceMs);
      fa.elapse(const Duration(seconds: 40));
    });
    return SharedPreferences.getInstance().then((prefs) {
      expect(prefs.getInt('alarm_epoch'), 1750000000);
      expect(prefs.getBool('alarm_epoch_confirmed'), isTrue);
    });
  });

  test('an arm the band never confirms leaves the alert for the next launch',
      () async {
    SharedPreferences.setMockInitialValues({});
    final epoch = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 36000;
    fakeAsync((fa) {
      headlessArmAndConfirm(
        () async =>
            (epoch: epoch, disabled: false, failed: false, echoed: false),
        (sinceMs) async => false,
      );
      fa.elapse(const Duration(seconds: 40));
    });
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('alarm_epoch_confirmed'), isFalse);
    expect(
        alarmLatchAlertResumeDelay(prefs.getStringList('alarm_latch_alert'),
            savedEpoch: epoch,
            confirmed: false,
            nowMs: DateTime.now().millisecondsSinceEpoch),
        isNotNull);

    // A later arm the band does confirm drops it.
    await headlessArmAndConfirm(
      () async => (
        epoch: epoch + 86400,
        disabled: false,
        failed: false,
        echoed: true
      ),
      (sinceMs) async => false,
    );
    expect(prefs.getStringList('alarm_latch_alert'), isNull);
  });

  test('a reply that echoed the wake time confirms without the latch wait',
      () async {
    SharedPreferences.setMockInitialValues({});
    await headlessArmAndConfirm(
      () async => (epoch: 1750000000, disabled: false, failed: false, echoed: true),
      (sinceMs) async => fail('must not wait for event 56'),
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('alarm_epoch'), 1750000000);
    expect(prefs.getBool('alarm_epoch_confirmed'), isTrue);
  });
}

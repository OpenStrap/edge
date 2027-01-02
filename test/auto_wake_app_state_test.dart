// AppState wiring: saving a complete Auto Wake rule persists it, arms the
// resolved emergency fallback on the connected band and clearing all alarms
// also turns Auto Wake off while keeping the rule fields.

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/state/auto_wake.dart';
import 'package:openstrap_edge/state/auto_wake_runtime.dart';
import 'package:openstrap_edge/state/wake_context.dart';

import 'support/app_state_sync_harness.dart';

const _db = 'auto_wake_app_state_test.db';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => deriveDbSetUp(_db));
  tearDown(() => deriveDbTearDown(_db));

  test('saving a rule persists and arms the emergency fallback',
      syncCase((rig, timers) async {
    await rig.openAndSettle();
    rig.engine.events.clear();
    const config = AutoWakeConfig(
      enabled: true,
      weekdaysMask: 0x7F,
      emergencyHour: 10,
      emergencyMinute: 0,
      maxSleepMinutes: 600,
      smartWindowMinutes: 30,
    );
    final ok = await rig.app.saveAutoWakeConfig(config);
    expect(ok, isTrue);
    expect(rig.app.autoWakeConfig, config);

    final prefs = await SharedPreferences.getInstance();
    expect(readAutoWakeConfig(prefs), config);

    final now = DateTime.now();
    final expected = resolveActiveWakeContext(
      alarms: const [],
      config: config,
      plan: rig.app.autoWakePlan,
      spentNightLabel: rig.app.autoWakeSpentNight,
      pairedRemoteId: kRemoteId,
      now: now,
    );
    expect(expected.source, WakeSource.autoEmergency);
    final armEvents = [
      for (final e in rig.engine.events)
        if (e.startsWith('armAlarm:')) e,
    ];
    expect(armEvents, isNotEmpty);
    expect(
      armEvents.last,
      'armAlarm:${expected.targetArmAt!.millisecondsSinceEpoch ~/ 1000}',
    );
  }));

  test('turn off all alarms also disables Auto Wake and clears its plan',
      syncCase((rig, timers) async {
    await rig.openAndSettle();
    const config = AutoWakeConfig(
      enabled: true,
      weekdaysMask: 0x7F,
      emergencyHour: 10,
      emergencyMinute: 0,
      maxSleepMinutes: 600,
      smartWindowMinutes: 30,
    );
    expect(await rig.app.saveAutoWakeConfig(config), isTrue);
    final prefs = await SharedPreferences.getInstance();
    final plan = AutoWakeActivePlan(
      nightDayLabel: autoWakeNightLabel(autoWakeMorningOf(DateTime.now())),
      onsetTsSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      trusted: true,
      windowStartEpoch:
          DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch ~/
              1000,
      deadlineEpoch:
          DateTime.now().add(const Duration(hours: 3)).millisecondsSinceEpoch ~/
              1000,
      emergencyEpoch: DateTime.now()
              .add(const Duration(hours: 4))
              .millisecondsSinceEpoch ~/
          1000,
      sleepNeedMin: 480,
      sleepNeedIsEstimate: true,
      armedRemoteId: kRemoteId,
    );
    await writeAutoWakeActivePlan(prefs, plan);
    expect(await rig.app.disableAllAlarms(), isTrue);
    expect(rig.app.autoWakeConfig.enabled, isFalse);
    expect(rig.app.autoWakeConfig.isComplete, isTrue,
        reason: 'rule fields are kept so it can be switched back on');
    expect(rig.app.autoWakePlan, isNull);
    expect(readAutoWakeActivePlan(prefs), isNull);
  }));
}

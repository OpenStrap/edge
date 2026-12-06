// HrThresholdAlert policy + the gate it rides (health category, normal
// priority: quiet hours and the health mute apply, no bypass).

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show kBleHrs;
import 'package:openstrap_edge/ble/hrs_link.dart';
import 'package:openstrap_edge/data/db.dart' show LocalDb;
import 'package:openstrap_edge/data/models.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/paired_device.dart' show PairedDevice;
import 'package:openstrap_edge/state/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/notify/hr_threshold_alert.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';

final t0 = DateTime(2026, 12, 5, 14, 0, 0);
DateTime at(int sec) => t0.add(Duration(seconds: sec));

/// Feed [hr] once a second from [from] to [to] seconds; returns the seconds
/// at which the policy asked to notify.
List<int> run(HrThresholdAlert a, int from, int to, int? Function(int) hr,
    {bool Function(int)? workout, bool confirm = false}) {
  final asks = <int>[];
  for (var s = from; s <= to; s++) {
    if (a.onSample(at(s), hr(s), workoutLive: workout?.call(s) ?? false)) {
      asks.add(s);
      if (confirm) a.confirmFired(at(s));
    }
  }
  return asks;
}

void main() {
  HrThresholdAlert mk({int? target = 120}) => HrThresholdAlert()..target = target;

  test('a request refused with canAsk does not start the retry window', () {
    final a = mk();
    run(a, 0, 59, (_) => 125);
    expect(a.onSample(at(60), 125, canAsk: false), isFalse);
    expect(a.onSample(at(61), 125), isTrue);
  });

  test('no target set: never fires', () {
    expect(run(mk(target: null), 0, 600, (_) => 200), isEmpty);
  });

  test('sustained at or above target fires once the hold has passed', () {
    final asks = run(mk(), 0, 120, (_) => 120, confirm: true);
    expect(asks, [60]); // AT the target counts; hold is 60 s
  });

  test('a spike shorter than the hold is ignored', () {
    final a = mk();
    expect(run(a, 0, 40, (s) => s < 30 ? 80 : 125), isEmpty);
    expect(run(a, 41, 55, (_) => 90), isEmpty);
  });

  test('stays quiet while still above after the alert', () {
    final a = mk();
    expect(run(a, 0, 3600, (_) => 125, confirm: true), [60]);
  });

  test('re-arms only after dropping to target minus margin, then cooldown', () {
    final a = mk();
    expect(run(a, 0, 100, (_) => 125, confirm: true), [60]);
    // dips to 117: inside the margin (needs <= 115), so no re-arm
    run(a, 101, 130, (_) => 117);
    expect(run(a, 131, 300, (_) => 125, confirm: true), isEmpty);
    // real drop to 110, then back up: re-armed but cooldown (30 min) holds
    run(a, 301, 330, (_) => 110);
    expect(run(a, 331, 700, (_) => 125, confirm: true), isEmpty);
    // after the cooldown a new excursion fires
    run(a, 701, 2200, (_) => 110);
    final later = run(a, 2201, 2400, (_) => 125, confirm: true);
    expect(later.length, 1);
  });

  test('a missing reading or a stream gap resets the hold', () {
    final a = mk();
    run(a, 0, 50, (_) => 125);
    a.onSample(at(51), null);
    expect(run(a, 52, 100, (_) => 125), isEmpty); // hold restarted at 52
    final b = mk();
    run(b, 0, 50, (_) => 125);
    // 40 s of silence (> maxGap), then readings resume
    expect(run(b, 90, 140, (_) => 125), isEmpty);
    expect(run(b, 141, 160, (_) => 125), [150]);
  });

  test('workout live suppresses and does not carry hold across', () {
    final a = mk();
    expect(run(a, 0, 200, (_) => 140, workout: (_) => true), isEmpty);
    // workout ends: the hold starts fresh
    expect(run(a, 201, 250, (_) => 140), isEmpty);
    expect(run(a, 251, 270, (_) => 140), [261]);
  });

  test('stillness gate: a fast ramp is treated as exertion', () {
    final a = mk();
    // 80 -> 125 within a minute, then holds above target
    final asks = run(a, 0, 150, (s) => s < 30 ? 80 + s * 2 : 125);
    expect(asks.where((s) => s < 90), isEmpty);
    // once the ramp leaves the 2-minute window it may fire
    expect(asks, isNotEmpty);
    // gate off: fires as soon as the hold passes
    final b = mk()..stillOnly = false;
    expect(run(b, 0, 150, (s) => s < 30 ? 80 + s * 2 : 125).first, lessThan(95));
  });

  test('an unconfirmed ask (quiet hours drop) is retried, not lost', () {
    final a = mk();
    final asks = run(a, 0, 700, (_) => 125); // caller never confirms
    expect(asks, [60, 360, 660]); // every 5 minutes
    a.confirmFired(at(700));
    expect(run(a, 701, 1500, (_) => 125), isEmpty);
  });

  test('a drop while the alert is being presented keeps the re-arm', () {
    final a = mk();
    final asks = run(a, 0, 100, (_) => 125);
    expect(asks, [60]);
    run(a, 101, 110, (_) => 110); // dips below target - margin
    a.confirmFired(at(111)); // the late confirm of the 60 s ask
    // new excursion after the cooldown still alerts
    final again = run(a, 3000, 3100, (_) => 125);
    expect(again, isNotEmpty);
  });

  test('reset forgets hold and cooldown (setting changed)', () {
    final a = mk();
    run(a, 0, 59, (_) => 125);
    a.reset();
    a.target = 140;
    // 59 s of hold is gone: the first 60 s above the new target start fresh
    expect(run(a, 60, 100, (_) => 145), isEmpty);
    expect(run(a, 101, 130, (_) => 145), isNotEmpty);
  });

  test('a dip during a workout re-arms', () {
    final a = mk();
    expect(run(a, 0, 100, (_) => 125, confirm: true), [60]);
    run(a, 101, 110, (_) => 110, workout: (_) => true);
    expect(run(a, 111, 2000, (_) => 125, confirm: true), isNotEmpty);
  });

  test('breakHold: a device switch mid-hold restarts the hold', () {
    final a = mk();
    run(a, 0, 59, (_) => 125);
    a.breakHold();
    expect(run(a, 60, 118, (_) => 125), isEmpty);
    expect(run(a, 119, 125, (_) => 125), isNotEmpty);
  });

  test('restore: a restart mid-excursion does not repeat the alert', () {
    final a = mk()..restore(at(-600), now: at(0));
    expect(run(a, 0, 300, (_) => 125), isEmpty);
    run(a, 301, 310, (_) => 100); // drop re-arms
    expect(run(a, 311, 3000, (_) => 125), isNotEmpty);
  });

  test('restore: a day-old stamp is ignored, first excursion still fires', () {
    final a = mk()..restore(at(-86400), now: at(0));
    expect(run(a, 0, 100, (_) => 125), [60]);
  });

  test('restore: a future stamp is ignored, first excursion still fires', () {
    final a = mk()..restore(at(600), now: at(0));
    expect(run(a, 0, 100, (_) => 125), [60]);
  });

  group('gate: health category, normal priority', () {
    setUp(() => SharedPreferences.setMockInitialValues(const {}));

    NotificationEvent ev() => const NotificationEvent(
          dedupeKey: '2026-12-05:hr_alert:840',
          category: NotifCategory.health,
          title: 'Heart rate alert',
          body: 'x',
          date: '2026-12-05',
          route: '/heart',
        );

    test('fires by day, dropped inside quiet hours (no bypass)', () async {
      final p = await NotificationPrefs.load();
      expect(p.shouldFireOs(ev(), 14 * 60), isTrue);
      expect(p.shouldFireOs(ev(), 23 * 60), isFalse);
    });

    test('muting the health category silences it', () async {
      final p = (await NotificationPrefs.load()).copyWith(healthEnabled: false);
      expect(p.shouldFireOs(ev(), 14 * 60), isFalse);
    });
  });

  group('AppState wiring', () {
    DeviceState st(int hr, DateTime n) => DeviceState()
      ..connection = 'connected'
      ..liveHr = hr
      ..liveHrAt = n.millisecondsSinceEpoch;

    late AppState app;
    late List<Completer<bool>> sinks;
    late List<bool> prompts;
    final oldSink = NotificationCenter.instance.presentSink;

    setUpAll(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'hr_threshold_alert_test.db';
      await databaseFactory.deleteDatabase(
          '${await databaseFactory.getDatabasesPath()}/${LocalDb.dbName}');
      SharedPreferences.setMockInitialValues({'notif_quiet_enabled': false});
      await Prefs.reload();
      sinks = [];
      prompts = [];
      NotificationCenter.instance.presentSink = (e, {allowPermissionPrompt = true}) {
        prompts.add(allowPermissionPrompt);
        final c = Completer<bool>();
        sinks.add(c);
        return c.future;
      };
      app = AppState.forTesting();
      app.device.connection = 'connected';
      app.paired = PairedDevice('AA:BB:CC:DD:EE:FF', 'SER1');
    });
    tearDown(() async {
      await LocalDb.close();
      NotificationCenter.instance.presentSink = oldSink;
      app.dispose();
    });

    // The monitored device has one fresh reading; the policy then sees a
    // virtual clock, one tick a second from [from].
    late DateTime base;
    setUp(() => base = DateTime.now());
    void tick(String id, int from, int n) {
      for (var i = from; i < from + n; i++) {
        app.debugHrAlertTick(id, base.add(Duration(seconds: i)));
      }
    }

    test('a tick from a non-monitored device does not feed the hold', () async {
      await app.setHrAlert(120);
      app.debugFeedEngineState(LocalDb.kPrimaryDeviceId, st(130, base));
      tick('other', 1, 70);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(sinks, isEmpty);
    });

    test('alert never asks for a notification permission prompt', () async {
      await app.setHrAlert(120);
      app.debugFeedEngineState(LocalDb.kPrimaryDeviceId, st(130, base));
      tick(LocalDb.kPrimaryDeviceId, 1, 70);
      for (var i = 0; i < 50 && sinks.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(prompts, [false]);
      sinks.single.complete(false);
    });

    test('a late confirm after a target change is not persisted', () async {
      await app.setHrAlert(120);
      app.debugFeedEngineState(LocalDb.kPrimaryDeviceId, st(130, base));
      tick(LocalDb.kPrimaryDeviceId, 1, 70);
      for (var i = 0; i < 50 && sinks.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(sinks, hasLength(1));
      await app.setHrAlert(125); // bumps the generation, wipes last_fired
      sinks.single.complete(true);
      await pumpEventQueue();
      expect(Prefs.getInt(Prefs.hrAlertLastFired, 0), 0);
    });

    test('switching the shown device and back restarts the hold', () async {
      await app.setHrAlert(120);
      app.debugFeedEngineState(LocalDb.kPrimaryDeviceId, st(130, base));
      tick(LocalDb.kPrimaryDeviceId, 1, 40);
      const sensor = 'hrs-0a1b2c3d';
      LocalDb.sessionSensorSources = {kBleHrs.id};
      addTearDown(() => LocalDb.sessionSensorSources = const {});
      await HrsLink.instance.ingestForTest(sensor, [
        (DateTime.now().millisecondsSinceEpoch ~/ 1000, <int>[0x00, 61]),
      ]);
      addTearDown(HrsLink.instance.disarm);
      app.showLiveHrFrom(sensor);
      expect(app.liveHrDeviceId, sensor);
      app.showLiveHrFrom(null);
      expect(app.liveHrDeviceId, LocalDb.kPrimaryDeviceId);
      tick(LocalDb.kPrimaryDeviceId, 41, 30); // 60 s since the first tick
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(sinks, isEmpty);
    });

    test('a confirmed alert is persisted and a restart stays quiet', () async {
      await app.setHrAlert(120);
      app.debugFeedEngineState(LocalDb.kPrimaryDeviceId, st(130, base));
      tick(LocalDb.kPrimaryDeviceId, 1, 70);
      for (var i = 0; i < 50 && sinks.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(sinks, hasLength(1));
      sinks.single.complete(true);
      await pumpEventQueue();
      expect(Prefs.getInt(Prefs.hrAlertLastFired, 0), greaterThan(0));

      final app2 = AppState.forTesting();
      addTearDown(app2.dispose);
      app2.device.connection = 'connected';
      app2.paired = PairedDevice('AA:BB:CC:DD:EE:FF', 'SER1');
      app2.debugFeedEngineState(LocalDb.kPrimaryDeviceId, st(130, base));
      for (var i = 1; i < 71; i++) {
        app2.debugHrAlertTick(
            LocalDb.kPrimaryDeviceId, base.add(Duration(seconds: i)));
      }
      await pumpEventQueue();
      expect(sinks, hasLength(1));
    });

    test('an out-of-range stored target reads as off', () async {
      Prefs.setInt(Prefs.hrAlertTarget, 5);
      expect(app.hrAlertTarget, isNull);
      Prefs.setInt(Prefs.hrAlertTarget, 500);
      expect(app.hrAlertTarget, isNull);
      Prefs.setInt(Prefs.hrAlertTarget, 150);
      expect(app.hrAlertTarget, 150);
    });
  });
}

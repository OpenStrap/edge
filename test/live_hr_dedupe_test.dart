// M6 -- per-device live-HR dedupe (spec-m6.md §11.3-§11.4, §13.2 test 10).

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show kBleHrs;
import 'package:openstrap_edge/ble/hrs_link.dart';
import 'package:openstrap_edge/data/db.dart' show LocalDb;
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/paired_device.dart' show PairedDevice;

DeviceState _state(int hr, int atMs) => DeviceState()
  ..connection = 'connected'
  ..liveHr = hr
  ..liveHrAt = atMs;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('two devices reporting at the SAME stamp yield two samples, not one',
      () {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final now = DateTime.now().millisecondsSinceEpoch;
    app.debugFeedEngineState('', _state(58, now));
    app.debugFeedEngineState('ring-A', _state(72, now));

    expect(app.liveHrTrace(''), [58]);
    expect(app.liveHrTrace('ring-A'), [72]);
  });

  test('a drop clears the trace and the stale pre-drop reading stays out',
      () {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final t = DateTime.now().millisecondsSinceEpoch;
    app.debugFeedEngineState('', _state(130, t));
    expect(app.liveHrTrace(''), [130]);
    // The engine keeps its last reading across a drop.
    app.debugFeedEngineState('', _state(130, t)..connection = 'disconnected');
    expect(app.liveHrTrace(''), isEmpty);
    app.debugFeedEngineState('', _state(130, t)..connection = 'reconnecting');
    expect(app.liveHrTrace(''), isEmpty);
    app.debugFeedEngineState('', _state(64, t + 5000));
    expect(app.liveHrTrace(''), [64]);
  });

  test('a stalled stream notifies once its last reading is too old', () {
    fakeAsync((async) {
      final app = AppState.forTesting();
      app.debugFeedEngineState(
          '', _state(58, DateTime.now().millisecondsSinceEpoch));
      var notified = 0;
      app.addListener(() => notified++);
      async.elapse(AppState.liveHrMaxAge);
      expect(notified, 0);
      async.elapse(const Duration(seconds: 2));
      expect(notified, 1);
      app.dispose();
    });
  });

  test('the per-device cap evicts only its own device\'s trace', () {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var i = 0; i < AppState.liveHrTraceMax + 5; i++) {
      app.debugFeedEngineState('', _state(50 + i, now + i));
    }
    app.debugFeedEngineState('ring-A', _state(99, now + 1000));

    expect(app.liveHrTrace('').length, AppState.liveHrTraceMax);
    expect(app.liveHrTrace('ring-A'), [99]);
  });

  test('liveHrDeviceId follows signal_priority and falls through to the '
      'ladder when the table is silent', () {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    app.paired = PairedDevice('r1', 's1', generation: 'gen4');
    app.device.connection = 'connected';
    final now = DateTime.now().millisecondsSinceEpoch;
    app.debugFeedEngineState('', _state(58, now));
    app.debugFeedEngineState('ring-A', _state(72, now));

    // No priority row: falls through to the physics ladder — the primary
    // band, via `rankSources`.
    expect(app.liveHrDeviceId, LocalDb.kPrimaryDeviceId);

    // Two devices ARE streaming in this fixture.
    expect(app.liveHrMultiDevice, isTrue);
  });

  test('single-device install: liveHrMultiDevice is false', () {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    app.device.connection = 'connected';
    app.debugFeedEngineState('', _state(58, DateTime.now().millisecondsSinceEpoch));
    expect(app.liveHrMultiDevice, isFalse);
  });

  group('a paired sensor reaches the same trace', () {
    const sensorId = 'hrs-0a1b2c3d';
    // flags 0x00 (no RR), 61 bpm — the plainest frame a strap sends.
    const bpmOnly = <int>[0x00, 61];

    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'live_hr_dedupe_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });

    tearDown(() async => LocalDb.close());

    test('an HRS reading is a second live device, and disarm clears it',
        () async {
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      LocalDb.sessionSensorSources = {kBleHrs.id};
      addTearDown(() => LocalDb.sessionSensorSources = const {});
      app.device.connection = 'connected';
      app.debugFeedEngineState(
          '', _state(58, DateTime.now().millisecondsSinceEpoch));
      expect(app.liveHrMultiDevice, isFalse);

      // The sensor's own path — no engine state, no second persistence path.
      await HrsLink.instance.ingestForTest(sensorId, [
        (DateTime.now().millisecondsSinceEpoch ~/ 1000, bpmOnly),
      ]);

      expect(app.liveHrTrace(sensorId), [61],
          reason: 'production only ever fed the primary band before this');
      expect(app.liveHrMultiDevice, isTrue);

      await HrsLink.instance.disarm();
      expect(app.liveHrTrace(sensorId), isEmpty);
      expect(app.liveHrMultiDevice, isFalse);
    });

    // Rule R6: a workout the strap scored live is stamped with it, so its
    // score is served empty once the flag is off, its raw pruned or not.
    test('a workout the strap scored live is stamped with the strap',
        () async {
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      LocalDb.sessionSensorSources = {kBleHrs.id};
      addTearDown(() => LocalDb.sessionSensorSources = const {});
      await HrsLink.instance.ingestForTest(sensorId, [
        (DateTime.now().millisecondsSinceEpoch ~/ 1000, bpmOnly),
      ]);
      addTearDown(HrsLink.instance.disarm);
      app.showLiveHrFrom(sensorId);
      expect(app.liveHrDeviceId, sensorId);
      final start = DateTime.now().subtract(const Duration(minutes: 5));
      app.activeWorkout = LiveWorkoutState(
          startTime: start, targetKcal: 0, workoutId: 'w-strap', type: 'run');
      app.debugTickWorkout();
      final db = await LocalDb.instance;
      // Durable mid-workout: a relaunch loses the in-memory latch.
      for (var i = 0;
          i < 100 && (await db.query('session_sensor')).isEmpty;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await db.query('session_sensor'), [
        {'session_id': 'w-strap', 'source': kBleHrs.id},
      ], reason: 'stamped as it latched, before the stop');
      await app.stopWorkout();

      expect(await db.query('session_sensor'), [
        {'session_id': 'w-strap', 'source': kBleHrs.id},
      ]);
      await db.delete('decoded_onehz');
      final from = start.millisecondsSinceEpoch ~/ 1000;
      Future<Map<String, dynamic>> served() async =>
          (await LocalDb.sessionsInRange(from - 1, from + 1)).single;
      expect((await served())['zone_min_json'], isNotNull);
      LocalDb.sessionSensorSources = const {};
      expect((await served())['zone_min_json'], isNull);
    });

    // Rule R6: a strap whose flag is off is never the live device, so a
    // workout tick banks no peak, zone seconds, strain or calories from it.
    test('a flag-off strap is never the live device', () async {
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      addTearDown(() => LocalDb.sessionSensorSources = const {});
      await HrsLink.instance.ingestForTest(sensorId, [
        (DateTime.now().millisecondsSinceEpoch ~/ 1000, bpmOnly),
      ]);
      addTearDown(HrsLink.instance.disarm);
      app.showLiveHrFrom(sensorId);

      LocalDb.sessionSensorSources = {kBleHrs.id};
      expect(app.liveHrDeviceId, sensorId);
      expect(app.liveHr, 61);

      LocalDb.sessionSensorSources = const {};
      expect(app.liveHrDeviceId, isNull);
      expect(app.liveHr, isNull);
      expect(app.liveHrTrace(sensorId), [61],
          reason: 'still recorded; it just scores nothing');

      // Nor is it offered by the card's pill: the override would be refused.
      app.device.connection = 'connected';
      app.debugFeedEngineState(
          '', _state(58, DateTime.now().millisecondsSinceEpoch));
      expect(app.liveHrMultiDevice, isFalse);
      expect(app.liveHrSelectable(sensorId), isFalse);
      LocalDb.sessionSensorSources = {kBleHrs.id};
      expect(app.liveHrMultiDevice, isTrue);
    });
  });
}

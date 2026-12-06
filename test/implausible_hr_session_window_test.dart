import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/ed2a_recalc_fixture.dart';

void main() {
  setUpAll(edInit);
  setUp(() => edFresh('implausible_hr_window.db'));
  tearDown(() async {
    LocalDb.sessionSensorSources = const {};
    LocalDb.sessionWearableSource = null;
    await edDrop();
    databaseFactory = databaseFactoryFfi;
  });

  test('sensor with only implausible hr does not take the window from the wearable', () async {
    LocalDb.sessionSensorSources = {'ble_hrs'};
    LocalDb.sessionWearableSource = 'garmin';
    await edRows(edStart, edStart + 300, id: 'watch', family: 'garmin', source: 'garmin', hr: 70, az: 0);
    await edRows(edStart + 50, edStart + 150, id: 'strap', family: 'ble_hrs', source: 'ble_hrs', hr: 255, az: 0);
    final rows = await LocalDb.hrSamplesInRange(edStart, edStart + 299);
    expect(rows, isNotEmpty);
    expect(rows.map((r) => r['hr']).toSet(), {70});
  });

  test('stored seconds count a rejected row at 1 hz', () async {
    await edRows(edStart, edStart + 10, id: 'a', family: 'gen4', source: null, hr: 254, az: 0);
    expect(await LocalDb.hrSamplesInRange(edStart, edStart + 9), isEmpty);
    expect(await LocalDb.hrStoredSecondsInRange(edStart, edStart + 9), 10);
  });

  test('stored seconds weight a rejected sparse row by its cadence', () async {
    // 60 garmin rows, one per minute, hour long; one reads 254.
    final db = await LocalDb.instance;
    for (var i = 0; i < 60; i++) {
      await db.insert('decoded_onehz', {'device_id': 'w', 'ts_ms': (edStart + i * 60) * 1000,
        'rec_ts': edStart + i * 60, 'counter': i, 'hr': i == 5 ? 254 : 70,
        'ax': 0.0, 'ay': 0.0, 'az': 0.0, 'device_family': 'garmin', 'source': 'garmin'});
    }
    for (final sensors in [<String>{}, {'ble_hrs'}]) {
      LocalDb.sessionSensorSources = sensors;
      LocalDb.sessionWearableSource = 'garmin';
      expect(await LocalDb.hrStoredSecondsInRange(edStart, edStart + 3599), 3600);
      expect((await LocalDb.hrSamplesInRange(edStart, edStart + 3599)).length, 59);
    }
  });

  test('stored seconds ignore rejected rows of a flag-off source', () async {
    LocalDb.sessionSensorSources = {'ble_hrs'};
    LocalDb.sessionWearableSource = 'garmin';
    await edRows(edStart, edStart + 10, id: 'x', family: 'other', source: 'unflagged', hr: 254, az: 0);
    expect(await LocalDb.hrStoredSecondsInRange(edStart, edStart + 9), 0);
  });

  test('stored seconds use the same window owner as the samples when band rows have null hr', () async {
    LocalDb.sessionSensorSources = {'ble_hrs'};
    final db = await LocalDb.instance;
    for (var ts = edStart; ts < edStart + 100; ts++) {
      await db.insert('decoded_onehz', {'device_id': 'b', 'ts_ms': ts * 1000,
        'rec_ts': ts, 'counter': ts, 'hr': null, 'ax': 0.0, 'ay': 0.0,
        'az': 0.0, 'device_family': 'gen4', 'source': null});
    }
    await edRows(edStart, edStart + 100, id: 'strap', family: 'ble_hrs', source: 'ble_hrs', hr: 150, az: 0);
    final samples = await LocalDb.hrSamplesInRange(edStart, edStart + 99);
    final stored = await LocalDb.hrStoredSecondsInRange(edStart, edStart + 99);
    // band rows own the window, so the strap's hr is not served and not counted
    expect(samples, isEmpty);
    expect(stored, 0);
  });

  test('clearSessionHrTrace also drops vo2max and split hr', () async {
    await edSession();
    final db = await LocalDb.instance;
    await db.update('sessions', {'vo2max_estimate': 50.0, 'avg_hr': 240}, where: 'id = ?', whereArgs: ['s1']);
    await LocalDb.putWorkoutSplits('s1', [
      {'km': 1, 'meters': 1000.0, 'duration_sec': 300, 'avg_hr': 240.0, 'net_elev_m': null}
    ]);
    await LocalDb.clearSessionHrTrace('s1');
    final r = (await db.query('sessions', where: 'id = ?', whereArgs: ['s1'])).first;
    expect(r['vo2max_estimate'], isNull);
    expect(r['avg_hr'], isNull);
    final sp = await db.query('workout_split', where: 'session_id = ?', whereArgs: ['s1']);
    expect(sp.single['avg_hr'], isNull);
  });

  test('stored seconds count an enabled sensor whose rows are all rejected', () async {
    LocalDb.sessionSensorSources = {'ble_hrs'};
    await edRows(edStart, edStart + 600, id: 'strap', family: 'ble_hrs', source: 'ble_hrs', hr: 240, az: 0);
    expect(await LocalDb.hrSamplesInRange(edStart, edStart + 599), isEmpty);
    expect(await LocalDb.hrStoredSecondsInRange(edStart, edStart + 599), 600);
  });

  test('a failing split update leaves the session row uncleared', () async {
    await edSession();
    final db = await LocalDb.instance;
    await db.update('sessions', {'avg_hr': 240, 'strain': 9.0}, where: 'id = ?', whereArgs: ['s1']);
    await LocalDb.putWorkoutSplits('s1', [
      {'km': 1, 'meters': 1000.0, 'duration_sec': 300, 'avg_hr': 240.0, 'net_elev_m': null}
    ]);
    await db.execute('CREATE TRIGGER no_split_upd BEFORE UPDATE ON workout_split '
        "BEGIN SELECT RAISE(ABORT, 'boom'); END");
    await expectLater(LocalDb.clearSessionHrTrace('s1'), throwsA(anything));
    final r = (await db.query('sessions', where: 'id = ?', whereArgs: ['s1'])).first;
    expect(r['avg_hr'], 240);
    expect(r['strain'], 9.0);
  });

  test('a disabled wearable with only rejected rows still masks its scores', () async {
    LocalDb.sessionWearableSource = null;
    await edRows(edStart, edStart + 600, id: 'w', family: 'garmin', source: 'garmin', hr: 240, az: 0);
    final out = await LocalDb.withoutFlagOffScores([
      {'id': 's1', 'status': 'done', 'start_ts': edStart, 'end_ts': edStart + 600, 'strain': 9.0}
    ]);
    expect(out.single['strain'], isNull);
  });
}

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
}

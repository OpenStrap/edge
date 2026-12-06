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

  test('hrRejectedInRange counts stored out-of-range seconds', () async {
    await edRows(edStart, edStart + 10, id: 'a', family: 'garmin', source: null, hr: 254, az: 0);
    expect(await LocalDb.hrSamplesInRange(edStart, edStart + 9), isEmpty);
    expect(await LocalDb.hrRejectedInRange(edStart, edStart + 9), 10);
  });
}

// A wearable row stamped years ahead must not become the data edge the raw
// prune ages against.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'wearable_edge_future_clamp_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('a 2050 wearable row does not push the edge past now', () async {
    await LocalDb.upsertDevice(
        id: 'garmin-x', adapterId: 'garmin', label: 'garmin');
    final future = DateTime.utc(2050, 3, 1).millisecondsSinceEpoch ~/ 1000;
    await (await LocalDb.instance).insert('decoded_onehz', {
      'device_id': 'garmin-x',
      'ts_ms': future * 1000,
      'rec_ts': future,
      'counter': 1,
      'hr': 70,
      'device_family': 'garmin',
      'source': 'garmin',
    });
    await LocalDb.setCursor(kActiveWearableCursor, 'garmin-x');
    await LocalDb.setCursor(wearableEnabledCursor('garmin'), '1');
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    expect(await wearableLastTs(), lessThanOrEqualTo(now + 86400 + 5));
  });
}

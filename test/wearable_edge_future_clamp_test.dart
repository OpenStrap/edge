// A wearable row stamped years ahead must not become the data edge the raw
// prune ages against.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
final past = now - 3 * 86400;
final future = DateTime.utc(2050, 3, 1).millisecondsSinceEpoch ~/ 1000;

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

  test('a 2050 row is dropped; the real edge and day set survive', () async {
    await LocalDb.upsertDevice(
        id: 'garmin-x', adapterId: 'garmin', label: 'garmin');
    final db = await LocalDb.instance;
    var n = 0;
    for (final t in [past, future]) {
      await db.insert('decoded_onehz', {
        'device_id': 'garmin-x',
        'ts_ms': t * 1000,
        'rec_ts': t,
        'counter': ++n,
        'hr': 70,
        'device_family': 'garmin',
        'source': 'garmin',
      });
    }
    await LocalDb.setCursor(kActiveWearableCursor, 'garmin-x');
    await LocalDb.setCursor(wearableEnabledCursor('garmin'), '1');
    expect(await wearableLastTs(), past);
    final days = await wearableRecTsMaxByDay(('garmin-x', 'garmin'));
    expect(days.values, [past]);
  });

  test('a strap session stamped 2050 is dropped from the day set too',
      () async {
    await LocalDb.upsertDevice(
        id: 'garmin-x', adapterId: 'garmin', label: 'garmin');
    final db = await LocalDb.instance;
    await db.insert(
        'decoded_onehz',
        {
          'device_id': 'garmin-x',
          'ts_ms': past * 1000,
          'rec_ts': past,
          'counter': 1,
          'hr': 70,
          'device_family': 'garmin',
          'source': 'garmin',
        },
        conflictAlgorithm: ConflictAlgorithm.ignore);
    LocalDb.sessionSensorSources = {'ble_hrs'};
    addTearDown(() => LocalDb.sessionSensorSources = const {});
    await db.insert('sessions', {
      'id': 'future-run',
      'start_ts': future,
      'end_ts': future + 600,
      'type': 'run',
      'status': 'done',
      'created_at': now,
    });
    for (var t = future; t <= future + 600; t += 60) {
      await db.insert('decoded_onehz', {
        'device_id': 'strap-x',
        'ts_ms': t * 1000,
        'rec_ts': t,
        'counter': 1000 + (t - future),
        'hr': 150,
        'device_family': 'ble_hrs',
        'source': 'ble_hrs',
      });
    }
    await LocalDb.setCursor(kActiveWearableCursor, 'garmin-x');
    await LocalDb.setCursor(wearableEnabledCursor('garmin'), '1');
    expect(await wearableLastTs(), past);
    final days = await wearableRecTsMaxByDay(('garmin-x', 'garmin'));
    expect(days.values, [past]);
  });
}

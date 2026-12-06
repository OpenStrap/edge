import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/ui2/screens/day_timeline.dart' show hasKeptUnusableHr;

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_first_retained_hr_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('first retained minute: primary band, hr>0, implausible counts', () async {
    final db = await LocalDb.instance;
    var n = 0;
    Future<void> put(int ts, int hr, String? source) => db.insert(
      'decoded_onehz',
      {'rec_ts': ts, 'hr': hr, 'source': source, 'counter': ++n, 'ts_ms': n},
    );
    expect(await firstRetainedHrMinute(db, 1000, 5000), isNull);
    await put(1900, 254, null); // implausible but retained, minute 1860
    await put(2000, 70, null);
    await put(1500, 70, 'ble:other'); // other source ignored
    await put(1700, 0, null); // hr 0 ignored
    await put(6000, 70, null); // outside window
    expect(await firstRetainedHrMinute(db, 1000, 5000), 1860);
  });

  test('kept-but-unusable probe ignores unadmitted sources', () async {
    final db = await LocalDb.instance;
    await db.delete('decoded_onehz');
    await db.insert('decoded_onehz', {
      'rec_ts': 100, 'ts_ms': 100000, 'counter': 1, 'hr': 70, 'source': 'ble:other',
    });
    expect(await hasKeptUnusableHr(db, 0, 200), isFalse);
    await db.insert('decoded_onehz', {
      'rec_ts': 101, 'ts_ms': 101000, 'counter': 2, 'hr': 70, 'source': null,
    });
    expect(await hasKeptUnusableHr(db, 0, 200), isTrue);
  });
}

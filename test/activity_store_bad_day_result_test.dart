import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/activity_store.dart';
import 'package:openstrap_edge/data/db.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('unreadable day_result payloads are skipped, not thrown', () async {
    await LocalDb.close();
    LocalDb.dbName = 'bad_day_result.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    final db = await LocalDb.instance;
    final s = DateTime(2026, 3, 10, 10).millisecondsSinceEpoch ~/ 1000;
    final rows = {'2026-03-10': '{not json', '2026-03-11': 'null'};
    for (final e in rows.entries) {
      await db.insert('day_result', {
        'day_id': e.key,
        'algo_version': kAlgoVersion,
        'payload_json': e.value,
        'computed_at': 1,
      });
    }
    expect(await ActivityStore.overlapsMainSleep(db, s, s + 1800), isFalse);
    expect(await ActivityStore.mainSleepWindowsAround(db, s, s + 1800), isEmpty);
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });
}

// Settings › Data & storage › Storage breaks the database down by table.
// A table that holds data must show a size, deleting rows must show up as
// free pages, and the measure never invents a table that is not there.

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_storage_by_table_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('sizes follow the data, and deletes become free space', () async {
    final db = await LocalDb.instance;
    final empty = await LocalDb.storageByTable();
    expect(empty.tables.keys, isNot(contains('sqlite_master')));
    expect(empty.tables, contains('decoded_onehz'));

    final batch = db.batch();
    for (var i = 0; i < 20000; i++) {
      batch.insert('decoded_onehz', {
        'device_id': '', 'ts_ms': (1700000000 + i) * 1000,
        'rec_ts': 1700000000 + i, 'counter': i, 'hr': 60 + i % 40,
      });
    }
    await batch.commit(noResult: true);
    final full = await LocalDb.storageByTable();
    expect(full.tables['decoded_onehz'], greaterThan(0));
    expect(full.incomplete, isFalse);

    await db.delete('decoded_onehz');
    final after = await LocalDb.storageByTable();
    expect(after.tables['decoded_onehz'], lessThan(full.tables['decoded_onehz']!));
    expect(after.freeBytes, greaterThan(0));
  });
}

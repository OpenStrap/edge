// #1048: importing a backup while a sync was mid-drain crashed with
// "database is locked". WAL allows one writer; the foreground connection and
// the background sync isolate each open their own handle, so their writes
// contend for the single write lock. With busy_timeout=0 (SQLite's default) the
// loser fails INSTANTLY instead of waiting. [LocalDb._open] now sets a
// busy_timeout so a blocked writer retries first.
//
// This opens the REAL open path (LocalDb.instance → _open → onConfigure) and
// reads the pragma back: if the busy_timeout line is removed, issued with
// execute() on the value-returning pragma, or the constant goes to 0, the
// connection reports 0 and this fails.

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a sane, positive busy_timeout is configured', () {
    // A zero (or negative) timeout is the broken default this fix exists to
    // replace: the blocked writer would not wait at all.
    expect(LocalDb.busyTimeoutMs, greaterThan(0));
  });

  test('_open applies busy_timeout to the connection', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_busy_timeout_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    addTearDown(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });

    final db = await LocalDb.instance;
    final rows = await db.rawQuery('PRAGMA busy_timeout');
    // `PRAGMA busy_timeout` returns one row holding the current value; read it
    // by position so the column name ("timeout") is not load-bearing.
    final value = rows.single.values.first as int;
    expect(value, LocalDb.busyTimeoutMs);
  });
}

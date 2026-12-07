// A restore reads the file being restored through two connections: ATTACHed
// to the app's connection as `imp` for the bulk copies, and opened on its own
// (`src`) for everything else. While `imp` is attached, a transaction on the
// app's connection locks the backup file too, and a BEGIN EXCLUSIVE (a
// derive's `updateBaseline`, a `bumpUsageCounter`) locks `src` out of it. On
// a phone that killed a 176 MB restore partway with SQLITE_BUSY, twice, on
// three different `src` reads. `imp` is now attached only for each bulk copy.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late String backupPath;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('restore_lock');
    // A real export of this schema, carrying a row in a table `src` reads.
    await LocalDb.close();
    LocalDb.dbName = 'restore_lock_source.db';
    final source = await LocalDb.instance;
    await source.insert('compute_freshness', {
      'key': 'restore_lock_marker',
      'payload_json': '{"from":"backup"}',
      'updated_at': 1,
    });
    final sourcePath = source.path;
    await LocalDb.close();
    backupPath = p.join(tmp.path, 'backup.db');
    await File(sourcePath).copy(backupPath);
    await databaseFactory.deleteDatabase(sourcePath);
    // Exports are in rollback-journal mode, not the live file's WAL, and
    // that is the mode in which an EXCLUSIVE lock on `imp` shuts readers out.
    final b = await databaseFactory.openDatabase(backupPath,
        options: OpenDatabaseOptions(singleInstance: false));
    expect(await b.rawQuery('PRAGMA journal_mode=DELETE'), [
      {'journal_mode': 'delete'}
    ]);
    await b.close();

    LocalDb.dbName = 'restore_lock_target.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    await LocalDb.instance;
  });

  tearDown(() async {
    LocalDb.debugBeforeSourceReads = null;
    final path = (await LocalDb.instance).path;
    await LocalDb.close();
    await databaseFactory.deleteDatabase(path);
    await tmp.delete(recursive: true);
  });

  test('the backup is not attached while the restore reads it on its own',
      () async {
    var hookRan = false;
    LocalDb.debugBeforeSourceReads = (src) async {
      final db = await LocalDb.instance;
      final attached = await db.rawQuery('PRAGMA database_list');
      expect(attached.map((r) => r['name']), isNot(contains('imp')));
      hookRan = true;
    };
    await LocalDb.importFromDbFile(backupPath);
    expect(hookRan, isTrue);
  });

  test('a read through src survives an exclusive app transaction', () async {
    // What a derive does mid-restore: BEGIN EXCLUSIVE on the app's
    // connection while the restore's own reader is reading the backup.
    LocalDb.debugBeforeSourceReads = (src) async {
      final db = await LocalDb.instance;
      await db.transaction((txn) async {
        await txn.insert('compute_freshness', {
          'key': 'restore_lock_app_write',
          'payload_json': '{}',
          'updated_at': 2,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        final rows = await src.query('compute_freshness',
            where: 'key = ?', whereArgs: ['restore_lock_marker']);
        expect(rows, hasLength(1));
      }, exclusive: true);
    };
    await LocalDb.importFromDbFile(backupPath)
        .timeout(const Duration(seconds: 30));
    final db = await LocalDb.instance;
    expect(
        await db.query('compute_freshness',
            where: 'key = ?', whereArgs: ['restore_lock_app_write']),
        hasLength(1));
  });
}

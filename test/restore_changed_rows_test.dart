// A restore reports the rows it CHANGED, not the rows it offered. Every row
// went through INSERT OR REPLACE (or INSERT OR IGNORE) and was counted, so
// restoring the same backup twice reported thousands of entries "added" the
// second time, when nothing on the phone had moved.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';

const _dbName = 'openstrap_restore_changed_rows_test.db';

Future<String> _snapshot(String name) async {
  final dir = await databaseFactory.getDatabasesPath();
  final path = p.join(dir, name);
  if (File(path).existsSync()) File(path).deleteSync();
  await (await LocalDb.instance).execute("VACUUM INTO '$path'");
  return path;
}

Future<void> _seed() async {
  final db = await LocalDb.instance;
  for (final t in ['food_entry', 'journal', 'decoded_onehz']) {
    await db.delete(t);
  }
  for (var i = 0; i < 3; i++) {
    await db.insert('food_entry', {
      'id': 'f$i', 'date': '2026-10-1$i', 'meal': 'lunch', 'label': 'Rice',
      'kcal': 200.0 + i, 'created_at': 1, 'updated_at': 1,
    });
  }
  await db.insert('journal',
      {'date': '2026-10-12', 'tags_json': '[]', 'note': 'n', 'updated_at': 5});
  for (var i = 0; i < 4; i++) {
    await db.insert('decoded_onehz', {
      'device_id': '', 'ts_ms': (1700000000 + i) * 1000,
      'rec_ts': 1700000000 + i, 'counter': i, 'hr': 60 + i,
    });
  }
}

int _changed(Map<String, int> counts) =>
    counts[LocalDb.kRestoreChangedRowsKey] ?? -1;

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = _dbName;
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, _dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    for (final f in [_dbName, 'changed_rows.db']) {
      try {
        File(p.join(dir, f)).deleteSync();
      } catch (_) {}
    }
  });

  for (final rowByRow in [false, true]) {
    final how = rowByRow ? 'per-row' : 'bulk';
    test('$how: the same backup restored twice changes nothing the second time',
        () async {
      await _seed();
      final backup = await _snapshot('changed_rows.db');
      final db = await LocalDb.instance;
      // Lose a meal and a second of 1 Hz, edit another second.
      await db.delete('food_entry', where: 'id = ?', whereArgs: ['f1']);
      await db.delete('decoded_onehz', where: 'counter = 0');
      await db.update('decoded_onehz', {'hr': 99}, where: 'counter = 1');

      LocalDb.debugRowByRowMerge = rowByRow;
      try {
        final first = await LocalDb.importFromDbFile(backup);
        // The meal and two seconds came back; nothing else moved.
        expect(_changed(first), 3);
        expect((await db.query('food_entry')), hasLength(3));
        expect(
            (await db.query('decoded_onehz', where: 'counter = 1'))
                .single['hr'],
            61);

        final again = await LocalDb.importFromDbFile(backup);
        expect(_changed(again), 0);
      } finally {
        LocalDb.debugRowByRowMerge = false;
      }
    });
  }
}

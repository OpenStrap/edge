// The oldV<55 skin_temp_z scrub used raw json_* SQL, so on a phone without
// JSON1 it threw, was swallowed, and never reran. It now rewrites in Dart.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';

void main() {
  sqfliteFfiInit();

  for (final json1 in [false, true]) {
    test('scrub drops imported skin_temp_z (json1=$json1)', () async {
      LocalDb.debugJson1 = json1;
      addTearDown(() => LocalDb.debugJson1 = null);
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      addTearDown(db.close);
      await db.execute('CREATE TABLE day_result (day_id TEXT, '
          'payload_json TEXT NOT NULL)');
      Future<void> put(String d, String p) =>
          db.insert('day_result', {'day_id': d, 'payload_json': p});
      await put('a', jsonEncode({
        'source': 'whoop_export',
        'scalars': {'skin_temp_z': 33, 'rhr': 50},
      }));
      await put('b', jsonEncode({
        'source': 'band',
        'scalars': {'skin_temp_z': 0.4},
      }));
      await put('c', 'not json skin_temp_z whoop_export');

      await LocalDb.scrubImportedSkinTempZForTest(db);

      Future<String> get(String d) async => (await db.query('day_result',
              where: 'day_id = ?', whereArgs: [d]))
          .first['payload_json'] as String;
      expect(jsonDecode(await get('a')), {
        'source': 'whoop_export',
        'scalars': {'rhr': 50},
      });
      expect(jsonDecode(await get('b'))['scalars']['skin_temp_z'], 0.4);
      expect(await get('c'), 'not json skin_temp_z whoop_export');
    });
  }
}

// A failed raw-day lookup used to become an empty set, which finalized every
// imported day (locking raw-bearing days out of DerivationEngine). It must
// abort the import instead.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/import/whoop_import.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('import aborts and writes nothing when the raw-day lookup throws',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_whoop_rawdays_fail_test.db';
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    final tmp = Directory.systemTemp.createTempSync('openstrap_rawdays_fail');
    addTearDown(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
      tmp.deleteSync(recursive: true);
    });
    // makes decodedRecTsMaxByDay() throw while every other write still works
    await (await LocalDb.instance).execute('DROP TABLE decoded_onehz');

    final f = File(p.join(tmp.path, 'sleeps.csv'))
      ..writeAsStringSync(
        'Cycle start time,Cycle end time,Cycle timezone,Sleep onset,'
        'Wake onset,Asleep duration (min),In bed duration (min),Nap\n'
        '2024-03-09 23:00:00,2024-03-10 23:00:00,UTC+01:00,'
        '2024-03-09 23:10:00,2024-03-10 07:00:00,440,470,false\n',
      );
    await expectLater(WhoopImporter.importFiles([f.path]), throwsA(anything));
    expect(await LocalDb.dayResult('2024-03-10'), isNull);
  });
}

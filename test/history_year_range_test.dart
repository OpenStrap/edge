// The 12-month workout range: getWorkouts(range: 'year') and the
// importedWorkouts(sinceTs:) lower bound the History filter asks for.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

int _daysAgo(int n) {
  final t = DateTime.now();
  return DateTime(t.year, t.month, t.day - n, 12).millisecondsSinceEpoch ~/
      1000;
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_history_year_range_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    for (final d in [20, 200, 400]) {
      final s = _daysAgo(d);
      await LocalDb.putSession({
        'id': 's$d',
        'start_ts': s,
        'end_ts': s + 600,
        'type': 'run',
        'status': 'done',
        'duration_min': 10,
        'source': 'manual',
        'created_at': s * 1000,
      });
    }
    await LocalDb.putImportedWorkouts([
      for (final d in [20, 200, 400])
        {
          'uuid': 'i$d',
          'start_ts': _daysAgo(d),
          'end_ts': _daysAgo(d) + 600,
          'kind': 'run',
          'source': 'Apple Health',
        },
    ]);
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  final repo = LocalRepositoryImpl(getProfileMap: () => const {});

  Future<Set<Object?>> ids(String range) async {
    final r = await repo.getWorkouts(range: range);
    return {for (final w in (r['workouts'] as List)) (w as Map)['id']};
  }

  test("range 'year' keeps 20 and 200 days ago, drops 400", () async {
    expect(await ids('year'), {'s20', 's200'});
  });

  test("range 'month' still returns only the 20-day-old session", () async {
    expect(await ids('month'), {'s20'});
  });

  test('importedWorkouts(sinceTs) bounds by start_ts', () async {
    final rows = await LocalDb.importedWorkouts(sinceTs: _daysAgo(200) - 1);
    expect({for (final r in rows) r['uuid']}, {'i20', 'i200'});
  });

  test('importedWorkouts() without sinceTs is unchanged', () async {
    final rows = await LocalDb.importedWorkouts();
    expect({for (final r in rows) r['uuid']}, {'i20', 'i200', 'i400'});
  });
}

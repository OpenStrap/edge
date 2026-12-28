// The activity streak's input query: which stored workouts count. Pins the SQL
// behind `LocalDb.workoutStartsForStreak`: finished band and manual sessions
// count, a live one does not, a private one never does (the streak card is a
// summary and an export), and a workout another app recorded counts.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const int _t0 = 1_700_000_040;

Future<void> _session(String id, int startTs,
    {String status = 'done', int private = 0}) async {
  final db = await LocalDb.instance;
  await db.insert('sessions', {
    'id': id,
    'start_ts': startTs,
    'end_ts': startTs + 1800,
    'type': 'running',
    'status': status,
    'source': 'manual',
    'private': private,
    'created_at': startTs,
  });
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'streak_starts_db_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDown(() async => await LocalDb.close());

  test('finished public sessions and imported workouts count; live and private do not',
      () async {
    await _session('own', _t0);
    await _session('live', _t0 + 100, status: 'live');
    await _session('secret', _t0 + 200, private: 1);
    final db = await LocalDb.instance;
    await db.insert('imported_workout', {
      'uuid': 'imp-1',
      'start_ts': _t0 + 86400,
      'end_ts': _t0 + 86400 + 1200,
      'kind': 'running',
      'source': 'health',
    });
    final starts = await LocalDb.workoutStartsForStreak();
    expect(starts.map((s) => s.startTs).toList()..sort(), [_t0, _t0 + 86400]);
    expect(starts.firstWhere((s) => s.startTs == _t0 + 86400).minutes, 20);
  });
}

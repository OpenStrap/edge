// The strength-set store: migration and the one invariant that made it
// necessary.
//
// Nothing measures a bench press. Until v38 there was nowhere to put what the
// user typed — `sessions` has no exercise, set, rep, load or RPE column — so
// every number on the strength screens was unbacked. This checks the ladder
// lands the tables on an existing install, and that a bodyweight set survives
// the round trip as NULL rather than as zero kilos, which is the whole reason
// `load_kg` is nullable.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<String> _dbPath(String name) async =>
    p.join(await databaseFactory.getDatabasesPath(), name);

/// Build a database file at [version] with nothing but a marker table, then
/// close it — the strength step is a pure create, so it needs no predecessor.
Future<void> _seedOldDb(String name, int version) async {
  final path = await _dbPath(name);
  await databaseFactory.deleteDatabase(path);
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: version,
      onCreate: (db, _) async {
        await db.execute('CREATE TABLE marker (id INTEGER PRIMARY KEY)');
        await db.insert('marker', {'id': 1});
      },
    ),
  );
  await db.close();
}

Future<Database> _openThroughLocalDb(String name) async {
  await LocalDb.close();
  LocalDb.dbName = name;
  return LocalDb.instance;
}

Future<bool> _hasTable(Database db, String table) async =>
    (await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
      [table],
    ))
        .isNotEmpty;

void main() {
  final created = <String>[];

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDownAll(() async {
    await LocalDb.close();
    for (final n in created) {
      await databaseFactory.deleteDatabase(await _dbPath(n));
    }
  });

  Future<Database> upgradeFrom(int version, String name) async {
    created.add(name);
    await _seedOldDb(name, version);
    return _openThroughLocalDb(name);
  }

  test('v34 upgrades to the current version and gains the strength tables',
      () async {
    final db = await upgradeFrom(34, 'strength_from_34.db');

    final rows = await db.rawQuery('PRAGMA user_version');
    expect((rows.first.values.first as num).toInt(), LocalDb.schemaVersion);
    expect(LocalDb.schemaVersion, greaterThanOrEqualTo(38));

    expect(await _hasTable(db, 'strength_set'), isTrue);
    expect(await _hasTable(db, 'exercise_def'), isTrue);
    // The pre-existing data is untouched — this step creates, never rewrites.
    expect(await db.query('marker'), hasLength(1));
  });

  test('a fresh database has the tables too', () async {
    created.add('strength_fresh.db');
    await databaseFactory.deleteDatabase(await _dbPath('strength_fresh.db'));
    final db = await _openThroughLocalDb('strength_fresh.db');
    expect(await _hasTable(db, 'strength_set'), isTrue);
    expect(await _hasTable(db, 'exercise_def'), isTrue);
  });

  test('a bodyweight set round-trips as NULL, not as zero kilos', () async {
    created.add('strength_rows.db');
    await databaseFactory.deleteDatabase(await _dbPath('strength_rows.db'));
    await _openThroughLocalDb('strength_rows.db');

    await LocalDb.saveStrengthSets('sess-1', [
      {
        'exercise_key': 'bench_press',
        'set_index': 1,
        'reps': 8,
        'load_kg': 80.0,
        'rpe': 7,
        'at_ts': 1770000000,
      },
      {
        'exercise_key': 'pull_up',
        'set_index': 1,
        'reps': 9,
        'rpe': 8,
        'at_ts': 1770000600,
      },
    ]);

    final sets = await LocalDb.strengthSets('sess-1');
    expect(sets, hasLength(2));
    expect(sets[0]['seq'], 0);
    expect(sets[0]['load_kg'], 80.0);
    expect(sets[1]['load_kg'], isNull,
        reason: 'a bodyweight pull-up at 0 kg would zero the session volume');
    expect(sets[1]['note'], '');

    // Re-saving the same session replaces rather than duplicates.
    await LocalDb.saveStrengthSets('sess-1', [
      {
        'exercise_key': 'bench_press',
        'set_index': 1,
        'reps': 8,
        'load_kg': 82.5,
        'at_ts': 1770000000,
      },
    ]);
    final again = await LocalDb.strengthSets('sess-1');
    expect(again.first['load_kg'], 82.5);
  });

  test('deleting a session takes its sets with it', () async {
    created.add('strength_cascade.db');
    await databaseFactory.deleteDatabase(await _dbPath('strength_cascade.db'));
    await _openThroughLocalDb('strength_cascade.db');

    await LocalDb.putSession({
      'id': 'sess-del',
      'start_ts': 1770100000,
      'end_ts': 1770103600,
      'type': 'strength',
      'status': 'done',
      'created_at': 1770100000,
    });
    await LocalDb.saveStrengthSets('sess-del', [
      {
        'exercise_key': 'bench_press',
        'set_index': 1,
        'reps': 1,
        'load_kg': 200.0,
        'at_ts': 1770100100,
      },
    ]);

    await LocalDb.appendExternalHr([
      {'ts': 1770100100, 'source': 'h10', 'hr': 120, 'session_id': 'sess-del'},
    ]);

    // The strap's live rows: decoded_onehz/decoded_rr tagged by its source.
    final raw = await LocalDb.instance;
    // 'wear' is a wearable stamped on the session then switched off; 'h10o'
    // sits in a window another session of the same sensor also covers.
    await LocalDb.putSession({
      'id': 'sess-other',
      'start_ts': 1770103000,
      'end_ts': 1770107000,
      'type': 'run',
      'status': 'done',
      'created_at': 1770103000,
    });
    await LocalDb.stampSessionSensor('sess-other', 'ble_hrs');
    for (final (dev, src, ts) in [
      ('h10', 'ble_hrs', 1770100100),
      ('h10', 'ble_hrs', 1770200000),
      ('h10o', 'ble_hrs', 1770103500),
      ('wear', 'whoop5', 1770100100),
      ('band', null, 1770100100),
    ]) {
      await raw.insert('decoded_onehz', {
        'device_id': dev, 'ts_ms': ts * 1000, 'rec_ts': ts,
        'counter': 0, 'hr': 120, 'source': src,
      });
      await raw.insert('decoded_rr', {
        'device_id': dev, 'ts_ms': ts * 1000, 'rec_ts': ts,
        'beat_index': 0, 'rr_ts_ms': ts * 1000, 'rr_ms': 500, 'source': src,
      });
    }
    await LocalDb.stampSessionSensor('sess-del', 'ble_hrs');
    await LocalDb.stampSessionSensor('sess-del', 'whoop5');

    await LocalDb.deleteSession('sess-del');

    expect(await LocalDb.externalHrForSession('sess-del'), isEmpty);
    for (final t in ['decoded_onehz', 'decoded_rr']) {
      final left = await raw.query(t, columns: ['device_id', 'ts_ms']);
      // in-window strap row gone; out-of-window, overlapped, wearable and
      // band rows stay
      expect(left.map((r) => '${r['device_id']}@${r['ts_ms']}').toSet(), {
        'h10@1770200000000',
        'h10o@1770103500000',
        'wear@1770100100000',
        'band@1770100100000',
      });
    }
    expect(await LocalDb.strengthSets('sess-del'), isEmpty);
  });

  test('deleting a workout drops lone strap beats, spares an open one',
      () async {
    created.add('strength_cascade2.db');
    await databaseFactory.deleteDatabase(await _dbPath('strength_cascade2.db'));
    await _openThroughLocalDb('strength_cascade2.db');
    final raw = await LocalDb.instance;
    Future<void> rr(int ts) => raw.insert('decoded_rr', {
          'device_id': 'h10', 'ts_ms': ts * 1000, 'rec_ts': ts,
          'beat_index': 0, 'rr_ts_ms': ts * 1000, 'rr_ms': 500,
          'source': 'ble_hrs',
        });
    await LocalDb.putSession({
      'id': 'closed', 'start_ts': 1000, 'end_ts': 2000, 'type': 'run',
      'status': 'done', 'created_at': 1000,
    });
    await LocalDb.stampSessionSensor('closed', 'ble_hrs');
    await rr(1500); // no 1 Hz row at this second
    await LocalDb.deleteSession('closed');
    expect(await raw.query('decoded_rr'), isEmpty);

    await LocalDb.putSession({
      'id': 'open', 'start_ts': 1000, 'type': 'run', 'status': 'active',
      'created_at': 1000,
    });
    await LocalDb.stampSessionSensor('open', 'ble_hrs');
    await rr(5000);
    await LocalDb.deleteSession('open');
    expect(await raw.query('decoded_rr'), hasLength(1));
  });

  test('strength history candidates are newest and heaviest without N queries',
      () async {
    created.add('strength_history.db');
    await databaseFactory.deleteDatabase(await _dbPath('strength_history.db'));
    await _openThroughLocalDb('strength_history.db');

    await LocalDb.saveStrengthSets('older', [
      {
        'exercise_key': 'bench_press',
        'set_index': 1,
        'reps': 8,
        'load_kg': 80.0,
        'at_ts': 100,
      },
      {
        'exercise_key': 'bench_press',
        'set_index': 2,
        'reps': 10,
        'load_kg': 80.0,
        'at_ts': 200,
      },
      {
        'exercise_key': 'pull_up',
        'set_index': 1,
        'reps': 9,
        'at_ts': 250,
      },
    ]);
    await LocalDb.saveStrengthSets('newer', [
      {
        'exercise_key': 'bench_press',
        'set_index': 1,
        'reps': 12,
        'load_kg': 70.0,
        'at_ts': 300,
      },
    ]);

    final candidates = await LocalDb.strengthHistoryCandidates();
    final previousBench = candidates.previous
        .firstWhere((row) => row['exercise_key'] == 'bench_press');
    expect(previousBench['at_ts'], 300);
    expect(previousBench['load_kg'], 70.0);

    final bestBench = candidates.best
        .firstWhere((row) => row['exercise_key'] == 'bench_press');
    expect(bestBench['load_kg'], 80.0);
    expect(bestBench['reps'], 10,
        reason: 'more reps wins a tied best-load candidate');
    expect(candidates.previous.any((row) => row['exercise_key'] == 'pull_up'),
        isTrue);
    expect(candidates.best.any((row) => row['exercise_key'] == 'pull_up'),
        isFalse,
        reason: 'bodyweight history has no fabricated zero-kilo best');
  });

  test('strength history leaves the open session out', () async {
    final db = await LocalDb.instance;
    await db.delete('strength_set');
    await db.insert('sessions', {
      'id': 'now', 'start_ts': 5000, 'type': 'strength', 'status': 'live',
      'created_at': 5000,
    });
    // 'last' has no session row and still counts.
    await LocalDb.saveStrengthSets('last', [
      {'exercise_key': 'bench_press', 'set_index': 1, 'reps': 5, 'load_kg': 80.0, 'at_ts': 100},
      {'exercise_key': 'plank', 'set_index': 1, 'hold_sec': 30, 'at_ts': 100},
    ]);
    await LocalDb.saveStrengthSets('now', [
      {'exercise_key': 'bench_press', 'set_index': 1, 'reps': 1, 'load_kg': 400.0, 'at_ts': 5001},
      {'exercise_key': 'plank', 'set_index': 1, 'hold_sec': 90, 'at_ts': 5002},
    ]);
    final c = await LocalDb.strengthHistoryCandidates();
    expect({for (final r in c.previous) r['session_id']}, {'last'});
    expect({for (final r in c.best) r['session_id']}, {'last'});
    expect({for (final r in c.best) r['exercise_key']}, {'bench_press', 'plank'});

    await db.update('sessions', {'status': 'done'}, where: "id = 'now'");
    final after = await LocalDb.strengthHistoryCandidates();
    expect({for (final r in after.previous) r['session_id']}, {'now'});
  });

  test('exercises logged since a day, newest first', () async {
    final db = await LocalDb.instance;
    await db.delete('strength_set');
    await db.insert('sessions', {'id': 'untimed', 'start_ts': 1500, 'type': 'strength', 'status': 'done', 'created_at': 1500},
        conflictAlgorithm: ConflictAlgorithm.replace);
    await LocalDb.saveStrengthSets('timed', [
      {'exercise_key': 'bench_press', 'set_index': 1, 'reps': 5, 'at_ts': 100},
      {'exercise_key': 'bench_press', 'set_index': 2, 'reps': 5, 'at_ts': 2000},
      {'exercise_key': 'pull_up', 'set_index': 1, 'reps': 5, 'at_ts': 999},
    ]);
    // A set without its own time counts from its session.
    await LocalDb.saveStrengthSets('untimed', [
      {'exercise_key': 'back_squat', 'set_index': 1, 'reps': 5},
    ]);
    expect(await LocalDb.exercisesLoggedSince(1000), ['bench_press', 'back_squat']);
  });

  test('sessions carries the private flag, defaulting to not-private',
      () async {
    final db = await upgradeFrom(39, 'sessions_private_from_39.db');
    final cols = await db.rawQuery('PRAGMA table_info(sessions)');
    final private = cols.firstWhere((c) => c['name'] == 'private');
    expect(private['notnull'], 1);
    expect(private['dflt_value'], '0');

    await LocalDb.putSession({
      'id': 'sess-priv',
      'start_ts': 1770200000,
      'end_ts': 1770203600,
      'type': 'run',
      'status': 'done',
      'created_at': 1770200000,
    });
    expect((await LocalDb.session('sess-priv'))!['private'], 0);
    await LocalDb.setSessionPrivate('sess-priv', true);
    expect((await LocalDb.session('sess-priv'))!['private'], 1);
    await LocalDb.setSessionPrivate('sess-priv', false);
    expect((await LocalDb.session('sess-priv'))!['private'], 0);
  });

  test('replaceStrengthSets replaces all sets and prunes removed rows',
      () async {
    created.add('strength_replace.db');
    await databaseFactory.deleteDatabase(await _dbPath('strength_replace.db'));
    await _openThroughLocalDb('strength_replace.db');

    await LocalDb.replaceStrengthSets('sess-r', [
      {
        'exercise_key': 'bench_press',
        'set_index': 1,
        'reps': 10,
        'load_kg': 60.0,
        'at_ts': 1770000000,
      },
      {
        'exercise_key': 'bench_press',
        'set_index': 2,
        'reps': 8,
        'load_kg': 70.0,
        'at_ts': 1770000100,
      },
    ]);

    var sets = await LocalDb.strengthSets('sess-r');
    expect(sets, hasLength(2));
    expect(sets[0]['load_kg'], 60.0);
    expect(sets[1]['load_kg'], 70.0);

    // Replace with a single updated set
    await LocalDb.replaceStrengthSets('sess-r', [
      {
        'exercise_key': 'bench_press',
        'set_index': 1,
        'reps': 12,
        'load_kg': 65.0,
        'rpe': 9,
        'note': 'Good set 💪',
        'at_ts': 1770000000,
      },
    ]);

    sets = await LocalDb.strengthSets('sess-r');
    expect(sets, hasLength(1));
    expect(sets[0]['reps'], 12);
    expect(sets[0]['load_kg'], 65.0);
    expect(sets[0]['rpe'], 9);
    expect(sets[0]['note'], 'Good set 💪');
  });
}

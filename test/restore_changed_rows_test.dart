// A restore reports the rows it CHANGED, not the rows it offered. Every row
// went through INSERT OR REPLACE (or INSERT OR IGNORE) and was counted, so
// restoring the same backup twice reported thousands of entries "added" the
// second time, when nothing on the phone had moved.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart' show kAlgoVersion;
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

  // A stale local beat the restore removes is a change to what is stored, even
  // when every beat the backup carries is identical to the one here.
  for (final rowByRow in [false, true]) {
    final how = rowByRow ? 'per-row' : 'bulk';
    test('$how: a removed tail beat counts as a change', () async {
      final db = await LocalDb.instance;
      await db.delete('decoded_rr');
      Map<String, Object?> beat(int i, int rr) => {
            'device_id': '', 'ts_ms': 1700000000000, 'rec_ts': 1700000000,
            'beat_index': i, 'rr_ts_ms': 1700000000000 + i * 700, 'rr_ms': rr,
          };
      await db.insert('decoded_rr', beat(0, 700));
      final backup = await _snapshot('changed_rows.db');
      // Here the second also has a beat the backup does not.
      await db.insert('decoded_rr', beat(1, 710));

      LocalDb.debugRowByRowMerge = rowByRow;
      try {
        final r = await LocalDb.importFromDbFile(backup);
        expect(await db.query('decoded_rr'), hasLength(1));
        expect(_changed(r), 1);
        expect(_changed(await LocalDb.importFromDbFile(backup)), 0);
      } finally {
        LocalDb.debugRowByRowMerge = false;
      }
    });
  }

  // `observation` has no declared key; the UNIQUE expression index is what a
  // REPLACE collides on, so a repeat restore must read as zero changes.
  for (final rowByRow in [false, true]) {
    final how = rowByRow ? 'per-row' : 'bulk';
    test('$how: an observation restored twice changes nothing the second time',
        () async {
      final db = await LocalDb.instance;
      await db.delete('observation');
      Map<String, Object?> obs(int i) => {
            'device_id': '', 'ts_ms': 1700000000000 + i, 'date': '2026-10-12',
            'source_kind': 'wearable', 'vendor_key': 'steps', 'key': null,
            'value': 10.0 + i, 'unit': 'count', 'attribution': 'test',
          };
      await db.insert('observation', obs(0));
      await db.insert('observation', obs(1));
      final backup = await _snapshot('changed_rows.db');
      await db.delete('observation', where: 'ts_ms = ?', whereArgs: [1700000000001]);

      LocalDb.debugRowByRowMerge = rowByRow;
      try {
        expect(_changed(await LocalDb.importFromDbFile(backup)), 1);
        expect(await db.query('observation'), hasLength(2));
        expect(_changed(await LocalDb.importFromDbFile(backup)), 0);
      } finally {
        LocalDb.debugRowByRowMerge = false;
      }
    });
  }

  test('a restore over an imported day that stops partway is finished by the '
      'next one', () async {
    const day = '2026-10-14';
    final db = await LocalDb.instance;
    Future<void> put(String who, double rhr) => LocalDb.putDayResult(
          dayId: day,
          algoVersion: who == 'import' ? kAlgoVersion : kAlgoVersion - 1,
          payloadJson: jsonEncode(
              {'who': who, 'imported': ?(who == 'import' ? true : null)}),
          windowJson: '{}',
          finalized: true,
          source: who == 'import' ? 'whoop' : 'band',
          series: {'rhr': rhr},
        );
    Future<void> clear() async {
      for (final t in [
        'day_result', 'metric_series', 'metric_series_version',
        'metric_method',
      ]) {
        await db.delete(t);
      }
    }

    await clear();
    await put('mine', 50);
    final backup = await _snapshot('changed_rows.db');
    // Stopped before each page in turn, until one restore gets through.
    for (var stopAt = 1;; stopAt++) {
      await clear();
      await put('import', 70);
      var page = 0;
      LocalDb.debugBeforePageCommit = (_) async {
        if (++page == stopAt) throw StateError('stopped');
      };
      var stopped = false;
      try {
        await LocalDb.importFromDbFile(backup);
      } catch (_) {
        stopped = true;
      } finally {
        LocalDb.debugBeforePageCommit = null;
      }
      if (!stopped) break;
      // Never a gap, and never one's day beside the other's numbers.
      expect(
          (await db.query('metric_series',
                  where: "date = ? AND key = 'rhr'", whereArgs: [day]))
              .single['value'],
          (jsonDecode((await LocalDb.dayResult(day))!['payload_json']
                      as String) as Map)['who'] ==
                  'mine'
              ? 50.0
              : 70.0,
          reason: 'stopped at page $stopAt');
      await LocalDb.importFromDbFile(backup);
      final row = (await LocalDb.dayResult(day))!;
      expect((jsonDecode(row['payload_json'] as String) as Map)['who'], 'mine',
          reason: 'stopped at page $stopAt');
      final series = await db.query('metric_series',
          where: "date = ? AND key = 'rhr'", whereArgs: [day]);
      expect(series.single['value'], 50.0, reason: 'stopped at page $stopAt');
    }
  });

  // An importer finalizes its days too, but its snapshot is always
  // replaceable: the days the band measured win, whatever version they are at.
  for (final rowByRow in [false, true]) {
    final how = rowByRow ? 'per-row' : 'bulk';
    test('$how: a measured day in the backup replaces an imported local one',
        () async {
      const same = '2026-10-12', older = '2026-10-13';
      const newer = '2026-10-15', partial = '2026-10-16';
      const mixed = '2026-10-17', rescaled = '2026-10-18';
      final db = await LocalDb.instance;
      Future<void> clear() async {
        for (final t in [
          'day_result', 'metric_series', 'metric_series_version',
          'metric_method',
        ]) {
          await db.delete(t);
        }
      }

      Future<void> put(String day, int version, String who, String source,
              Map<String, double?> series) =>
          LocalDb.putDayResult(
            dayId: day,
            algoVersion: version,
            payloadJson: jsonEncode(
                {'who': who, 'imported': ?(who == 'import' ? true : null)}),
            windowJson: '{}',
            finalized: true,
            source: source,
            series: series,
          );

      await clear();
      await put(same, kAlgoVersion, 'mine', 'band', {'rhr': 50});
      await put(older, kAlgoVersion - 1, 'mine', 'band', {'rhr': 50});
      // A rescale adds a row and leaves the stamp; a newer build then only got
      // the headline.
      await put(rescaled, kAlgoVersion - 1, 'mine', 'band', {'rhr': 50});
      final before = (await db.query('day_result',
              where: 'day_id = ?', whereArgs: [rescaled]))
          .single;
      await db.insert('day_result', {...before, 'algo_version': kAlgoVersion});
      await db.insert('day_result',
          {...before, 'algo_version': kAlgoVersion + 1, 'partial': 1});
      await db.insert('day_result', {
        ...before,
        'algo_version': kAlgoVersion - 2,
        'payload_json': jsonEncode({'who': 'theirs', 'imported': true}),
      });
      // Measured once, then imported over: the series could be either's.
      await put(mixed, kAlgoVersion - 1, 'mine', 'band', {'rhr': 50});
      await db.insert('day_result', {
        ...(await db.query('day_result',
                where: 'day_id = ?', whereArgs: [mixed]))
            .single,
        'algo_version': kAlgoVersion,
        'payload_json': jsonEncode({'who': 'theirs', 'imported': true}),
      });
      // Measured by a newer build: nothing here can read it.
      await db.insert('day_result', {
        ...(await db.query('day_result',
                where: 'day_id = ?', whereArgs: [same]))
            .single,
        'day_id': newer,
        'algo_version': kAlgoVersion + 1,
      });
      // Only the headline of this one was ever measured.
      await db.insert('day_result', {
        ...(await db.query('day_result',
                where: 'day_id = ?', whereArgs: [same]))
            .single,
        'day_id': partial,
        'partial': 1,
      });
      await db.insert('metric_series', {
        ...(await db.query('metric_series',
                where: "date = ? AND key = 'rhr'", whereArgs: [same]))
            .single,
        'date': newer,
      });
      final backup = await _snapshot('changed_rows.db');
      await clear();
      for (final day in [same, older, newer, partial, mixed, rescaled]) {
        await put(day, kAlgoVersion, 'import', 'whoop',
            {'rhr': 70, 'readiness': 90});
      }

      LocalDb.debugRowByRowMerge = rowByRow;
      try {
        await LocalDb.importFromDbFile(backup);
      } finally {
        LocalDb.debugRowByRowMerge = false;
      }
      for (final day in [newer, partial, mixed]) {
        expect(
            (jsonDecode((await LocalDb.dayResult(day))!['payload_json']
                as String) as Map)['who'],
            'import',
            reason: '$day keeps its snapshot');
        expect(
            (await db.query('metric_series',
                    where: "date = ? AND key = 'rhr'", whereArgs: [day]))
                .single['value'],
            70.0,
            reason: '$day keeps its numbers');
      }
      for (final day in [same, older, rescaled]) {
        final row = (await LocalDb.dayResult(day))!;
        expect((jsonDecode(row['payload_json'] as String) as Map)['who'],
            'mine', reason: day);
        final series = await db
            .query('metric_series', where: 'date = ?', whereArgs: [day]);
        expect({for (final r in series) r['key']: r['value']},
            containsPair('rhr', 50.0), reason: day);
        expect([for (final r in series) r['key']],
            isNot(contains('readiness')),
            reason: 'the import\'s score must not outlive it');
      }
    });
  }
}

// A sleep begun before midnight is stored under the next date, while a nap it
// covers is filed under the date it started on. Storing the night queues that
// earlier day for a recompose, and the compose step can find the night.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/activity_store.dart';
import 'package:openstrap_edge/data/db.dart';

void main() {
  late Database db;
  int at(int d, int h, int m) =>
      DateTime(2026, 11, d, h, m).millisecondsSinceEpoch ~/ 1000;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'nap_covered_by_night_test.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    db = await LocalDb.instance;
  });
  tearDown(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  Future<void> nap(String day, int s, int e, {required bool auto}) =>
      db.insert('sleep_nap', {
        'day_id': day,
        'start_ts': s,
        'end_ts': e,
        'source': 'confirmed',
        'created_at': s,
        'payload_json': jsonEncode({'start': s, 'end': e, if (auto) 'auto_logged': true}),
      });

  Map<String, dynamic> night(int onset, int offset) => {
        'sleep': {
          'window': {'value': {'onset_ms': onset * 1000, 'offset_ms': offset * 1000}}
        }
      };

  Future<List<String>> queued() async => [
        for (final r in await db.query('activity_review_days')) r['day_id'] as String
      ];

  test('storing the night queues the earlier day whose auto-logged nap it covers', () async {
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    expect(await queued(), ['2026-11-10']);
  });

  test('a nap the user logged is not queued', () async {
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: false);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    expect(await queued(), isEmpty);
  });

  test('a nap the night barely touches is not queued', () async {
    await nap('2026-11-10', at(10, 21, 0), at(10, 23, 40), auto: true);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    expect(await queued(), isEmpty);
  });

  Future<void> stored(String day, int onset, int offset) => db.insert('day_result', {
        'day_id': day,
        'algo_version': 1,
        'payload_json': jsonEncode(night(onset, offset)),
        'window_json': '{}',
        'computed_at': 0,
      });

  test('the compose step can see the night stored under the next date', () async {
    await stored('2026-11-11', at(10, 23, 30), at(11, 7, 30));
    final w = await ActivityStore.nextNightWindows(db, '2026-11-10');
    expect(w, hasLength(1));
    expect(w.single.onsetMs, at(10, 23, 30) * 1000);
  });

  test('the day being composed contributes no window of its own', () async {
    // its stored row may be the one the incoming bundle replaces
    await stored('2026-11-10', at(10, 0, 30), at(10, 7, 0));
    expect(await ActivityStore.nextNightWindows(db, '2026-11-10'), isEmpty);
  });

  test('a night that moves off an absorbed nap queues the earlier day again', () async {
    await nap('2026-11-10', at(10, 23, 5), at(10, 23, 45), auto: true);
    // the stored night began at 22:00; the replacement begins at 00:00
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(11, 0, 0), at(11, 7, 30)),
        previous: night(at(10, 22, 0), at(11, 7, 30)));
    expect(await queued(), ['2026-11-10']);
  });

  test('a night that loses its window queues the days its old window covered', () async {
    await nap('2026-11-10', at(10, 23, 5), at(10, 23, 45), auto: true);
    await ActivityStore.queueNapsCoveredBy(db, '2026-11-11', const {},
        previous: night(at(10, 22, 0), at(11, 7, 30)));
    expect(await queued(), ['2026-11-10']);
  });

  test('putting a rejected auto-logged nap back makes it the user\'s own', () async {
    final s = at(10, 23, 32), e = at(11, 1, 31);
    await db.insert('sleep_nap', {
      'day_id': '2026-11-10',
      'start_ts': s,
      'end_ts': e,
      'source': 'rejected',
      'created_at': s,
      'payload_json': jsonEncode(
          {'start': s, 'end': e, 'source': 'confirmed', 'auto_logged': true}),
    });
    await LocalDb.deleteNapEdit('2026-11-10', s);
    final row = (await db.query('sleep_nap')).single;
    expect(row['source'], 'confirmed');
    expect((jsonDecode(row['payload_json'] as String) as Map).containsKey('auto_logged'), isFalse);
  });

  test('queueing a day starts review processing through the one hook', () async {
    var started = 0;
    ActivityStore.onNapDaysQueued = () => started++;
    addTearDown(() => ActivityStore.onNapDaysQueued = null);
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    await Future<void>.delayed(Duration.zero);
    expect(started, 1);
    // nothing queued, nothing started
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-12', night(at(11, 23, 30), at(12, 7, 30)));
    await Future<void>.delayed(Duration.zero);
    expect(started, 1);
  });

  test('deleting a night queues the day whose nap it had absorbed', () async {
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
    await stored('2026-11-11', at(10, 23, 30), at(11, 7, 30));
    await LocalDb.deleteDays({'2026-11-11'});
    expect(await queued(), ['2026-11-10']);
  });

  test('an unreadable stored payload does not stop the delete', () async {
    await db.insert('day_result', {
      'day_id': '2026-11-11',
      'algo_version': 1,
      'payload_json': '{not json',
      'window_json': '{}',
      'computed_at': 0,
    });
    await LocalDb.deleteDays({'2026-11-11'});
    expect(await db.query('day_result'), isEmpty);
  });

}

// a session starting exactly at local midnight belongs to the new day only.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';

Future<void> _insertMid(int mid) async {
  final db = await LocalDb.instance;
  await db.insert('sessions', {
    'id': 'mid',
    'start_ts': mid,
    'end_ts': mid + 1800,
    'type': 'run',
    'status': 'done',
    'created_at': mid * 1000,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_timeline_midnight_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
  });

  test('midnight workout shows on the new day, not the one before', () async {
    final mid = DateTime(2026, 12, 5).millisecondsSinceEpoch ~/ 1000;
    await _insertMid(mid);
    for (final d in ['2026-12-04', '2026-12-05']) {
      await LocalDb.putDayResult(
        dayId: d,
        algoVersion: 15,
        payloadJson: jsonEncode({
          'scalars': {'rhr': 52.0},
        }),
        windowJson: '{}',
      );
    }
    final repo = LocalRepositoryImpl(getProfileMap: () => const {});
    final before = await repo.getDayTimeline('2026-12-04');
    final after = await repo.getDayTimeline('2026-12-05');
    expect(before['sessions'], isEmpty);
    expect(after['sessions'], hasLength(1));
  });

  test('the timeline carries the onset of a night that starts before midnight',
      () async {
    int ms(int d, int h) => DateTime(2026, 12, d, h).millisecondsSinceEpoch;
    Future<void> put(String day, int from, int to) => LocalDb.putDayResult(
          dayId: day,
          algoVersion: 15,
          payloadJson: jsonEncode({
            'scalars': {'rhr': 52.0},
          }),
          windowJson: jsonEncode({'onset_ms': from, 'offset_ms': to}),
        );
    await put('2026-12-10', ms(9, 23), ms(10, 7));
    await put('2026-12-11', ms(10, 22), ms(11, 6));
    await put('2026-12-12', ms(12, 1), ms(12, 8));
    final repo = LocalRepositoryImpl(getProfileMap: () => const {});
    expect((await repo.getDayTimeline('2026-12-10'))['tonight_onset_ts'],
        ms(10, 22) ~/ 1000);
    expect((await repo.getDayTimeline('2026-12-11'))['tonight_onset_ts'],
        isNull, reason: 'that night began after midnight');
  });

  test('gen5 skin temperature is served in degrees, gen4 as stored', () async {
    for (final (day, family) in [
      ('2026-12-14', 'gen5'),
      ('2026-12-15', 'gen4'),
    ]) {
      await LocalDb.putDayResult(
        dayId: day,
        algoVersion: 15,
        payloadJson: jsonEncode({
          'device_family': family,
          'scalars': {'rhr': 52.0},
          'series': {
            'skin_temp_day': [
              {'t': 1000, 'v': 180.0},
            ],
          },
        }),
        windowJson: '{}',
      );
    }
    final repo = LocalRepositoryImpl(getProfileMap: () => const {});
    expect((await repo.getDayTimeline('2026-12-14'))['skin_temp'], [
      {'t': 1000, 'v': 1.8},
    ]);
    expect((await repo.getDayTimeline('2026-12-15'))['skin_temp'], [
      {'t': 1000, 'v': 180.0},
    ]);
  });

  test(
    'step span at the end of the day before is not named after a midnight workout',
    () async {
      final mid = DateTime(2026, 12, 5).millisecondsSinceEpoch ~/ 1000;
      await _insertMid(mid);
      await LocalDb.putDayResult(
        dayId: '2026-12-04',
        algoVersion: 15,
        payloadJson: jsonEncode({
          'steps': {
            'source': 'strap_counter',
            'value': 100,
            'spans': [
              {'start_ts': mid - 1800, 'end_ts': mid + 1800, 'steps': 100},
            ],
          },
        }),
        windowJson: '{}',
      );
      final repo = LocalRepositoryImpl(getProfileMap: () => const {});
      final steps = await repo.getDaySteps('2026-12-04');
      expect((steps['spans'] as List), hasLength(1));
      expect((steps['spans'] as List).first['activity'], isNull);
    },
  );
}

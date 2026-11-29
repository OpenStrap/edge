// getChart's coverage_recording started its window at NOON of the oldest
// chart day, so a device that recorded only that day's night (ending before
// noon) was dropped and the first point read as "nothing recording".

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart' show kAlgoVersion;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_chart_coverage_oldest_day_test.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  test('a night-only recording on the oldest chart day is kept', () async {
    final n = DateTime.now();
    final day = dayLabelOf(DateTime(n.year, n.month, n.day - 3));
    await LocalDb.putDayResult(
      dayId: day,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({'scalars': {'rhr': 55}}),
      windowJson: '{}',
      series: {'rhr': 55},
    );
    final db = await LocalDb.instance;
    await db.insert('metric_series_version',
        {'date': day, 'algo_version': kAlgoVersion, 'coverage_devices': 'a,b'},
        conflictAlgorithm: ConflictAlgorithm.replace);
    // 23:00 the night before to 07:00 on the day.
    final midnight = localDayStartSec(day)!;
    await db.insert('device_coverage', {
      'device_id': 'b',
      'signal': 'hr',
      'start_ts': midnight - 3600,
      'end_ts': midnight + 7 * 3600,
    });

    final repo = LocalRepositoryImpl(getProfileMap: () => const {});
    final chart = await repo.getChart('rhr', signals: {'hr'});
    final rec = chart['coverage_recording'] as Map;
    expect(rec[day], contains('b'));
  });
}

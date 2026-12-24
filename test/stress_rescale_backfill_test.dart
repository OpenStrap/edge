// One-shot backfill of stored stress scores onto the recalibrated floor (#631).
//
// Raw 1 Hz substrate is pruned `rawRetentionDays` behind the data edge, so the
// stress history CANNOT be re-derived from raw and a kAlgoVersion bump alone
// leaves old low nights flat at 0. It does not need raw: the score is a pure
// function of the stored Baevsky index, which every day_result already carries,
// so the rescale reads `stress.si` and re-maps it with `stressScoreFromSi`,
// in place, at the version each row already has.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/onehz_pipeline.dart'
    show stressScoreFromSi;
import 'package:openstrap_edge/compute/stress_backfill.dart';
import 'package:openstrap_edge/data/db.dart';

/// Seed a derived day the way the engine would have on the OLD (floor-20) scale.
Future<void> seedStressDay(
  String day, {
  required Object? si,
  required double? score,
  bool partial = false,
  bool imported = false,
  int algoVersion = 120,
}) async {
  await LocalDb.putDayResult(
    dayId: day,
    algoVersion: algoVersion,
    payloadJson: jsonEncode({
      'date': day,
      'imported': ?(imported ? true : null),
      'scalars': {'rhr': 55, 'stress': ?score},
      'stress': {'value': score, 'score': score, 'si': si, 'level': 'low'},
    }),
    windowJson: '{}',
    finalized: true,
    partial: partial,
    series: {'stress': ?score},
  );
}

Future<double?> seriesValue(String day) async {
  for (final r in await LocalDb.metricSeries('stress')) {
    if (r['date'] == day) return (r['value'] as num?)?.toDouble();
  }
  return null;
}

Future<Map<String, Object?>> stored(String day, int version) async {
  final db = await LocalDb.instance;
  final row = (await db.query('day_result',
          where: 'day_id = ? AND algo_version = ?', whereArgs: [day, version]))
      .single;
  final payload = jsonDecode(row['payload_json'] as String) as Map;
  return {
    'score': (payload['stress'] as Map)['score'],
    'value': (payload['stress'] as Map)['value'],
    'scalar': (payload['scalars'] as Map)['stress'],
  };
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_stress_backfill_test.db';
  });

  // Every test starts from an empty database, so none depends on another's
  // writes or on run order.
  setUp(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  final raw = stressScoreFromSi(12)!;
  final rounded = ((raw * 10).round()) / 10;

  test('a flat-0 low night is rescaled in place from its own index', () async {
    // SI 12 was exactly 0 under the floor of 20.
    await seedStressDay('2026-05-01', si: 12, score: 0);

    final result = await backfillStressScale();
    expect(result.bundleDays, 1);
    expect(result.seriesDays, 1);

    expect(rounded, greaterThan(0)); // the whole point of #631
    // Same row, same version: the derive gate, the strain and readiness
    // one-shots and the day's provenance all see what they saw before.
    final s = await stored('2026-05-01', 120);
    expect(s['score'], rounded);
    expect(s['value'], rounded);
    expect(s['scalar'], closeTo(raw, 1e-9)); // unrounded, as the derive writes
    expect(await seriesValue('2026-05-01'), closeTo(raw, 1e-9));
  });

  test('a missing or wrong-typed index is skipped, never zeroed or thrown on',
      () async {
    await seedStressDay('2026-05-01', si: null, score: 40);
    await seedStressDay('2026-05-02', si: '12', score: 41);
    await seedStressDay('2026-05-03', si: 12, score: 0);

    final result = await backfillStressScale();

    expect(result.skipped, 2);
    for (final (day, v) in [('2026-05-01', 40.0), ('2026-05-02', 41.0)]) {
      final s = await stored(day, 120);
      expect(s['score'], v);
      expect(s['scalar'], v);
      expect(await seriesValue(day), v);
    }
    // A bad row does not stop the walk.
    expect(await seriesValue('2026-05-03'), closeTo(raw, 1e-9));
  });

  test('a partial newest row: the trend point follows the complete row',
      () async {
    await seedStressDay('2026-05-01', si: 12, score: 0); // wrote the series
    await seedStressDay('2026-05-01',
        si: 300, score: 73, partial: true, algoVersion: 121);

    await backfillStressScale();

    expect(await seriesValue('2026-05-01'), closeTo(raw, 1e-9));
    expect((await stored('2026-05-01', 121))['score'],
        ((stressScoreFromSi(300)! * 10).round()) / 10);
  });

  test('the trend follows only its writer row, never an older one', () async {
    await seedStressDay('2026-05-01', si: 12, score: 0);
    // Newest complete row has no usable index: the trend stays as it wrote it.
    await seedStressDay('2026-05-01', si: null, score: 40, algoVersion: 121);

    await backfillStressScale();

    expect(await seriesValue('2026-05-01'), 40);
    // The older bundle is still rescaled on its own.
    expect((await stored('2026-05-01', 120))['score'], rounded);
  });

  test('a stamped series writer wins over a newer complete row', () async {
    await seedStressDay('2026-05-01', si: 300, score: 73, algoVersion: 121);
    // A rolled-back build rewrote the series (and its stamp) at v120.
    await seedStressDay('2026-05-01', si: 12, score: 0);

    await backfillStressScale();

    expect(await seriesValue('2026-05-01'), closeTo(raw, 1e-9));
  });

  test('an imported day keeps its score', () async {
    await seedStressDay('2026-05-01', si: 12, score: 0, imported: true);

    final result = await backfillStressScale();

    expect(result.didWork, isFalse);
    expect((await stored('2026-05-01', 120))['score'], 0);
    expect(await seriesValue('2026-05-01'), 0);
  });

  test('an empty store is not marked done', () async {
    expect((await backfillStressScale()).didWork, isFalse);
    expect(await LocalDb.computeFreshness(kStressRescaleKey), isNull);
  });

  test('a restore re-arms the rescales, so its old days are rescaled too',
      () async {
    await seedStressDay('2026-05-01', si: 12, score: 0);
    final tmp = Directory.systemTemp.createTempSync('stress-rescale-import-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final path = p.join(tmp.path, 'backup.db');
    final db = await LocalDb.instance;
    await db.execute('VACUUM INTO ?', [path]);
    for (final t in ['day_result', 'metric_series', 'metric_series_version']) {
      await db.delete(t);
    }
    await LocalDb.putComputeFreshness(kStressRescaleKey, '{"done":true}');
    await LocalDb.putComputeFreshness(
        LocalDb.kStrainRescaleKey, '{"done":true}');
    await LocalDb.putComputeFreshness(
        LocalDb.kReadinessCalibrationKey, '{"done":true}');

    final before = LocalDb.dayRestores;
    await LocalDb.importFromDbFile(path);
    // A pass that read the days before the restore finishes after it.
    await LocalDb.putComputeFreshness(kStressRescaleKey, '{"done":true}',
        ifRestores: before);

    expect(await LocalDb.computeFreshness(kStressRescaleKey), isNull);
    expect(await LocalDb.computeFreshness(LocalDb.kStrainRescaleKey), isNull);
    expect(await LocalDb.computeFreshness(LocalDb.kReadinessCalibrationKey),
        isNull);
    expect((await backfillStressScale()).didWork, isTrue);
    expect(await seriesValue('2026-05-01'), closeTo(raw, 1e-9));
  });

  test('it is a one-shot: a second pass rewrites nothing', () async {
    await seedStressDay('2026-05-01', si: 12, score: 0);

    expect((await backfillStressScale()).didWork, isTrue);
    expect(await LocalDb.computeFreshness(kStressRescaleKey), isNotNull);
    expect((await backfillStressScale()).didWork, isFalse);
    // Forced, an already-rescaled store is a no-op.
    expect((await backfillStressScale(force: true)).didWork, isFalse);
  });

  test('a row a fresh derive wrote (si rounded to 2 dp) is left alone',
      () async {
    const rawSi = 12.3456;
    final exact = stressScoreFromSi(rawSi)!;
    final db = await LocalDb.instance;
    await LocalDb.putDayResult(
      dayId: '2026-05-02',
      algoVersion: 120,
      payloadJson: jsonEncode({
        'date': '2026-05-02',
        'scalars': {'stress': exact},
        'stress': {
          'value': double.parse(exact.toStringAsFixed(1)),
          'score': double.parse(exact.toStringAsFixed(1)),
          'si': 12.35,
          'level': 'low',
        },
      }),
      windowJson: '{}',
      finalized: true,
      partial: false,
      series: {'stress': exact},
    );
    final before = (await db.query('day_result')).single['payload_json'];

    final r = await backfillStressScale();
    expect(r.bundleDays, 0);
    expect(r.seriesDays, 0);
    expect(await seriesValue('2026-05-02'), exact);
    expect((await db.query('day_result')).single['payload_json'], before);
  });

  test('an old-scale row near the ceiling is still rescaled', () async {
    await seedStressDay('2026-05-03', si: 594, score: 99.7);
    final db = await LocalDb.instance;
    final row = (await db.query('day_result')).single;
    final p = jsonDecode(row['payload_json'] as String) as Map;
    (p['scalars'] as Map)['stress'] = 99.705;
    await db.update('day_result', {'payload_json': jsonEncode(p)});

    await db.update('metric_series', {'value': 99.705},
        where: "date = '2026-05-03' AND key = 'stress'");

    final r = await backfillStressScale();
    expect(r.bundleDays, 1);
    expect(r.seriesDays, 1);
    expect((await stored('2026-05-03', 120))['score'], 99.8);
    expect(await seriesValue('2026-05-03'),
        closeTo(stressScoreFromSi(594)!, 1e-9));
  });

  test('fresh rows are left alone across a sweep of indices', () async {
    final db = await LocalDb.instance;
    for (var i = 0; i < 60; i++) {
      final rawSi = 3 + i * 0.137;
      final exact = stressScoreFromSi(rawSi)!;
      final r1 = double.parse(exact.toStringAsFixed(1));
      final day = '2026-06-${(i % 28 + 1).toString().padLeft(2, '0')}';
      await LocalDb.putDayResult(
        dayId: day,
        algoVersion: 100 + i,
        payloadJson: jsonEncode({
          'date': day,
          'scalars': {'stress': exact},
          'stress': {
            'value': r1,
            'score': r1,
            'si': double.parse(rawSi.toStringAsFixed(2)),
            'level': 'low',
          },
        }),
        windowJson: '{}',
        finalized: true,
        partial: false,
        series: {'stress': exact},
      );
    }
    final before = await db.query('day_result', orderBy: 'day_id, algo_version');
    final r = await backfillStressScale();
    expect(r.bundleDays, 0);
    expect(r.seriesDays, 0);
    expect(await db.query('day_result', orderBy: 'day_id, algo_version'), before);
  });
}
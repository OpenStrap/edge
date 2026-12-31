// Settings › Vitals only: the coach's run_sql never hands the model a score.
//
// The prompt rule asks the model not to say one; this pins that the views it
// queries hold none to say. Scores stay stored (the second half proves the
// same rows come back with the setting off).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/coach/coach_db.dart';
import 'package:openstrap_edge/data/db.dart';

Future<Map<String, dynamic>> _q(String sql,
        {required bool scores,
        ({String day, num? readiness, bool pending})? today}) async =>
    jsonDecode(await CoachDb.runCoachSql(sql, scores: scores, today: today))
        as Map<String, dynamic>;

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_coach_sql_vitals_only_test.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    final db = await LocalDb.instance;
    for (final (k, v) in [
      ('readiness', 61.0),
      ('strain', 12.4),
      ('stress', 40.0),
      ('trimp', 88.0),
      ('rhr', 52.0),
      ('rmssd', 64.0),
    ]) {
      await db.insert('metric_series',
          {'date': '2026-11-29', 'key': k, 'value': v});
    }
  });
  tearDownAll(() async {
    await CoachDb.close();
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  test('v_daily keeps its columns but the scores read NULL', () async {
    final out = await _q(
        'SELECT readiness, strain, stress, resting_hr, hrv FROM v_daily',
        scores: false);
    expect(out['error'], isNull, reason: '$out');
    final row = (out['rows'] as List).single as Map;
    expect(row['readiness'], isNull);
    expect(row['strain'], isNull);
    expect(row['stress'], isNull);
    expect(row['resting_hr'], 52.0);
    expect(row['hrv'], 64.0);
  });

  test('v_metric has no score rows', () async {
    final out =
        await _q('SELECT key FROM v_metric ORDER BY key', scores: false);
    expect(out['error'], isNull, reason: '$out');
    expect([for (final r in out['rows'] as List) (r as Map)['key']],
        ['rhr', 'rmssd']);
  });

  test('the other shadowed views still compile and pass the guard', () async {
    for (final v in ['v_series', 'v_sessions', 'v_baselines', 'v_insights']) {
      final out = await _q('SELECT * FROM $v', scores: false);
      expect(out['error'], isNull, reason: '$v: $out');
    }
  });

  test('v_baselines gives updated_at in seconds', () async {
    final before = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await LocalDb.putBaseline('rolling', '{}');
    final out = await _q(
        "SELECT updated_at FROM v_baselines WHERE key = 'rolling'",
        scores: true);
    final at = ((out['rows'] as List).single as Map)['updated_at'] as int;
    expect(at, inInclusiveRange(before, before + 60));
  });

  test("a night still settling is held back from today's rows", () async {
    final db = await LocalDb.instance;
    final added = [
      ('2026-12-01', 'tst_min', 440.0),
      ('2026-12-02', 'tst_min', 120.0),
      ('2026-12-02', 'rmssd', 55.0),
      ('2026-12-02', 'steps', 900.0),
    ];
    for (final (d, k, v) in added) {
      await db.insert('metric_series', {'date': d, 'key': k, 'value': v});
    }
    await db.insert('day_result', {
      'day_id': '2026-12-02',
      'algo_version': 1,
      'window_json': '{}',
      'computed_at': 0,
      'finalized': 0,
      'payload_json': jsonEncode({
        'series': {
          'hypnogram': [
            {'start': 1, 'end': 61, 'stage': 'deep'}
          ],
          'resp_day': [
            {'t': 1, 'v': 14.0}
          ],
          'hr_curve': [
            {'t': 1, 'v': 60.0}
          ],
        }
      }),
    });
    try {
      Future<List> rows(String sql, bool pending) async {
        final out = await _q(sql,
            scores: false,
            today: (day: '2026-12-02', readiness: null, pending: pending));
        expect(out['error'], isNull, reason: '$out');
        return out['rows'] as List;
      }

      const daily = "SELECT sleep_min, hrv, steps FROM v_daily "
          "WHERE date >= '2026-12-01' ORDER BY date";
      final held = await rows(daily, true);
      expect(held.first['sleep_min'], 440.0, reason: 'the day before is final');
      expect(held.last, {'sleep_min': null, 'hrv': null, 'steps': 900.0});
      expect((await rows(daily, false)).last,
          {'sleep_min': 120.0, 'hrv': 55.0, 'steps': 900.0});
      const metric = "SELECT value FROM v_metric WHERE date = '2026-12-02' "
          "AND key = 'tst_min'";
      expect((await rows(metric, true)).single['value'], isNull);
      expect((await rows(metric, false)).single['value'], 120.0);
      const stages = "SELECT stage FROM v_hypnogram WHERE date = '2026-12-02'";
      expect(await rows(stages, true), isEmpty);
      expect(await rows(stages, false), hasLength(1));
      const series = "SELECT series FROM v_series WHERE date = '2026-12-02'";
      expect((await rows(series, true)).map((r) => r['series']), ['hr_curve']);
      expect(await rows(series, false), hasLength(2));
    } finally {
      await db.delete('metric_series',
          where: 'date >= ?', whereArgs: ['2026-12-01']);
      await db.delete('day_result',
          where: 'day_id = ?', whereArgs: ['2026-12-02']);
    }
  });

  test('with the setting off the scores are all there', () async {
    final out =
        await _q('SELECT readiness, strain FROM v_daily', scores: true);
    final row = (out['rows'] as List).single as Map;
    expect(row['readiness'], 61.0);
    expect(row['strain'], 12.4);
  });
}

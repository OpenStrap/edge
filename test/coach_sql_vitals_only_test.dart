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

Future<Map<String, dynamic>> _q(String sql, {required bool scores}) async =>
    jsonDecode(await CoachDb.runCoachSql(sql, scores: scores))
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

  test('with the setting off the scores are all there', () async {
    final out =
        await _q('SELECT readiness, strain FROM v_daily', scores: true);
    final row = (out['rows'] as List).single as Map;
    expect(row['readiness'], 61.0);
    expect(row['strain'], 12.4);
  });
}

// Coach derived-only SQL views — verify they CREATE (json1 available) and that
// CoachDb.runCoachSql reads them through a read-only handle while rejecting raw.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/coach/coach_db.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_coach_views_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await CoachDb.close();
    await LocalDb.close();
  });

  test('views create + json1 unnest works; CoachDb reads, rejects raw', () async {
    final db = await LocalDb.instance; // onCreate builds tables + views

    // Seed derived data.
    await db.insert('metric_series', {'date': '2026-06-29', 'key': 'rhr', 'value': 55.0});
    await db.insert('metric_series', {'date': '2026-06-29', 'key': 'hrr_bpm', 'value': 31.0});
    await db.insert('day_result', {
      'day_id': '2026-06-29',
      'algo_version': 25,
      'payload_json': jsonEncode({
        'series': {
          'hr_curve': [
            {'t': 0, 'v': 60},
            {'t': 60, 'v': 62},
          ],
        },
      }),
      'window_json': '{}',
      'computed_at': 0,
      'finalized': 0,
      'rhr': 55.0,
    });

    // Views via the RW handle (json1 sanity).
    final daily = await db.rawQuery('SELECT resting_hr, hrr_bpm FROM v_daily');
    expect((daily.first['resting_hr'] as num).toInt(), 55);
    expect((daily.first['hrr_bpm'] as num).toInt(), 31);
    final series = await db.rawQuery(
        "SELECT t, v FROM v_series WHERE date='2026-06-29' AND series='hr_curve' ORDER BY t");
    expect(series.length, 2);
    expect((series.last['v'] as num).toInt(), 62);

    // End-to-end through the read-only handle + shaping.
    final ok = await CoachDb.runCoachSql(
        "SELECT date, value FROM v_metric WHERE key='rhr'");
    final decoded = jsonDecode(ok) as Map<String, dynamic>;
    expect(decoded['row_count'], 1);
    expect((decoded['rows'] as List).first['value'], 55.0);

    // Raw access is rejected with a self-correct reason, not rows.
    final bad = await CoachDb.runCoachSql('SELECT * FROM raw_records');
    final badDec = jsonDecode(bad) as Map<String, dynamic>;
    expect(badDec.containsKey('error'), isTrue);
  });

  test("today's readiness in v_daily / v_metric follows the headline rule",
      () async {
    final db = await LocalDb.instance;
    // Mid-sync the last derive wrote a partial night's 2 for today.
    await db.insert('metric_series',
        {'date': '2026-10-08', 'key': 'readiness', 'value': 2.0});
    await db.insert('metric_series',
        {'date': '2026-10-07', 'key': 'readiness', 'value': 40.0});
    Future<Map<String, Object?>> rows(String sql,
        ({String day, num? readiness, bool pending})? today) async {
      final out = jsonDecode(await CoachDb.runCoachSql(sql, today: today))
          as Map<String, dynamic>;
      expect(out.containsKey('error'), isFalse, reason: '$out');
      return {
        for (final r in (out['rows'] as List).cast<Map>())
          r['date'] as String: r.values.last,
      };
    }

    const daily =
        'SELECT date, readiness FROM v_daily WHERE readiness IS NOT NULL '
        'OR date >= \'2026-10-07\' ORDER BY date';
    const metric =
        "SELECT date, value FROM v_metric WHERE key='readiness' ORDER BY date";
    // Not final yet: no number for today, earlier days untouched.
    const pending = (day: '2026-10-08', readiness: null, pending: true);
    expect((await rows(daily, pending))['2026-10-08'], isNull);
    expect((await rows(daily, pending))['2026-10-07'], 40.0);
    expect((await rows(metric, pending))['2026-10-08'], isNull);
    // Final: the headline's number (the pin), not the series value.
    const done = (day: '2026-10-08', readiness: 28, pending: false);
    expect((await rows(daily, done))['2026-10-08'], 28);
    expect((await rows(metric, done))['2026-10-08'], 28);
    // No headline read: the stored views as before.
    expect((await rows(daily, null))['2026-10-08'], 2.0);
    // A pinned day with no stored readiness row still reads as the headline.
    const pinnedOnly = (day: '2026-10-09', readiness: 31, pending: false);
    expect((await rows(daily, pinnedOnly))['2026-10-09'], 31);
    expect((await rows(metric, pinnedOnly))['2026-10-09'], 31);
    const noPin = (day: '2026-10-09', readiness: null, pending: true);
    expect((await rows(metric, noPin)).containsKey('2026-10-09'), isFalse);
    // Concurrent turns each read their own headline: one turn's view swap
    // never lands between another's setup and query.
    final both = await Future.wait([
      for (var i = 0; i < 6; i++)
        rows(metric, i.isEven ? done : pending),
    ]);
    for (var i = 0; i < 6; i++) {
      expect(both[i]['2026-10-08'], i.isEven ? 28 : isNull, reason: 'turn $i');
    }
  });

  test('blood oxygen reads as a percentage or not at all', () async {
    final db = await LocalDb.instance;
    for (final (d, v) in [
      ('2026-12-01', 96.0),
      ('2026-12-02', 12.0), // not a percentage
      ('2026-12-03', 88.0), // a relative index, see the bundle below
      ('2026-12-04', 97.0),
    ]) {
      await db.insert('metric_series', {'date': d, 'key': 'spo2', 'value': v});
    }
    await db.insert('day_result', {
      'day_id': '2026-12-03',
      'algo_version': 1,
      'payload_json': jsonEncode({'source': 'cloud_v2'}),
      'window_json': '{}',
      'computed_at': 0,
      'finalized': 1,
    });
    for (final scores in [true, false]) {
      final out = jsonDecode(await CoachDb.runCoachSql(
          "SELECT date, value FROM v_metric WHERE key='spo2' ORDER BY date",
          scores: scores,
          today: (day: '2026-12-04', readiness: null, pending: true))) as Map;
      expect(out['rows'], [
        {'date': '2026-12-01', 'value': 96.0},
        {'date': '2026-12-04', 'value': null}, // the night is not final yet
      ], reason: '$out');
    }
  });

  test("today's overnight columns wait for a final headline", () async {
    final db = await LocalDb.instance;
    for (final r in [
      ['2026-11-02', 'tst_min', 160.0],
      ['2026-11-02', 'rmssd', 55.0],
      ['2026-11-02', 'dip_pct', 12.0],
      ['2026-11-02', 'steps', 900.0],
      ['2026-11-02', 'stress', 70.0],
      ['2026-11-01', 'tst_min', 440.0],
    ]) {
      await db.insert('metric_series',
          {'date': r[0], 'key': r[1], 'value': r[2]});
    }
    Future<Map> row(String sql, ({String day, num? readiness, bool pending}) today) async {
      final out = jsonDecode(await CoachDb.runCoachSql(sql, today: today))
          as Map<String, dynamic>;
      expect(out.containsKey('error'), isFalse, reason: '$out');
      return (out['rows'] as List).first as Map;
    }

    const d = "SELECT sleep_min, hrv, steps FROM v_daily WHERE date = '";
    final pending = await row("${d}2026-11-02'",
        (day: '2026-11-02', readiness: null, pending: true));
    expect(pending['sleep_min'], isNull);
    expect(pending['hrv'], isNull);
    expect(pending['steps'], 900.0);
    final prior = await row("${d}2026-11-01'",
        (day: '2026-11-02', readiness: null, pending: true));
    expect(prior['sleep_min'], 440.0);
    final m = await row(
        "SELECT value FROM v_metric WHERE date = '2026-11-02' AND key = 'tst_min'",
        (day: '2026-11-02', readiness: null, pending: true));
    expect(m['value'], isNull);
    final dip = await row(
        "SELECT dip_pct FROM v_daily WHERE date = '2026-11-02'",
        (day: '2026-11-02', readiness: null, pending: true));
    expect(dip['dip_pct'], isNull);
    final st = await row(
        "SELECT stress, (SELECT value FROM v_metric WHERE date = '2026-11-02' "
        "AND key = 'stress') AS m FROM v_daily WHERE date = '2026-11-02'",
        (day: '2026-11-02', readiness: null, pending: true));
    expect(st['stress'], isNull);
    expect(st['m'], isNull);
    // A final night that abstained (need_baseline) keeps its sleep and vitals.
    final settled = await row("${d}2026-11-02'",
        (day: '2026-11-02', readiness: null, pending: false));
    expect(settled['sleep_min'], 160.0);
    expect(settled['hrv'], 55.0);
    final settledM = await row(
        "SELECT value FROM v_metric WHERE date = '2026-11-02' AND key = 'tst_min'",
        (day: '2026-11-02', readiness: null, pending: false));
    expect(settledM['value'], 160.0);
    final done = await row("${d}2026-11-02'",
        (day: '2026-11-02', readiness: 60, pending: false));
    expect(done['sleep_min'], 160.0);
    expect(done['hrv'], 55.0);
  });

  test("a pending night hides the other overnight keys, stages and curves",
      () async {
    final db = await LocalDb.instance;
    await db.insert('metric_series',
        {'date': '2026-11-03', 'key': 'ln_rmssd', 'value': 4.0});
    await db.insert('metric_series',
        {'date': '2026-11-03', 'key': 'sol_min', 'value': 9.0});
    await db.insert('day_result', {
      'day_id': '2026-11-03',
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
    Future<List> q(String sql, bool pending) async {
      final out = jsonDecode(await CoachDb.runCoachSql(sql,
          today: (day: '2026-11-03', readiness: null, pending: pending)))
          as Map<String, dynamic>;
      expect(out.containsKey('error'), isFalse, reason: '$out');
      return out['rows'] as List;
    }

    const m = "SELECT value FROM v_metric WHERE date = '2026-11-03' "
        "AND key IN ('ln_rmssd', 'sol_min')";
    expect((await q(m, true)).every((r) => r['value'] == null), isTrue);
    expect((await q(m, false)).map((r) => r['value']).toSet(), {4.0, 9.0});
    const h = "SELECT stage FROM v_hypnogram WHERE date = '2026-11-03'";
    expect(await q(h, true), isEmpty);
    expect(await q(h, false), hasLength(1));
    const s = "SELECT series FROM v_series WHERE date = '2026-11-03'";
    expect((await q(s, true)).map((r) => r['series']), ['hr_curve']);
    expect(await q(s, false), hasLength(2));
  });
}

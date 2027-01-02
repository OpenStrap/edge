// outbound readiness (intervals.icu, doctor report) follows the ring: the pin
// wins over the re-derived series value, a held night is left out.

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/served_readiness.dart';
import 'package:openstrap_edge/integrations/intervals_icu.dart';

void main() {
  final today = todayLabel();

  setUpAll(() async {
    // pushRecent reads Vitals only off the store; unmocked it fails closed and drops readiness
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'served_readiness_rows_test.db';
    await databaseFactory.deleteDatabase(p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
  });
  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
  });

  Future<void> seed() async {
    var wake = DateTime.now().subtract(const Duration(hours: 13));
    if (wake.hour < kMinPinWakeHour) wake = DateTime(wake.year, wake.month, wake.day - 1, 11);
    final wakeSec = wake.millisecondsSinceEpoch ~/ 1000;
    final db = await LocalDb.instance;
    await db.delete('day_result');
    await db.delete('metric_series');
    await LocalDb.putDayResult(
      dayId: today,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({'date': today}),
      windowJson: jsonEncode({'offset_ms': wakeSec * 1000}),
      series: {'readiness': 69.0},
    );
    await LocalDb.setFrozenHeadline(today, 74, wakeSec: wakeSec);
  }

  test('pinned day serves the pin, not the re-derived series value', () async {
    await seed();
    final rows = await servedReadinessRows('2000-01-01');
    expect(rows.single, {'date': today, 'value': 74.0});

    final bodies = <Map>[];
    final i = IntervalsIcu(
        client: MockClient((r) async {
          bodies.add(jsonDecode(r.body) as Map);
          return http.Response('{}', 200);
        }),
        auth: const IntervalsAuth('i1', 'k', apiKey: true));
    await i.pushRecent(days: 2);
    expect(bodies.single['readiness'], 74);
  });

  test('held night with no pin is left out', () async {
    await seed();
    await (await LocalDb.instance).delete('sync_cursor', where: 'name = ?', whereArgs: [LocalDb.kFrozenHeadlineCursor]);
    await LocalDb.putComputeFreshness(
        'today',
        jsonEncode({
          'overnight_recheck_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
          'today_day': today,
        }));
    expect(await servedReadinessRows('2000-01-01'), isEmpty);
  });

  test('unreadable freshness with no pin withholds today', () async {
    await seed();
    await (await LocalDb.instance).delete('sync_cursor', where: 'name = ?', whereArgs: [LocalDb.kFrozenHeadlineCursor]);
    await LocalDb.putComputeFreshness('today', 'not json');
    expect(await servedReadinessRows('2000-01-01'), isEmpty);
  });

  test('held night leaves overnight keys out of the push too', () async {
    await seed();
    await LocalDb.putDayResult(
      dayId: today,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({'date': today}),
      windowJson: '{}',
      series: {'tst_min': 180.0, 'rhr': 58.0, 'rmssd': 41.0, 'skin_temp_z': 0.4, 'steps': 900.0},
    );
    await (await LocalDb.instance).delete('sync_cursor', where: 'name = ?', whereArgs: [LocalDb.kFrozenHeadlineCursor]);
    await LocalDb.putComputeFreshness(
        'today',
        jsonEncode({
          'overnight_recheck_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
          'today_day': today,
        }));
    expect(await servedOvernightRows('rhr', '2000-01-01'), isEmpty);
    // The metric screen keeps the point and is told it is not final.
    await LocalDb.putComputeFreshness(
        'today',
        jsonEncode({
          'overnight_recheck_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
          'today_day': today,
          'recovery_state': 'night_in_progress',
        }));
    final chart = await LocalRepositoryImpl(getProfileMap: () => const {}).getChart('resting_hr');
    expect(chart['points'], hasLength(1));
    expect(chart['night_state'], 'night_in_progress');
    expect(await servedOvernightRows('skin_temp_z', '2000-01-01'), isEmpty);
    final bodies = <Map>[];
    final i = IntervalsIcu(
        client: MockClient((r) async {
          bodies.add(jsonDecode(r.body) as Map);
          return http.Response('{}', 200);
        }),
        auth: const IntervalsAuth('i1', 'k', apiKey: true));
    await i.pushRecent(days: 2);
    expect(bodies.single.keys.toSet(), {'id', 'steps'});
  });
}

// A workout past two hours was found and then dropped whole by the detector's
// 120 min cap, so a long ride or match was never offered. The pinned analytics
// (OpenStrap/analytics#162) keeps it when wrist motion confirms it; a long
// raised heart rate on a still wrist is still not a workout.
//
// End to end through the derive engine, on fixed local dates.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';

const _profile = Profile(
    ageYears: 30, weightKg: 75, heightCm: 178, sex: 'm', restingHrManual: 55);

/// 06:00-14:00 at 75 bpm, with 150 bpm from 09:00 to 11:30, on a wrist that
/// turns ([moving]) or lies still. Returns the bouts the derived day holds.
Future<List> _derive(int dayOfMonth, {required bool moving}) async {
  int at(int h, int m) =>
      DateTime(2025, 6, dayOfMonth, h, m).millisecondsSinceEpoch ~/ 1000;
  final batch = (await LocalDb.instance).batch();
  for (var t = at(6, 0); t < at(14, 0); t++) {
    final rad = moving ? (t % 9) * 10.0 * math.pi / 180.0 : 0.0;
    batch.insert('decoded_onehz', {
      'device_id': LocalDb.kPrimaryDeviceId,
      'ts_ms': t * 1000,
      'rec_ts': t,
      'counter': t - at(6, 0),
      'hr': t >= at(9, 0) && t < at(11, 30) ? 150 : 75,
      'ax': math.cos(rad),
      'ay': 0.0,
      'az': math.sin(rad),
      'device_family': 'gen5',
    });
  }
  await batch.commit(noResult: true);
  final day = '2025-06-$dayOfMonth';
  await DerivationEngine().runDays(_profile, {day}, force: true);
  final row = await LocalDb.dayResult(day);
  return (jsonDecode(row!['payload_json'] as String)
      as Map)['workout_suggestions'] as List;
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'long_workout_suggested_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('two and a half hours with the wrist moving is one suggestion',
      () async {
    final found = await _derive(10, moving: true);
    expect(found, hasLength(1));
    final bout = found.single as Map;
    expect((bout['end'] as num) - (bout['start'] as num),
        closeTo(150 * 60, 180));
  });

  test('the same heart rate on a still wrist is not', () async {
    expect(await _derive(20, moving: false), isEmpty);
  });
}

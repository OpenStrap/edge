// A brisk walk stays under the workout detector's heart-rate gate, so it was
// never offered. The band's step counter sees it. End to end through the derive
// engine, on fixed local dates.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';

const _profile = Profile(
    ageYears: 30, weightKg: 75, heightCm: 178, sex: 'm', restingHrManual: 55);

/// 08:00-14:00 at 70 bpm, with a walk at 95 bpm and 114 steps/min from 10:00
/// to 10:40, on a band with ([family] gen5) or without a step counter. With
/// [holes], the records from 5 s before to 4 s after each minute line are
/// missing.
Future<Map> _derive(int dayOfMonth, String family,
    {double stepsPerSec = 1.9, bool holes = false}) async {
  int at(int h, int m) =>
      DateTime(2025, 6, dayOfMonth, h, m).millisecondsSinceEpoch ~/ 1000;
  final batch = (await LocalDb.instance).batch();
  var steps = 0.0;
  for (var t = at(8, 0); t < at(14, 0); t++) {
    final walking = t >= at(10, 0) && t < at(10, 40);
    if (walking) steps += stepsPerSec;
    if (holes && (t % 60 >= 55 || t % 60 <= 4)) continue;
    batch.insert('decoded_onehz', {
      'device_id': LocalDb.kPrimaryDeviceId,
      'ts_ms': t * 1000,
      'rec_ts': t,
      'counter': t - at(8, 0),
      'hr': walking ? 95 : 70,
      'ax': 0.0,
      'ay': 0.0,
      'az': 1.0,
      'step_count': family == 'gen5' ? steps.floor() : null,
      'device_family': family,
    });
  }
  await batch.commit(noResult: true);
  final day = '2025-06-$dayOfMonth';
  await DerivationEngine().runDays(_profile, {day}, force: true);
  final row = await LocalDb.dayResult(day);
  return jsonDecode(row!['payload_json'] as String) as Map;
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'walk_suggested_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('a 40 minute walk is suggested as walking, with no recovery figure',
      () async {
    final found = (await _derive(10, 'gen5'))['workout_suggestions'] as List;
    expect(found, hasLength(1));
    final walk = found.single as Map;
    expect(walk['sport'], 'walking');
    expect(walk['duration_min'], closeTo(40, 1));
    expect(walk['avg_bpm'], 95);
    expect(walk.containsKey('hrr_bpm'), isFalse);
  });

  test('missing records do not make a slower walk brisk', () async {
    // 90 steps/min. Read across a 10 s hole, a minute holds the steps of 70 s.
    final found = (await _derive(15, 'gen5', stepsPerSec: 1.5, holes: true))[
        'workout_suggestions'];
    expect(found, isEmpty);
  });

  test('a band without a step counter suggests nothing', () async {
    expect((await _derive(20, 'gen4'))['workout_suggestions'], isEmpty);
  });
}

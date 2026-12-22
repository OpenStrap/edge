// A day with no night of its own (no sleep, or one under 3 h) has no nocturnal
// resting HR. Workout detection took that one only, so such a day suggested
// nothing until a later sleep was booked to it (edge#1382). It now reads the
// resting HR the day's strain already uses: the typed value, else the median
// of the user's prior nights. With neither it still abstains.
//
// End to end through the derive engine. Fixed local `DateTime(...)` literals,
// never `DateTime.now()`.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';

int _local(int y, int mo, int d, [int h = 0, int mi = 0]) =>
    DateTime(y, mo, d, h, mi).millisecondsSinceEpoch ~/ 1000;

const _dayId = '2025-06-16';
// 06:00 to 20:00, awake and moving throughout: no sleep to read a resting HR
// from. HR 75, except 40 min at 150 from 10:00.
final _start = _local(2025, 6, 16, 6);
final _boutStart = _local(2025, 6, 16, 10);
final _boutEnd = _local(2025, 6, 16, 10, 40);
const _len = 14 * 3600;

// Age 30 puts the ceiling near 187, so at a resting HR of 55 the gate is about
// 114 bpm: 150 clears it, 75 does not.
const _profile = Profile(ageYears: 30, weightKg: 75, heightCm: 178, sex: 'm');
const _typed = Profile(
    ageYears: 30, weightKg: 75, heightCm: 178, sex: 'm', restingHrManual: 55);

/// Derives the day and returns its stored bundle.
Future<Map<String, dynamic>> _derive(Profile profile) async {
  final done = await DerivationEngine().runDays(profile, {_dayId}, force: true);
  expect(done, 1, reason: 'the day must actually derive');
  final row = await LocalDb.dayResult(_dayId);
  final bundle =
      (jsonDecode(row!['payload_json'] as String) as Map).cast<String, dynamic>();
  expect(row['rhr'], isNull, reason: 'precondition: the day has no night');
  return bundle;
}

void _expectTheBout(Map<String, dynamic> bundle) {
  expect(bundle['workout_suggestions'], isNotNull,
      reason: 'detection was skipped');
  final bouts = (bundle['workout_suggestions'] as List).cast<Map>();
  expect(bouts, hasLength(1), reason: '$bouts');
  expect((bouts.single['start'] as num).toInt(), closeTo(_boutStart, 120));
  expect((bouts.single['end'] as num).toInt(), closeTo(_boutEnd, 120));
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'workout_detect_no_night_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));

    final db = await LocalDb.instance;
    final batch = db.batch();
    for (var i = 0; i < _len; i++) {
      final t = _start + i;
      // A 10°/s ramp: real movement, never a still block.
      final rad = (i % 9) * 10.0 * math.pi / 180.0;
      batch.insert('decoded_onehz', {
        'device_id': LocalDb.kPrimaryDeviceId,
        'ts_ms': t * 1000,
        'rec_ts': t,
        'counter': i,
        'hr': t >= _boutStart && t < _boutEnd ? 150 : 75,
        'ax': math.cos(rad),
        'ay': 0.0,
        'az': math.sin(rad),
        'device_family': 'gen5',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  // In this order: each case adds a resting HR the one before did not have.
  test('no resting HR from anywhere: detection is skipped, not empty',
      () async {
    final bundle = await _derive(_profile);
    expect(bundle.containsKey('workout_suggestions'), isTrue);
    expect(bundle['workout_suggestions'], isNull);
  });

  test('the typed resting HR finds the bout', () async {
    _expectTheBout(await _derive(_typed));
  });

  test('two prior nights are not a baseline', () async {
    await LocalDb.putMetricSeriesValue('2025-06-14', 'rhr', 54);
    await LocalDb.putMetricSeriesValue('2025-06-15', 'rhr', 56);
    expect((await _derive(_profile))['workout_suggestions'], isNull);
  });

  test('the median of three prior nights finds the bout', () async {
    await LocalDb.putMetricSeriesValue('2025-06-13', 'rhr', 55);
    _expectTheBout(await _derive(_profile));
  });
}

// "Did you work out?" could come in the middle of a workout: a sync 12 minutes
// into a run already found a bout. Answering yes saved those 12 minutes, and
// the rest of the run was never offered. A bout is now asked about once the
// data runs past the longest rest the detector joins (15 min).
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

const _dayId = '2025-06-16';
int _at(int h, int m) =>
    DateTime(2025, 6, 16, h, m).millisecondsSinceEpoch ~/ 1000;

const _profile = Profile(
    ageYears: 30, weightKg: 75, heightCm: 178, sex: 'm', restingHrManual: 55);

/// Stores 1 Hz from [from] to [to], moving throughout, HR 150 inside a run
/// (10:00-10:20 and 10:30-11:00, a 10 min breather at 100 between) and 75
/// outside it.
Future<void> _wear(int from, int to) async {
  final batch = (await LocalDb.instance).batch();
  for (var t = from; t < to; t++) {
    final rad = (t % 9) * 10.0 * math.pi / 180.0;
    final running = (t >= _at(10, 0) && t < _at(10, 20)) ||
        (t >= _at(10, 30) && t < _at(11, 0));
    final resting = t >= _at(10, 20) && t < _at(10, 30);
    batch.insert('decoded_onehz', {
      'device_id': LocalDb.kPrimaryDeviceId,
      'ts_ms': t * 1000,
      'rec_ts': t,
      'counter': t - _at(6, 0),
      'hr': running ? 150 : (resting ? 100 : 75),
      'ax': math.cos(rad),
      'ay': 0.0,
      'az': math.sin(rad),
      'device_family': 'gen5',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  await batch.commit(noResult: true);
}

/// Derives the day: how many bouts it found, and the suggestions listed.
Future<(int, List<Map<String, Object?>>)> _derive() async {
  await DerivationEngine().runDays(_profile, {_dayId}, force: true);
  final row = await LocalDb.dayResult(_dayId);
  final bundle = jsonDecode(row!['payload_json'] as String) as Map;
  return (
    (bundle['workout_suggestions'] as List).length,
    await (await LocalDb.instance)
        .query('activity_suggestions', where: "kind = 'workout'"),
  );
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'workout_prompt_after_end_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    await (await LocalDb.instance)
        .update('activity_review_meta', {'activated_at': 0});
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  // One test, because --total-shards runs the cases of a file apart and each
  // step here is the next sync of the same morning.
  test('asked about once, when the run is over', () async {
    await _wear(_at(6, 0), _at(10, 15));
    var (found, asked) = await _derive();
    expect(found, 1, reason: 'precondition: the detector already sees it');
    expect(asked, isEmpty, reason: 'mid-run');

    await _wear(_at(10, 15), _at(10, 28));
    (found, asked) = await _derive();
    expect(found, 1);
    expect(asked, isEmpty, reason: 'in a breather the detector would join');

    await _wear(_at(10, 28), _at(11, 20));
    (_, asked) = await _derive();
    expect(asked, hasLength(1));
    expect(asked.single['start_ts'], closeTo(_at(10, 0), 120));
    expect(asked.single['end_ts'], closeTo(_at(11, 0), 120));
  });

  test('each held day waits by itself, until data as new lets it go', () async {
    await LocalDb.holdSuggestion('2025-07-01', 100);
    await LocalDb.holdSuggestion('2025-07-02', 200);
    await LocalDb.releaseSuggestion('2025-07-02', 150);
    expect(await LocalDb.heldSuggestionDays(), {'2025-07-01', '2025-07-02'});
    await LocalDb.releaseSuggestion('2025-07-02', 200);
    expect(await LocalDb.heldSuggestionDays(), {'2025-07-01'});
    await LocalDb.releaseSuggestion('2025-07-01', 300);
    expect(await LocalDb.heldSuggestionDays(), isEmpty);
  });

  test('still asked about when the next sync comes after midnight', () async {
    // 23:00 to 23:44 with a run from 23:05 to 23:40, then a sync at 00:10.
    Future<void> late(int from, int to) async {
      final batch = (await LocalDb.instance).batch();
      for (var t = from; t < to; t++) {
        final rad = (t % 9) * 10.0 * math.pi / 180.0;
        batch.insert('decoded_onehz', {
          'device_id': LocalDb.kPrimaryDeviceId,
          'ts_ms': t * 1000,
          'rec_ts': t,
          'counter': t - _at(6, 0),
          'hr': t >= _at(23, 5) && t < _at(23, 40) ? 150 : 75,
          'ax': math.cos(rad),
          'ay': 0.0,
          'az': math.sin(rad),
          'device_family': 'gen5',
        });
      }
      await batch.commit(noResult: true);
    }

    Future<List<Object?>> asked() async => [
          for (final r in await (await LocalDb.instance).query(
              'activity_suggestions',
              where: "kind = 'workout' AND start_ts > ?",
              whereArgs: [_at(22, 0)]))
            r['end_ts'],
        ];

    await late(_at(23, 0), _at(23, 44));
    await DerivationEngine().run(_profile);
    expect(await asked(), isEmpty, reason: 'it may still be going');
    expect(await LocalDb.heldSuggestionDays(), {_dayId});

    // The light pass picks the new day; the held one has to come with it.
    await late(_at(23, 44), _at(24, 10));
    await DerivationEngine().run(_profile);
    expect(await asked(), [closeTo(_at(23, 40), 120)]);
    expect(await LocalDb.heldSuggestionDays(), isEmpty);
  });
}

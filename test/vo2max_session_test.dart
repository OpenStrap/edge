// Submax VO2max backfill (`_rescoreSessionFromSubstrate` ->
// `_submaxVo2maxFromSplits`) over a REAL LocalDb (sqflite_ffi):
//   • a clean 1 km GPS split + steady HR backfills `vo2max_estimate`.
//   • it is written ONCE and never recomputed on a later read.
//   • a session with no route never gets an estimate.
//   • an all-out (near-maximal) split abstains — no fabricated number.
//   • a ruck never gets one: its speed was held under a pack.

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_edge/gps/route_models.dart';

RawRecord _raw(int ts, int counter) => RawRecord(
      counter: counter,
      packetType: 47,
      hex: 'v02$counter',
      capturedAt: ts * 1000,
      recTs: ts,
    );

Sample _sample(int ts, int counter, int hr) => Sample(
      tsEpoch: ts,
      counter: counter,
      hr: hr,
      rrIntervalsMs: const [],
      ax: 0,
      ay: 0,
      az: 0,
      spo2RedRaw: 0,
      spo2IrRaw: 0,
      skinTempRaw: 0,
    );

Future<void> _insertHr(int fromTs, int toTs, int hr,
    {required int counterBase}) async {
  final raws = <RawRecord>[];
  final samples = <Sample?>[];
  var c = counterBase;
  for (var ts = fromTs; ts <= toTs; ts++) {
    raws.add(_raw(ts, c));
    samples.add(_sample(ts, c, hr));
    c++;
  }
  await LocalDb.commitSyncBatch(raws, samples, deviceFamily: 'gen4');
}

/// A straight-line 1 km route walked in [durationSec], starting at [startTs]
/// (epoch seconds), one fix every 10 s. ~0.009 deg latitude ≈ 1 km.
Future<void> _insertKmRoute(String sessionId, int startTs, int durationSec) async {
  const points = 30;
  final rows = <Map<String, Object?>>[];
  for (var i = 0; i <= points; i++) {
    final frac = i / points;
    rows.add(RoutePoint(
      seq: i,
      tsMs: (startTs + (durationSec * frac).round()) * 1000,
      lat: 40.0 + 0.009 * frac,
      lng: -74.0,
    ).toRow(sessionId));
  }
  await LocalDb.appendRoutePoints(sessionId, rows);
}

/// A straight-line route of [km] kilometres covered at an even pace in
/// [durationSec], one fix about every 10 s.
Future<void> _insertRoute(String sessionId, int startTs, int durationSec,
    {required int km}) async {
  final points = 30 * km;
  final rows = <Map<String, Object?>>[];
  for (var i = 0; i <= points; i++) {
    final frac = i / points;
    rows.add(RoutePoint(
      seq: i,
      tsMs: (startTs + (durationSec * frac).round()) * 1000,
      lat: 40.0 + 0.009 * km * frac,
      lng: -74.0,
    ).toRow(sessionId));
  }
  await LocalDb.appendRoutePoints(sessionId, rows);
}

Future<void> _putRun(String id, int start, int end) => LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'run',
      'status': 'done',
      'duration_min': ((end - start) / 60).round(),
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });

void main() {
  late LocalRepositoryImpl repo;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_vo2max_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    repo = LocalRepositoryImpl(
      getProfileMap: () => {'age': 30, 'resting_hr': 55},
    );
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('a clean 1 km split at a submax HR backfills vo2max_estimate',
      () async {
    const id = 'w-vo2-1';
    const start = 500000;
    const durationSec = 330; // ~3.03 m/s, a moderate run pace
    const end = start + durationSec;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'run',
      'status': 'done',
      'duration_min': (durationSec / 60).round(),
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    // Steady 150 bpm for the whole bout. maxHr (Tanaka, age 30) = 187,
    // restingHr 55 -> %HRR = (150-55)/(187-55) ≈ 72%, inside the submax band.
    await _insertHr(start, end, 150, counterBase: 40000);
    await _insertKmRoute(id, start, durationSec);

    final w = await repo.getWorkout(id);
    final vo2max = w['vo2max_estimate'];
    expect(vo2max, isNotNull);
    expect((vo2max as num).toDouble(), inInclusiveRange(30, 70));

    final row = await LocalDb.session(id);
    expect(row?['vo2max_estimate'], isNotNull);
  });

  test('a walked km gets no estimate', () async {
    const id = 'w-vo2-walk';
    const start = 600000;
    const durationSec = 900; // ~1.1 m/s, a walk
    const end = start + durationSec;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'run',
      'status': 'done',
      'duration_min': (durationSec / 60).round(),
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    await _insertHr(start, end, 120, counterBase: 60000);
    await _insertKmRoute(id, start, durationSec);

    final w = await repo.getWorkout(id);
    expect(w['vo2max_estimate'], isNull);
  });

  test('a ruck never gets an estimate: the split was held under a pack',
      () async {
    // The first test's session exactly, except for its type. The equation
    // reads the speed as unloaded, so the same split would score low.
    const id = 'w-vo2-ruck';
    const start = 505000;
    const durationSec = 330;
    const end = start + durationSec;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'rucking',
      'status': 'done',
      'duration_min': (durationSec / 60).round(),
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    await _insertHr(start, end, 150, counterBase: 40500);
    await _insertKmRoute(id, start, durationSec);

    final w = await repo.getWorkout(id);
    expect(w['vo2max_estimate'], isNull);
    expect((await LocalDb.session(id))?['vo2max_estimate'], isNull);
  });

  test('a session that carried weight is left out whatever its type now is',
      () async {
    // A ruck retyped to a walk: the type no longer says it, the row does.
    const id = 'w-vo2-retyped';
    const start = 535000;
    const durationSec = 330;
    const end = start + durationSec;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'walking',
      'status': 'done',
      'duration_min': (durationSec / 60).round(),
      'source': 'manual',
      'device_family': 'gen4',
      'load_kg': 12.0,
      'created_at': start * 1000,
    });
    await _insertHr(start, end, 150, counterBase: 43500);
    await _insertKmRoute(id, start, durationSec);

    final w = await repo.getWorkout(id);
    expect(w['vo2max_estimate'], isNull);
    expect((await LocalDb.session(id))?['vo2max_estimate'], isNull);
  });

  test('an estimate banked unloaded is not served once the session is a ruck',
      () async {
    // Recorded as a run, so the estimate was banked. Then the type is put
    // right, or the pack is entered: the stored figure was worked out as if
    // nothing was carried, so it is served empty, and kept in the row.
    const id = 'w-vo2-then-ruck';
    const start = 540000;
    const durationSec = 330;
    const end = start + durationSec;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'run',
      'status': 'done',
      'duration_min': (durationSec / 60).round(),
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    await _insertHr(start, end, 150, counterBase: 44000);
    await _insertKmRoute(id, start, durationSec);

    final banked = (await repo.getWorkout(id))['vo2max_estimate'];
    expect(banked, isNotNull);
    Future<Object?> listed() async =>
        ((await repo.getWorkouts(range: 'all'))['workouts'] as List)
            .cast<Map>()
            .firstWhere((w) => w['id'] == id)['vo2max_estimate'];
    expect(await listed(), banked);

    await LocalDb.setSessionType(id, 'rucking');
    expect((await repo.getWorkout(id))['vo2max_estimate'], isNull);
    expect(await listed(), isNull);
    expect((await LocalDb.session(id))?['vo2max_estimate'], banked);

    await LocalDb.setSessionType(id, 'run');
    expect((await repo.getWorkout(id))['vo2max_estimate'], banked);

    await LocalDb.setSessionLoad(id, 12);
    expect((await repo.getWorkout(id))['vo2max_estimate'], isNull);
    expect(await listed(), isNull);

    await LocalDb.setSessionLoad(id, null);
    expect((await repo.getWorkout(id))['vo2max_estimate'], banked);
    expect(await listed(), banked);
  });

  test('it is written once and a second read does not recompute it',
      () async {
    const id = 'w-vo2-once';
    const start = 510000;
    const durationSec = 330;
    const end = start + durationSec;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'run',
      'status': 'done',
      'duration_min': (durationSec / 60).round(),
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    await _insertHr(start, end, 150, counterBase: 41000);
    await _insertKmRoute(id, start, durationSec);

    await repo.getWorkout(id);
    final first = (await LocalDb.session(id))?['vo2max_estimate'] as num?;
    expect(first, isNotNull);

    // Manually poison the banked value — a real recompute would overwrite it.
    await LocalDb.setSessionVo2max(id, 12.34);
    await repo.getWorkout(id);
    final second = (await LocalDb.session(id))?['vo2max_estimate'] as num?;
    expect(second, 12.34, reason: 'backfill-only: never recomputed once set');
  });

  test('a session with no GPS route never gets an estimate', () async {
    const id = 'w-vo2-no-route';
    const start = 520000;
    const end = start + 600;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    await _insertHr(start, end, 150, counterBase: 42000);

    final w = await repo.getWorkout(id);
    expect(w['vo2max_estimate'], isNull);
  });

  test('an all-out split (near-maximal HR) abstains rather than fabricate',
      () async {
    const id = 'w-vo2-maximal';
    const start = 530000;
    const durationSec = 330;
    const end = start + durationSec;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'run',
      'status': 'done',
      'duration_min': (durationSec / 60).round(),
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    // 183 bpm vs maxHr 187, restingHr 55 -> %HRR ≈ 97% — well past the
    // submaximal band vo2maxSubmaxEstimate accepts.
    await _insertHr(start, end, 183, counterBase: 43000);
    await _insertKmRoute(id, start, durationSec);

    final w = await repo.getWorkout(id);
    expect(w['vo2max_estimate'], isNull);
  });

  test('estimates banked before the pace guard are cleared once, not again',
      () async {
    const id = 'w-vo2-legacy';
    const start = 700000;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': start + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    await LocalDb.setSessionVo2max(id, 14.1);
    // Earlier tests' rescores already ran the one-time clear; start it over.
    await (await LocalDb.instance).delete('sync_cursor',
        where: 'name = ?', whereArgs: ['vo2max_pace_guard_v1']);
    await LocalDb.clearPreGuardVo2maxEstimates();
    expect((await LocalDb.session(id))?['vo2max_estimate'], isNull);

    // A figure banked by this build survives every later call.
    await LocalDb.setSessionVo2max(id, 48.0);
    await LocalDb.clearPreGuardVo2maxEstimates();
    expect((await LocalDb.session(id))?['vo2max_estimate'], 48.0);
  });

  test('a missing estimate is backfilled even when no other score changes',
      () async {
    const id = 'w-vo2-backfill';
    const start = 800000;
    const durationSec = 330;
    const end = start + durationSec;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': 'run',
      'status': 'done',
      'duration_min': (durationSec / 60).round(),
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    await _insertHr(start, end, 150, counterBase: 80000);
    await _insertKmRoute(id, start, durationSec);
    // First open banks the scores and the estimate.
    expect((await repo.getWorkout(id))['vo2max_estimate'], isNotNull);

    // The estimate alone goes missing (the one-time clear); strain, trace and
    // average are all banked, so nothing else would change on the next open.
    final db = await LocalDb.instance;
    await db.update('sessions', {'vo2max_estimate': null},
        where: 'id = ?', whereArgs: [id]);
    expect((await repo.getWorkout(id))['vo2max_estimate'], isNotNull);
    // Banked in the row, not just served from the rescored copy.
    expect((await LocalDb.session(id))?['vo2max_estimate'], isNotNull);
  });

  // Two kms at 4:30/km (270 s each): neither lasts 300 s alone, so only the
  // joined stretch can rate the run. 155 bpm -> %HRR (155-55)/(187-55) ≈ 76 %.
  test('a run faster than 5:00/km is rated on two joined kms', () async {
    const id = 'w-vo2-joined';
    const start = 1200000, durationSec = 540;
    await _putRun(id, start, start + durationSec);
    await _insertHr(start, start + durationSec, 155, counterBase: 120000);
    await _insertRoute(id, start, durationSec, km: 2);
    final vo2 = (await repo.getWorkout(id))['vo2max_estimate'];
    expect(vo2, isNotNull);
    expect((vo2 as num).toDouble(), inInclusiveRange(30, 75));
  });

  test('a shortened run is not rated on kms outside its window', () async {
    // The route holds 2 full kms, but the session now ends at 500 s: the
    // second km is no longer in it, and one 270 s km is too short alone.
    const id = 'w-vo2-joined-clip';
    const start = 1300000, durationSec = 540;
    await _putRun(id, start, start + 500);
    await _insertHr(start, start + durationSec, 155, counterBase: 130000);
    await _insertRoute(id, start, durationSec, km: 2);
    expect((await repo.getWorkout(id))['vo2max_estimate'], isNull);
  });

  test('a run shortened by seconds is not rated on a km the pad would finish',
      () async {
    // 2 kms in 540 s, the session now ending at 536 s. The route screen's 5 s
    // pad would still reach the fix at 540 s and complete the second km; the
    // bout is scored on the exact window, where that km is unfinished.
    const id = 'w-vo2-joined-pad';
    const start = 1350000, durationSec = 540;
    await _putRun(id, start, start + 536);
    await _insertHr(start, start + durationSec, 155, counterBase: 135000);
    await _insertRoute(id, start, durationSec, km: 2);
    expect((await repo.getWorkout(id))['vo2max_estimate'], isNull);
    // The route screen still keeps its pad: the fix at 540 s is on its map.
    final route = await repo.getWorkoutRoute(id);
    expect(route!.points.last.tsMs, (start + durationSec) * 1000);
  });

  test('a joined stretch with one HR reading in a km gets no estimate',
      () async {
    const id = 'w-vo2-joined-sparse';
    const start = 1400000, durationSec = 540;
    await _putRun(id, start, start + durationSec);
    await _insertHr(start, start + 269, 155, counterBase: 140000);
    await _insertHr(start + 400, start + 400, 155, counterBase: 140500);
    await _insertRoute(id, start, durationSec, km: 2);
    expect((await repo.getWorkout(id))['vo2max_estimate'], isNull);
  });

  // Two kms whose crossings are at 250.4 s and 500.8 s: each rounds to 250 s,
  // so adding the rounded durations cut the window at 500 s, a hair short of
  // the stretch. HR over the first 395 s covers 40 of 50 ten-second bins of
  // 500 s (0.80, enough) but 40 of 51 of 500.8 s (0.78, not enough).
  test('a joined stretch is cut at its real crossing instants', () async {
    const id = 'w-vo2-joined-exact';
    const start = 1500000;
    await _putRun(id, start, start + 527);
    await _insertHr(start, start + 395, 155, counterBase: 150000);
    // A fix every 100 m, 25.04 s apart: the kms end at exactly 250.4 s and
    // 500.8 s. One degree of latitude is 111194.9266 m on the haversine sphere.
    final rows = <Map<String, Object?>>[];
    for (var i = 0; i <= 21; i++) {
      rows.add(RoutePoint(
        seq: i,
        tsMs: start * 1000 + i * 25040,
        lat: 40.0 + i * 100 / 111194.92664455873,
        lng: -74.0,
      ).toRow(id));
    }
    await LocalDb.appendRoutePoints(id, rows);
    expect((await repo.getWorkout(id))['vo2max_estimate'], isNull);
  });

  test('retiming a run drops its estimate: the km may be outside the window',
      () async {
    const id = 'w-vo2-retime';
    const start = 900000;
    const durationSec = 330;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': start + durationSec,
      'type': 'run',
      'status': 'done',
      'duration_min': 6,
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    await _insertHr(start, start + durationSec, 150, counterBase: 90000);
    await _insertKmRoute(id, start, durationSec);
    expect((await repo.getWorkout(id))['vo2max_estimate'], isNotNull);
    await LocalDb.setSessionWindow(id, start + 60, start + durationSec);
    expect((await LocalDb.session(id))?['vo2max_estimate'], isNull);
  });

  test('an estimate is only written against the window it was worked out for',
      () async {
    const id = 'w-vo2-window';
    const start = 1000000;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': start + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    await LocalDb.setSessionVo2max(id, 50.0, ifWindow: (start + 60, start + 600));
    expect((await LocalDb.session(id))?['vo2max_estimate'], isNull);
    await LocalDb.setSessionVo2max(id, 50.0, ifWindow: (start, start + 600));
    expect((await LocalDb.session(id))?['vo2max_estimate'], 50.0);
  });
}

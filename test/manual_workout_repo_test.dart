// Manual / retimed workout logging — the REPO path, against a real database.
//
// `manual_session_test.dart` pins the pure policy. This pins the wiring: that
// `logManualWorkout` / `setWorkoutWindow` actually read the 1 Hz substrate over
// the window they were given, persist a row the workout screens can render,
// retire the auto-detect suggestion they supersede, and — the reported bug —
// that widening a clipped window really does raise the numbers.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show kBleHrs;
import 'package:openstrap_edge/compute/inputs/canonical.dart' show strapSessionCount;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/compute/manual_session.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_edge/health/health_export.dart'
    show kScoredImportSessionSource;
import 'package:openstrap_edge/integrations/tcx.dart';
import 'package:openstrap_edge/gps/route_models.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart'
    show ghostRouteOf;

/// A profile with every anchor the scored metrics need.
Map<String, dynamic> _profile() => {
      'age': 30,
      'weight_kg': 75.0,
      'height_cm': 180.0,
      'sex': 'm',
      'resting_hr': 55,
    };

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

RawRecord _raw(int ts, int counter) => RawRecord(
      counter: counter,
      packetType: 47,
      hex: 'manual$counter',
      capturedAt: ts * 1000,
      recTs: ts,
    );

/// Lay down 1 Hz HR at [hr] bpm for [seconds] starting at [start].
/// One row per 10 s keeps the fixture small; the estimators weight each sample
/// by the elapsed gap, so the window is still covered end to end.
/// STAMPED gen4: since TS-03a the zone ceiling comes from `estimatedMaxHr(age,
/// family)`, so an UNSTAMPED window scores nothing at all — which is the
/// honest answer for an import or a pre-v41 row, and not what this fixture is
/// about. `commitSyncBatch` is the seam that carries the stamp.
Future<void> _seedHr(int start, int seconds, int hr,
    {String? deviceFamily = 'gen4'}) async {
  final raws = <RawRecord>[];
  final samples = <Sample?>[];
  for (var i = 0; i < seconds; i += 10) {
    final ts = start + i;
    raws.add(_raw(ts, ts));
    samples.add(_sample(ts, ts, hr));
  }
  await LocalDb.commitSyncBatch(raws, samples, deviceFamily: deviceFamily);
}

void main() {
  // A fixed, comfortably-past window so nothing here depends on wall clock
  // beyond "this is in the past", which it always is.
  final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final sessionStart = nowSec - 6 * 3600;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_manual_workout_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    // A settled week of quiet-waking levels before every window below: a
    // session is priced on the quiet level of the day it sits in, and strain
    // abstains without one.
    // Days 1-14 back. A session is priced on levels strictly before its own
    // day, so it needs 3 of these: safe only up to ~10 days back (a 00:00-06:00
    // run shifts a -11d session a day further). Sessions further back
    // (offsets go to 70d) abstain, so a strain assertion there must seed its
    // own levels.
    final n = DateTime.now();
    for (var d = 1; d <= 14; d++) {
      await LocalDb.putMetricSeriesValue(
          DateTime(n.year, n.month, n.day - d).toIso8601String().substring(0, 10),
          'quiet_hrr', 0.20);
    }
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  final repo = LocalRepositoryImpl(getProfileMap: _profile);
  rhrSteadyTest();

  test(
    'logManualWorkout scores a past window from the 1 Hz substrate',
    () async {
      // An hour at 150 bpm.
      await _seedHr(sessionStart, 3600, 150);

      final res = await repo.logManualWorkout(
        startTs: sessionStart,
        endTs: sessionStart + 3600,
        type: 'run',
      );
      expect(res['unscored'], isFalse);
      expect(res['hr_samples'], greaterThan(0));

      final w = await repo.getWorkout(res['workout_id'] as String);
      expect(w['status'], 'done');
      expect(w['source'], 'manual');
      expect(w['type'], 'run');
      expect(w['duration_min'], 60);
      // Scored from real HR — not inferred from the duration.
      expect(w['strain'], isNotNull);
      expect(w['calories'], isNotNull);
      expect(w['avg_hr'], 150);
      // getWorkout's on-read enrichment fills the detail screen's chart.
      expect((w['hr'] as List?) ?? const [], isNotEmpty);
      expect((w['zone_bands'] as List?) ?? const [], isNotEmpty);
    },
  );

  test(
    "a sample stamped exactly at end_ts is not scored (half-open window)",
    () async {
      final s = sessionStart + 20000;
      await _seedHr(s, 600, 150);
      await _seedHr(s + 600, 1, 200);
      final res = await repo.logManualWorkout(
        startTs: s,
        endTs: s + 600,
        type: "run",
      );
      expect(res["hr_samples"], 60);
      final w = await repo.getWorkout(res["workout_id"] as String);
      expect(w["avg_hr"], 150);
      // list read and tcx export use the same window as the detail read.
      final list = (await repo.getWorkouts(range: 'week'))['workouts'] as List;
      final row = list.firstWhere((e) => e['id'] == res['workout_id']);
      expect(row['avg_hr'], 150);
      expect(row['max_hr'], w['max_hr']);
      final tcx = await tcxActivityForSession(res['workout_id'] as String);
      expect(tcx!.hr.length, 60);
    },
  );

  test(
    'an UNSTAMPED window still scores off the AGE estimate',
    () async {
      // REVERSAL of the TS-03a over-application. The ceiling here is Tanaka
      // `208 − 0.7·age` — a population regression that reads no sensor — so an
      // unstamped window (every pre-schema-41 row, every import, every raw
      // replay) is banded on it exactly as a stamped one is. Gating it on
      // `device_family` cost zones/strain/calories on a user's whole history
      // for a number the strap cannot move.
      //
      // What DOES still refuse for an unstamped strap is the ceiling the band
      // MEASURED (analytics `observed_max_hr.dart`, whose motion-corroboration
      // floor is 0.10 g on gen4 and 0.04 g on gen5) — see the seam's own tests.
      final unstampedStart = sessionStart - 3 * 86400;
      await _seedHr(unstampedStart, 3600, 150, deviceFamily: null);

      final res = await repo.logManualWorkout(
        startTs: unstampedStart,
        endTs: unstampedStart + 3600,
        type: 'run',
      );
      final w = await repo.getWorkout(res['workout_id'] as String);
      expect(w['avg_hr'], 150);
      expect(w['strain'], isNotNull);
      expect(w['calories'], isNotNull);
      expect((w['zone_bands'] as List?) ?? const [], isNotEmpty);
      expect((w['zone_min'] as List?) ?? const [], isNotEmpty);
    },
  );

  test(
    'a window with no substrate is still saved, just honestly unscored',
    () async {
      // Two days before anything we seeded — no decoded_onehz rows at all.
      final start = sessionStart - 2 * 86400;
      final res = await repo.logManualWorkout(
        startTs: start,
        endTs: start + 1800,
        type: 'strength',
      );
      expect(res['unscored'], isTrue);
      expect(res['hr_samples'], 0);

      final w = await repo.getWorkout(res['workout_id'] as String);
      // The athlete's assertion about the window is kept...
      expect(w['duration_min'], 30);
      expect(w['type'], 'strength');
      // ...but nothing is invented to fill the gaps.
      expect(w['strain'], isNull);
      expect(w['calories'], isNull);
      expect(w['max_hr'], isNull);
    },
  );

  test(
    'setWorkoutWindow widening a clipped detection raises the numbers — '
    'the whole point of the feature',
    () async {
      // A 2 h block of real training at 150 bpm.
      final start = sessionStart - 5 * 86400;
      await _seedHr(start, 7200, 150);

      // What the detector reported: the hard-effort CORE only, 25 minutes of a
      // two-hour session, written the way _logDetectedSession writes one.
      const detectedMin = 25;
      await LocalDb.putSession({
        'id': 'auto:$start',
        'start_ts': start,
        'end_ts': start + detectedMin * 60,
        'type': 'cardio',
        'status': 'done',
        'duration_min': detectedMin,
        'source': 'auto',
        'created_at': start * 1000,
      });

      // Score it over the detected window first, for a like-for-like baseline.
      final narrow = await repo.setWorkoutWindow(
        'auto:$start',
        startTs: start,
        endTs: start + detectedMin * 60,
      );
      final before = await repo.getWorkout(narrow['workout_id'] as String);

      // Now say what actually happened: the full two hours.
      final wide = await repo.setWorkoutWindow(
        'auto:$start',
        startTs: start,
        endTs: start + 7200,
      );
      final after = await repo.getWorkout(wide['workout_id'] as String);

      expect(after['duration_min'], 120);
      expect(
        (after['strain'] as num).toDouble(),
        greaterThan((before['strain'] as num).toDouble()),
        reason: 'a longer window at the same intensity must score more strain',
      );
      expect(
        (after['calories'] as num).toDouble(),
        greaterThan((before['calories'] as num).toDouble()),
      );
      // Retiming must not re-attribute how the session was captured, and must
      // not fork a second row.
      expect(after['id'], 'auto:$start');
      expect(after['source'], 'auto');
    },
  );

  test(
    'retiming does not leave the old row behind as a duplicate',
    () async {
      final start = sessionStart - 9 * 86400;
      await LocalDb.putSession({
        'id': 'w-retime',
        'start_ts': start,
        'end_ts': start + 600,
        'type': 'run',
        'status': 'done',
        'duration_min': 10,
        'source': 'manual',
        'created_at': start * 1000,
      });
      await repo.setWorkoutWindow('w-retime',
          startTs: start, endTs: start + 3600);

      final rows = await LocalDb.sessionsInRange(start - 60, start + 7200);
      expect(rows.where((r) => r['id'] == 'w-retime').length, 1);
      expect(rows.firstWhere((r) => r['id'] == 'w-retime')['duration_min'], 60);
    },
  );

  test("a sample only at end_ts: no strap session, banked retime refused",
      () async {
    final s = sessionStart - 70 * 86400;
    final d = DateTime.fromMillisecondsSinceEpoch(s * 1000);
    String two(int n) => n.toString().padLeft(2, '0');
    final day = '${d.year}-${two(d.month)}-${two(d.day)}';
    await LocalDb.putSession({
      'id': 'w-edge',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'source': 'whoop',
      'strain': 9.0,
      'created_at': s * 1000,
    });
    addTearDown(() => LocalDb.deleteSession('w-edge'));
    await (await LocalDb.instance).insert('decoded_onehz', {
      'device_id': '',
      'ts_ms': (s + 600) * 1000,
      'rec_ts': s + 600,
      'counter': 1,
      'hr': 150,
      'source': kBleHrs.id,
    });
    LocalDb.sessionSensorSources = {kBleHrs.id};
    addTearDown(() => LocalDb.sessionSensorSources = const {});
    expect(await strapSessionCount(day), isNull);
    await expectLater(
      repo.setWorkoutWindow('w-edge', startTs: s, endTs: s + 600),
      throwsA(isA<ManualWindowException>().having((e) => e.error, 'error',
          ManualWindowError.scoreNotRecomputable)),
    );
  });

  test('a session banked at dur+1 seconds still recomputes on read', () async {
    final s = sessionStart + 21000;
    await _seedHr(s, 600, 150);
    final res =
        await repo.logManualWorkout(startTs: s, endTs: s + 600, type: 'run');
    final id = res['workout_id'] as String;
    final row = Map<String, dynamic>.from((await LocalDb.session(id))!);
    row['trace_json'] = jsonEncode({'trace_seconds': 61});
    row['avg_hr'] = 99;
    await LocalDb.putSession(row);
    final w = await repo.getWorkout(id);
    expect(w['avg_hr'], 150);
  });

  test('retiming keeps the private flag and the rpe rating', () async {
    final start = sessionStart - 11 * 86400;
    await LocalDb.putSession({
      'id': 'w-retime-own',
      'start_ts': start,
      'end_ts': start + 600,
      'type': 'run',
      'status': 'done',
      'source': 'manual',
      'created_at': start * 1000,
    });
    await LocalDb.setSessionPrivate('w-retime-own', true);
    await LocalDb.setSessionRpe('w-retime-own', 8);
    await repo.setWorkoutWindow('w-retime-own',
        startTs: start, endTs: start + 3600);

    final row = await LocalDb.session('w-retime-own');
    expect(row!['private'], 1);
    expect(row['rpe'], 8);
  });

  test('retiming a ruck keeps its pack weight and the body weight banked '
      'with it', () async {
    final start = sessionStart - 12 * 86400;
    await LocalDb.putSession({
      'id': 'w-retime-ruck',
      'start_ts': start,
      'end_ts': start + 600,
      'type': 'rucking',
      'status': 'done',
      'source': 'manual',
      'created_at': start * 1000,
    });
    await LocalDb.setSessionLoad('w-retime-ruck', 16, bodyKg: 82);
    await repo.setWorkoutWindow('w-retime-ruck',
        startTs: start, endTs: start + 3600);

    final row = await LocalDb.session('w-retime-ruck');
    expect(row!['load_kg'], 16);
    expect(row['body_kg'], 82);
  });

  test('a save says whether the heart rate covers the window', () async {
    final start = sessionStart - 80 * 86400;
    await _seedHr(start + 3000, 600, 140);
    final thin = await repo.logManualWorkout(
        startTs: start, endTs: start + 3600, type: 'run');
    expect(thin['unscored'], isFalse);
    expect(thin['covers_window'], isFalse);
  });

  test('retiming keeps the distance typed off the treadmill', () async {
    final start = sessionStart - 14 * 86400;
    await LocalDb.putSession({
      'id': 'w-retime-belt',
      'start_ts': start,
      'end_ts': start + 600,
      'type': 'treadmill_ruck',
      'status': 'done',
      'source': 'manual',
      'created_at': start * 1000,
    });
    await LocalDb.setSessionEnteredDistance('w-retime-belt', 4828);
    await repo.setWorkoutWindow('w-retime-belt',
        startTs: start, endTs: start + 3600);

    expect((await LocalDb.session('w-retime-belt'))!['entered_distance_m'],
        4828);
  });

  test(
    'logging a session retires the auto-detect suggestion it covers',
    () async {
      // Within the week an unanswered suggestion stays listed.
      final start = sessionStart - 4 * 86400;
      await (await LocalDb.instance).update('activity_review_meta', {'activated_at': start - 1});
      await LocalDb.putWorkoutSuggestion({
        'id': 'sug-covered',
        'date': '2026-01-01',
        'start_ts': start + 900, // the fragment, inside the real session
        'end_ts': start + 2400,
        'duration_min': 25,
        'sport': 'cardio',
        'created_at': start * 1000,
      });
      await LocalDb.putWorkoutSuggestion({
        'id': 'sug-elsewhere',
        'date': '2026-01-01',
        'start_ts': start + 40000, // an unrelated effort later that day
        'end_ts': start + 42000,
        'duration_min': 33,
        'sport': 'run',
        'created_at': start * 1000,
      });

      await repo.logManualWorkout(
        startTs: start,
        endTs: start + 3600,
        type: 'cardio',
      );

      final active = await LocalDb.activeWorkoutSuggestions();
      final ids = [for (final s in active) s['id']];
      expect(ids, isNot(contains('sug-covered')),
          reason: 'the fragment the athlete just superseded must not keep '
              'asking "did you work out?"');
      expect(ids, contains('sug-elsewhere'),
          reason: 'an unrelated suggestion must survive');
    },
  );

  test('a scored import that covers too little retires no suggestion',
      () async {
    final start = sessionStart - 6 * 86400;
    await (await LocalDb.instance)
        .update('activity_review_meta', {'activated_at': start - 1});
    await _seedHr(start + 3000, 600, 140);
    await LocalDb.putWorkoutSuggestion({
      'id': 'sug-thin-import',
      'date': '2026-01-01',
      'start_ts': start + 900,
      'end_ts': start + 2400,
      'duration_min': 25,
      'sport': 'cardio',
      'created_at': start * 1000,
    });
    final thin = await repo.logManualWorkout(
        startTs: start,
        endTs: start + 3600,
        type: 'run',
        source: kScoredImportSessionSource);
    expect(thin['covers_window'], isFalse);
    expect([for (final s in await LocalDb.activeWorkoutSuggestions()) s['id']],
        contains('sug-thin-import'));
  });

  test('time, heart rate, distance and splits all leave a stored pause out',
      () async {
    // 10 min at 150, a 10 min pause walked about at 110, 10 min at 150.
    final start = sessionStart - 2 * 86400;
    final samples = [
      for (var i = 0; i < 1800; i++)
        _sample(start + i, start + i, i >= 600 && i < 1200 ? 110 : 150),
    ];
    await LocalDb.commitSyncBatch(
        [for (final s in samples) _raw(s.tsEpoch, s.counter)], samples,
        deviceFamily: 'gen4');
    Future<void> save(String id, String? pauses) => LocalDb.putSession({
          'id': id,
          'start_ts': start,
          'end_ts': start + 1800,
          'type': 'run',
          'status': 'done',
          'duration_min': pauses == null ? 30 : 20,
          'source': 'manual',
          'device_family': 'gen4',
          'pauses_json': pauses,
          'created_at': start * 1000,
        });
    // About 3.5 m a second throughout, the pause included.
    await LocalDb.appendRoutePoints('w-paused', [
      for (var i = 0; i <= 180; i++)
        RoutePoint(
                seq: i,
                tsMs: (start + i * 10) * 1000,
                lat: 51.5,
                lng: -0.12 + i * 0.0005)
            .toRow('w-paused'),
    ]);

    await save('w-paused', null);
    final whole = await repo.getWorkout('w-paused');
    final wholeM = (await repo.getWorkoutRoute('w-paused'))!.distanceMeters;

    await save('w-paused',
        '[[${(start + 600) * 1000},${(start + 1200) * 1000}]]');
    final w = await repo.getWorkout('w-paused');
    expect(w['avg_hr'], 150);
    expect(w['calories'], lessThan(whole['calories'] as num));
    expect((w['zone_min'] as List).fold<num>(0, (a, b) => a + (b as num)),
        closeTo(20, 0.5));
    expect(w['trace_coverage_pct'], 100);
    final list = (await repo.getWorkouts())['workouts'] as List;
    expect(list.singleWhere((e) => e['id'] == 'w-paused')['avg_hr'], 150);

    final route = (await repo.getWorkoutRoute('w-paused'))!;
    expect(route.points, hasLength(181), reason: 'the line stays whole');
    expect(route.distanceMeters, closeTo(wholeM * 2 / 3, 80));
    expect(route.splitsKm.fold<double>(0, (a, s) => a + s.meters),
        closeTo(route.distanceMeters, 1));
    expect(route.splitsKm.fold<int>(0, (a, s) => a + s.durationSec),
        closeTo(1200, 5));
    expect(
        (await LocalDb.workoutSplits('w-paused'))
            .fold<double>(0, (a, s) => a + (s['meters'] as num)),
        closeTo(route.distanceMeters, 1));
  });

  group('GPS routes follow the session window', () {
    // A run tracked for 90 min, one fix every 30 s heading due east.
    Future<void> seedRoute(String id, int start, int seconds) async {
      final rows = <Map<String, Object?>>[];
      for (var i = 0, seq = 0; i < seconds; i += 30, seq++) {
        rows.add(RoutePoint(
          seq: seq,
          tsMs: (start + i) * 1000,
          lat: 51.5,
          lng: -0.12 + seq * 0.0005, // ~35 m per step
        ).toRow(id));
      }
      await LocalDb.appendRoutePoints(id, rows);
    }

    test(
      'narrowing a session clips its route — no 90 minutes of GPS under a '
      '60 minute hero',
      () async {
        final start = sessionStart - 30 * 86400;
        await _seedHr(start, 5400, 140);
        await LocalDb.putSession({
          'id': 'w-route',
          'start_ts': start,
          'end_ts': start + 5400, // 90 min as recorded
          'type': 'run',
          'status': 'done',
          'duration_min': 90,
          'source': 'manual',
          'created_at': start * 1000,
        });
        await seedRoute('w-route', start, 5400);

        final full = await repo.getWorkoutRoute('w-route');
        expect(full, isNotNull);
        final fullPoints = full!.points.length;
        final fullDistance = full.distanceMeters;

        // The year wrap adds up the stored km splits.
        Future<double> splitMeters() async => [
              for (final s in await LocalDb.workoutSplits('w-route'))
                (s['meters'] as num).toDouble(),
            ].fold<double>(0, (a, b) => a + b);
        await repo.getWorkout('w-route');
        expect(await splitMeters(), closeTo(fullDistance, 50));

        // You actually ran an hour and forgot to stop the watch.
        await repo.setWorkoutWindow('w-route',
            startTs: start, endTs: start + 3600);
        expect(await splitMeters(), 0, reason: 'cut from the old window');
        final clipped = await repo.getWorkoutRoute('w-route');
        await repo.getWorkout('w-route');
        expect(await splitMeters(), closeTo(clipped!.distanceMeters, 50));

        expect(clipped.points.length, lessThan(fullPoints));
        expect(clipped.distanceMeters, lessThan(fullDistance));
        // Racing it later is racing the corrected run, not the drive home.
        expect((await ghostRouteOf('w-route'))?.map((p) => p.tsMs),
            clipped.points.map((p) => p.tsMs));
        // Every surviving fix sits inside the corrected window.
        for (final p in clipped.points) {
          expect(p.tsMs, greaterThanOrEqualTo((start - 5) * 1000));
          expect(p.tsMs, lessThanOrEqualTo((start + 3600 + 5) * 1000));
        }
      },
    );

    test(
      'clipping to a window with under two fixes yields no map at all',
      () async {
        final start = sessionStart - 33 * 86400;
        await LocalDb.putSession({
          'id': 'w-route-tiny',
          'start_ts': start,
          'end_ts': start + 3600,
          'type': 'run',
          'status': 'done',
          'duration_min': 60,
          'source': 'manual',
          'created_at': start * 1000,
        });
        // All the GPS sits in the SECOND hour.
        await seedRoute('w-route-tiny', start + 3600, 1800);

        // A single orphaned pin and a zero-length distance is worse than
        // honestly showing no route.
        expect(await repo.getWorkoutRoute('w-route-tiny'), isNull);
      },
    );

    test('a manually logged workout simply has no route', () async {
      final start = sessionStart - 36 * 86400;
      final res = await repo.logManualWorkout(
          startTs: start, endTs: start + 1800, type: 'run');
      expect(await repo.getWorkoutRoute(res['workout_id'] as String), isNull);
    });

    test('retiming preserves the route rows themselves (id is stable)',
        () async {
      // Self-contained: this used to read the rows the narrowing test above
      // happened to leave behind, so it failed the moment it ran alone.
      final start = sessionStart - 46 * 86400;
      await LocalDb.putSession({
        'id': 'w-route-keep',
        'start_ts': start,
        'end_ts': start + 5400,
        'type': 'run',
        'status': 'done',
        'duration_min': 90,
        'source': 'manual',
        'created_at': start * 1000,
      });
      await seedRoute('w-route-keep', start, 5400);
      final before = (await LocalDb.routePoints('w-route-keep')).length;
      await repo.setWorkoutWindow('w-route-keep',
          startTs: start, endTs: start + 3600);

      // The cascade delete lives on deleteSession; putSession must not touch
      // workout_route, or widening back would silently lose the map forever.
      final rows = await LocalDb.routePoints('w-route-keep');
      expect(rows.length, before);
      expect(rows.length, greaterThan(2),
          reason: 'the full route must survive a narrowing retime, so the '
              'athlete can widen the window back again');
    });
  });

  test('savedSessionSpans surfaces saved windows for the overlap check',
      () async {
    // Seed our own row rather than leaning on whatever earlier tests left.
    final start = sessionStart - 50 * 86400;
    await repo.logManualWorkout(
        startTs: start, endTs: start + 1800, type: 'walk');

    final spans = await repo.savedSessionSpans();
    expect(spans, isNotEmpty);
    expect(spans.map((e) => e.id), contains(manualSessionId(start)));
    // Every span is a real, ordered window.
    for (final s in spans) {
      expect(s.endSec, greaterThan(s.startSec));
      expect(s.id, isNotEmpty);
    }
  });

  test('endWorkout on a finished workout leaves its window alone', () async {
    final start = sessionStart - 50 * 86400;
    await LocalDb.putSession({
      'id': 'w-done',
      'start_ts': start,
      'end_ts': start + 1800,
      'type': 'run',
      'status': 'done',
      'source': 'manual',
      'created_at': start * 1000,
    });
    await repo.endWorkout('w-done');
    expect((await LocalDb.session('w-done'))!['end_ts'], start + 1800);
  });

  test('endWorkout ends a live workout', () async {
    final w = await repo.startWorkout('run');
    final id = w['workout_id'] as String;
    expect((await repo.endWorkout(id))['ended'], isTrue);
    expect((await repo.endWorkout('nope'))['ended'], isFalse);
    final r = (await LocalDb.session(id))!;
    expect(r['status'], 'done');
    expect(r['end_ts'], isNotNull);
  });

  group('the write seam re-validates — the form is not the only guard', () {
    test('an overlapping window is refused, not silently written', () async {
      final start = sessionStart - 20 * 86400;
      await repo.logManualWorkout(
          startTs: start, endTs: start + 3600, type: 'run');

      // A second session landing in the middle of the first.
      // await: expect() on an async callback returns before the future
      // settles, so the "nothing was written" query below would race it.
      await expectLater(
        () => repo.logManualWorkout(
            startTs: start + 1800, endTs: start + 5400, type: 'cycle'),
        throwsA(isA<ManualWindowException>().having(
            (e) => e.error, 'error', ManualWindowError.overlapsExisting)),
      );

      // Nothing was written.
      final rows = await LocalDb.sessionsInRange(start + 1800, start + 1800);
      expect(rows.where((r) => r['start_ts'] == start + 1800), isEmpty);
    });

    test('a future window is refused', () async {
      final future = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 7200;
      await expectLater(
        () => repo.logManualWorkout(
            startTs: future, endTs: future + 3600, type: 'run'),
        throwsA(isA<ManualWindowException>()
            .having((e) => e.error, 'error', ManualWindowError.inFuture)),
      );
    });

    test('a sub-minute window is refused', () async {
      final start = sessionStart - 25 * 86400;
      await expectLater(
        () => repo.logManualWorkout(
            startTs: start, endTs: start + 30, type: 'run'),
        throwsA(isA<ManualWindowException>()
            .having((e) => e.error, 'error', ManualWindowError.tooShort)),
      );
    });

    test('retiming a session never collides with its own existing span',
        () async {
      // Regression: without editingId, widening ANY saved session overlaps
      // itself and would be permanently unfixable.
      final start = sessionStart - 40 * 86400;
      await LocalDb.putSession({
        'id': 'w-self-overlap',
        'start_ts': start,
        'end_ts': start + 600,
        'type': 'run',
        'status': 'done',
        'duration_min': 10,
        'source': 'manual',
        'created_at': start * 1000,
      });
      await expectLater(
        repo.setWorkoutWindow('w-self-overlap',
            startTs: start, endTs: start + 7200),
        completes,
      );
    });

    test('a still-live session cannot be retimed', () async {
      // buildManualSessionRow always writes status 'done', so retiming a
      // running session would silently end it.
      final start = sessionStart - 43 * 86400;
      await LocalDb.putSession({
        'id': 'w-live',
        'start_ts': start,
        'end_ts': null,
        'type': 'run',
        'status': 'live',
        'source': 'manual',
        'created_at': start * 1000,
      });
      // A live row with no end_ts now overlap-checks through "now" — clean
      // it up so it doesn't shadow every later test's window.
      addTearDown(() => LocalDb.deleteSession('w-live'));
      await expectLater(
        repo.setWorkoutWindow('w-live', startTs: start, endTs: start + 3600),
        throwsA(isA<StateError>()),
      );
      final row = await LocalDb.session('w-live');
      expect(row!['status'], 'live', reason: 'must not have been ended');
    });

    test(
        'confirming a manual window that overlaps a still-live session is '
        'refused, not double-booked', () async {
      // Regression: a live row's null end_ts used to drop it out of
      // savedSessionSpans entirely, so a manual confirm overlapping the
      // still-running session would go through and double-count the effort.
      final start = sessionStart - 44 * 86400;
      await LocalDb.putSession({
        'id': 'w-live-overlap',
        'start_ts': start,
        'end_ts': null,
        'type': 'run',
        'status': 'live',
        'source': 'manual',
        'created_at': start * 1000,
      });
      addTearDown(() => LocalDb.deleteSession('w-live-overlap'));
      await expectLater(
        () => repo.logManualWorkout(
            startTs: start + 60, endTs: start + 3660, type: 'run'),
        throwsA(isA<ManualWindowException>().having(
            (e) => e.error, 'error', ManualWindowError.overlapsExisting)),
      );
    });
  });

  test(
    'marking a workout private does not rewind the day export',
    () async {
      // The day's active energy is the full daily total, workouts included,
      // so it does not change with the flag; the workout's own re-export
      // clears its window. Rewinding the cursor would only rewrite this day
      // and every day after it for nothing.
      SharedPreferences.setMockInitialValues({});
      final start = sessionStart - 20 * 86400;
      await LocalDb.putSession({
        'id': 'w-private-old',
        'start_ts': start,
        'end_ts': start + 1800,
        'type': 'run',
        'status': 'done',
        'source': 'manual',
        'created_at': start * 1000,
      });
      addTearDown(() => LocalDb.deleteSession('w-private-old'));
      final through = dayLabelOf(DateTime.now());
      await LocalDb.setCursor('health_export_through', through);
      addTearDown(() => LocalDb.setCursor('health_export_through', ''));

      await repo.setWorkoutPrivate('w-private-old', true);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await LocalDb.getCursor('health_export_through'), through);
    },
  );

  test(
    'a different window on the same start second is refused, not replaced',
    () async {
      final start = sessionStart - 16 * 86400;
      await repo.logManualWorkout(
          startTs: start, endTs: start + 3600, type: 'strength');
      await expectLater(
        () => repo.logManualWorkout(
            startTs: start, endTs: start + 1800, type: 'run'),
        throwsA(isA<ManualWindowException>().having(
            (e) => e.error, 'error', ManualWindowError.overlapsExisting)),
      );
      final row = await LocalDb.session(manualSessionId(start));
      expect(row!['type'], 'strength');
      expect(row['end_ts'], start + 3600);
    },
  );

  test(
    're-logging the identical window replaces rather than duplicates',
    () async {
      final start = sessionStart - 15 * 86400;
      final a = await repo.logManualWorkout(
          startTs: start, endTs: start + 1800, type: 'yoga');
      final b = await repo.logManualWorkout(
          startTs: start, endTs: start + 1800, type: 'yoga');
      expect(a['workout_id'], b['workout_id']);

      final rows = await LocalDb.sessionsInRange(start - 60, start + 3600);
      expect(rows.where((r) => r['id'] == a['workout_id']).length, 1);
    },
  );

  test(
    'logging at the old start second of a retimed session leaves it alone',
    () async {
      final start = sessionStart - 17 * 86400;
      final first = await repo.logManualWorkout(
          startTs: start, endTs: start + 1800, type: 'run');
      final movedId = first['workout_id'] as String;
      await repo.setWorkoutWindow(movedId,
          startTs: start + 7200, endTs: start + 9000);

      final fresh = await repo.logManualWorkout(
          startTs: start, endTs: start + 1200, type: 'strength');
      expect(fresh['workout_id'], isNot(movedId));

      final moved = await LocalDb.session(movedId);
      expect(moved!['start_ts'], start + 7200);
      expect(moved['type'], 'run');
      final added = await LocalDb.session(fresh['workout_id'] as String);
      expect(added!['start_ts'], start);
      expect(added['type'], 'strength');

      // A retry of that exact entry updates it rather than tripping over it.
      final retry = await repo.logManualWorkout(
          startTs: start, endTs: start + 1200, type: 'strength');
      expect(retry['workout_id'], fresh['workout_id']);
      final rows = await LocalDb.sessionsInRange(start, start);
      expect(rows, hasLength(1));
    },
  );

  test(
    'retiming a scored session whose heart rate is gone refuses rather than '
    'blanking its strain, calories, HR and trace',
    () async {
      // A WHOOP-import row: its strain and calories came from WHOOP, and no
      // band substrate exists over it (the same state a band session is in
      // once its day is past raw retention).
      final start = sessionStart - 60 * 86400;
      final banked = {
        'id': 'w-banked',
        'start_ts': start,
        'end_ts': start + 3600,
        'type': 'run',
        'status': 'done',
        'duration_min': 60,
        'source': 'whoop',
        'strain': 14.2,
        'calories': 620.0,
        'max_hr': 181,
        'avg_hr': 152,
        'zone_min_json': '[5,10,20,15,10]',
        'trace_json': '[[0,150],[60,152]]',
        'trace_samples': 2,
        'created_at': start * 1000,
      };
      await LocalDb.putSession(banked);
      addTearDown(() => LocalDb.deleteSession('w-banked'));

      await expectLater(
        repo.setWorkoutWindow('w-banked',
            startTs: start, endTs: start + 3600 + 300),
        throwsA(isA<ManualWindowException>().having((e) => e.error, 'error',
            ManualWindowError.scoreNotRecomputable)),
      );

      final row = await LocalDb.session('w-banked');
      expect(row!['end_ts'], start + 3600);
      expect(row['strain'], 14.2);
      expect(row['calories'], 620.0);
      expect(row['max_hr'], 181);
      expect(row['avg_hr'], 152);
      expect(row['zone_min_json'], '[5,10,20,15,10]');
      expect(row['trace_json'], isNotNull);
      expect(row['source'], 'whoop');
    },
  );

  test('retiming a session the prune cut into refuses, keeps the full score',
      () async {
    final start = sessionStart - 20 * 86400;
    // only the last 30 min of a 60 min session survive
    await _seedHr(start + 1800, 1800, 120);
    await LocalDb.putSession({
      'id': 'w-cut',
      'start_ts': start,
      'end_ts': start + 3600,
      'type': 'run',
      'status': 'done',
      'duration_min': 60,
      'source': 'manual',
      'strain': 12.0,
      'calories': 600.0,
      'max_hr': 175,
      'avg_hr': 150,
      'trace_json': '{"trace_seconds":3600}',
      'trace_samples': 3600,
      'created_at': start * 1000,
    });
    addTearDown(() => LocalDb.deleteSession('w-cut'));

    await expectLater(
      repo.setWorkoutWindow('w-cut', startTs: start, endTs: start + 3900),
      throwsA(isA<ManualWindowException>().having((e) => e.error, 'error',
          ManualWindowError.scoreNotRecomputable)),
    );
    final row = await LocalDb.session('w-cut');
    expect(row!['strain'], 12.0);
    expect(row['trace_json'], isNotNull);
  });

  test('a prune-cut session keeps its score on open and on an identical re-log',
      () async {
    final start = sessionStart - 22 * 86400;
    // only the cooldown survives of a 60 min session
    await _seedHr(start + 1800, 1800, 120);
    final id = manualSessionId(start);
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': start + 3600,
      'type': 'run',
      'status': 'done',
      'duration_min': 60,
      'source': 'manual',
      'strain': 12.0,
      'calories': 600.0,
      'max_hr': 182,
      'avg_hr': 150,
      'trace_json': '{"trace_seconds":3600}',
      'trace_samples': 3600,
      'created_at': start * 1000,
    });
    addTearDown(() => LocalDb.deleteSession(id));

    await repo.getWorkout(id);
    expect((await LocalDb.session(id))!['max_hr'], 182,
        reason: 'the on-read rescore must not score the surviving tail');
    await expectLater(
      repo.logManualWorkout(startTs: start, endTs: start + 3600, type: 'run'),
      throwsA(isA<ManualWindowException>().having((e) => e.error, 'error',
          ManualWindowError.scoreNotRecomputable)),
    );
    final row = await LocalDb.session(id);
    expect(row!['max_hr'], 182);
    expect(row['avg_hr'], 150);
    expect(row['strain'], 12.0);
    expect(row['trace_json'], '{"trace_seconds":3600}');
  });

  test('a dense tail that out-counts a gappy trace is still a pruned head',
      () async {
    final start = sessionStart - 23 * 86400;
    await _seedHr(start + 1800, 1800, 120); // 180 rows survive
    await LocalDb.putSession({
      'id': 'w-gappy',
      'start_ts': start,
      'end_ts': start + 3600,
      'type': 'run',
      'status': 'done',
      'duration_min': 60,
      'source': 'manual',
      'strain': 12.0,
      'max_hr': 182,
      'avg_hr': 150,
      // fewer banked seconds than survive, but starting at the session start
      'trace_json': '{"trace_seconds":100,"hr":[{"t":$start,"v":150}]}',
      'created_at': start * 1000,
    });
    addTearDown(() => LocalDb.deleteSession('w-gappy'));

    await repo.getWorkout('w-gappy');
    expect((await LocalDb.session('w-gappy'))!['max_hr'], 182);
    await expectLater(
      repo.setWorkoutWindow('w-gappy', startTs: start, endTs: start + 3600),
      throwsA(isA<ManualWindowException>()),
    );
  });

  test('retiming a session with an intact substrate rescores it', () async {
    final start = sessionStart - 21 * 86400;
    // true 1 Hz here (the shared fixture is 1 per 10 s), since the guard
    // compares covered seconds with the banked trace seconds
    final raws = <RawRecord>[];
    final samples = <Sample?>[];
    for (var i = 0; i < 3900; i++) {
      raws.add(_raw(start + i, start + i));
      samples.add(_sample(start + i, start + i, 140));
    }
    await LocalDb.commitSyncBatch(raws, samples, deviceFamily: 'gen4');
    await LocalDb.putSession({
      'id': 'w-intact',
      'start_ts': start,
      'end_ts': start + 3600,
      'type': 'run',
      'status': 'done',
      'duration_min': 60,
      'source': 'manual',
      'strain': 1.0,
      'calories': 1.0,
      'max_hr': 100,
      'avg_hr': 100,
      'trace_json': '{"trace_seconds":3600}',
      'trace_samples': 3600,
      'created_at': start * 1000,
    });
    addTearDown(() => LocalDb.deleteSession('w-intact'));

    await repo.setWorkoutWindow('w-intact',
        startTs: start, endTs: start + 3700);
    final row = await LocalDb.session('w-intact');
    expect(row!['end_ts'], start + 3700);
    expect(row['avg_hr'], isNot(100));
  });

  test('a type fix landing mid-retime is not reverted', () async {
    final start = sessionStart - 13 * 86400;
    await _seedHr(start, 3600, 140);
    await LocalDb.putSession({
      'id': 'w-type',
      'start_ts': start,
      'end_ts': start + 1500,
      'type': 'cardio',
      'status': 'done',
      'duration_min': 25,
      'source': 'auto',
      'created_at': start * 1000,
    });
    // The retime reads the row, then awaits a lot before writing it back.
    final retime =
        repo.setWorkoutWindow('w-type', startTs: start, endTs: start + 3600);
    await LocalDb.setSessionType('w-type', 'run');
    await retime;
    final row = await LocalDb.session('w-type');
    expect(row!['end_ts'], start + 3600);
    expect(row['type'], 'run');
  });

  test('a score write for a stale window touches nothing', () async {
    await LocalDb.putSession({
      'id': 'w-stale',
      'start_ts': 1000,
      'end_ts': 4600,
      'type': 'run',
      'status': 'done',
      'strain': 8.0,
      'source': 'manual',
      'created_at': 1,
    });
    final n = await LocalDb.setSessionScores(
      'w-stale',
      strain: 3.0,
      calories: null,
      maxHr: null,
      zoneMinJson: '[]',
      ifWindow: (1000, 2000),
    );
    expect(n, 0);
    expect((await LocalDb.session('w-stale'))!['strain'], 8.0);
  });
}

// A session is priced on the steady median of prior nights, not whichever night
// landed last (edge#471 for sessions).
void rhrSteadyTest() {
  test('a raised newest night does not move a logged session', () async {
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final start = nowSec - 5 * 3600;
    final day = DateTime.fromMillisecondsSinceEpoch(start * 1000);
    for (var i = 1; i <= 28; i++) {
      await LocalDb.putMetricSeriesValue(
          dayLabelOf(DateTime(day.year, day.month, day.day - i)), 'rhr', 52.0);
    }
    final today = dayLabelOf(DateTime.now());
    final repo = LocalRepositoryImpl(getProfileMap: _profile);
    await _seedHr(start, 3600, 140);

    Future<num?> strainWith(double night) async {
      await LocalDb.putMetricSeriesValue(today, 'rhr', night);
      final res = await repo.logManualWorkout(
          startTs: start, endTs: start + 3600, type: 'run');
      final w = await repo.getWorkout(res['workout_id'] as String);
      return w['strain'] as num?;
    }

    final calm = await strainWith(52);
    final raised = await strainWith(57);
    expect(calm, isNotNull);
    expect(raised, calm);
  });
}

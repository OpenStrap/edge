// The pure halves of the workout import: what survives filtering, and what a
// route payload turns into. Both are the places a bad record becomes a wrong
// number on a screen or a line drawn through the Gulf of Guinea.

import 'package:flutter_test/flutter_test.dart';
import 'package:health/health.dart';
import 'package:openstrap_edge/health/health_workout_import.dart';

HealthDataPoint _w({
  String uuid = 'w1',
  String source = 'Strava',
  String sourceId = 'src',
  HealthWorkoutActivityType type = HealthWorkoutActivityType.RUNNING,
  DateTime? from,
  DateTime? to,
  int? energy,
  int? distance,
  int? steps,
}) =>
    HealthDataPoint(
      uuid: uuid,
      value: WorkoutHealthValue(
        workoutActivityType: type,
        totalEnergyBurned: energy,
        totalDistance: distance,
        totalSteps: steps,
      ),
      type: HealthDataType.WORKOUT,
      unit: HealthDataUnit.NO_UNIT,
      dateFrom: from ?? DateTime(2026, 8, 1, 9),
      dateTo: to ?? DateTime(2026, 8, 1, 10),
      sourceId: sourceId,
      sourcePlatform: HealthPlatformType.appleHealth,
      sourceDeviceId: 'dev',
      sourceName: source,
    );

void main() {
  group('workoutsFrom', () {
    test('keeps the recording app\'s name', () {
      final w = workoutsFrom([_w(energy: 512, distance: 8200)]).single;
      expect(w.kind, 'RUNNING');
      // The whole claim is "we did not measure this — they did".
      expect(w.source, 'Strava');
      expect(w.energyKcal, 512.0);
      expect(w.distanceM, 8200.0);
    });

    test('Health Connect totals come from the workout\'s own app only', () {
      HealthDataPoint part(String uuid, HealthDataType type, num v,
              {String source = 'watch', DateTime? from, DateTime? to}) =>
          HealthDataPoint(
            uuid: uuid,
            value: NumericHealthValue(numericValue: v),
            type: type,
            unit: HealthDataUnit.NO_UNIT,
            dateFrom: from ?? DateTime(2026, 8, 1, 9),
            dateTo: to ?? DateTime(2026, 8, 1, 10),
            sourceId: '',
            sourcePlatform: HealthPlatformType.googleHealthConnect,
            sourceDeviceId: 'dev',
            sourceName: source,
          );
      final w = workoutsFrom([
        // The plugin's sums: both apps' records added up.
        _w(source: 'watch', energy: 900, distance: 10100, steps: 12000),
      ], parts: [
        part('d1', HealthDataType.DISTANCE_DELTA, 3000,
            to: DateTime(2026, 8, 1, 9, 30)),
        part('d2', HealthDataType.DISTANCE_DELTA, 2000,
            from: DateTime(2026, 8, 1, 9, 30)),
        part('d3', HealthDataType.DISTANCE_DELTA, 5100, source: 'phone'),
        part('s1', HealthDataType.STEPS, 6000),
        part('s2', HealthDataType.STEPS, 6000, source: 'phone'),
        // The next session's, inside the slack but not in this workout.
        part('d4', HealthDataType.DISTANCE_DELTA, 100,
            from: DateTime(2026, 8, 1, 10),
            to: DateTime(2026, 8, 1, 10, 0, 30)),
        // The whole day's steps are not this workout's.
        part('s3', HealthDataType.STEPS, 15000,
            from: DateTime(2026, 8, 1), to: DateTime(2026, 8, 2)),
        part('k1', HealthDataType.TOTAL_CALORIES_BURNED, 400, source: 'ours'),
      ]).single;
      expect(w.distanceM, 5000.0);
      expect(w.steps, 6000);
      expect(w.energyKcal, isNull, reason: 'the watch wrote no calories');
    });

    test('absent energy and distance stay absent, never zero', () {
      // A "0.0 km" under a run is a wrong number, not a missing one.
      final w = workoutsFrom([_w()]).single;
      expect(w.energyKcal, isNull);
      expect(w.distanceM, isNull);
      expect(w.steps, isNull);
    });

    test('our own exported workouts are not imported back', () {
      // The export rewrites them under a new uuid each pass; importing them
      // would duplicate every band session in History.
      final rows = workoutsFrom([
        _w(uuid: 'ios', source: 'OpenStrap', sourceId: 'wtf.openstrap.x'),
        _w(uuid: 'android', source: 'wtf.openstrap.x', sourceId: ''),
        _w(uuid: 'strava'),
      ], ownApp: 'wtf.openstrap.x');
      expect(rows.map((r) => r.uuid), ['strava']);
      // An unknown own id must not drop Health Connect's empty sourceIds.
      expect(workoutsFrom([_w(sourceId: '')], ownApp: ''), hasLength(1));
    });

    test('a workout with no uuid is skipped, not given a synthetic key', () {
      // A minted key re-inserts the same run on every import.
      expect(workoutsFrom([_w(uuid: '')]), isEmpty);
    });

    test('the same uuid twice yields one row', () {
      expect(workoutsFrom([_w(), _w()]).length, 1);
    });

    test('a workout that ends before it starts is dropped', () {
      final rows = workoutsFrom([
        _w(uuid: 'bad', from: DateTime(2026, 8, 1, 10), to: DateTime(2026, 8, 1, 9)),
        _w(uuid: 'good'),
      ]);
      expect(rows.single.uuid, 'good');
    });

    test('a workout longer than a day is dropped', () {
      // A forgotten "stop" is not a 40-hour run.
      final rows = workoutsFrom([
        _w(
          uuid: 'stuck',
          from: DateTime(2026, 8, 1),
          to: DateTime(2026, 8, 2, 16),
        ),
      ]);
      expect(rows, isEmpty);
    });

    test('an unnamed source still gets attributed', () {
      expect(workoutsFrom([_w(source: '  ')]).single.source, 'Unknown app');
    });
  });

  group('routeRowsFrom', () {
    Map<String, Object?> payload(List<Object?> pts) => {
          'uuid': 'w1',
          'points': pts,
        };

    test('carries session_id itself — appendRoutePoints does not add it', () {
      // LocalDb.appendRoutePoints inserts the maps verbatim; a row without
      // session_id is unreachable by every reader of workout_route.
      final rows = routeRowsFrom(payload([
        [51.5, -0.12, 12.0, 1000],
      ]));
      expect(rows.single['session_id'], 'w1');
      expect(rows.single['seq'], 0);
      expect(rows.single['lat'], 51.5);
      expect(rows.single['ts_ms'], 1000);
    });

    test('seq is dense and ordered after a bad point is dropped', () {
      final rows = routeRowsFrom(payload([
        [51.5, -0.12, 12.0, 1000],
        [999.0, -0.12, 12.0, 2000], // impossible latitude
        [51.6, -0.13, 12.0, 3000],
      ]));
      expect(rows.map((r) => r['seq']), [0, 1]);
      expect(rows.map((r) => r['ts_ms']), [1000, 3000]);
    });

    test('a NaN coordinate is skipped — NaN comparisons are always false', () {
      // lat.abs() > 90 is false for NaN, so the range guard alone lets it
      // through; this needs its own isNaN check.
      expect(routeRowsFrom(payload([
        [double.nan, -0.12, 12.0, 1000],
      ])), isEmpty);
      expect(routeRowsFrom(payload([
        [51.5, double.nan, 12.0, 1000],
      ])), isEmpty);
    });

    test('a null coordinate is skipped, never defaulted to zero', () {
      // (0, 0) is a real place and would draw a line to it.
      expect(routeRowsFrom(payload([
        [null, -0.12, 12.0, 1000],
      ])), isEmpty);
    });

    test('a payload with no uuid yields nothing', () {
      // There would be nothing to key the rows under.
      expect(
        routeRowsFrom({
          'points': [
            [51.5, -0.12, 12.0, 1000],
          ]
        }),
        isEmpty,
      );
    });

    test('malformed payloads are empty, not a throw', () {
      expect(routeRowsFrom(null), isEmpty);
      expect(routeRowsFrom('nope'), isEmpty);
      expect(routeRowsFrom(payload(const [])), isEmpty);
      expect(routeRowsFrom(payload([1, 'x'])), isEmpty);
    });

    test('altitude is optional', () {
      final rows = routeRowsFrom(payload([
        [51.5, -0.12, null, 1000],
      ]));
      expect(rows.single['alt'], isNull);
    });
  });

  group('routesToStore', () {
    List<Object?> pt() => [
          [51.5, -0.12, 12.0, 1000],
        ];

    test('a dropped workout\'s route is not stored', () {
      // HealthKit hands back the route of every workout in the window. A 26 h
      // ultra is dropped by workoutsFrom, so its GPS track would land under a
      // session_id no imported_workout row points at, and nothing deletes it.
      final ultra = _w(
        uuid: 'ultra',
        from: DateTime(2026, 8, 1, 6),
        to: DateTime(2026, 8, 2, 8),
      );
      final kept = workoutsFrom([ultra, _w(uuid: 'run')]);
      final keep = {for (final r in kept) r.uuid};
      expect(keep, {'run'});

      final routes = routesToStore([
        {'uuid': 'ultra', 'points': pt()},
        {'uuid': 'run', 'points': pt()},
      ], keep);
      expect(routes.map((e) => e.key), ['run']);
      expect(routes.single.value.single['session_id'], 'run');
    });

    test('routes for workouts outside the kept set are dropped', () {
      // Our own exports and tombstoned deletes never reach the kept set.
      expect(
        routesToStore([
          {'uuid': 'own', 'points': pt()},
          {'uuid': 'deleted', 'points': pt()},
        ], {'run'}),
        isEmpty,
      );
    });

    test('malformed entries and empty routes are skipped', () {
      expect(
        routesToStore([
          null,
          'x',
          {'uuid': '', 'points': pt()},
          {'uuid': 'run', 'points': const []},
        ], {'run', ''}),
        isEmpty,
      );
    });
  });

  test('routelessFrom keeps only settled workouts checked with no route', () {
    expect(
      routelessFrom([
        {'uuid': 'yoga', 'points': const []},
        {'uuid': 'fresh', 'points': const []},
        {'uuid': 'run', 'points': [
          [51.5, -0.12, null, 1000],
        ]},
        {'uuid': 'bad'},
        null,
      ], {'yoga', 'run', 'bad'}),
      {'yoga'},
    );
  });
}

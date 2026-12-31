// sync()'s returned WorkoutImportResult.workouts must count what actually
// got stored, not what got read. A workout the user tombstoned via
// rememberDeletedUuid is correctly kept out of LocalDb — but the count used
// to be taken from the pre-filter read, so a tombstoned-only sync reported
// "1 workout brought in" while storing zero rows. That false count skipped
// the empty-state branch, ran markImported, and told the user a deleted
// workout was just re-added. See health_workout_import.dart sync().

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:health/health.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/auto_workout_import.dart';
import 'package:openstrap_edge/health/health_workout_import.dart';

HealthDataPoint _w(
  String uuid, {
  String sourceId = 'src',
  String sourceName = 'Strava',
}) => HealthDataPoint(
      uuid: uuid,
      value: WorkoutHealthValue(
        workoutActivityType: HealthWorkoutActivityType.RUNNING,
      ),
      type: HealthDataType.WORKOUT,
      unit: HealthDataUnit.NO_UNIT,
      dateFrom: DateTime(2026, 8, 1, 9),
      dateTo: DateTime(2026, 8, 1, 10),
      sourceId: sourceId,
      sourcePlatform: HealthPlatformType.appleHealth,
      sourceDeviceId: 'dev',
      sourceName: sourceName,
    );

/// Stubs the platform channel calls sync() makes so it never leaves Dart:
/// no route fetch (routesSupported is false for a non-Apple fake here).
class _FakeHealth extends Health {
  _FakeHealth(this.points, {this.granted = true});
  final List<HealthDataPoint> points;
  final bool granted;

  @override
  Future<void> configure() async {}

  @override
  Future<bool?> hasPermissions(
    List<HealthDataType> types, {
    List<HealthDataAccess>? permissions,
  }) async =>
      granted;

  @override
  Future<List<HealthDataPoint>> getHealthDataFromTypes({
    required List<HealthDataType> types,
    required DateTime startTime,
    required DateTime endTime,
    List<RecordingMethod> recordingMethodsToFilter = const [],
  }) async =>
      points;
}

/// The workouts read fine, the distance, calories and steps around them don't.
/// The plugin either throws or, more often, answers with nothing.
class _NoTotalsHealth extends _FakeHealth {
  _NoTotalsHealth(super.points, {required this.throws});
  final bool throws;

  @override
  Future<List<HealthDataPoint>> getHealthDataFromTypes({
    required List<HealthDataType> types,
    required DateTime startTime,
    required DateTime endTime,
    List<RecordingMethod> recordingMethodsToFilter = const [],
  }) async {
    if (!types.contains(HealthDataType.WORKOUT)) {
      if (throws) throw PlatformException(code: 'unavailable');
      return const [];
    }
    return points;
  }
}

/// A store that refuses the read after the permission check passed, the way
/// Health Connect does on a quota limit or a revoked companion grant.
class _ThrowingHealth extends Health {
  int reads = 0;

  @override
  Future<void> configure() async {}

  @override
  Future<bool?> hasPermissions(
    List<HealthDataType> types, {
    List<HealthDataAccess>? permissions,
  }) async =>
      true;

  @override
  Future<List<HealthDataPoint>> getHealthDataFromTypes({
    required List<HealthDataType> types,
    required DateTime startTime,
    required DateTime endTime,
    List<RecordingMethod> recordingMethodsToFilter = const [],
  }) async {
    reads++;
    throw PlatformException(
        code: 'SecurityException',
        message: "Caller doesn't have android.permission.health.READ_DISTANCE");
  }
}

/// Records what the permission request asked for.
class _PermHealth extends Health {
  List<HealthDataType>? asked;

  @override
  Future<void> configure() async {}

  @override
  Future<bool?> hasPermissions(
    List<HealthDataType> types, {
    List<HealthDataAccess>? permissions,
  }) async =>
      false;

  @override
  Future<bool> requestAuthorization(
    List<HealthDataType> types, {
    List<HealthDataAccess>? permissions,
  }) async {
    asked = types;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() async {
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_workout_import_sync_test.db';
    dir = Directory(await databaseFactory.getDatabasesPath());
    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir.path, LocalDb.dbName));
    await LocalDb.instance;
    SharedPreferences.setMockInitialValues(const {});
  });

  tearDown(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir.path, LocalDb.dbName));
  });

  test('unreadable totals keep the workout and the totals stored before',
      () async {
    final start = DateTime(2026, 8, 1, 9).millisecondsSinceEpoch ~/ 1000;
    await LocalDb.putImportedWorkouts([
      {
        'uuid': 'w1',
        'start_ts': start,
        'end_ts': start + 3600,
        'kind': 'RUNNING',
        'energy_kcal': null,
        'distance_m': 5000.0,
        'steps': null,
        'source': 'Strava',
      },
    ]);
    for (final throws in [true, false]) {
      final r = await HealthWorkoutImporter(
        health: _NoTotalsHealth([_w('w1'), _w('w2')], throws: throws),
        isApple: false,
      ).sync(now: DateTime(2026, 8, 2));
      expect(r.workouts, 2);
      expect({
        for (final w in await LocalDb.importedWorkouts())
          w['uuid']: w['distance_m'],
      }, {'w1': 5000.0, 'w2': null}, reason: 'throws: $throws');
    }
  });

  test('a fully-tombstoned read reports zero, not the pre-filter count',
      () async {
    await rememberDeletedUuid('w1');
    final importer = HealthWorkoutImporter(
      health: _FakeHealth([_w('w1')]),
      isApple: false,
    );

    final res = await importer.sync();

    expect(res.workouts, 0,
        reason: 'the only row read was tombstoned and never stored');
    expect(await LocalDb.importedWorkouts(), isEmpty);
  });

  test('a mixed read counts only what survives the tombstone filter',
      () async {
    await rememberDeletedUuid('gone');
    final importer = HealthWorkoutImporter(
      health: _FakeHealth([_w('gone'), _w('kept')]),
      isApple: false,
    );

    final res = await importer.sync();

    expect(res.workouts, 1);
    final stored = await LocalDb.importedWorkouts();
    expect(stored.map((r) => r['uuid']), ['kept']);
  });

  test('no tombstones: reported count matches what was stored', () async {
    final importer = HealthWorkoutImporter(
      health: _FakeHealth([_w('a'), _w('b')]),
      isApple: false,
    );

    final res = await importer.sync();

    expect(res.workouts, 2);
    expect(await LocalDb.importedWorkouts(), hasLength(2));
  });

  test('our own exported workouts are not imported back', () async {
    const app = 'wtf.openstrap.openstrap_edge';
    PackageInfo.setMockInitialValues(
      appName: 'OpenStrap',
      packageName: app,
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    // An earlier import already stored one of them.
    await LocalDb.putImportedWorkouts([
      {
        'uuid': 'ours-ios',
        'start_ts': 1,
        'end_ts': 2,
        'kind': 'RUNNING',
        'source': 'OpenStrap',
      },
    ]);
    final importer = HealthWorkoutImporter(
      health: _FakeHealth([
        _w('ours-ios', sourceId: app, sourceName: 'OpenStrap'),
        _w('ours-android', sourceId: '', sourceName: app),
        _w('strava'),
      ]),
      isApple: false,
    );

    final res = await importer.sync();

    expect(res.workouts, 1);
    final stored = await LocalDb.importedWorkouts();
    expect(stored.map((r) => r['uuid']), ['strava']);
  });

  test('apple: only a prompt:true sync lets the route fetch ask', () async {
    final sent = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(kHealthRoutesChannel, (call) async {
      sent.add((call.arguments as Map)['prompt']);
      return const <Object?>[];
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(kHealthRoutesChannel, null));
    final importer = HealthWorkoutImporter(
      health: _FakeHealth([_w('a')]),
      isApple: true,
    );

    await importer.sync();
    await importer.sync(prompt: true);

    expect(sent, [false, true],
        reason: 'the auto path calls sync() bare and must never prompt');
  });

  test('apple: a route already stored is not fetched or rewritten again',
      () async {
    final calls = <Map>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(kHealthRoutesChannel, (call) async {
      calls.add(call.arguments as Map);
      return [
        {
          'uuid': 'a',
          // lat differs per call so a rewrite would show in the store.
          'points': [
            [50.0 + calls.length, -0.1, 10.0, 1000],
          ],
        },
      ];
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(kHealthRoutesChannel, null));
    final importer = HealthWorkoutImporter(
      health: _FakeHealth([_w('a'), _w('b')]),
      isApple: true,
    );

    final first = await importer.sync();
    expect(first.withRoutes, 1);
    expect(calls.single['skip'], isEmpty);

    final second = await importer.sync();
    expect(second.withRoutes, 1, reason: 'the stored route still counts');
    expect(calls.last['skip'], ['a'],
        reason: 'b has no route yet, so the fetch runs but skips a');
    final pts = await LocalDb.routePoints('a');
    expect(pts, hasLength(1));
    expect(pts.single['lat'], 51.0, reason: 'the first write stands');
  });

  test('copies of our own exports stored before the filter get cleaned up',
      () async {
    PackageInfo.setMockInitialValues(
      appName: 'Edge',
      packageName: 'site.openstrap.edge',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    await LocalDb.putImportedWorkouts([
      for (final u in ['old1', 'old2'])
        ImportedWorkoutRow(
          uuid: u,
          startTs: 1,
          endTs: 2,
          kind: 'running',
          source: 'Edge',
        ).toRow(),
    ]);
    final importer = HealthWorkoutImporter(
      health: _FakeHealth([
        _w('ours', sourceId: 'site.openstrap.edge', sourceName: 'Edge'),
        _w('theirs'),
      ]),
      isApple: false,
    );

    await importer.sync();

    final stored = await LocalDb.importedWorkouts();
    expect(stored.map((r) => r['uuid']), ['theirs']);
  });

  test('health connect asks for the reads the workout read needs', () async {
    // The plugin reads distance, total calories and steps per session; a
    // missing grant on any of them empties the whole workout read.
    final health = _PermHealth();
    await HealthWorkoutImporter(health: health, isApple: false)
        .requestPermission();
    expect(
        health.asked,
        containsAll([
          HealthDataType.WORKOUT,
          HealthDataType.DISTANCE_DELTA,
          HealthDataType.TOTAL_CALORIES_BURNED,
          HealthDataType.STEPS,
        ]));
  });

  test('a read that throws surfaces as an error, not as an empty store',
      () async {
    // Returning zero here sent the Import button down "holds no workouts",
    // styled as a normal result, for a store that was never read.
    final importer =
        HealthWorkoutImporter(health: _ThrowingHealth(), isApple: false);
    await expectLater(importer.sync(), throwsA(isA<PlatformException>()));
  });

  test('the auto pass does not report a thrown read as a pass that ran',
      () async {
    final health = _ThrowingHealth();
    final out = await AutoWorkoutImport.maybeRun(
      importer: HealthWorkoutImporter(health: health, isApple: false),
      nowFn: () => DateTime(2026, 10, 1, 12),
    );
    expect(health.reads, 1);
    expect(out, AutoImportOutcome.failed);
  });

  group('a workout deleted in the health app leaves the history', () {
    // Android window is 30 days back from `now`; _w's workouts start
    // 2026-08-01 09:00, inside it.
    final now = DateTime(2026, 8, 10, 12);
    int sec(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;
    Map<String, Object?> row(String uuid, DateTime at) => ImportedWorkoutRow(
          uuid: uuid,
          startTs: sec(at),
          endTs: sec(at) + 3600,
          kind: 'running',
          source: 'Garmin Connect',
        ).toRow();
    Map<String, Object?> pt(String sid) => {
          'session_id': sid,
          'seq': 0,
          'ts_ms': 1,
          'lat': 51.5,
          'lng': -0.1,
        };

    test('a uuid the store no longer returns is dropped with its route',
        () async {
      // Two watches recorded the same run; both were imported, then the
      // Garmin copy was deleted in the Fitness app.
      await LocalDb.putImportedWorkouts([
        row('watch', DateTime(2026, 8, 1, 9)),
        row('garmin', DateTime(2026, 8, 1, 9)),
      ]);
      await LocalDb.appendRoutePoints('garmin', [pt('garmin')]);

      await HealthWorkoutImporter(
        health: _FakeHealth([_w('watch')]),
        isApple: false,
      ).sync(now: now);

      final stored = await LocalDb.importedWorkouts();
      expect(stored.map((r) => r['uuid']), ['watch']);
      expect(await LocalDb.routePoints('garmin'), isEmpty);
    });

    test('rows outside the read window are left alone', () async {
      await LocalDb.putImportedWorkouts([
        row('old', DateTime(2026, 6, 1, 9)),
      ]);

      await HealthWorkoutImporter(
        health: _FakeHealth([_w('watch')]),
        isApple: false,
      ).sync(now: now);

      final stored = await LocalDb.importedWorkouts();
      expect(stored.map((r) => r['uuid']).toSet(), {'watch', 'old'});
    });

    test('a read left with only our own exports still prunes deleted ones',
        () async {
      const app = 'wtf.openstrap.openstrap_edge';
      PackageInfo.setMockInitialValues(
        appName: 'OpenStrap',
        packageName: app,
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      await LocalDb.putImportedWorkouts([
        row('garmin', DateTime(2026, 8, 1, 9)),
      ]);

      await HealthWorkoutImporter(
        health: _FakeHealth([
          _w('ours', sourceId: app, sourceName: 'OpenStrap'),
        ]),
        isApple: false,
      ).sync(now: now);

      expect(await LocalDb.importedWorkouts(), isEmpty);
    });

    test('health connect: only our own exports and no read grant deletes nothing',
        () async {
      const app = 'wtf.openstrap.openstrap_edge';
      PackageInfo.setMockInitialValues(
        appName: 'OpenStrap',
        packageName: app,
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      await LocalDb.putImportedWorkouts([
        row('garmin', DateTime(2026, 8, 1, 9)),
      ]);

      await HealthWorkoutImporter(
        health: _FakeHealth(
          [_w('ours', sourceId: '', sourceName: app)],
          granted: false,
        ),
        isApple: false,
      ).sync(now: now);

      final stored = await LocalDb.importedWorkouts();
      expect(stored.map((r) => r['uuid']), ['garmin']);
    });

    test('apple: a read of only our own exports deletes nothing', () async {
      // Read access denied: HealthKit still returns what we wrote ourselves.
      const app = 'wtf.openstrap.openstrap_edge';
      PackageInfo.setMockInitialValues(
        appName: 'OpenStrap',
        packageName: app,
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      await LocalDb.putImportedWorkouts([
        row('garmin', DateTime(2026, 8, 1, 9)),
      ]);

      await HealthWorkoutImporter(
        health: _FakeHealth([
          _w('ours', sourceId: app, sourceName: 'OpenStrap'),
        ]),
        isApple: true,
      ).sync(now: now);

      final stored = await LocalDb.importedWorkouts();
      expect(stored.map((r) => r['uuid']), ['garmin']);
    });

    test('an empty read (a denied HealthKit read) deletes nothing', () async {
      await LocalDb.putImportedWorkouts([
        row('garmin', DateTime(2026, 8, 1, 9)),
      ]);

      await HealthWorkoutImporter(
        health: _FakeHealth(const []),
        isApple: false,
      ).sync(now: now);

      final stored = await LocalDb.importedWorkouts();
      expect(stored.map((r) => r['uuid']), ['garmin']);
    });
  });
}

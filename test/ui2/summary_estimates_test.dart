// Estimated core temperature and critical speed on a finished workout: shown
// when the session supports them, missing otherwise, never a guess.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/gps/route_math.dart' show haversineMeters;
import 'package:openstrap_edge/gps/route_models.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/critical_speed_read.dart';
import 'package:openstrap_edge/ui2/activity/poster.dart';
import 'package:openstrap_edge/ui2/activity/share.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:provider/provider.dart';

import '../support/app_state_workout_harness.dart';

const _db = 'summary_estimates.db';
const _core = 'Core temp (est.)';
const _critical = 'Critical speed';

final _start = DateTime(2026, 5, 20, 7, 15);
final _metresPerDegree = haversineMeters(0, 10, 1, 10);

/// A straight run at one speed, a fix every five seconds.
WorkoutRoute _route(String id, double mps, double metres) {
  final n = (metres / (mps * 5)).ceil() + 1;
  return WorkoutRoute(
    sessionId: id,
    points: [
      for (var i = 0; i < n; i++)
        RoutePoint(
            seq: i,
            tsMs: _start.millisecondsSinceEpoch + i * 5000,
            lat: i * 5 * mps / _metresPerDegree,
            lng: 10),
    ],
    hr: const [],
    distanceMeters: metres,
    movingSec: (n - 1) * 5,
    splitsKm: const [],
    splitsMi: const [],
  );
}

class _Repo extends LocalRepository {
  _Repo(this.routes);
  final Map<String, WorkoutRoute> routes;
  final asked = <String>[];
  final held = <String, Completer<void>>{};
  @override
  Future<WorkoutRoute?> getWorkoutRoute(String id) async {
    asked.add(id);
    await held[id]?.future;
    return routes[id];
  }
}

/// Four runs of different lengths, each at its own steady speed. By hand:
/// 400 m in 80 s, 800 in 177.8, 1000 in 222.2, 1500 in 375, 3000 in 750 and
/// 5000 in 1315.8 fit a line of slope 3.72 m/s, a pace of 4:29 /km.
_Repo _fourRuns() => _Repo({
      'a': _route('a', 5, 460),
      'b': _route('b', 4.5, 1100),
      'c': _route('c', 4, 3100),
      'd': _route('d', 3.8, 5100),
    });

/// Rows for a, b and c, one a day before the run being shown, newest first c.
Future<void> _putOthers({String type = 'running', int daysBack = 1}) async {
  for (final (i, id) in ['c', 'b', 'a'].indexed) {
    final ts =
        _start.millisecondsSinceEpoch ~/ 1000 - (daysBack + i) * 86400;
    await LocalDb.putSession({
      'id': id,
      'start_ts': ts,
      'end_ts': ts + 1800,
      'type': type,
      'status': 'done',
      'duration_min': 30,
      'created_at': ts * 1000,
    });
  }
}

ActivityResult _session(String type,
        {String? id,
        DateTime? start,
        List<double?> hr = const [],
        double? km = 5.1}) =>
    ActivityResult(activityByName(type)!,
        start: start ?? _start,
        duration: const Duration(seconds: 1342),
        sessionId: id,
        hr: hr,
        distanceKm: km);

String? _stat(List<(String, String)> stats, String name) =>
    [for (final s in stats) if (s.$1 == name) s.$2].firstOrNull;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('core temperature', () {
    String? text(List<double?> hr, [UnitSystem? units]) => _stat(
        sessionStats(_session('Weight training', hr: hr, km: null),
            units == null ? null : UnitsController.seed(units)),
        _core);
    final steady = List<double?>.filled(40, 150);

    test('forty minutes of heart rate give a peak in the chosen unit', () {
      expect(text(steady), '38.2 °C');
      expect(text(steady, UnitSystem.metric), '38.2 °C');
      expect(text(steady, UnitSystem.imperial), '100.8 °F');
      expect(_stat(shareStats(_session('Running', hr: steady)), _core),
          '38.2 °C');
    });

    test('empty minutes at either end do not cost the estimate', () {
      final padding = List<double?>.filled(8, null);
      expect(text([...padding, ...steady, ...padding]), text(steady));
    });

    test('a sauna or a cold plunge gets no estimate', () {
      final hr = List<double?>.filled(40, 120);
      for (final type in ['Sauna', 'Cold plunge']) {
        expect(
            _stat(sessionStats(_session(type, hr: hr, km: null), null),
                'Core temp (est.)'),
            isNull);
      }
    });

    test('too little heart rate gives no row', () {
      expect(text(List.filled(5, 150)), isNull);
      expect(text(List.filled(40, null)), isNull);
      expect(text(const []), isNull);
      // Six minutes missing in the middle is a hole, not padding.
      expect(text([...steady, ...List.filled(6, null), ...steady]), isNull);
      expect(_stat(shareStats(_session('Running', hr: List.filled(5, 150))),
          _core), isNull);
    });
  });

  test('critical speed prints as a pace in the chosen unit', () {
    final r = _session('Running').copyWith(criticalSpeedMps: 4);
    expect(_stat(sessionStats(r, null), _critical), '4:10 /km');
    expect(
        _stat(sessionStats(r, UnitsController.seed(UnitSystem.imperial)),
            _critical),
        '6:42 /mi');
    expect(_stat(shareStats(r), _critical), '4:10 /km');
    expect(_stat(sessionStats(_session('Running'), null), _critical), isNull);
  });

  test('a fix with poor accuracy is left out of the efforts', () {
    final pts = [..._route('x', 5, 500).points];
    pts.insert(
        10,
        RoutePoint(
            seq: 99,
            tsMs: pts[9].tsMs + 2500,
            lat: pts[9].lat + 1000 / _metresPerDegree,
            lng: 10,
            accuracy: 80));
    final e = routeEfforts(pts);
    expect(e.single.distanceM, 400);
    expect(e.single.timeSec, closeTo(80, .1));
  });

  testWidgets('a share card with every stat a run can have fits', (t) async {
    t.view.physicalSize = const Size(390 * 3, 900 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final r = ActivityResult(activityByName('Running')!,
        start: _start,
        duration: const Duration(minutes: 40),
        distanceKm: 8,
        steps: 6400,
        avgHr: 150,
        calories: 500,
        gainM: 40,
        criticalSpeedMps: 4,
        hr: List.filled(40, 150));
    await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: Center(child: PosterCard(r)))));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('CORE TEMP (EST.)'), findsOneWidget);
    expect(find.text('CRITICAL SPEED'), findsOneWidget);
  });

  group('critical speed', () {
    setUp(() => workoutDbSetUp(_db));
    tearDown(() => workoutDbTearDown(_db));

    test('is fitted over this run and the runs before it', () async {
      await _putOthers();
      expect(await readCriticalSpeed(_fourRuns(), 'd', _start),
          closeTo(3.72, .02));
    });

    test('one short run, or no route on this one, is not enough', () async {
      final repo = _fourRuns();
      expect(await readCriticalSpeed(repo, 'a', _start), isNull);
      await _putOthers();
      repo.routes.remove('d');
      expect(await readCriticalSpeed(repo, 'd', _start), isNull);
    });

    test('a read dropped during its last route gives nothing', () async {
      await _putOthers();
      final repo = _fourRuns();
      final gate = repo.held['a'] = Completer<void>(); // the oldest, read last
      var wanted = true;
      final read =
          readCriticalSpeed(repo, 'd', _start, wanted: () => wanted);
      await until(() => repo.asked.contains('a'), what: 'the last route read');
      wanted = false;
      gate.complete();
      expect(await read, isNull);
    });

    test('rides, and runs from over 84 days before, are not read', () async {
      final repo = _fourRuns();
      await _putOthers(type: 'cycling');
      await readCriticalSpeed(repo, 'd', _start);
      expect(repo.asked, ['d']);
      await _putOthers(daysBack: 85);
      await readCriticalSpeed(repo, 'd', _start);
      expect(repo.asked, ['d', 'd']);
    });

    Future<void> show(WidgetTester t, AppState app, ActivityResult r) =>
        t.pumpWidget(MaterialApp(
            theme: buildTheme(Brightness.light),
            home: ChangeNotifierProvider<AppState>.value(
                value: app, child: ActivitySummary(r))));

    /// Real time for the database and the isolate, a pump for what they
    /// return, until [done] or [turns] run out.
    Future<void> turn(WidgetTester t,
        {int turns = 200, bool Function()? done}) async {
      for (var i = 0; i < turns; i++) {
        if (done?.call() ?? false) return;
        await t.runAsync(() => settleMs(20));
        await t.pump();
      }
    }

    AppState host(WidgetTester t, LocalRepository repo) {
      t.view.physicalSize = const Size(390 * 3, 4000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      app.repo = repo;
      return app;
    }

    final row = find.text('CRITICAL SPEED');
    final line = find.textContaining('of your critical speed');

    testWidgets('a run gets the row and the percent line', (t) async {
      await t.runAsync(_putOthers);
      await show(t, host(t, _fourRuns()), _session('Running', id: 'd'));
      expect(row, findsNothing); // the first frame does not wait for it
      await turn(t, done: () => row.evaluate().isNotEmpty);
      expect(row, findsOneWidget);
      expect(find.text('4:29'), findsOneWidget);
      expect(find.text('This run averaged 102% of your critical speed.'),
          findsOneWidget);
    });

    testWidgets('a ride gets neither, and no other route is read', (t) async {
      await t.runAsync(_putOthers);
      final repo = _fourRuns();
      await show(t, host(t, repo), _session('Cycling', id: 'd'));
      await turn(t, turns: 15);
      expect(row, findsNothing);
      expect(line, findsNothing);
      expect(repo.asked.toSet().difference({'d'}), isEmpty);
    });

    testWidgets('a read for the last session does not land on this one',
        (t) async {
      await t.runAsync(_putOthers);
      final repo = _fourRuns();
      repo.routes['solo'] = _route('solo', 5, 460);
      final gate = repo.held['c'] = Completer<void>();
      final app = host(t, repo);
      await show(t, app, _session('Running', id: 'd'));
      await turn(t, done: () => repo.asked.contains('c'));
      expect(repo.asked, contains('c'));
      // A year earlier, so none of the other runs are in its window.
      await show(t, app,
          _session('Running', id: 'solo', start: DateTime(2025, 5, 20, 7)));
      gate.complete();
      await turn(t, turns: 40);
      expect(row, findsNothing);
      expect(line, findsNothing);
    });
  });
}

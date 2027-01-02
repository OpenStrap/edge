// Strength progress: which rows count, whose record is whose, and that the
// screen says what it could not read instead of showing "nothing logged".

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart'
    show activityByName, exerciseByKey, exerciseLibrary;
import 'package:openstrap_edge/ui2/activity/exercise_icon.dart';
import 'package:openstrap_edge/ui2/activity/strength_progress.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart'
    show ActivityResult, ActivitySummary, LoggedSet, StrengthLog, oneRepMax, loadText;
import 'package:openstrap_edge/ui2/screens/workout_screen.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

int _ts(int day) => DateTime(2026, 11, day, 18).millisecondsSinceEpoch ~/ 1000;

Map<String, Object?> _row(int day, int reps, double? kg,
        {String key = 'bench_press'}) =>
    {
      'session_id': 's$day',
      'exercise_key': key,
      'reps': reps,
      'load_kg': kg,
      'session_ts': _ts(day),
    };

Future<void> _pump(WidgetTester t, Widget home) async {
  t.view.physicalSize = const Size(1170, 6000);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: home,
  ));
  await t.pump();
  await t.pump();
}

StrengthRowsLoader _rows(List<Map<String, Object?>> rows) =>
    ({String? exerciseKey}) async => [
          for (final r in rows)
            if (exerciseKey == null || r['exercise_key'] == exerciseKey) r,
        ];

class _NoRecentWorkouts extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getProfile() async => {'weight_kg': 70.0};
  @override
  Future<Map<String, dynamic>> getInsights() async => {};
  @override
  Future<Map<String, dynamic>> getRecords() async => {'workouts_tracked': 1};
  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      {'points': []};
  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async =>
      {'workouts': []};
}

void main() {
  group('records', () {
    test('a record keeps the day it was set, not the day it was equalled', () {
      final e = strengthProgressFrom([
        _row(1, 5, 100),
        _row(8, 5, 100),
        _row(15, 4, 100),
      ]).single;
      expect(e.heaviest!.at.day, 1);
      expect(e.mostVolume!.at.day, 1);
      expect(e.bestOneRepMax!.at.day, 1);
    });

    test('more reps at the same load is the heavier set', () {
      final e =
          strengthProgressFrom([_row(1, 3, 100), _row(8, 5, 100)]).single;
      expect(e.heaviest!.heaviest!.reps, 5);
    });

    test('a long set never sets the 1RM record', () {
      // Epley on 30 × 60 says 120, above the 5 × 90 that estimates 105.
      final e = strengthProgressFrom([_row(1, 30, 60), _row(8, 5, 90)]).single;
      expect(oneRepMax(e.bestOneRepMax!.bestOneRepMax), closeTo(105, .01));
      expect(strengthProgressFrom([_row(1, 11, 60)]).single.bestOneRepMax,
          isNull);
    });

    test('bodyweight sets have reps and no kilos', () {
      final e = strengthProgressFrom([
        _row(1, 8, null, key: 'pull_up'),
        _row(8, 12, null, key: 'pull_up'),
      ]).single;
      expect(e.loaded, isFalse);
      expect(e.heaviest, isNull);
      expect(e.mostVolume, isNull);
      expect(e.bestOneRepMax, isNull);
      expect(e.mostReps!.mostReps!.reps, 12);
    });

    test('a zero load is no load', () {
      final e = strengthProgressFrom([_row(1, 8, 0)]).single;
      expect(e.loaded, isFalse);
      expect(e.mostReps!.mostReps!.reps, 8);
    });

    test('exercises stay apart, the last trained first', () {
      final all = strengthProgressFrom([
        _row(1, 5, 100),
        _row(8, 5, 140, key: 'squat'),
        _row(8, 5, 90, key: 'barbell_row'),
        _row(9, 5, 102.5),
      ]);
      expect(all.first.key, 'bench_press');
      expect(all.first.sessions, hasLength(2));
      expect(all.first.heaviest!.heaviest!.loadKg, 102.5);
      expect(all, hasLength(3));
    });
  });

  test('added weight on a bodyweight lift is a record, but not a 1RM', () {
    final e = strengthProgressFrom([
      _row(1, 8, null, key: 'pull_up'),
      _row(8, 5, 20, key: 'pull_up'),
    ]).single;
    expect(e.heaviest!.heaviest!.loadKg, 20);
    expect(e.mostReps!.mostReps!.reps, 8);
    expect(e.bestOneRepMax, isNull);
  });

  test('a pictogram matches the movement, not a word inside another', () {
    expect({
      for (final e in exerciseLibrary)
        if (movementOf(e.key) == null) e.label,
    }, {
      'Back lever',
      'Cable glute extension',
      'Front lever',
      'Glute Kickback (Machine)',
      'Handstand hold',
      'Machine Hip Abduction',
      'Planche',
      'Standing Adduction (Cable)',
      'Superman',
      'Turkish Get-Up',
    });
    Movement? of(String label) =>
        movementOf(exerciseLibrary.firstWhere((e) => e.label == label).key);
    expect(of('Leg Curls (laying)'), Movement.legMachine);
    expect(of('Calf Press Using Leg Press Machine'), Movement.calfRaise);
    expect(of('Bench Press Narrow Grip'), Movement.bench); // nar-row
    expect(of('Dumbbell Split Squat'), Movement.lunge);
    expect(of('Upright Row, SZ-bar'), Movement.shrug);
    expect(of('Renegade Row'), Movement.row);
    expect(of('Bench dip'), Movement.dip); // not the bench press
    expect(of('Nordic hamstring curl'), Movement.legMachine); // not the arms
    expect(of('Muscle-up'), Movement.pullUp);
    expect(of('Hanging knee raise'), Movement.legRaise); // not lateral
    expect(of('Lying leg raise'), Movement.core); // no bar
    expect(movementOf('not_in_the_catalogue'), isNull);
  });

  group('strengthProgressRows', () {
    const name = 'strength_progress.db';
    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await LocalDb.close();
      LocalDb.dbName = name;
      await databaseFactory.deleteDatabase(
          p.join(await databaseFactory.getDatabasesPath(), name));
    });
    tearDownAll(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(
          p.join(await databaseFactory.getDatabasesPath(), name));
    });

    test('finished sessions only, oldest first, dated by the session',
        () async {
      final db = await LocalDb.instance;
      Future<void> session(String id, int day, String status) =>
          db.insert('sessions', {
            'id': id,
            'start_ts': _ts(day),
            'type': 'weight_training',
            'status': status,
            'created_at': _ts(day),
          });
      Map<String, Object?> set(int reps, {int? at, String key = 'squat'}) => {
            'exercise_key': key,
            'set_index': 1,
            'reps': reps,
            'load_kg': 100.0,
            'at_ts': at,
          };
      await session('late', 9, 'done');
      await session('early', 2, 'done');
      await session('open', 10, 'live');
      await LocalDb.saveStrengthSets('late', [set(5), set(0)]);
      await LocalDb.saveStrengthSets('early', [set(6), set(4, key: 'row')]);
      await LocalDb.saveStrengthSets('open', [set(7)]);
      // No session row: dated by the set itself, or left out without a date.
      await LocalDb.saveStrengthSets('orphan', [set(8, at: _ts(5)), set(9)]);

      final rows = await LocalDb.strengthProgressRows();
      expect([for (final r in rows) r['reps']], [6, 4, 8, 5]);
      expect(rows.first['session_ts'], _ts(2));
      expect([
        for (final r in await LocalDb.strengthProgressRows(exerciseKey: 'row'))
          r['reps']
      ], [4]);
    });
  });

  testWidgets('an exercise shows its records and every session', (t) async {
    await _pump(
        t,
        ExerciseProgressScreen('bench_press',
            loader: _rows([
              _row(1, 5, 100),
              _row(8, 5, 90),
              _row(8, 8, 90),
              _row(9, 3, 200, key: 'squat'),
            ])));
    expect(find.text('Heaviest set'), findsWidgets);
    expect(find.text('100 kg × 5'), findsWidgets);
    expect(find.text('117 kg'), findsOneWidget); // Epley, 5 × 100
    expect(find.text('90 kg × 5 · 90 kg × 8'), findsOneWidget);
    expect(find.text('1,170 kg'), findsWidgets); // 90 × 13, the volume record
    expect(find.textContaining('200 kg'), findsNothing);
    expect(find.byType(ChartFrame), findsNWidgets(2));
  });

  testWidgets('0 kg reads as bodyweight and leaves the volume a floor',
      (t) async {
    await _pump(
        t,
        ExerciseProgressScreen('bench_press',
            loader: _rows([_row(1, 5, 100), _row(8, 12, 0), _row(8, 5, 90)])));
    expect(find.text('12 reps · 90 kg × 5'), findsOneWidget);
    expect(find.textContaining('0 kg × 12'), findsNothing);
    expect(find.textContaining('the real total may be higher'), findsOneWidget);
  });

  testWidgets('a session with no load at all makes the volume a floor too',
      (t) async {
    await _pump(
        t,
        ExerciseProgressScreen('bench_press',
            loader: _rows(
                [_row(1, 5, 100), _row(8, 12, null), _row(9, 5, 90)])));
    expect(find.textContaining('the real total may be higher'), findsOneWidget);
  });

  testWidgets('one session says its volume is a floor, with no chart to say it',
      (t) async {
    await _pump(
        t,
        ExerciseProgressScreen('bench_press',
            loader: _rows([_row(8, 5, 90), _row(8, 12, null)])));
    expect(find.text('450 kg'), findsWidgets);
    expect(find.textContaining('the real total may be higher'), findsOneWidget);
  });

  testWidgets('a long history only builds the sessions on screen', (t) async {
    await _pump(
        t,
        ExerciseProgressScreen('bench_press',
            loader: _rows([
              for (var d = 1; d <= 400; d++) _row(d, 5, 100),
            ])));
    expect(find.byType(Surface).evaluate().length, lessThan(40));
  });

  group('History tab', () {
    // Opened outside the widget test, whose fake clock would never let it finish.
    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfiNoIsolate;
      await LocalDb.close();
      LocalDb.dbName = 'strength_progress_link.db';
      await databaseFactory.deleteDatabase(p.join(
          await databaseFactory.getDatabasesPath(), LocalDb.dbName));
      await LocalDb.saveStrengthSets('old', [
        {
          'exercise_key': 'squat',
          'set_index': 1,
          'reps': 5,
          'load_kg': 100.0,
          'at_ts': _ts(1),
        },
      ]);
    });
    tearDownAll(LocalDb.close);

    Future<void> openHistory(WidgetTester t) async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.ensureLoaded();
      final app = AppState.forTesting()..repo = _NoRecentWorkouts();
      addTearDown(app.dispose);
      t.view.physicalSize = const Size(1170, 6000);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider<UnitsController>(
              create: (_) => UnitsController.seed(UnitSystem.metric)),
        ],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: WorkoutScreen()),
        ),
      ));
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('History'));
      await t.pumpAndSettle();
      await t.tap(find.text('History'));
      await t.pumpAndSettle();
      // On History: the card that sits below the (empty) list.
      expect(find.text('Log a past workout'), findsOneWidget);
    }

    testWidgets('the link stays after a month without a workout', (t) async {
      await openHistory(t);
      expect(find.text('Strength progress'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    });

    group('with only the open session', () {
      setUpAll(() async {
        final db = await LocalDb.instance;
        await db.insert('sessions', {
          'id': 'old',
          'start_ts': _ts(1),
          'type': 'weight_training',
          'status': 'live',
          'created_at': _ts(1),
        });
      });
      testWidgets('there is no link to an empty screen', (t) async {
        await openHistory(t);
        expect(find.text('Strength progress'), findsNothing);
        await t.pumpWidget(const SizedBox());
      });
    });

    group('when the sets cannot be read', () {
      setUpAll(() async {
        final db = await LocalDb.instance;
        await db.execute('ALTER TABLE strength_set RENAME TO strength_gone');
      });
      testWidgets('the link stays, so the screen can retry', (t) async {
        await openHistory(t);
        expect(find.text('Strength progress'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
      });
    });
  });

  testWidgets('one session draws no chart', (t) async {
    await _pump(
        t,
        ExerciseProgressScreen('bench_press',
            loader: _rows([_row(1, 5, 100)])));
    expect(find.byType(ChartFrame), findsNothing);
    expect(find.text('100 kg × 5'), findsWidgets);
  });

  testWidgets('weight added to the body is written with a plus', (t) async {
    await _pump(
        t,
        ExerciseProgressScreen('pull_up',
            loader: _rows([_row(1, 5, 20, key: 'pull_up')])));
    expect(find.text('+20 kg × 5'), findsWidgets);
    expect(find.textContaining('1RM'), findsNothing);
  });

  testWidgets('the list opens an exercise', (t) async {
    await _pump(
        t,
        StrengthProgressScreen(
            loader: _rows([
          _row(1, 5, 100),
          _row(8, 9, null, key: 'pull_up'),
        ])));
    expect(find.text('1 session · best 9 reps'), findsOneWidget);
    await t.tap(find.text('1 session · best 100 kg × 5'));
    await t.pumpAndSettle();
    expect(find.text('Records'), findsOneWidget);
  });

  testWidgets('nothing logged and a failed read are different', (t) async {
    await _pump(t, StrengthProgressScreen(loader: _rows(const [])));
    expect(find.text('No sets logged'), findsOneWidget);
    await _pump(t, ExerciseProgressScreen('squat', loader: _rows(const [])));
    expect(find.text('No sets logged'), findsOneWidget);
    expect(t.takeException(), isNull);

    var broken = true;
    await _pump(
        t,
        StrengthProgressScreen(
            key: UniqueKey(),
            loader: ({String? exerciseKey}) async =>
                broken ? throw StateError('closed') : [_row(1, 5, 100)]));
    expect(find.text('Could not read your sets.'), findsOneWidget);
    expect(find.text('No sets logged'), findsNothing);
    broken = false;
    await t.tap(find.text('Try again'));
    await t.pump();
    await t.pump();
    expect(find.text('1 session · best 100 kg × 5'), findsOneWidget);
  });

  group('sets per muscle', () {
    test('1 for the main muscle, half for the helpers', () {
      expect(setShares(exerciseByKey('pull_up')!),
          {'back': 1, 'biceps': .5, 'core': .5});
      // wger: Glutes and Quads both direct, Hamstrings already in legs.
      expect(
          setShares(exerciseByKey('wger:e9f3446f-ca98-4bf2-817c-0dacd123cecd')!),
          {'glutes': 1, 'legs': 1});
    });

    test('every lift counts for something, forearm work aside', () {
      expect([
        for (final e in exerciseLibrary)
          if (setShares(e).isEmpty) e.label
      ], everyElement(contains('Wrist')));
      // Two of them list the biceps as a helper.
      for (final e in exerciseLibrary) {
        if (e.label.toLowerCase().contains('wrist curl')) {
          expect(setShares(e), isEmpty, reason: e.label);
        }
      }
    });

    test('only the sessions of the week', () {
      final all = strengthProgressFrom([
        _row(8, 5, 60),
        _row(9, 5, 60),
        _row(9, 5, 60),
        _row(16, 5, 60),
      ]);
      expect(weeklySets(all, DateTime(2026, 11, 9), DateTime(2026, 11, 16)),
          {'chest': 2, 'triceps': 1, 'shoulders': 1});
    });

    testWidgets('coming back in another week moves them along', (t) async {
      var now = DateTime(2026, 11, 15, 23, 50); // Sunday
      await withClock(Clock(() => now), () async {
        await _pump(t, StrengthProgressScreen(loader: _rows([_row(10, 5, 60)])));
        expect(
            find.text('1 · last week 0', findRichText: true), findsOneWidget);
        now = DateTime(2026, 11, 16, 7);
        for (final s in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          t.binding.handleAppLifecycleStateChanged(s);
        }
        await t.pump();
        expect(
            find.text('0 · last week 1', findRichText: true), findsOneWidget);
      });
    });

    testWidgets('the list opens with them, and drops an empty fortnight',
        (t) async {
      Map<String, Object?> at(DateTime d) => {
            ..._row(1, 5, 60),
            'session_ts': d.millisecondsSinceEpoch ~/ 1000,
          };
      final now = DateTime.now();
      await _pump(
          t, StrengthProgressScreen(key: UniqueKey(), loader: _rows([at(now)])));
      expect(find.text('Sets per muscle this week'), findsOneWidget);
      expect(find.text('1 · last week 0', findRichText: true), findsOneWidget);
      expect(find.text('0.5 · last week 0', findRichText: true),
          findsNWidgets(2));
      await _pump(
          t,
          StrengthProgressScreen(
              key: UniqueKey(),
              loader: _rows([at(now.subtract(const Duration(days: 30)))])));
      expect(find.text('Sets per muscle this week'), findsNothing);
    });
  });

  testWidgets('a quarter-kilo load is shown as it was logged', (t) async {
    late BuildContext c;
    await _pump(t, Builder(builder: (x) {
      c = x;
      return const SizedBox();
    }));
    expect(loadText(c, 61.25, null), '61.25 kg');
    expect(loadText(c, 61.25, UnitsController.seed(UnitSystem.metric)), '61.25 kg');
    expect(loadText(c, 62.5, UnitsController.seed(UnitSystem.metric)), '62.5 kg');
  });

  group('1RM of a lift that moves the body', () {
    Map<String, Object?> row(String key, int reps, double? kg, double? body) =>
        {..._row(1, reps, kg, key: key), 'body_kg': body};
    double? rm(Map<String, Object?> r) =>
        strengthProgressFrom([r]).single.sessions.single.oneRepMaxKg;

    test('counts the body and gives back the added weight', () {
      // (75 + 20) x (1 + 5/30) - 75
      expect(rm(row('muscle_up', 5, 20, 75)), closeTo(35.83, .01));
      expect(rm(row('bench_press', 5, 20, 75)), closeTo(23.33, .01));
    });

    test('no body weight, or only part of the body: no estimate', () {
      expect(rm(row('pull_up', 5, 20, null)), isNull);
      expect(rm(row('push_up', 5, 20, 75)), isNull);
      expect(rm(row('pull_up', 5, null, 75)), isNull);
      expect(rm(row('wger:37abbe32-2fab-4818-8355-fffcff2dc3e3', 5, 20, 75)), isNull);
      expect(
          oneRepMax(LoggedSet('dip', 5, loadKg: 0, at: DateTime(2026)),
              bodyKg: 75),
          isNull);
    });

    testWidgets('is shown as added weight, with a note', (t) async {
      await _pump(
          t,
          ExerciseProgressScreen('dip',
              loader: _rows([row('dip', 5, 20, 75)])));
      expect(find.text('+36 kg'), findsOneWidget);
      expect(find.textContaining('counts your body weight'), findsOneWidget);
    });

    testWidgets('the summary agrees, and leaves it out without a body weight',
        (t) async {
      final at = DateTime(2026, 11, 1, 18);
      ActivitySummary summary(double? bodyKg) => ActivitySummary(
          ActivityResult(activityByName('weight_training')!,
              start: at,
              duration: const Duration(minutes: 30),
              bodyKg: bodyKg,
              strength: StrengthLog([LoggedSet('dip', 5, loadKg: 20, at: at)])),
          key: ValueKey(bodyKg));
      await _pump(t, summary(75));
      expect(find.text('1RM estimate +36 kg'), findsOneWidget);
      await _pump(t, summary(null));
      expect(find.textContaining('1RM estimate'), findsNothing);
      expect(t.takeException(), isNull);
    });
  });
}

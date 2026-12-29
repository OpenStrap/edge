// Where things are now: the Log sheet reaches every way of logging, Health and
// Activity have the tabs they should, and a spotted workout shows as a dot
// until it is answered.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/screens/calm_breathing.dart';
import 'package:openstrap_edge/ui2/screens/health_screen.dart';
import 'package:openstrap_edge/ui2/screens/log_sheet.dart';
import 'package:openstrap_edge/ui2/screens/log_workout.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/live_guide_harness.dart' show GuideFakeRepo;

Future<AppState> _pump(WidgetTester t, Widget home,
    {bool pending = true, double scale = 1}) async {
  SharedPreferences.setMockInitialValues({});
  await Prefs.reload();
  t.view.physicalSize = const Size(390, 1600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final app = AppState.forTesting()
    ..repo = GuideFakeRepo(withPending: pending, singlePending: true);
  addTearDown(app.dispose);
  await t.pumpWidget(MultiProvider(
    providers: [
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<UnitsController>(
          create: (_) => UnitsController.seed(UnitSystem.metric)),
      ChangeNotifierProvider<ThemeController>.value(
          value: ThemeController.seed(AppThemeChoice.light, Brightness.light)),
    ],
    child: MaterialApp(
      theme: buildTheme(Brightness.light),
      builder: (c, child) => MediaQuery(
          data: MediaQuery.of(c)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!),
      home: Scaffold(body: home),
    ),
  ));
  await t.pumpAndSettle();
  return app;
}

Widget get _door =>
    Builder(builder: (c) => SingleChildScrollView(child: logRow(c)));

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    await LocalDb.close();
    LocalDb.dbName = 'layout_access_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.instance;
  });
  tearDownAll(LocalDb.close);

  testWidgets('the sheet closes, then opens what was tapped', (t) async {
    await _pump(t, _door);
    await t.tap(find.text('Log'));
    await t.pumpAndSettle();
    for (final s in [
      'Food', 'Water, 250 ml', 'Journal and mood', 'Medication', 'Habits', //
      'Past workout', 'Workout', 'Breathe', 'Focus timer', 'Stopwatch',
      'Going to bed',
    ]) {
      expect(find.text(s), findsOneWidget, reason: s);
    }
    await t.tap(find.text('Breathe'));
    await t.pumpAndSettle();
    expect(find.byType(LogSheet), findsNothing);
    expect(find.byType(CalmBreathing), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('water adds one step to today', (t) async {
    final app = await _pump(t, _door);
    app.repo = _Water();
    await t.tap(find.text('Log'));
    await t.pumpAndSettle();
    await t.tap(find.text('Water, 250 ml'));
    await t.pumpAndSettle();
    expect((app.repo! as _Water).ml, 250);
    expect(find.text('250 ml of water added'), findsOneWidget);
  });

  testWidgets('a spotted workout is a dot and words, and waits on the log '
      'screen', (t) async {
    await _pump(t, _door);
    expect(find.text('1 to review'), findsOneWidget);
    expect(find.byType(ReviewDot), findsOneWidget);
    await t.tap(find.text('Log'));
    await t.pumpAndSettle();
    await t.tap(find.text('Past workout'));
    await t.pumpAndSettle();
    expect(find.byType(LogWorkout), findsOneWidget);
    expect(find.text('Spotted by your band'), findsOneWidget);
    expect(find.text('Not a workout'), findsOneWidget);
    expect(find.text('Or enter it yourself'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('nothing waiting: no dot, and the log screen is only the form',
      (t) async {
    await _pump(t, const LogWorkout(), pending: false);
    expect(find.byType(ReviewDot), findsNothing);
    expect(find.text('Spotted by your band'), findsNothing);
    expect(find.text('Or enter it yourself'), findsNothing);
  });

  testWidgets('Health has three tabs, Activity two', (t) async {
    await _pump(t, const HealthScreen(data: HealthData()));
    expect(t.widget<SubTabs>(find.byType(SubTabs)).items,
        ['Overview', 'All measures', 'Labs']);
    for (final s in ['Your day', 'Tools', 'Stay awake', 'What changed']) {
      expect(find.textContaining(s), findsWidgets, reason: s);
    }
    await _pump(t, const WorkoutScreen());
    expect(t.widget<SubTabs>(find.byType(SubTabs)).items,
        ['For you', 'History']);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('the sheet lays out at every text size', (t) async {
    for (final s in [1.0, 1.3, 2.0, 3.1]) {
      await _pump(t, _door, scale: s);
      await t.tap(find.text('Log'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull, reason: '$s');
      await t.pumpWidget(const SizedBox());
    }
  });
}

class _Water extends GuideFakeRepo {
  double? ml;
  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(String date) async =>
      const {};
  @override
  Future<void> postJournalMetrics(
      String date, Map<String, JournalMetricValue> metrics) async {
    ml = metrics['water_ml']?.value;
  }
}

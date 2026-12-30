// History and training cards say what they are hiding.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/screens/metric_detail.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _OldHistoryRepo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getProfile() async => {'weight_kg': 70.0};
  @override
  Future<Map<String, dynamic>> getInsights() async => {
        'stale': {'kind': 'algo_version'}
      };
  @override
  Future<Map<String, dynamic>> getRecords() async => {'workouts_tracked': 3};
  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      {'points': []};
  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async =>
      {'workouts': []};
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    await LocalDb.close();
    LocalDb.dbName = 'ui2_sweep_g48_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    await LocalDb.instance;
  });
  tearDownAll(() async => LocalDb.close());

  testWidgets('old sessions and a rebuild are not reported as no history',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = AppState.forTesting()..repo = _OldHistoryRepo();
    addTearDown(app.dispose);
    final l = lookupAppLocalizations(const Locale('en'));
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
    expect(find.text(l.homeInsightsRebuildingTitle), findsOneWidget);
    expect(find.text(l.workoutNoLoadTitle), findsNothing);

    await t.ensureVisible(find.text(l.workoutTabHistory));
    await t.pumpAndSettle();
    await t.tap(find.text(l.workoutTabHistory));
    await t.pumpAndSettle();
    expect(find.text(l.workoutLogPastFix), findsOneWidget,
        reason: 'History is open');
    expect(find.text(l.workoutNoSessionsTitle), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('one range tab: no pointer to wider ranges above', (t) async {
    t.view.physicalSize = const Size(390 * 3, 1600 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final now = DateTime.now();
    final yesterday = DateTime(now.year, now.month, now.day - 1, 12);
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(
        body: MetricDetail('resting_hr',
            data: MetricData(daysAvailable: 3, series: [
              (t: yesterday.millisecondsSinceEpoch ~/ 1000, v: 54.0),
            ])),
      ),
    ));
    await t.pumpAndSettle();
    expect(find.text('Nothing recorded today'), findsOneWidget);
    expect(find.textContaining('ranges above'), findsNothing);
  });
}

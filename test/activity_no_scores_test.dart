// Vitals only on the rest of the Activity tab: no strain on History (the
// Weekly load tile becomes the week's zone minutes, rows lose their strain),
// none in a session's stats, and the log-a-workout screens say "measured"
// rather than "scored". Off, each is as before.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/locale_controller.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/screens/log_workout.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/scrub_surface_laws.dart';

/// One band session today with strain 12.3, and 10/20/30/4/1 zone minutes
/// on every day of the week.
class _Repo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getProfile() async => {};
  @override
  Future<Map<String, dynamic>> getInsights() async => {};
  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from,
          int? to,
          Set<String> signals = const {},
          Set<String> extra = const {}}) async =>
      {'points': const []};
  @override
  Future<List<int>?> getDayZoneMinutes(String date) async => [10, 20, 30, 4, 1];
  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async => {
        'workouts': [
          {
            'id': 's1',
            'type': 'Running',
            'start_ts': DateTime.now()
                    .subtract(const Duration(minutes: 90))
                    .millisecondsSinceEpoch ~/
                1000,
            'duration_min': 40,
            'strain': 12.3,
          },
        ],
      };
  @override
  Future<Map<String, dynamic>> getRecords() async => {};
}

Future<void> _history(WidgetTester t) async {
  phone(t, 390, 1600);
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  app.repo = _Repo();
  await t.pumpWidget(scaledApp(
      1,
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider<LocaleController>.value(
              value: LocaleController.seed(null)),
          ChangeNotifierProvider<UnitsController>.value(
              value: UnitsController.seed(UnitSystem.metric)),
        ],
        child: const Scaffold(body: WorkoutScreen()),
      )));
  await t.pumpAndSettle();
  await t.ensureVisible(find.text('History'));
  await t.pumpAndSettle();
  await t.tap(find.text('History'), warnIfMissed: true);
  await t.pumpAndSettle();
}

Future<void> _logWorkout(WidgetTester t) async {
  t.view.physicalSize = const Size(390 * 3, 2400 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: LogWorkout(now: DateTime(2026, 8, 19, 21))));
  await t.pumpAndSettle();
}

ActivityResult _run() => ActivityResult(allActivities.first,
    start: DateTime.utc(2026, 7, 14, 17, 40),
    duration: const Duration(minutes: 45),
    strain: 9.4);

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  group('Vitals only on', () {
    setUp(() => VitalsOnlyMode.instance.set(true));
    tearDown(() => VitalsOnlyMode.instance.set(false));

    testWidgets('History: zone minutes tile, no weekly load, no row strain',
        (t) async {
      await _history(t);
      expect(find.text('Weekly load'), findsNothing);
      expect(find.text('Zone min, 7 days'), findsOneWidget);
      expect(find.text('${65 * 7}'), findsOneWidget);
      expect(find.text('12.3'), findsNothing);
      expect(find.text('strain'), findsNothing);
    });

    test('session stats have no Strain row', () {
      final names = [for (final s in sessionStats(_run(), null)) s.$1];
      expect(names, isNot(contains('Strain')));
    });

    testWidgets('Log a past workout says measured, not scored', (t) async {
      await _logWorkout(t);
      expect(find.text('Measured from what the band recorded'), findsOneWidget);
      expect(find.text('Scored from what the band recorded'), findsNothing);
      expect(find.textContaining('Strain'), findsNothing);
    });
  });

  group('Vitals only off', () {
    testWidgets('History keeps weekly load and the row strain', (t) async {
      await _history(t);
      expect(find.text('Weekly load'), findsOneWidget);
      expect(find.text('Zone min, 7 days'), findsNothing);
      expect(find.text('12.3'), findsWidgets);
    });

    test('session stats keep Strain', () {
      final names = [for (final s in sessionStats(_run(), null)) s.$1];
      expect(names, contains('Strain'));
    });

    testWidgets('Log a past workout keeps its wording', (t) async {
      await _logWorkout(t);
      expect(find.text('Scored from what the band recorded'), findsOneWidget);
    });
  });
}

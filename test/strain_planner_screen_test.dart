import 'dart:io';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/compute/strain_duration.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart';
import 'package:provider/provider.dart';
import 'package:openstrap_edge/ui2/activity/strain_planner.dart';
import 'package:openstrap_edge/ui2/ui2.dart' show buildTheme;
import 'package:shared_preferences/shared_preferences.dart';

class _PlannerApp extends AppState {
  _PlannerApp() : super.forTesting();

  @override
  bool deriving = false;
  @override
  bool derivePending = false;

  void analysis({bool pending = false, bool running = false}) {
    deriving = running;
    derivePending = pending;
    notifyListeners();
  }
}

class _Repo extends LocalRepository {
  Map<String, dynamic> reading = {};
  final requests = <String>[];
  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async => {
    'workouts': [],
  };
  @override
  Future<List<int>?> getDayZoneMinutes(String date) async => null;

  @override
  Future<Map<String, dynamic>> getStrainPlanner(String date) async {
    requests.add(date);
    if (date != todayLabel(clock.now())) return const {};
    if (reading['fail'] == true) throw StateError('test read failure');
    return reading;
  }

  @override
  Future<Map<String, dynamic>> getInsights() async => {
    'load': {
      'value': {'ctl': 36, 'atl': 42, 'tsb': -6},
    },
  };
}

Widget activity(AppState app) => MultiProvider(
  providers: [
    ChangeNotifierProvider<AppState>.value(value: app),
    ChangeNotifierProvider<UnitsController>(
      create: (_) => UnitsController.seed(UnitSystem.metric),
    ),
  ],
  child: const Scaffold(body: WorkoutScreen()),
);

Map<String, dynamic> sample(DateTime now) {
  final hr = <double>[
    ...List.filled(85, 77.0),
    ...List.filled(14, 129.0),
    ...List.filled(110, 86.0),
    ...List.filled(23, 116.0),
    ...List.filled(75, 78.0),
  ];
  const zones = [96.0, 115.0, 134.0, 153.0, 172.0];
  final curve = ana.strainCurveFromSeries(
    hr,
    restingHr: 55,
    maxHr: 191,
    quietHrr: .2,
    sex: ana.Sex.male,
  )!;
  final raw = strainBasis(
    observed: hr,
    restingHr: 55,
    maxHr: 191,
    quietHrr: .2,
    sex: ana.Sex.male,
    lower: zones,
    asOf: now.millisecondsSinceEpoch ~/ 1000,
    settled: true,
  )!;
  final load = ana
      .netTrimpAboveQuiet(
        hr,
        restingHr: 55,
        maxHr: 191,
        quietHrr: .2,
        sex: ana.Sex.male,
      )!
      .net;
  return {
    'strain': curve.last,
    'strain_basis': raw,
    'strain_net': load,
    'strain_goal': const {'low': 10, 'high': 12},
  };
}

StrainBasis basis(Map<String, dynamic> data) =>
    StrainBasis.read(data['strain_basis'], data['strain_net'], data['strain'])!;

Future<void> loadFonts() async {
  for (final family in ['Manrope', '.SF Pro Text']) {
    final loader = FontLoader(family);
    for (final weight in [400, 500, 600, 700, 800]) {
      loader.addFont(
        rootBundle.load('assets/fonts/Manrope/Manrope-$weight.ttf'),
      );
    }
    await loader.load();
  }
  await (FontLoader('packages/lucide_icons_flutter/Lucide')..addFont(
        rootBundle.load('packages/lucide_icons_flutter/assets/lucide.ttf'),
      ))
      .load();
}

// Opt-in local previews of the actual screen, using synthetic data only.
Future<void> capture(WidgetTester t, GlobalKey key, String name) async {
  if (!const bool.fromEnvironment('PLANNER_PREVIEW')) return;
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await t.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    await File(
      'build/strain-$name.png',
    ).writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadFonts);
  testWidgets('an unavailable planner loads the new day without a revision', (
    t,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final repo = _Repo();
    final app = _PlannerApp()..repo = repo;
    addTearDown(app.dispose);
    var now = DateTime(2026, 12, 31, 23, 59, 45);
    await withClock(Clock(() => now), () async {
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: ChangeNotifierProvider<AppState>.value(
            value: app,
            child: const Scaffold(
              body: SingleChildScrollView(child: ActivityStrainPlanner()),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(repo.requests, ['2026-12-31']);
      expect(find.textContaining('Estimates will appear'), findsOneWidget);
      now = DateTime(2027, 1, 1);
      repo.reading = sample(now);
      await t.pump(const Duration(seconds: 15));
      await t.pumpAndSettle();
      expect(repo.requests, ['2026-12-31', '2027-01-01']);
      expect(find.byType(StrainPlanner), findsOneWidget);
      await t.pump(const Duration(minutes: 1));
      expect(repo.requests, hasLength(2));
      await t.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('narrow phone with large text keeps the target controls usable', (
    t,
  ) async {
    SharedPreferences.setMockInitialValues({});
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 640);
    addTearDown(t.view.reset);
    final data = sample(clock.now());
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: MediaQuery(
          data: MediaQueryData.fromView(
            t.view,
          ).copyWith(textScaler: TextScaler.linear(1.6)),
          child: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: StrainPlanner(
                basis: basis(data),
                goal: data['strain_goal'],
              ),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Strain target up'));
    await t.pumpAndSettle();
    expect(t.widget<Slider>(find.byType(Slider)).value, 11.1);
    await t.ensureVisible(find.text('Use coach target'));
    await t.tap(find.text('Use coach target'));
    await t.pumpAndSettle();
    expect(t.widget<Slider>(find.byType(Slider)).value, 11);
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final mode in Brightness.values) {
    testWidgets('Activity For you controls in ${mode.name} mode', (t) async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.reload();
      final key = GlobalKey();
      final repo = _Repo();
      final app = _PlannerApp()..repo = repo;
      addTearDown(app.dispose);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(390, 844);
      addTearDown(t.view.reset);
      final data = sample(clock.now());
      repo.reading = data;
      await t.pumpWidget(
        RepaintBoundary(
          key: key,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildTheme(mode),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: activity(app),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.drag(find.byType(ListView).first, const Offset(0, -490));
      await t.pumpAndSettle();
      expect(repo.requests, isNotEmpty);
      expect(repo.requests, everyElement(todayLabel(clock.now())));
      final planner = find.byType(StrainPlanner);
      expect(
        t.getTopLeft(planner).dy,
        greaterThan(t.getTopLeft(find.text('Training load')).dy),
      );
      final slider = find.byType(Slider);
      double target() => t.widget<Slider>(slider).value;
      void checkMinutes() {
        final now = clock.now();
        final remaining = DateTime(
          now.year,
          now.month,
          now.day + 1,
        ).difference(now).inMinutes;
        final options = basis(data).options(target(), remaining);
        final labels = find
            .descendant(of: planner, matching: find.byType(Text))
            .evaluate()
            .map((e) => (e.widget as Text).data)
            .toList();
        for (final option in options) {
          expect(labels, contains('${option.bpm} bpm'));
          expect(
            labels,
            contains(
              option.minutes == null ? 'Beyond today' : '${option.minutes} min',
            ),
          );
        }
      }

      expect(target(), 11);
      checkMinutes();
      await Scrollable.ensureVisible(t.element(planner), alignment: .17);
      await t.pumpAndSettle();
      await capture(t, key, mode.name);
      await t.tap(find.byTooltip('Strain target up'));
      await t.pumpAndSettle();
      expect(target(), 11.1);
      await t.tap(find.byTooltip('Strain target down'));
      await t.pumpAndSettle();
      expect(target(), 11);
      await t.drag(slider, const Offset(28, 0));
      await t.pumpAndSettle();
      expect(target(), greaterThan(11));
      checkMinutes();
      await capture(t, key, '${mode.name}-edited');
      await t.tap(find.text('Use coach target'));
      await t.pumpAndSettle();
      expect(target(), 11);
      await t.drag(slider, const Offset(-180, 0));
      await t.pumpAndSettle();
      expect(find.text('Strain target met'), findsOneWidget);
      await capture(t, key, '${mode.name}-met');
      for (final (reading, reason) in [
        ({'strain': 5.0}, 'Re-analyze everything'),
        (
          {'strain': 5.0, 'planner_no_zones': true},
          'Heart rate zones are missing',
        ),
        ({...data, 'strain_net': -1}, 'don’t match'),
        ({'note': 'need_baseline:have=1,need=3'}, '2 more days'),
      ]) {
        repo.reading = reading;
        app.bumpInsights();
        await t.pumpAndSettle();
        expect(slider, findsNothing);
        expect(find.textContaining(reason), findsOneWidget);
      }
      repo.reading = {'fail': true};
      app.bumpInsights();
      app.bumpInsights();
      await t.pumpAndSettle();
      expect(find.text('Today’s strain couldn’t be loaded.'), findsOneWidget);
      repo.reading = {};
      app.bumpInsights();
      await t.pumpAndSettle();
      expect(slider, findsNothing);
      expect(find.textContaining('Estimates will appear'), findsOneWidget);
      await capture(t, key, '${mode.name}-waiting');
      repo.reading = data;
      app.bumpInsights();
      await t.pumpAndSettle();
      expect(planner, findsOneWidget);
      final zero = {
        ...data,
        'strain': 0.0,
        'strain_net': 0.0,
        'strain_basis': {
          ...data['strain_basis'] as Map,
          'exercise': 0.0,
          'living': 0.0,
        },
      };
      repo.reading = zero;
      app.analysis(pending: true);
      app.bumpInsights();
      await t.pumpAndSettle();
      expect(slider, findsNothing);
      expect(find.textContaining('still being calculated'), findsOneWidget);
      app.analysis(running: true);
      await t.pumpAndSettle();
      expect(planner, findsNothing);
      repo.reading = data;
      app.analysis();
      await t.pumpAndSettle();
      expect(t.widget<StrainPlanner>(planner).basis.current, data['strain']);
      repo.reading = zero;
      app.bumpInsights();
      await t.pumpAndSettle();
      expect(t.widget<StrainPlanner>(planner).basis.current, 0);
      VitalsOnlyMode.instance.set(true);
      addTearDown(() => VitalsOnlyMode.instance.set(false));
      await t.pumpAndSettle();
      expect(find.byType(ActivityStrainPlanner), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}

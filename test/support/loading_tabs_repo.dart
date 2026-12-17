import 'dart:async';
import 'package:openstrap_edge/l10n/app_localizations.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';

final loadingToday = todayLabel();
final loadingYesterday = dayLabelOf(
  DateTime.now().subtract(const Duration(days: 1)),
);
final loadingOlder = dayLabelOf(
  DateTime.now().subtract(const Duration(days: 2)),
);

// Repository is the boundary: production loaders still assemble all screen data.
// Each queued gate is consumed by one actual read; unqueued reads settle normally.
class LoadingTabsRepo extends LocalRepository {
  final reads = <String>[];
  final gates = <String, List<Completer<Map<String, dynamic>>>>{};
  bool empty = false;
  Completer<Map<String, dynamic>> hold(String key) {
    final gate = Completer<Map<String, dynamic>>();
    gates.putIfAbsent(key, () => []).add(gate);
    return gate;
  }

  Future<Map<String, dynamic>> read(String key, Map<String, dynamic> normal) {
    reads.add(key);
    final queue = gates[key];
    if (queue != null && queue.isNotEmpty) return queue.removeAt(0).future;
    return Future.value(empty ? <String, dynamic>{} : normal);
  }

  Map<String, dynamic> today([int readiness = 73]) => {
    'status': {'today_day': loadingToday},
    'daily': {
      'readiness': {'value': readiness, 'confidence': .8, 'tier': 'HIGH'},
      'resting_hr': {'value': 51, 'confidence': .8, 'tier': 'HIGH'},
      'strain': {'value': 6.2, 'confidence': .8, 'tier': 'ESTIMATE'},
      'steps': {'value': 1234, 'confidence': .8, 'tier': 'ESTIMATE'},
    },
  };
  Map<String, dynamic> night([int minutes = 437]) => {
    'has_sleep': true,
    'duration_min': minutes,
  };
  @override
  Future<Map<String, dynamic>> getToday() => read('today', today());
  @override
  Future<Map<String, dynamic>> getProfile() async => {'name': 'Alex'};
  @override
  Future<Map<String, dynamic>> getInsights() async => {};
  @override
  Future<List<String>> availableDays() async => [
    loadingToday,
    loadingYesterday,
    loadingOlder,
  ];
  @override
  Future<Map<String, dynamic>> getDayOverview(String date) => read(
    'home:$date',
    {'readiness': date == loadingYesterday ? 41 : 29, 'resting_hr': 59},
  );
  @override
  Future<Map<String, dynamic>> getDayStrain(String date) async => {
    'strain': 9.8,
    'steps': 2678,
  };
  @override
  Future<Map<String, dynamic>> getDaySleepV2(String date) =>
      read('sleep:$date', night(date == loadingYesterday ? 437 : 281));
  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async => {};
  @override
  Future<List<Map<String, Object?>>> getDeviceNights(String date) async => [];
  @override
  Future<Map<String, dynamic>> getChart(
    String metric, {
    int? from,
    int? to,
    Set<String> signals = const {},
  }) async => {};
  @override
  Future<List<Map<String, dynamic>>> sleepWindows({
    int days = 60,
    String? before,
  }) async => [];
}

// Only the substrate correction capability probe is substituted. It does not
// participate in reading the displayed night or owning any request.
class LoadingTabsApp extends AppState {
  LoadingTabsApp() : super.forTesting();
  @override
  Future<bool> sleepCorrectable(
    String date, {
    String sleepSource = 'auto',
    int? onsetSec,
  }) async => true;
}

Future<void> loadingFrames(WidgetTester t) async {
  for (var i = 0; i < 12; i++) {
    await t.pump(const Duration(milliseconds: 20));
  }
}

Future<LoadingTabsApp> mountLoadingTab(
  WidgetTester t,
  LoadingTabsRepo repo,
  Widget screen, {
  LoadingTabsApp? providedApp,
  Locale? locale,
}) async {
  t.view.physicalSize = const Size(1200, 4200);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  final app = (providedApp ?? LoadingTabsApp())..repo = repo;
  addTearDown(app.dispose);
  await t.pumpWidget(
    ChangeNotifierProvider<ThemeController>(
      create: (_) =>
          ThemeController.seed(AppThemeChoice.light, Brightness.light),
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: locale == null
            ? null
            : AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildTheme(Brightness.light),
        home: ChangeNotifierProvider<AppState>.value(
          value: app,
          child: RepaintBoundary(
            key: const ValueKey('loading-tab-capture'),
            child: Scaffold(body: screen),
          ),
        ),
      ),
    ),
  );
  await loadingFrames(t);
  return app;
}

void selectLoadingDay(WidgetTester t, String day) =>
    t.widget<DayNav>(find.byType(DayNav)).onDay(day);

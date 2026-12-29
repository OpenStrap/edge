import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/activity/zones.dart';
import 'package:openstrap_edge/ui2/screens/beats.dart';
import 'package:openstrap_edge/ui2/screens/circadian_detail.dart';
import 'package:openstrap_edge/ui2/screens/compare_days.dart';
import 'package:openstrap_edge/ui2/screens/custom_chart.dart';
import 'package:openstrap_edge/ui2/screens/cycle_screen.dart';
import 'package:openstrap_edge/ui2/screens/day_steps.dart';
import 'package:openstrap_edge/ui2/screens/day_timeline.dart';
import 'package:openstrap_edge/ui2/screens/detail_load.dart';
import 'package:openstrap_edge/ui2/screens/health_screen.dart';
import 'package:openstrap_edge/ui2/screens/investigate.dart';
import 'package:openstrap_edge/ui2/screens/metric_detail.dart';
import 'package:openstrap_edge/ui2/screens/naps.dart';
import 'package:openstrap_edge/ui2/screens/readiness_detail.dart';
import 'package:openstrap_edge/ui2/screens/what_changed.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';
import 'package:path/path.dart' as p;

class _Held extends LocalRepository implements CustomChartSource {
  @override
  Future<Map<String, int>> counts(List<String> keys) => _read();

  @override
  Future<Map<String, double>> series(String key, String from) => _read();

  final gate = Completer<void>();
  int reads = 0;

  Future<Never> _read() async {
    reads++;
    await gate.future;
    throw StateError('database locked');
  }

  @override
  Future<List<String>> availableDays() => _read();

  @override
  Future<Map<String, dynamic>> getToday() => _read();

  @override
  Future<Map<String, dynamic>> getZones() => _read();

  @override
  Future<Map<String, dynamic>> getInsights() => _read();

  @override
  Future<Map<String, dynamic>> getChart(
    String metric, {
    int? from,
    int? to,
    Set<String> signals = const {},
  }) => _read();
  // The spotted list on Naps loads on its own.
  @override
  Future<List<ActivitySuggestion>> pendingActivities() async => const [];
}

void main() {
  // The Health tab's blood pressure card reads the local database directly,
  // not through the held repo: without one it fails at once and offers a retry,
  // which this file means to assert against.
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_detail_loading_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  for (final screen in const <Widget>[
    Beats(),
    DayStepsDetail(),
    Investigate('hrv'),
    WhatChangedScreen(),
    ReadinessDetail(),
    CircadianDetail(),
    ZonesDetail(),
    MetricDetail('hrv'),
    NapsScreen(),
    DayTimelineScreen(),
    CompareDays(),
    CustomChartScreen(),
    CycleTab(),
    HealthScreen(),
  ]) {
    // why: an unread history must not announce absence or offer a retry.
    // catches: skipping the mask or leaving it over a failed read.
    testWidgets(
      '${screen.runtimeType} announces loading until retry is possible',
      (t) async {
        SharedPreferences.setMockInitialValues({});
        final repo = _Held();
        final app = AppState.forTesting()..repo = repo;
        addTearDown(app.dispose);
        await t.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.light),
            home: ChangeNotifierProvider<AppState>.value(
              value: app,
              child: Scaffold(
                body: switch (screen) {
                  CustomChartScreen() => CustomChartScreen(source: repo),
                  CycleTab() => CycleTab(loader: repo._read),
                  _ => screen,
                },
              ),
            ),
          ),
        );
        await t.pump(const Duration(seconds: 1));
        // Health's Overview is two reads: the night's and the day's.
        expect(repo.reads, screen is HealthScreen ? 2 : 1);
        expect(find.bySemanticsLabel('Loading'), findsOneWidget);
        expect(find.text('Try again'), findsNothing);
        repo.gate.complete();
        await t.pumpAndSettle();
        expect(find.bySemanticsLabel('Loading'), findsNothing);
        expect(find.text('Try again').hitTestable(), findsOneWidget);
      },
    );
  }

  // why: CodeRabbit on #1212/#1213: the held findings card drew a down arrow
  // per placeholder row; the painter keeps icons, so a direction showed
  // before any finding existed.
  // catches: a placeholder finding that carries a direction glyph.
  testWidgets('What changed shows no direction while its read is held',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    final repo = _Held();
    final app = AppState.forTesting()..repo = repo;
    addTearDown(app.dispose);
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ChangeNotifierProvider<AppState>.value(
          value: app,
          child: const WhatChangedScreen(),
        ),
      ),
    );
    await t.pump(const Duration(seconds: 1));
    expect(find.bySemanticsLabel('Loading'), findsOneWidget);
    expect(find.byType(SweepFindingRow), findsWidgets);
    expect(find.byIcon(LucideIcons.arrowDown), findsNothing);
    expect(find.byIcon(LucideIcons.arrowUp), findsNothing);
    repo.gate.complete();
    await t.pumpAndSettle();
  });

  group('refresh outcome', () {
    final about = About.undated('k');
    About same(int _) => about;

    test('a read that publishes is loaded', () async {
      final m = DetailLoad<int>('k');
      addTearDown(m.dispose);
      expect(await m.refresh(about, LoadCause.initial, () async => 1, same),
          isA<RefreshLoaded>());
      expect(m.last, 1);
    });

    test('a read replaced by a newer one is superseded', () async {
      final m = DetailLoad<int>('k');
      addTearDown(m.dispose);
      final gate = Completer<int>();
      final first = m.refresh(about, LoadCause.initial, () => gate.future, same);
      final second = m.refresh(about, LoadCause.retry, () async => 2, same);
      gate.complete(1);
      expect(await first, isA<RefreshSuperseded>());
      expect(await second, isA<RefreshLoaded>());
      expect(m.last, 2);
    });

    test('a read that throws is failed and publishes the failure', () async {
      final m = DetailLoad<int>('k');
      addTearDown(m.dispose);
      expect(
          await m.refresh(about, LoadCause.initial,
              () async => throw StateError('read failed'), same),
          isA<RefreshFailed>());
      expect(m.section('k'), isA<SectionFailed<int>>());
    });

    // why: CodeRabbit on #1214: a Cycle delete that finished after its tab
    // closed refreshed the disposed model and hit the used-after-dispose
    // assertion.
    // catches: running a read on a model whose screen is gone.
    test('a refresh on a disposed model is superseded and reads nothing', () async {
      final m = DetailLoad<int>('k');
      m.dispose();
      var reads = 0;
      expect(
          await m.refresh(about, LoadCause.background, () async => ++reads, same),
          isA<RefreshSuperseded>());
      expect(reads, 0);
    });

    test('a read that lands after dispose is superseded', () async {
      final m = DetailLoad<int>('k');
      final gate = Completer<int>();
      final read = m.refresh(about, LoadCause.initial, () => gate.future, same);
      m.dispose();
      gate.complete(1);
      expect(await read, isA<RefreshSuperseded>());
    });
  });
}

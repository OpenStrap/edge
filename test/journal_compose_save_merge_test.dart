// Saving the journal compose screen used to write back the snapshot it read
// when it opened. postJournalMetrics/postJournal REPLACE the day, so a glass of
// water or a moment tag logged from the strap while the screen was open was
// put back to the old value on Save.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/journal_compose.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _Repo extends LocalRepository {
  Map<String, JournalMetricValue> metrics = {
    'water_ml': const JournalMetricValue(500),
  };
  List<String> tags = ['gym'];

  @override
  Future<List<JournalFieldSpec>> getJournalFields() async => const [];
  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(String date) async {
    asked.add(date);
    return {...metrics};
  }

  final asked = <String>[];
  @override
  Future<void> postJournalMetrics(
    String date,
    Map<String, JournalMetricValue> values,
  ) async =>
      metrics = {...values};
  @override
  Future<List<Map<String, dynamic>>> getJournal({String range = '30d'}) async =>
      [
        {'date': '2026-09-01', 'tags': [...tags], 'note': ''},
      ];
  @override
  Future<void> postJournal(String date, List<String> t, String note) async =>
      tags = [...t];
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('save keeps a strap-logged glass and tag', (t) async {
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);

    final app = AppState.forTesting();
    final repo = _Repo();
    app.repo = repo;
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: ChangeNotifierProvider<AppState>.value(
        value: app,
        child: const Scaffold(body: JournalCompose(date: '2026-09-01')),
      ),
    ));
    await t.pumpAndSettle();

    // The double-tap lands while the screen is open.
    repo.metrics['water_ml'] = const JournalMetricValue(750);
    repo.tags.add('moment 21:04');

    await t.tap(find.text('Save').first);
    await t.pumpAndSettle();

    expect(repo.metrics['water_ml']?.value, 750);
    expect(repo.tags, containsAll(['gym', 'moment 21:04']));
  });

  testWidgets('intake is read from the calendar day, not the log day',
      (t) async {
    await Prefs.reload();
    Prefs.logDayRolloverMax = 1440;
    addTearDown(() => Prefs.logDayRolloverMax = 360);
    Prefs.setInt(Prefs.logDayRolloverMin, 1440);
    final app = AppState.forTesting();
    final repo = _Repo();
    app.repo = repo;
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: ChangeNotifierProvider<AppState>.value(
        value: app,
        child: const Scaffold(body: JournalCompose()),
      ),
    ));
    await t.pumpAndSettle();
    expect(repo.asked, contains(dayLabelOf(DateTime.now())));
    expect(repo.asked.toSet().length, 2);
  });

  for (final split in [true, false]) {
    testWidgets('save writes ${split ? 'intake and the rest to their own days' : 'everything to one day'}',
        (t) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await Prefs.reload();
      Prefs.logDayRolloverMax = 1440;
      addTearDown(() => Prefs.logDayRolloverMax = 360);
      Prefs.setInt(Prefs.logDayRolloverMin, split ? 1440 : 0);
      final app = AppState.forTesting();
      final repo = _SpecRepo();
      app.repo = repo;
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ChangeNotifierProvider<AppState>.value(
          value: app,
          child: const Scaffold(body: JournalCompose()),
        ),
      ));
      await t.pumpAndSettle();
      // first row is water_ml, second is sleep_h
      await t.tap(find.byIcon(LucideIcons.plus).at(0));
      await t.tap(find.byIcon(LucideIcons.plus).at(1));
      await t.tap(find.text('Save').first);
      await t.pumpAndSettle();

      final today = dayLabelOf(DateTime.now());
      expect(repo.posted.keys.toSet(), split ? hasLength(2) : hasLength(1));
      if (split) {
        expect(repo.posted[today]!.keys, ['water_ml']);
        final other = repo.posted.keys.firstWhere((d) => d != today);
        expect(repo.posted[other]!.keys, ['sleep_h']);
      } else {
        expect(repo.posted[today]!.keys.toSet(), {'water_ml', 'sleep_h'});
      }
    });
  }

  testWidgets('a dose stepped back to zero drops its time', (t) async {
    final repo = _StepRepo();
    await _open(t, repo);
    await t.tap(find.byIcon(LucideIcons.minus).at(0));
    await t.tap(find.text('Save').first);
    await t.pumpAndSettle();
    expect(repo.metrics['caffeine_mg'], const JournalMetricValue(0));
  });

  testWidgets('a rating stepped below 1 is cleared, a habit logs zero',
      (t) async {
    final repo = _StepRepo();
    await _open(t, repo);
    await t.tap(find.byIcon(LucideIcons.minus).at(1));
    await t.tap(find.byIcon(LucideIcons.minus).at(2));
    await t.tap(find.text('Save').first);
    await t.pumpAndSettle();
    expect(repo.metrics.containsKey('stress'), isFalse);
    expect(repo.metrics['habit']?.value, 0);
  });

  testWidgets('back during a save leaves the screen underneath', (t) async {
    final repo = _StepRepo()..gate = Completer<void>();
    await _open(t, repo);
    await t.tap(find.text('Save').first);
    await t.pump();
    await t.binding.handlePopRoute();
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    // Still mounted: the exit transition is running when the write lands.
    expect(find.byType(JournalCompose), findsOneWidget);
    repo.gate!.complete();
    await t.pumpAndSettle();
    expect(repo.saved, isTrue);
    expect(find.byType(JournalCompose), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });
}

/// Pushes the editor over a root screen, as the app does.
Future<void> _open(WidgetTester t, _Repo repo) async {
  t.view.physicalSize = const Size(390 * 3, 2400 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  final app = AppState.forTesting();
  app.repo = repo;
  await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
    value: app,
    child: MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () => Navigator.of(c).push(MaterialPageRoute<void>(
              builder: (_) =>
                  const Scaffold(body: JournalCompose(date: '2026-09-01')))),
          child: const Text('open'),
        ),
      ),
    ),
  ));
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
}

class _StepRepo extends _Repo {
  _StepRepo() {
    metrics = {
      'caffeine_mg': const JournalMetricValue(40, atMinuteOfDay: 1260),
      'stress': const JournalMetricValue(1),
      'habit': const JournalMetricValue(1),
    };
  }

  Completer<void>? gate;
  bool saved = false;

  @override
  Future<List<JournalFieldSpec>> getJournalFields() async => const [
        JournalFieldSpec(
            key: 'caffeine_mg',
            label: 'Caffeine',
            kind: JournalFieldKind.dose,
            unit: 'mg',
            max: 2000,
            step: 40),
        JournalFieldSpec(
            key: 'stress',
            label: 'Stress',
            kind: JournalFieldKind.rating,
            unit: '',
            max: 5,
            step: 1),
        JournalFieldSpec(
            key: 'habit',
            label: 'Habit',
            kind: JournalFieldKind.rating,
            unit: '',
            max: 1,
            step: 1),
      ];

  @override
  Future<void> postJournal(String date, List<String> t, String note) async {
    await gate?.future;
    await super.postJournal(date, t, note);
    saved = true;
  }
}

class _SpecRepo extends _Repo {
  final posted = <String, Map<String, JournalMetricValue>>{};
  @override
  Future<List<JournalFieldSpec>> getJournalFields() async => const [
        JournalFieldSpec(
            key: 'water_ml',
            label: 'Water',
            kind: JournalFieldKind.dose,
            unit: 'ml',
            max: 5000,
            step: 250),
        JournalFieldSpec(
            key: 'sleep_h',
            label: 'Sleep',
            kind: JournalFieldKind.duration,
            unit: 'h',
            max: 24,
            step: 1),
      ];
  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(String date) async =>
      {};
  @override
  Future<void> postJournalMetrics(
          String date, Map<String, JournalMetricValue> values) async =>
      posted[date] = {...values};
}

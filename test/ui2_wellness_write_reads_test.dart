// A tick shows as soon as it is saved, not after the whole tab is read again,
// and the full tab does not read the sleep plan it never draws.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _Repo extends LocalRepository {
  int stressReads = 0, planReads = 0;
  final writes = <double?>[];

  /// Set once the tab is up: every later re-read hangs.
  Completer<Map<String, dynamic>>? held;

  @override
  Future<Map<String, dynamic>> getDayStress(String date) {
    stressReads++;
    return held?.future ?? Future.value(const {});
  }

  @override
  Future<Map<String, dynamic>> getDayHeart(String date) async => const {};

  @override
  Future<Map<String, dynamic>> getInsights() async {
    planReads++;
    return const {};
  }

  @override
  Future<Map<String, dynamic>> getChart(String metric,
      {int? from, int? to, Set<String> signals = const {}}) async {
    planReads++;
    return const {};
  }

  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(String date) async =>
      {};

  @override
  Future<List<JournalFieldSpec>> getJournalFields() async => const [];

  @override
  Future<void> editJournalMetrics(String date,
      void Function(Map<String, JournalMetricValue> day) edit) async {
    final day = <String, JournalMetricValue>{};
    edit(day);
    writes.add(day['mood']?.value);
  }
}

class _App extends AppState {
  _App() : super.forTesting();

  @override
  Future<void> refreshAiReminders() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a mood shows before the re-read ends', (t) async {
    t.view.physicalSize = const Size(390 * 3, 844 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final repo = _Repo();
    final app = _App()..repo = repo;
    addTearDown(app.dispose);

    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: ChangeNotifierProvider<AppState>.value(
        value: app,
        child: const Scaffold(body: WellnessScreen()),
      ),
    ));
    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    int? mood() => t.widget<MoodPicker>(find.byType(MoodPicker)).value;
    void pick(int v) =>
        t.widget<MoodPicker>(find.byType(MoodPicker)).onChanged(v);

    // The first database open can be slow under a full parallel run.
    for (var i = 0;
        i < 10 && find.bySemanticsLabel('Loading').evaluate().isNotEmpty;
        i++) {
      await settle();
    }
    await settle();
    expect(repo.planReads, 0);
    final reads = repo.stressReads;
    repo.held = Completer();

    pick(4);
    await settle();
    expect(repo.stressReads, greaterThan(reads), reason: 'no re-read started');
    expect(mood(), 4);

    // The re-read is still running: a second tap is written too.
    pick(2);
    await settle();
    expect(repo.writes, [4.0, 2.0]);
    expect(mood(), 2);
  }, timeout: const Timeout(Duration(seconds: 60)));
}

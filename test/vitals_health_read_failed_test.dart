// Health's Overview is two reads, the night's and the day's. When they fail the
// page must say so once, and its one retry must bring both back.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _HealthRepo extends LocalRepository {
  bool fail = true;
  int reads = 0;

  @override
  Future<Map<String, dynamic>> getToday() async {
    reads++;
    if (fail) throw const FormatException('database is locked');
    return {'status': {'today_day': '2026-05-22'}};
  }

  @override
  Future<List<String>> availableDays() async => const ['2026-05-22'];

  @override
  Future<Map<String, dynamic>> getDayLungs(String date) async => const {
        'resp': {'value': 17.3}
      };

  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async => const {};

  @override
  Future<Map<String, dynamic>> getDayWear(String date) async => const {};

  @override
  Future<Map<String, dynamic>> getDayHrv(String date) async => const {};

  @override
  Future<Map<String, dynamic>> getInsights() async => const {};

  @override
  Future<Map<String, dynamic>> getProfile() async => const {};

  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      const {};
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a failed read is one card on Overview, and one tap retries it all',
      (t) async {
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final repo = _HealthRepo();
    app.repo = repo;

    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: ChangeNotifierProvider<AppState>.value(
        value: app,
        child: const Scaffold(
          body: HealthScreen(),
        ),
      ),
    ));
    await t.pumpAndSettle();

    // Both of the page's reads failed: one card says so, and one tap brings
    // both back.
    expect(find.text('Could not read your vitals'), findsOneWidget);
    expect(find.text('17.3'), findsNothing);
    expect(find.text('Tools'), findsOneWidget, reason: 'not a stored reading');

    repo.fail = false;
    final before = repo.reads;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(repo.reads, before + 2);
    expect(find.text('Could not read your vitals'), findsNothing);

    await t.tap(find.bySemanticsLabel('Previous day'));
    await t.pumpAndSettle();
    expect(find.text('17.3'), findsOneWidget);
  });
}

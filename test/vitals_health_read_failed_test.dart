// The Vitals tab draws skin temperature and the HRV preview from the Health
// read, not from its own. When that read fails the tab must say so and offer
// a retry rather than drop those rows without a word.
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

  // why: Fable on #1213: a failed Health re-read left the Vitals tab without
  // its skin temperature row and HRV preview, and nothing said why.
  // catches: the Vitals tab ignoring a failed Health read.
  testWidgets('a failed Health read is reported on the Vitals tab and retried',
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
          body: HealthScreen(
            vitals: VitalsData(
              day: '2026-05-22',
              days: ['2026-05-22'],
              lungs: {'resp': {'value': 17.3}},
            ),
            tab: 3,
          ),
        ),
      ),
    ));
    await t.pumpAndSettle();

    expect(find.text('17.3'), findsOneWidget, reason: 'the tab\'s own read still shows');
    expect(find.text('Could not read your vitals'), findsOneWidget);

    repo.fail = false;
    final before = repo.reads;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(repo.reads, greaterThan(before));
    expect(find.text('Could not read your vitals'), findsNothing);
    expect(find.text('17.3'), findsOneWidget);
  });
}

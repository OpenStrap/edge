// Picking a Vitals day drops the old day's readings. A day whose read keeps
// failing must still leave the day stepper on screen, or there is no way off
// it.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _days = ['2026-05-22', '2026-05-20', '2026-05-19'];

class _FailingDayRepo extends LocalRepository {
  final timeline = Completer<Map<String, dynamic>>();

  @override
  Future<Map<String, dynamic>> getToday() async => {
        'status': {'today_day': '2026-05-22'},
      };

  @override
  Future<List<String>> availableDays() async => _days;

  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async =>
      date == _days.first ? {'date': date} : await timeline.future;

  @override
  Future<Map<String, dynamic>> getDayLungs(String date) async => const {
        'resp': {'value': 17.3}
      };
  @override
  Future<Map<String, dynamic>> getDayWear(String date) async => const {};
  @override
  Future<Map<String, dynamic>> getDayHrv(String date) async => const {};
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a picked day that keeps failing keeps the day stepper',
      (t) async {
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final repo = _FailingDayRepo();
    app.repo = repo;

    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: ChangeNotifierProvider<AppState>.value(
        value: app,
        child: const Scaffold(
          body: HealthScreen(
            data: HealthData(daysWithData: 3),
            vitals: VitalsData(
              day: '2026-05-22',
              days: _days,
              lungs: {'resp': {'value': 17.3}},
            ),
          ),
        ),
      ),
    ));
    await t.pump();
    expect(find.byType(DayNav), findsOneWidget);

    // Step to a stored day, then on to one whose read hangs.
    t.widget<DayNav>(find.byType(DayNav)).onDay('2026-05-22');
    await t.pumpAndSettle();
    // A date change must retire the previous respiratory rate before
    // either the new result or the retry card appears.
    expect(find.text('17.3'), findsOneWidget);
    t.widget<DayNav>(find.byType(DayNav)).onDay('2026-05-19');
    await t.pump();
    expect(find.bySemanticsLabel(RegExp(r'^(Loading|Updating)$')), findsOneWidget);
    expect(find.text('17.3'), findsNothing);
    expect(t.widget<DayNav>(find.byType(DayNav)).day, '2026-05-19');
    repo.timeline.completeError(const FormatException('database is locked'));
    await t.pumpAndSettle();
    expect(find.text('17.3'), findsNothing);

    expect(find.textContaining('Could not read'), findsOneWidget);
    expect(find.byType(DayNav), findsOneWidget);
    expect(t.widget<DayNav>(find.byType(DayNav)).day, '2026-05-19');
  });
}

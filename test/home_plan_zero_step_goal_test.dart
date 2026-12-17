// A stored step goal of 0 (a cloud import copies it unchecked) means "no
// goal", not a goal already met. The plan card used to read it as done.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _Repo extends LocalRepository {
  _Repo(this.goal);
  final int goal;

  @override
  Future<Map<String, dynamic>> getToday() async => {
        'daily': {
          'steps': {'value': 40, 'confidence': .8, 'tier': 'ESTIMATE'},
        },
        'sleep': const {},
        'step_goal': goal,
        'status': {'today_day': todayLabel()},
      };
  @override
  Future<Map<String, dynamic>> getInsights() async => const {};
  @override
  Future<Map<String, dynamic>> getProfile() async =>
      {'name': 'Alex', 'step_goal': goal};
  @override
  Future<List<String>> availableDays() async => [todayLabel()];
}

Future<void> _pump(WidgetTester t, int goal) async {
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  app.repo = _Repo(goal);
  t.view.physicalSize = const Size(390 * 3, 3000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    home: ChangeNotifierProvider<AppState>.value(
      value: app,
      child: const Scaffold(body: HomeScreen(hour: 9)),
    ),
  ));
  for (var i = 0; i < 40; i++) {
    await t.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  testWidgets('a zero step goal is not "Step goal met"', (t) async {
    await _pump(t, 0);
    expect(find.text('Step goal met'), findsNothing);
  });

  testWidgets('a real goal still shows steps left', (t) async {
    await _pump(t, 10000);
    expect(find.text('9,960 steps left'), findsOneWidget);
  });
}

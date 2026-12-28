// Home cards at large text: a plan row's side note drops under its title
// instead of squeezing it, and a signal tile's name may take two lines.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _Repo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getToday() async => {
        'daily': {
          'steps': {'value': 40, 'confidence': .8, 'tier': 'ESTIMATE'},
        },
        'sleep': const {},
        'step_goal': 10000,
        'status': {'today_day': todayLabel()},
      };
  @override
  Future<Map<String, dynamic>> getInsights() async => const {};
  @override
  Future<Map<String, dynamic>> getProfile() async =>
      {'name': 'Alex', 'step_goal': 10000};
  @override
  Future<List<String>> availableDays() async => [todayLabel()];
}

void main() {
  testWidgets('a plan row puts its note under the title at large text',
      (t) async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    app.repo = _Repo();
    t.view.physicalSize = const Size(390 * 3, 6000 * 3);
    t.view.devicePixelRatio = 3;
    t.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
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

    expect(t.getTopLeft(find.text('Goal 10,000')).dy,
        greaterThan(t.getTopLeft(find.text('9,960 steps left')).dy));
  });

  testWidgets('a signal tile name may wrap to a second line', (t) async {
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: const Scaffold(
        body: SignalCard(Icons.air, C.teal, 'Frecuencia respiratoria', '14'),
      ),
    ));

    expect(t.widget<Text>(find.text('Frecuencia respiratoria')).maxLines, 2);
  });
}

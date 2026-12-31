// Under "Rest today" the plan must not argue: sleep first, strain as a limit,
// and the step goal optional. Any other day reads as it did.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Metric _m(num v) => Metric(value: v, confidence: 1);

Future<void> _pump(WidgetTester t, num recovery, {num strain = 2.1}) async {
  t.view.physicalSize = const Size(390 * 3, 3000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    home: Scaffold(
      body: HomeScreen(
        hour: 9,
        data: HomeData(
          readiness: _m(recovery),
          strain: _m(strain),
          steps: _m(1200),
          sleepNeedMin: _m(480),
          strainTarget: const {'value': 4.0, 'low': 2.0, 'high': 6.0},
        ),
      ),
    ),
  ));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('a rest day limits strain and leads with sleep', (t) async {
    await _pump(t, 15);
    expect(find.text('Rest today'), findsWidgets);
    expect(find.text('Keep strain under 6.0'), findsOneWidget);
    expect(find.text('Now 2.1'), findsOneWidget);
    expect(find.text('Movement · Optional today'), findsOneWidget);
    expect(find.textContaining('Aim for'), findsNothing);
    double y(String s) => t.getTopLeft(find.textContaining(s)).dy;
    expect(y('of sleep'), lessThan(y('Keep strain')));
    expect(y('Keep strain'), lessThan(y('steps left')));
  });

  testWidgets('past the limit it no longer says to stay under it', (t) async {
    await _pump(t, 15, strain: 8.4);
    expect(find.text('Strain is above target'), findsWidgets);
    expect(find.text('Now 8.4'), findsOneWidget);
    expect(find.textContaining('Keep strain'), findsNothing);
  });

  testWidgets('any other day still aims', (t) async {
    await _pump(t, 70);
    expect(find.text('Aim for 4.0 strain'), findsOneWidget);
    expect(find.textContaining('Optional today'), findsNothing);
  });
}

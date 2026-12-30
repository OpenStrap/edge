// The `render` figures keep names, positions and numbers as the coach sent them.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/charts.dart';
import 'package:openstrap_edge/ui2/screens/coach_figures.dart';

Widget _wrap(Map<String, dynamic> spec) => MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: CoachFigure(spec: spec))),
    );

void main() {
  testWidgets('an all-null lane does not hand its name to the next', (t) async {
    await t.pumpWidget(_wrap({
      'type': 'lanes',
      'series': [
        {'name': 'HRV', 'values': [null, null, null]},
        {'name': 'Resting HR', 'values': [58, 60, 57]},
      ],
    }));
    expect(find.text('Resting HR'), findsOneWidget);
    expect(find.text('HRV'), findsNothing);
  });

  testWidgets('a number with more digits is not cut to its first group', (
    t,
  ) async {
    await t.pumpWidget(_wrap({'type': 'gauge', 'value': '12,345'}));
    expect(find.text('12'), findsNothing);
    expect(find.textContaining('no value'), findsOneWidget);
  });

  testWidgets('an unreadable gauge bound is not replaced by 100', (t) async {
    await t.pumpWidget(
      _wrap({'type': 'gauge', 'value': 5000, 'max': '20,000'}),
    );
    expect(find.text('0–100'), findsNothing);
  });

  testWidgets('a null zone keeps its place', (t) async {
    await t.pumpWidget(
      _wrap({'type': 'zone_bar', 'zones': [null, 22, 9, 4, 1]}),
    );
    final m = t.widget<ZoneRows>(find.byType(ZoneRows)).minutes;
    expect(m.length, 5);
    expect(m.first.isNaN, isTrue);
    expect(m.sublist(1), [22, 9, 4, 1]);
    expect(find.text('—'), findsOneWidget);
    expect(find.textContaining('total'), findsNothing);
  });

  testWidgets('a heatmap of real values shades low and high days apart', (
    t,
  ) async {
    await t.pumpWidget(_wrap({
      'type': 'heatmap',
      'unit': '%',
      'weeks': [
        [12, null, 95],
      ],
    }));
    final painter = t
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((w) => w.painter)
        .whereType<HeatMap>()
        .single;
    expect(painter.weeks, [
      [0, null, 1],
    ]);
  });
}

// The `render` figures keep names, positions and numbers as the coach sent them.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/charts.dart';
import 'package:openstrap_edge/ui2/screens/coach_figures.dart';

Widget _wrap(Map<String, dynamic> spec) => MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: CoachFigure(spec: spec))),
    );

List<T> _painters<T>(WidgetTester t) => t
    .widgetList<CustomPaint>(find.byType(CustomPaint))
    .map((w) => w.painter)
    .whereType<T>()
    .toList();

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

  testWidgets('sleep nobody recorded is a gap, not awake', (t) async {
    for (final hole in [
      [
        {'start': 3600, 'end': 7200, 'stage': 'unobserved'},
      ],
      <Map<String, Object>>[],
    ]) {
      await t.pumpWidget(_wrap({
        'type': 'hypnogram',
        'segments': [
          {'start': 0, 'end': 3600, 'stage': 'deep'},
          ...hole,
          {'start': 7200, 'end': 10800, 'stage': 'wake'},
        ],
      }));
      final drawn = _painters<Hypnogram>(t);
      expect(drawn, hasLength(2));
      expect(drawn.first.stages.toSet(), {SleepStage.deep});
      expect(drawn.last.stages.toSet(), {SleepStage.awake});
      expect(drawn.last.stages.length, closeTo(160, 1));
    }
  });

  testWidgets('bars draw every series on one axis, with a legend', (t) async {
    await t.pumpWidget(_wrap({
      'type': 'bar',
      'series': [
        {'name': 'Deep', 'values': [60, 70]},
        {'name': 'REM', 'values': [90, 110]},
      ],
    }));
    final drawn = _painters<Bars>(t);
    expect([for (final b in drawn) b.d.nonNulls.toList()], [
      [60, 70],
      [90, 110],
    ]);
    // No slot holds two bars.
    for (var i = 0; i < drawn.first.d.length; i++) {
      expect(drawn.where((b) => b.d[i] != null).length, lessThan(2));
    }
    expect(drawn.first.axis!.max, greaterThanOrEqualTo(110));
    expect(drawn.first.axis, same(drawn.last.axis));
    expect(find.text('Deep'), findsOneWidget);
    expect(find.text('REM'), findsOneWidget);
  });

  testWidgets('a short series keeps its x positions beside a longer one', (
    t,
  ) async {
    for (final type in ['bar', 'line']) {
      await t.pumpWidget(_wrap({
        'type': type,
        'series': [
          {'name': 'A', 'values': [for (var i = 0; i < 30; i++) 50 + i]},
          {'name': 'B', 'values': [10]},
        ],
      }));
      final drawn = _painters<LineChart>(t);
      expect(drawn, hasLength(2), reason: type);
      expect(drawn.last.d, [10, for (var i = 1; i < 30; i++) null],
          reason: type);
    }
  });
}

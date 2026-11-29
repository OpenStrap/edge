// String values that parse to NaN/Infinity read as absent in figures.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/coach_figures.dart';

Widget _wrap(Map<String, dynamic> spec) => MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: CoachFigure(spec: spec))),
    );

void main() {
  testWidgets('hypnogram segment end Infinity does not throw', (t) async {
    await t.pumpWidget(_wrap({
      'type': 'hypnogram',
      'segments': [
        {'start': 0, 'end': 'Infinity', 'stage': 'deep'},
        {'start': 0, 'end': 600, 'stage': 'light'},
      ],
    }));
    expect(t.takeException(), isNull);
  });

  testWidgets('heatmap NaN and 1e999 values are skipped', (t) async {
    await t.pumpWidget(_wrap({
      'type': 'heatmap',
      'weeks': [
        ['NaN', '1e999', 3],
      ],
    }));
    expect(t.takeException(), isNull);
  });
}

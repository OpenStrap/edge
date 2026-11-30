// The no-scores gauge: where today sits against your own usual range.
// |z| <= 1 is usual (the pipeline's own convention), red by |z| = 2, and the
// arc's ends are |z| = 3. HRV is two-sided; resting HR is one-sided (low is
// never a warning). No baseline, or under 14 nights, is no gauge at all.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/baseline_gauge.dart';

void main() {
  const ok = {'baseline': 54, 'spread': 2, 'n_valid': 20};

  group('usualZ', () {
    test('the baseline itself is 0', () => expect(usualZ(54, ok), 0));

    test('the edge of usual is 1', () {
      expect(usualZ(54 + 1.253 * 2, ok), closeTo(1, 1e-9));
    });

    test('no gauge without a full baseline or a value', () {
      expect(usualZ(54, {'baseline': 54, 'spread': 2, 'n_valid': 13}), isNull);
      expect(usualZ(54, null), isNull);
      expect(usualZ(54, {'baseline': 54}), isNull);
      expect(usualZ(54, {'baseline': 54, 'spread': 0, 'n_valid': 20}), isNull);
      expect(usualZ(null, ok), isNull);
    });

    test('baselineNights reads n_valid, or 0', () {
      expect(baselineNights(ok), 20);
      expect(baselineNights(null), 0);
    });
  });

  group('gaugeColor', () {
    const g = Color(0xFF00FF00), r = Color(0xFFFF0000);

    test('green inside usual', () {
      expect(gaugeColor(0.5, twoSided: true, good: g, bad: r), g);
    });

    test('red well outside, either side', () {
      expect(gaugeColor(-2.5, twoSided: true, good: g, bad: r), r);
      expect(gaugeColor(2.5, twoSided: true, good: g, bad: r), r);
    });

    test('an even blend between 1 and 2', () {
      expect(gaugeColor(1.5, twoSided: true, good: g, bad: r),
          Color.lerp(g, r, .5));
    });

    test('one-sided stays green below usual', () {
      expect(gaugeColor(-2.5, twoSided: false, good: g, bad: r), g);
      expect(gaugeColor(2.5, twoSided: false, good: g, bad: r), r);
    });
  });

  testWidgets('a z off the end of the scale paints without throwing',
      (t) async {
    await t.pumpWidget(Center(
      child: SizedBox.square(
        dimension: 96,
        child: CustomPaint(
          painter: BaselineGauge(9,
              twoSided: true,
              good: const Color(0xFF00FF00),
              bad: const Color(0xFFFF0000),
              track: const Color(0xFFDDDDDD),
              dot: const Color(0xFF000000),
              stroke: 7),
        ),
      ),
    ));
    expect(t.takeException(), isNull);
  });
}

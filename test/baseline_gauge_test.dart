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

  // Zones, not a blend: green is usual, orange just outside, red well
  // outside, each its own rounded bar like the Sleep ring's pieces.
  group('gaugeColor', () {
    const g = Color(0xFF00FF00), o = Color(0xFFFF8800), r = Color(0xFFFF0000);
    Color at(double z, {bool two = true}) =>
        gaugeColor(z, twoSided: two, good: g, mid: o, bad: r);

    test('green inside usual', () => expect(at(0.5), g));

    test('orange just outside, either side', () {
      expect(at(1.25), o);
      expect(at(-1.75), o);
    });

    test('red well outside, either side', () {
      expect(at(-2.5), r);
      expect(at(2.5), r);
    });

    test('one-sided stays green below usual', () {
      expect(at(-2.5, two: false), g);
      expect(at(2.5, two: false), r);
    });
  });

  group('gaugeZones', () {
    test('two-sided: red, orange, green at the top, orange, red', () {
      expect(gaugeZones(twoSided: true), [
        (-3.0, -2.0, GaugeZone.bad),
        (-2.0, -1.0, GaugeZone.mid),
        (-1.0, 1.0, GaugeZone.good),
        (1.0, 2.0, GaugeZone.mid),
        (2.0, 3.0, GaugeZone.bad),
      ]);
    });

    test('one-sided: green from the low end through usual', () {
      expect(gaugeZones(twoSided: false), [
        (-3.0, 1.0, GaugeZone.good),
        (1.0, 2.0, GaugeZone.mid),
        (2.0, 3.0, GaugeZone.bad),
      ]);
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
              mid: const Color(0xFFFF8800),
              bad: const Color(0xFFFF0000),
              dot: const Color(0xFF000000),
              stroke: 7),
        ),
      ),
    ));
    expect(t.takeException(), isNull);
  });
}

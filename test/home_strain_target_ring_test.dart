import 'support/bundled_fonts.dart';
// Home's strain ring draws the day's strain target: a tick at the aim and a
// zone over the range, the same numbers the plan row prints ("Aim for 12.0
// strain · 10.0–14.0"). With no target there is no mark, and Vitals only has
// no strain ring to mark.
//
// The ring is checked by what its painter draws: the painter Home builds is
// asked to paint onto a canvas that records every call.

import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/ui2/ui2.dart';
import 'support/ring_harness.dart';

void _expectTick(
  WidgetTester t,
  DrawnRing ring,
  double lap, {
  required double stroke,
}) {
  final p = targetPalette(t);
  final ticks = ring.lines(p.ink).toList();
  expect(
    ticks,
    hasLength(1),
    reason: 'the strain ring draws one target tick in body ink',
  );
  final a = ticks.single.positionalArguments[0] as Offset;
  final b = ticks.single.positionalArguments[1] as Offset;
  final r = ring.size.shortestSide / 2 - stroke / 2;
  expect((a - ring.centre).distance, closeTo(r - stroke / 2, 1e-6));
  expect((b - ring.centre).distance, closeTo(r + stroke / 2, 1e-6));
  expect(
    normalizedRingAngle((b - a).direction),
    closeTo(normalizedRingAngle(ringAngle(lap)), 1e-6),
    reason: 'the tick sits at $lap of the lap',
  );
  // Under it, a wider line in the card colour: body ink on the purple arc is
  // only about 2.5:1, so the card keeps the tick apart from the arc.
  final halo = ring.lines(p.card).toList();
  expect(halo, hasLength(1));
  // Drawn last, so neither the arc nor the zone can cover them.
  expect(
    ring.calls.sublist(ring.calls.length - 2),
    [same(halo.single), same(ticks.single)],
    reason: 'the band, then the tick, on top of everything else',
  );
  expect(
    (halo.single.positionalArguments[2] as Paint).strokeWidth,
    greaterThan((ticks.single.positionalArguments[2] as Paint).strokeWidth),
  );
}

void main() {
  setUpAll(loadFonts);
  _targetMotionTests();
  group("Home's strain ring shows the day's strain target", () {
    testWidgets('strain below the range: a tick at 12.0 and a zone 10.0–14.0', (
      t,
    ) async {
      await showTargetRings(t, targetRingDay(9.2));
      final strain = drawnHomeRings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      final zone = strain.arcs(targetPalette(t).ink3).toList();
      expect(zone, hasLength(1), reason: 'one zone, in muted ink');
      final args = zone.single.positionalArguments;
      expect(args[1] as double, closeTo(ringAngle(10 / 21), 1e-9));
      expect(args[2] as double, closeTo(2 * pi * 4 / 21, 1e-9));
      expect((args[4] as Paint).style, PaintingStyle.stroke);
      expect(
        (args[4] as Paint).strokeWidth,
        lessThan(7),
        reason: 'a thin line along the track, not a second arc',
      );
    });

    testWidgets('dark theme: the same marks, in the dark inks', (t) async {
      await showTargetRings(t, targetRingDay(9.2), theme: Brightness.dark);
      final strain = drawnHomeRings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      expect(strain.arcs(targetPalette(t).ink3), hasLength(1));
    });

    testWidgets('strain inside the range: the zone starts past the arc', (
      t,
    ) async {
      await showTargetRings(t, targetRingDay(11.4));
      final strain = drawnHomeRings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      final zone = strain
          .arcs(targetPalette(t).ink3)
          .single
          .positionalArguments;
      final start = zone[1] as double, sweep = zone[2] as double;
      expect(
        start,
        greaterThan(ringAngle(11.4 / 21)),
        reason: 'the arc covers the part of the zone it has passed',
      );
      expect(start + sweep, closeTo(ringAngle(14 / 21), 1e-9));
    });

    testWidgets('strain above the range: no zone, the tick on the arc', (
      t,
    ) async {
      await showTargetRings(t, targetRingDay(15.3));
      final strain = drawnHomeRings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      expect(strain.arcs(targetPalette(t).ink3), isEmpty);
    });

    testWidgets('no strain reading yet: the whole target, on an empty ring', (
      t,
    ) async {
      await showTargetRings(t, targetRingDay(null));
      expect(find.text('No strain'), findsOneWidget);
      final strain = drawnHomeRings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      final zone = strain
          .arcs(targetPalette(t).ink3)
          .single
          .positionalArguments;
      expect(zone[1] as double, closeTo(ringAngle(10 / 21), 1e-9));
      expect(zone[2] as double, closeTo(2 * pi * 4 / 21, 1e-9));
    });

    testWidgets('calibrating: the dashes count days, so no mark', (t) async {
      await showTargetRings(
        t,
        targetRingDay(null, note: 'need_baseline:have=3,need=7'),
      );
      expect(find.text('No strain'), findsNothing);
      final strain = drawnHomeRings(t)[1];
      expect(strain.lines(targetPalette(t).ink), isEmpty);
      expect(
        strain
            .arcs(targetPalette(t).ink3)
            .where((a) => (a.positionalArguments[4] as Paint).strokeWidth < 7),
        isEmpty,
      );
    });

    testWidgets('a target with no range: the tick alone', (t) async {
      await showTargetRings(
        t,
        targetRingDay(9.2, target: const {'value': 12.0}),
      );
      final strain = drawnHomeRings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      expect(strain.named(#drawArc), isEmpty);
    });

    testWidgets('large text: the small ring in the row layout has it too', (
      t,
    ) async {
      await showTargetRings(t, targetRingDay(9.2), textScale: 3.1);
      expect(t.takeException(), isNull);
      final strain = drawnHomeRings(t)[1];
      expect(strain.size.width, 56, reason: 'the row layout');
      _expectTick(t, strain, 12 / 21, stroke: 5);
      expect(strain.arcs(targetPalette(t).ink3), hasLength(1));
    });

    testWidgets('no target (no plan): no mark on any ring', (t) async {
      // why: no plan removes its marks without removing the rings being checked.
      // catches: pass the no-mark loop by returning an empty painter list
      // reaches: when a marked plan is removed, then all three rings remain and none paints a tick or zone.
      await showTargetRings(t, targetRingDay(9.2));
      expect(drawnHomeRings(t)[1].lines(targetPalette(t).ink), hasLength(1));
      await showTargetRings(t, targetRingDay(9.2, target: null));
      final rings = drawnHomeRings(t);
      expect(rings, hasLength(3));
      for (final ring in rings) {
        expect(ring.named(#drawLine), isEmpty);
        expect(ring.named(#drawArc), isEmpty);
      }
    });

    testWidgets('only the strain ring is marked', (t) async {
      await showTargetRings(t, targetRingDay(9.2));
      final rings = drawnHomeRings(t);
      for (final i in [0, 2]) {
        expect(rings[i].named(#drawLine), isEmpty);
        expect(rings[i].named(#drawArc), isEmpty);
      }
    });

    testWidgets('Vitals only: no strain ring, so no target, even with one', (
      t,
    ) async {
      await showTargetRings(t, targetRingDay(9.2), noScores: true);
      expect(find.text('Strain'), findsNothing);
      for (final ring in drawnHomeRings(t, scoreRingsOnly: true)) {
        expect(ring.named(#drawLine), isEmpty);
        expect(ring.named(#drawArc), isEmpty);
      }
    });
  });

  group('odd targets', () {
    testWidgets('no value: nothing to aim at, so no mark', (t) async {
      await showTargetRings(
        t,
        targetRingDay(9.2, target: const {'low': 10.0, 'high': 14.0}),
      );
      expect(drawnHomeRings(t)[1].named(#drawLine), isEmpty);
      expect(drawnHomeRings(t)[1].named(#drawArc), isEmpty);
    });

    testWidgets('a range with one end, or the wrong way round: tick only', (
      t,
    ) async {
      for (final target in const [
        {'value': 12.0, 'low': 10.0},
        {'value': 12.0, 'low': 14.0, 'high': 10.0},
      ]) {
        await showTargetRings(t, targetRingDay(9.2, target: target));
        final strain = drawnHomeRings(t)[1];
        _expectTick(t, strain, 12 / 21, stroke: 7);
        expect(strain.named(#drawArc), isEmpty, reason: '$target');
      }
    });

    testWidgets('past 21: held at the end of the lap', (t) async {
      await showTargetRings(
        t,
        targetRingDay(
          9.2,
          target: const {'value': 25.0, 'low': 20.0, 'high': 30.0},
        ),
      );
      final strain = drawnHomeRings(t)[1];
      _expectTick(t, strain, 1, stroke: 7);
      final zone = strain
          .arcs(targetPalette(t).ink3)
          .single
          .positionalArguments;
      // The arc's round start cap reaches half a stroke back past 12 o'clock.
      final r = strain.size.shortestSide / 2 - 7 / 2;
      final end = (zone[1] as double) + (zone[2] as double);
      expect(
        end,
        closeTo(ringAngle(1) - 1.1 * 7 / r, 1e-9),
        reason: 'signed target gap is 1.1 stroke at both zone ends',
      );
    });

    testWidgets('past 21 with no arc: the zone runs to the end of the lap', (
      t,
    ) async {
      await showTargetRings(
        t,
        targetRingDay(
          0,
          target: const {'value': 20.0, 'low': 19.0, 'high': 30.0},
        ),
      );
      final zone = drawnHomeRings(
        t,
      )[1].arcs(targetPalette(t).ink3).single.positionalArguments;
      expect(
        (zone[1] as double) + (zone[2] as double),
        closeTo(ringAngle(1), 1e-9),
      );
    });
  });
}

Invocation _zone(WidgetTester t, {Color? ink}) {
  final arcs = drawnHomeRings(t)[1].arcs(ink ?? targetPalette(t).ink3).toList();
  expect(arcs, hasLength(1), reason: 'a visible target zone is required');
  return arcs.single;
}

double _tickLength(WidgetTester t) {
  final args = targetTick(t).positionalArguments;
  return ((args[1] as Offset) - (args[0] as Offset)).distance;
}

Future<void> _targetOpacity(WidgetTester t, double opacity) async {
  final p = targetPalette(t),
      stroke = strainRingPainter().stroke,
      lap = targetTickLap(t);
  final box = strainRingElement().renderObject! as RenderBox;
  final circumference = 2 * pi * (box.size.shortestSide / 2 - stroke / 2);
  // Same-frame underlying ring, clear of both the tick backing and the thin zone.
  final under = (await strainRingPixels(t, [
    lap + .8 * stroke / circumference,
  ], radialOffset: .3 * stroke)).single;
  expectRingColor(
    (await strainRingPixels(t, [lap])).single,
    Color.lerp(under, p.ink, opacity)!,
    'the whole target layer, not just its ink, composites over the current ring',
  );
  expectRingColor(
    (await strainRingPixels(t, [lap + .35 * stroke / circumference])).single,
    Color.lerp(under, p.card, opacity)!,
    'backing fades with the target instead of cutting an opaque card notch',
  );
}

void _targetMotionTests() {
  group('strain sections and independent target motion', () {
    testWidgets('strain sections keep three legible shades and no plan keeps one hue', (
      t,
    ) async {
      // why: target-relative sections must be visible in both themes, not fixed mock-up hexes.
      // production: RingTrio -> strain dial -> Ring.paint.
      // catches: paint the whole strain arc in the usual purple despite its range
      // reaches: when strain passes the upper bound, then under, zone and over pixels have ordered lightness and solved contrast.
      for (final theme in Brightness.values) {
        await showTargetRings(t, targetRingDay(17), theme: theme);
        final p = targetPalette(t),
            colors = await strainRingPixels(t, [4 / 21, 11 / 21, 16 / 21]);
        expect(
          colors[0].computeLuminance(),
          greaterThan(colors[1].computeLuminance()),
        );
        expect(
          colors[1].computeLuminance(),
          greaterThan(colors[2].computeLuminance()),
        );
        expect(P.contrast(colors[0], colors[1]), greaterThanOrEqualTo(1.4));
        expect(P.contrast(colors[1], colors[2]), greaterThanOrEqualTo(1.4));
        final edges = await strainRingPixels(t, [
          9.2 / 21,
          10.8 / 21,
          13.2 / 21,
          14.8 / 21,
        ]);
        for (final (actual, expected) in [
          (edges[0], colors[0]),
          (edges[1], colors[1]),
          (edges[2], colors[1]),
          (edges[3], colors[2]),
        ]) {
          expectRingColor(
            actual,
            expected,
            'section boundaries lie at 10/21 and 14/21, clear of overlapping caps',
          );
        }
        for (final color in colors) {
          expect(HSVColor.fromColor(color).hue, inInclusiveRange(250.0, 290.0));
        }
        await showTargetRings(t, targetRingDay(12.8), theme: theme);
        expectRingColor(
          (await strainRingPixels(t, [11 / 21])).single,
          colors[1],
          'zone shade stays the same inside the range',
        );
        for (final color in colors) {
          for (final surface in [p.bg, p.card, p.card2]) {
            expect(P.contrast(color, surface), greaterThanOrEqualTo(4.5));
          }
        }
        await showTargetRings(t, targetRingDay(17, target: null), theme: theme);
        final plain = await strainRingPixels(t, [4 / 21, 11 / 21, 16 / 21]);
        for (final color in plain) {
          expectRingColor(color, plain.first, 'no plan is one hue');
        }
        expectRingColor(
          plain[1],
          p.mark(C.purple),
          "main's ring pigment when there's no target",
        );
        expect(drawnHomeRings(t)[1].lines(p.ink), isEmpty);
      }
    });

    testWidgets(
      'under section blends sixty percent inside the range with smooth edges',
      (t) async {
        // why: an abrupt in-range switch and a permanently light under section both contradict the signed sections rule.
        // production: RingTrio strain sections -> painted under-range pixels.
        // catches: use an on off range test instead of the 1.2 strain smoothstep blend
        // reaches: when strain crosses either range edge, then the under shade follows the signed smoothstep product.
        await showTargetRings(t, targetRingDay(17));
        final zone = (await strainRingPixels(t, [11 / 21])).single;
        await showTargetRings(t, targetRingDay(9.2));
        final base = (await strainRingPixels(t, [4 / 21])).single;
        expect(
          base.toARGB32(),
          isNot(zone.toARGB32()),
          reason: 'the outside colour is a discriminating anchor',
        );
        // At9.7 the smooth/linear weights are .09375/.15; at 13.7,.50625/.45.
        // More than two levels in at least one RGB channel keeps linear wrongs
        // outside the one-channel raster tolerance.
        for (final (smoothWeight, linearWeight) in [
          (.09375, .15),
          (.50625, .45),
        ]) {
          final smoothColour = ringChannels(
            Color.lerp(base, zone, smoothWeight)!,
          );
          final linearColour = ringChannels(
            Color.lerp(base, zone, linearWeight)!,
          );
          expect(
            [
              for (var i = 1; i < 4; i++)
                (smoothColour[i] - linearColour[i]).abs(),
            ].reduce(max),
            greaterThan(2),
          );
        }
        // Independent arithmetic from strainSegs in the signed mock-up.
        double smooth(double x) {
          final k = x.clamp(0.0, 1.0);
          return k * k * (3 - 2 * k);
        }

        for (final v in [
          9.4,
          9.7,
          10.0,
          10.3,
          10.6,
          12.0,
          13.4,
          13.7,
          14.0,
          14.3,
          14.6,
        ]) {
          await showTargetRings(t, targetRingDay(v));
          final blend =
              .6 * smooth((v - 9.4) / 1.2) * (1 - smooth((v - 13.4) / 1.2));
          expectRingColor(
            (await strainRingPixels(t, [4 / 21])).single,
            Color.lerp(base, zone, blend)!,
            'strain $v, blend $blend',
          );
        }
        {
          const plan = {'value': 10.0, 'low': 8.0, 'high': 12.0};
          await showTargetRings(
            t,
            targetRingDay(15, target: plan),
            theme: Brightness.light,
          );
          final zone = (await strainRingPixels(t, [9 / 21])).single;
          await showTargetRings(
            t,
            targetRingDay(6, target: plan),
            theme: Brightness.light,
          );
          final base = (await strainRingPixels(t, [3 / 21])).single;
          expect(base.computeLuminance(), greaterThan(zone.computeLuminance()));
          await showTargetRings(
            t,
            targetRingDay(10, target: plan),
            theme: Brightness.light,
          );
          expectRingColor(
            (await strainRingPixels(t, [3 / 21])).single,
            Color.lerp(base, zone, .6)!,
            'shifted in-range sixty percent blend',
          );
          expectRingColor(
            (await strainRingPixels(t, [9 / 21])).single,
            zone,
            'stable light-theme zone',
          );
        }
      },
    );

    testWidgets(
      'target geometry uses round ends a full stroke card gap and 1.1 stroke clearance',
      (t) async {
        // why: a butt ended target or the inherited .8 stroke gap crowds the arc tip.
        // production: Home strain painter -> Ring._paintTarget.
        // catches: keep the old .8 stroke zone clearance and narrow tick backing
        // reaches: when the arc is inside the range, then the remaining zone starts exactly 1.1 stroke past its tip in both layouts.
        for (final scale in [1.0, 3.1]) {
          await showTargetRings(t, targetRingDay(11.4), textScale: scale);
          final ring = drawnHomeRings(t)[1], stroke = scale == 1 ? 7.0 : 5.0;
          final zone = _zone(t).positionalArguments;
          final radius = ring.size.shortestSide / 2 - stroke / 2;
          expect(
            zone[1],
            closeTo(ringAngle(11.4 / 21) + 1.1 * stroke / radius, 1e-9),
          );
          expect(
            (zone[1] as double) + (zone[2] as double),
            closeTo(ringAngle(14 / 21), 1e-9),
          );
          expect((zone[4] as Paint).strokeCap, StrokeCap.round);
          final tick = targetTick(t).positionalArguments[2] as Paint;
          final backing =
              ring.lines(targetPalette(t).card).single.positionalArguments[2]
                  as Paint;
          expect(tick.strokeCap, StrokeCap.round);
          expect(backing.strokeCap, StrokeCap.round);
          expect(backing.strokeWidth, closeTo(stroke, 1e-9));
          expect(tick.strokeWidth, closeTo(.3 * stroke, 1e-6));
          expect(_tickLength(t), closeTo(stroke, 1e-9));
        }
      },
    );

    testWidgets(
      'unchanged target pixels stay identical while a refresh dims the arc',
      (t) async {
        // why: the target is a plan, not a reading; refresh must not pulse or fade its layer.
        // production: ShownScope refresh -> Home dial and rendered target.
        // catches: include target paint in the dimmed arc layer
        // reaches: when a same-day read refreshes and resolves, then target pixels are identical while the arc visibly dims.
        final source = HomeRingSource.target()..publish(targetRingDay(6));
        await showTargetRings(t, targetRingDay(6), source: source);
        final before = await strainRingPixels(t, [12 / 21, 13 / 21]);
        expectRingColor(
          before[0],
          targetPalette(t).ink,
          'positive tick witness',
        );
        expectRingColor(
          before[1],
          targetPalette(t).ink3,
          'positive zone witness',
        );
        final arc = (await strainRingPixels(t, [3 / 21])).single;
        source.publish(null);
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        await t.pump(const Duration(milliseconds: 200));
        final during = await strainRingPixels(t, [12 / 21, 13 / 21]);
        expect(
          during.map((c) => c.toARGB32()),
          before.map((c) => c.toARGB32()),
        );
        expect(
          (await strainRingPixels(t, [3 / 21])).single.toARGB32(),
          isNot(arc.toARGB32()),
        );
        source.publish(targetRingDay(7));
        await t.pump();
        await t.pump(const Duration(milliseconds: 100));
        expect(
          (await strainRingPixels(t, [
            12 / 21,
            13 / 21,
          ])).map((c) => c.toARGB32()),
          before.map((c) => c.toARGB32()),
        );
        await t.pumpAndSettle();
        // A new object with the same target must also keep the identical plan paint.
        source.publish(targetRingDay(7));
        await t.pump();
        await t.pump(const Duration(milliseconds: 80));
        expect(
          (await strainRingPixels(t, [
            12 / 21,
            13 / 21,
          ])).map((c) => c.toARGB32()),
          before.map((c) => c.toARGB32()),
        );
      },
    );

    testWidgets(
      'day step holds the old target at fifty five percent then moves on landing',
      (t) async {
        // why: the whole target layer must dim over the ring, hold its plan through reading, then move its zone and tick together.
        // production: About.day leave/resolve -> Home target layer and painter.
        // catches: fade only target ink, keep an opaque backing, or jump the zone before landing
        // reaches: when a new day is unread, then old plan geometry holds at 55 percent; landing restores opacity and moves both zone bounds and tick.
        final source = HomeRingSource.target()..publish(targetRingDay(6));
        await showTargetRings(t, targetRingDay(6), source: source);
        expectRingColor(
          (await strainRingPixels(t, [12 / 21])).single,
          targetPalette(t).ink,
          'old plan positive control',
        );
        source.publish(null, identity: '2026-10-05');
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        expect(targetTickLap(t), closeTo(12 / 21, 1e-9));
        await _targetOpacity(t, .55);
        await t.pump(const Duration(milliseconds: 500));
        expect(targetTickLap(t), closeTo(12 / 21, 1e-9));
        await _targetOpacity(t, .55);
        source.publish(
          targetRingDay(
            8,
            dayId: '2026-10-05',
            target: const {'value': 17.0, 'low': 15.0, 'high': 19.0},
          ),
        );
        await t.pump();
        expect(targetTickLap(t), closeTo(12 / 21, 1e-9));
        // the landing frame retains the dimmed body hue while geometry holds.
        expect(
          _zone(t, ink: targetPalette(t).ink).positionalArguments[1],
          closeTo(ringAngle(10 / 21), 1e-9),
        );
        await t.pump(const Duration(milliseconds: 125));
        final partial = (await strainRingPixels(t, [targetTickLap(t)])).single;
        expect(
          partial.toARGB32(),
          isNot(targetPalette(t).ink.toARGB32()),
          reason: 'opacity has not snapped to full',
        );
        final ringStroke = strainRingPainter().stroke,
            box = strainRingElement().renderObject! as RenderBox;
        final under = (await strainRingPixels(t, [
          targetTickLap(t) +
              .8 *
                  ringStroke /
                  (2 * pi * (box.size.width / 2 - ringStroke / 2)),
        ], radialOffset: .3 * ringStroke)).single;
        final dim = Color.lerp(under, targetPalette(t).ink, .55)!;
        expect(
          partial.computeLuminance(),
          greaterThan(
            min(
              dim.computeLuminance(),
              targetPalette(t).ink.computeLuminance(),
            ),
          ),
        );
        expect(
          partial.computeLuminance(),
          lessThan(
            max(
              dim.computeLuminance(),
              targetPalette(t).ink.computeLuminance(),
            ),
          ),
        );
        await t.pump(const Duration(milliseconds: 125));
        await t.pump(const Duration(milliseconds: 150));
        expect(targetTickLap(t), greaterThan(12 / 21));
        expect(targetTickLap(t), lessThan(17 / 21));
        final zoneStart = _zone(t).positionalArguments[1] as double;
        expect(zoneStart, greaterThan(ringAngle(10 / 21)));
        expect(zoneStart, lessThan(ringAngle(15 / 21)));
        await t.pumpAndSettle();
        expect(targetTickLap(t), closeTo(17 / 21, 1e-9));
        expect(
          _zone(t).positionalArguments[1],
          closeTo(ringAngle(15 / 21), 1e-9),
        );
        expectRingColor(
          (await strainRingPixels(t, [17 / 21])).single,
          targetPalette(t).ink,
          'full opacity restored',
        );
        // An unchanged plan on another day still dims, but never moves.
        source.publish(null, identity: '2026-10-06');
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        expect(targetTickLap(t), closeTo(17 / 21, 1e-9));
        await _targetOpacity(t, .55);
        source.publish(
          targetRingDay(
            8,
            dayId: '2026-10-06',
            target: const {'value': 17.0, 'low': 15.0, 'high': 19.0},
          ),
        );
        await t.pump();
        expect(targetTickLap(t), closeTo(17 / 21, 1e-9));
        await t.pump(const Duration(milliseconds: 400));
        expect(targetTickLap(t), closeTo(17 / 21, 1e-9));
        expect(
          _zone(t).positionalArguments[1],
          closeTo(ringAngle(15 / 21), 1e-9),
        );
        await t.pumpAndSettle();
        expectRingColor(
          (await strainRingPixels(t, [17 / 21])).single,
          targetPalette(t).ink,
          'same target becomes full without moving',
        );
      },
    );

    testWidgets('day step dims the zone in body ink in both themes', (t) async {
      // why: muted zone ink becomes lost over the pending ring; the zone needs body ink at 55 percent during a day step.
      // production: ShownScope day identity leave -> RingDial target -> real RepaintBoundary pixels.
      // catches: keep the dimmed zone in its resting muted ink; snap its hue to muted ink on landing
      // reaches: when a new day is unread, then the zone uses body ink over its actual underlay and changes hue continuously over 250 ms after landing.
      for (final theme in [Brightness.light, Brightness.dark]) {
        final source = HomeRingSource.target()..publish(targetRingDay(6));
        await showTargetRings(
          t,
          targetRingDay(6),
          theme: theme,
          source: source,
        );
        final p = targetPalette(t);
        expect(p.ink.toARGB32(), isNot(p.ink3.toARGB32()));
        expectRingColor(
          (await strainRingPixels(t, [13 / 21])).single,
          p.ink3,
          'positive control: resting zone is muted in $theme',
        );
        source.publish(null, identity: '2026-10-05');
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        final pixels = await strainRingPixels(t, [13 / 21, 15.2 / 21]);
        // 13/21 is inside the old 10–14 range and away from the 12/21 tick;
        //15.2/21 is the same placeholder surface outside that range.
        final expected = Color.lerp(pixels[1], p.ink, .55)!;
        expectRingColor(
          pixels[0],
          expected,
          'R7 zone is body ink at 55 percent in $theme',
        );
        expect(
          ringChannels(pixels[0]),
          isNot(ringChannels(Color.lerp(pixels[1], p.ink3, .55)!)),
          reason: 'the resting-zone fallback must give a different picture',
        );
        source.publish(targetRingDay(6, dayId: '2026-10-05'));
        await t.pump();
        final landing = await strainRingPixels(t, [13 / 21, 15.2 / 21]);
        expectRingColor(
          landing[0],
          Color.lerp(landing[1], p.ink, .55)!,
          'the zone keeps its dimmed body hue on the release frame in $theme',
        );
        await t.pump(const Duration(milliseconds: 125));
        final middle = await strainRingPixels(t, [13 / 21, 15.2 / 21]);
        // Independent opacity oracle: the dim layer returns .55 -> 1 over 250 ms.
        // Hue may ease, but must lie strictly between both composites, not snap.
        final body = ringChannels(Color.lerp(middle[1], p.ink, .775)!);
        final muted = ringChannels(Color.lerp(middle[1], p.ink3, .775)!);
        final actual = ringChannels(middle[0]);
        final channels = [1, 2, 3]
          ..sort(
            (a, b) => (body[b] - muted[b]).abs().compareTo(
              (body[a] - muted[a]).abs(),
            ),
          );
        final channel = channels.first;
        expect((body[channel] - muted[channel]).abs(), greaterThan(4));
        expect(
          actual[channel],
          greaterThan(min(body[channel], muted[channel]) + 2),
        );
        expect(
          actual[channel],
          lessThan(max(body[channel], muted[channel]) - 2),
        );
        await t.pump(const Duration(milliseconds: 125));
        expectRingColor(
          (await strainRingPixels(t, [13 / 21])).single,
          p.ink3,
          'the 250 ms zone handoff is complete in $theme',
        );
        await t.pumpAndSettle();
        expectRingColor(
          (await strainRingPixels(t, [13 / 21])).single,
          p.ink3,
          'the landed zone returns to its resting muted ink in $theme',
        );
        source.dispose();
        await t.pumpWidget(const SizedBox());
      }
    });

    testWidgets(
      'an absent strain reading removes the arc and keeps the same day plan',
      (t) async {
        // why: missing strain is no reading, while the target is an independent plan and must remain visible.
        // production: same-day ShownScope update -> Home arc absence and target layer.
        // catches: retain a stale strain arc or delete its target when strain becomes absent
        // reaches: when strain6 becomes absent, then the actual arc disappears on that frame and target pixels stay identical.
        final source = HomeRingSource.target()..publish(targetRingDay(6));
        await showTargetRings(t, targetRingDay(6), source: source);
        final before = await strainRingPixels(t, [12 / 21, 13 / 21]);
        expect(
          (await strainRingPixels(t, [3 / 21])).single.toARGB32(),
          isNot(strainRingPainter().track.toARGB32()),
        );
        source.publish(targetRingDay(null));
        await t.pump();
        expect(strainRingPainter().v * strainRingPainter().t, 0);
        expectRingColor(
          (await strainRingPixels(t, [3 / 21])).single,
          strainRingPainter().track,
          'absence leaves only the track',
        );
        expect(
          (await strainRingPixels(t, [
            12 / 21,
            13 / 21,
          ])).map((c) => c.toARGB32()),
          before.map((c) => c.toARGB32()),
        );
        await t.pumpAndSettle();
        expect(find.text('No strain'), findsOneWidget);
      },
    );

    testWidgets(
      'reduced motion lands target geometry and section colours on the first frame',
      (t) async {
        // why: the target controllers must honor the same accessibility gate as the reading.
        // production: MediaQuery.disableAnimations -> RingTrio target entry and update.
        // catches: animate the target despite reduced motion
        // reaches: when reduced motion is enabled, then tick and zone are complete immediately and a changed target lands without interpolation.
        await showTargetRings(
          t,
          targetRingDay(17),
          reduced: true,
          settle: false,
        );
        expect(_tickLength(t), closeTo(7, 1e-9));
        final colors = await strainRingPixels(t, [4 / 21, 11 / 21, 16 / 21]);
        expect(
          colors[0].computeLuminance(),
          greaterThan(colors[1].computeLuminance()),
        );
        expect(
          colors[1].computeLuminance(),
          greaterThan(colors[2].computeLuminance()),
        );
        await showTargetRings(
          t,
          targetRingDay(
            0,
            target: const {'value': 17.0, 'low': 15.0, 'high': 19.0},
          ),
          reduced: true,
          settle: false,
        );
        expect(targetTickLap(t), closeTo(17 / 21, 1e-9));
        expect(
          _zone(t).positionalArguments[1],
          closeTo(ringAngle(15 / 21), 1e-9),
        );
        expect(_zone(t).positionalArguments[2], closeTo(2 * pi * 4 / 21, 1e-9));
      },
    );
  });
}

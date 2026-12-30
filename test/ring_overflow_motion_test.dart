import 'support/bundled_fonts.dart';
import 'support/ring_harness.dart';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _blue = Color(0xFF0000FF);
const _track = Color(0xFF333333);

// cap radius + .55 stroke clear pad + half the plus + half its pen.
double _gap(Size size, double stroke) =>
    1.7 * stroke / (2 * math.pi * (size.shortestSide / 2 - stroke / 2));

Future<void> _home(
  WidgetTester t,
  num minutes, {
  bool reduced = false,
  SleepStageMin? stages,
  Brightness theme = Brightness.dark,
}) => showHomeRings(
  t,
  HomeData(
    dayId: '2026-12-20',
    readiness: callerMetric(82),
    strain: callerMetric(9),
    sleepMin: callerMetric(minutes),
    sleepNeedMin: callerMetric(480),
    sleepStages: stages,
  ),
  reduced: reduced,
  theme: theme,
  pixelRatio: 1,
  scroll: false,
  boundaryKey: const Key('overflow-pixels'),
);

(CustomPainter, Size, double, Color) _sleep(WidgetTester t) {
  final elements = find.byType(CustomPaint).evaluate().where((e) {
    final painter = (e.widget as CustomPaint).painter;
    return painter is Ring || painter is StageRing;
  }).toList();
  expect(elements, hasLength(3));
  final e = elements[2], painter = (elements[2].widget as CustomPaint).painter!;
  return switch (painter) {
    final Ring p => (p, (e.renderObject! as RenderBox).size, p.stroke, p.track),
    final StageRing p => (
      p,
      (e.renderObject! as RenderBox).size,
      p.stroke,
      p.track,
    ),
    _ => throw StateError('not a sleep dial'),
  };
}

double _sweep(CustomPainter painter) => switch (painter) {
  final Ring p => p.v * p.t,
  final StageRing p => p.arcs.fold<double>(0, (s, a) => s + a.fraction) * p.t,
  _ => throw StateError('not a sleep dial'),
};

Future<RingRaster> _sleepImage(WidgetTester t) async {
  final boundary = t.renderObject<RenderRepaintBoundary>(
    find.byKey(const Key('overflow-pixels')),
  );
  final element = find
      .byType(CustomPaint)
      .evaluate()
      .where(
        (e) =>
            (e.widget as CustomPaint).painter is Ring ||
            (e.widget as CustomPaint).painter is StageRing,
      )
      .last;
  final box = element.renderObject! as RenderBox;
  final image = await rasterRingBoundary(t, boundary);
  return RingRaster(
    image.bytes,
    image.width,
    image.ratio,
    box.size,
    origin: box.localToGlobal(Offset.zero, ancestor: boundary),
  );
}

const _stages = SleepStageMin(deep: 90, rem: 180, light: 450, awake: 80);

Future<(Ring, Size, P)> _stepsRing(WidgetTester t, bool detail) async {
  final place = detail ? RingPlace.detailSteps : RingPlace.homeSteps;
  final screen = detail
      ? MetricDetail('steps', data: stepsRingData(9900, goal: 10000))
      : HomeScreen(
          data: HomeData(steps: callerMetric(9900), stepGoal: 10000),
          hour: 12,
          workoutLive: false,
        );
  await mountRingCaller(t, screen, reduced: true);
  await t.pumpAndSettle();
  final element = ringCallerElement(place);
  expect((element.renderObject! as RenderBox).size.width, detail ? 56 : 20);

  return (
    (element.widget as CustomPaint).painter! as Ring,
    (element.renderObject! as RenderBox).size,
    P.of(element),
  );
}

void main() {
  setUpAll(loadFonts);
  testWidgets('sleep retains the earned ratio above one lap all the way to Home', (
    t,
  ) async {
    // why: capping the model hides the excess before the renderer can draw its plus.
    // production: sleepRingModel -> RingTrio -> StageRing.
    // catches: cap the earned sleep sweep at one before painting
    // reaches: when 720 minutes meet480 minutes of need, then the model and Home retain1.5 laps with the actual stage shares.
    const stages = SleepStageMin(deep: 90, rem: 180, light: 450, awake: 80);
    final model = sleepRingModel(
      durationMin: 720,
      needMin: 480,
      stages: stages,
    );
    expect(model.sweep, closeTo(1.5, 1e-9));
    expect(model.pct, 150);
    expect(
      model.arcs.map((a) => a.fraction),
      pairwiseCompare(
        [1.5 * 90 / 800, 1.5 * 180 / 800, 1.5 * 450 / 800, 1.5 * 80 / 800],
        (double a, double b) => (a - b).abs() < 1e-9,
        'stage fractions within 1e-9',
      ),
    );
    await _home(t, 720, stages: stages);
    await t.pumpAndSettle();
    expect(_sweep(_sleep(t).$1), closeTo(1.5, 1e-9));
    expect(find.textContaining('150%'), findsWidgets);
  });

  testWidgets(
    'measured single colour overflow fades from 55 to 100 percent along the visible bar',
    (t) async {
      // why: the fade belongs to the entire visible bar even when the value exceeds one lap.
      // production: measured Ring.paint -> overflow gradient.
      // catches: keep the measured overflow flat or normalize its gradient to the unpainted extra lap
      // reaches: when a measured white ring paints150 percent, then quarter and three-quarter bar pixels have66.25and88.75 percent brightness.
      const size = Size(200, 200), stroke = 20.0;
      final image = await paintRing(
        t,
        Ring(
          1.5,
          Colors.white,
          _track,
          stroke: stroke,
          solid: true,
          background: Colors.black,
        ),
        size,
      );
      final gap = _gap(size, stroke);
      for (final (share, channel) in [(.25, 169), (.75, 226)]) {
        final colour = image.lap(gap + share * (1 - 2 * gap), stroke);
        expectRingColor(
          colour,
          Color.fromARGB(255, channel, channel, channel),
          '55 percent +45 percent*$share, preblended against black',
          tolerance: 2,
        );
      }
    },
  );

  testWidgets('near 100 percent masks the overlapping tip with the card colour', (
    t,
  ) async {
    // why: the tip cap touching its start must not make99 percent look complete.
    // production: Ring.paint -> shared near-complete cap border.
    // catches: use the track or no masking border when the tip reaches its start
    // reaches: when 99 percent approaches the start, then a card-coloured halo separates it while the tip and ordinary arcs remain visible.
    const size = Size(200, 200), stroke = 20.0;
    final probe = ringLapPoint(size, stroke, 0) + const Offset(stroke * .4, 0);
    final ordinary = await paintRing(
      t,
      Ring(
        .8,
        _blue,
        _track,
        stroke: stroke,
        solid: true,
        background: Colors.black,
      ),
      size,
    );
    final near = await paintRing(
      t,
      Ring(
        .99,
        _blue,
        _track,
        stroke: stroke,
        solid: true,
        background: Colors.black,
      ),
      size,
    );
    final complete = await paintRing(
      t,
      Ring(
        1,
        _blue,
        _track,
        stroke: stroke,
        solid: true,
        background: Colors.black,
      ),
      size,
    );
    expectRingColor(
      ordinary.at(probe),
      _blue,
      'positive control: ordinary start cap is present',
    );
    expectRingColor(
      complete.at(probe),
      _blue,
      'positive control: exactly 100 percent remains a complete ring',
    );
    expectRingColor(
      near.at(probe),
      Colors.black,
      '99 percent border uses the card, not the track',
    );
    expectRingColor(
      near.lap(.99, stroke),
      _blue,
      'the tip cap remains visible inside its border',
    );
    // the tip-gap threshold is gap <1.5 stroke, not merely one cap radius.
    final behind = -.2 * stroke / (2 * math.pi * 90);
    final at97 = await paintRing(
      t,
      Ring(
        .97,
        _blue,
        _track,
        stroke: stroke,
        solid: true,
        background: Colors.black,
      ),
      size,
    );
    final at90 = await paintRing(
      t,
      Ring(
        .90,
        _blue,
        _track,
        stroke: stroke,
        solid: true,
        background: Colors.black,
      ),
      size,
    );
    expectRingColor(
      at97.lap(behind, stroke),
      Colors.black,
      '97 percent is already inside the 1.5 stroke mask threshold',
    );
    expectRingColor(
      at90.lap(behind, stroke),
      _blue,
      '90 percent start cap is the negative threshold control',
    );
    expectRingColor(
      ordinary.lap(.8 + .6 * stroke / (2 * math.pi * 90), stroke),
      _track,
      'ordinary ends do not acquire an unwanted card halo',
    );
    final round = await paintRing(
      t,
      Ring(
        .66,
        _blue,
        _track,
        stroke: stroke,
        solid: true,
        background: Colors.black,
      ),
      size,
    );
    expectRingColor(
      round.lap(-.008, stroke),
      _blue,
      'a normal measured start keeps its round cap',
    );
    for (final detail in [false, true]) {
      final (painter, actualSize, palette) = await _stepsRing(t, detail);
      expect(painter.v * painter.t, closeTo(.99, 1e-9));
      // A distinct raster backdrop makes a transparent fallback observable.
      final actual = await paintRing(
        t,
        painter,
        actualSize,
        background: palette.card2,
      );
      final probe =
          ringLapPoint(actualSize, painter.stroke, 0) +
          Offset(.4 * painter.stroke, 0);
      expectRingColor(
        actual.at(probe),
        palette.card,
        'Steps${detail ? 56 : 20} mask uses theme card even without an explicit background',
      );
      expect(actual.at(probe).toARGB32(), isNot(palette.card2.toARGB32()));
      await t.pumpWidget(const SizedBox());
    }
  });

  testWidgets('reduced motion lands the overflow plus and both gaps immediately', (
    t,
  ) async {
    // why: reduced motion removes the plus handoff as well as the arc draw-in.
    // production: RingTrio with disableAnimations -> overflow painter.
    // catches: animate the plus despite reduced motion
    // reaches: when an excess night mounts with reduced motion, then the full plus and both clear gaps are painted on its first frame.
    for (final theme in Brightness.values) {
      for (final stages in [null, _stages]) {
        await _home(t, 720, reduced: true, stages: stages, theme: theme);
        final (painter, size, stroke, track) = _sleep(t);
        expect(_sweep(painter), closeTo(1.5, 1e-9));
        final image = await _sleepImage(t), gap = _gap(size, stroke);
        expectRingColor(
          image.lap(gap / 2, stroke),
          track,
          'first frame clockwise gap',
        );
        expectRingColor(
          image.lap(1 - gap / 2, stroke),
          track,
          'first frame counterclockwise gap',
        );
        expectRingColor(
          image.lap(0, stroke),
          P.of(t.element(find.byType(RingTrio))).ink,
          'complete plus uses this theme ink',
        );
        await t.pump(const Duration(milliseconds: 150));
        expect(listEquals((await _sleepImage(t)).bytes, image.bytes), isTrue);
        await t.pumpWidget(const SizedBox());
      }
    }
  });
}

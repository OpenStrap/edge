import 'support/bundled_fonts.dart';
import 'support/ring_harness.dart';
// Home's three rings draw themselves in: they open empty and fill to their
// value over Motion.reveal. They do it once. A rebuild with the same values
// leaves them still, and a value that changes moves from the old sweep to the
// new one, not from zero, also when a refresh hides the ring while it reads.
// Another day's value fills from empty, and a value that goes away takes its
// arc with it. With reduced motion they are at their value at once.
//
// "Swept" is what the painter draws: its value times its draw-in progress, so
// these tests hold whether the dial animates the value or the progress.

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _full = [.82, 9 / 21, 442 / 480];

Ring _scoreRing(WidgetTester t, int index) => find
    .byType(CustomPaint)
    .evaluate()
    .map((e) => (e.widget as CustomPaint).painter)
    .whereType<Ring>()
    .elementAt(index);

Iterable<Element> _ringPaints() =>
    find.byType(CustomPaint).evaluate().where((e) {
      final painter = (e.widget as CustomPaint).painter;
      return painter is Ring || painter is StageRing;
    });

List<dynamic> _masksBelow(Finder boundary) => find
    .descendant(
      of: boundary,
      matching: find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_PendingMask',
      ),
    )
    .evaluate()
    .map((e) => e.widget as dynamic)
    .toList();

void _expectUnmaskedDials(WidgetTester t) {
  final boundaries = find.byWidgetPredicate(
    (w) => w is PendingContent && w.motion is RingLoadMotion,
  );
  expect(boundaries, findsNWidgets(3));
  for (final boundary in boundaries.evaluate()) {
    final finder = find.byElementPredicate((e) => identical(e, boundary));
    final masks = _masksBelow(finder);
    expect(masks, hasLength(1));
    expect(masks.single.pending, isFalse);
    expect(masks.single.outgoing, isFalse);
    expect(masks.single.fade, 1.0);
    final paint = find.descendant(
      of: finder,
      matching: find.byType(CustomPaint),
    );
    expect(
      paint,
      findsOneWidget,
      reason: 'each opted-in boundary owns one actual dial painter',
    );
    paint.evaluate().single.visitAncestorElements((e) {
      final widget = e.widget;
      if (widget is Opacity) {
        expect(
          widget.opacity,
          1.0,
          reason: 'the dial has no secondary opacity fade',
        );
      }
      if (widget is FadeTransition) {
        expect(
          widget.opacity.value,
          1.0,
          reason: 'the dial has no secondary animation fade',
        );
      }
      return !identical(e, boundary);
    });
  }
}

Future<List<Color>> _pixelsAt(
  WidgetTester t,
  RenderRepaintBoundary boundary,
  List<Offset> positions,
) => ringBoundaryPixels(t, boundary, positions, ratio: 3);

Future<List<Color>> _dialPixels(WidgetTester t, List<(int, double)> samples) {
  final boundary = t.renderObject<RenderRepaintBoundary>(
    find.byKey(const Key('home-pixels')),
  );
  final dials = _ringPaints().toList();
  final positions = [
    for (final (index, lap) in samples)
      () {
        final element = dials[index],
            painter = (element.widget as CustomPaint).painter;
        final box = element.renderObject! as RenderBox;
        final stroke = switch (painter) {
          final Ring p => p.stroke,
          final StageRing p => p.stroke,
          _ => throw StateError('not a dial'),
        };
        final point = ringLapPoint(box.size, stroke, lap);
        return box.localToGlobal(point, ancestor: boundary);
      }(),
  ];
  return _pixelsAt(t, boundary, positions);
}

void _expectPixel(Color actual, Color expected, String reason) =>
    expectRingColor(actual, expected, reason);

void main() {
  setUpAll(loadFonts);

  testWidgets(
    'shrinking strain leaves a half opacity ghost in its own colour then clears it',
    (t) async {
      // why: removed values must remain a dim ghost, never a lighter white trace or a live reading.
      // production: RingTrio sync -> shrinking RingTrace -> actual rendered pixels.
      // catches: lighten the shrinking ghost as if it were a growing trace
      // reaches: when strain shrinks15->6, then removed pixels have half opacity in purple and vanish once settled.
      const samples = [(1, .55), (1, .15), (1, .8)];
      await showHomeRings(t, homeRingDay(strain: 6));
      await t.pumpAndSettle();
      final empty = await _dialPixels(t, samples);
      await t.pumpWidget(const SizedBox());
      await showHomeRings(t, homeRingDay(strain: 15));
      await t.pumpAndSettle();
      final before = await _dialPixels(t, samples);
      expect(
        before[0].toARGB32(),
        isNot(empty[0].toARGB32()),
        reason: 'positive control: removed region previously held the reading',
      );
      await showHomeRings(t, homeRingDay(strain: 6));
      await t.pump(const Duration(milliseconds: 400));
      expect(homeRingSweeps(t)[1], lessThan(.55));
      final ghost = await _dialPixels(t, samples);
      _expectPixel(
        ghost[0],
        Color.lerp(empty[0], before[0], .5)!,
        'removed part is half-opacity ring ink, without white',
      );
      _expectPixel(
        ghost[1],
        before[1],
        'unchanged arc stays at its ordinary colour',
      );
      _expectPixel(ghost[2], empty[2], 'nothing paints beyond the old reading');
      await t.pumpAndSettle();
      final settled = await _dialPixels(t, samples);
      _expectPixel(settled[0], empty[0], 'no ghost remains once settled');
    },
  );

  testWidgets(
    'a short requested refresh follows the default ring placeholder clock',
    (t) async {
      // why: an unanswered requested read uses the default placeholder even if it answers quickly.
      // production: HomeRingSource refresh through the three real ring regions.
      // catches: hold an unsupported debounce or empty retained arcs during refresh
      // reaches: when a requested read answers at 50 ms, then arcs stay held under the shared dim clock and settle to the new strain.
      final source = HomeRingSource()..publish(homeRingDay());
      addTearDown(source.dispose);
      await showHomeRings(t, homeRingDay(), source: source);
      await t.pumpAndSettle();
      source.publish(null);
      await t.pump();
      await t.pump(const Duration(milliseconds: 50));
      expect(homeRingSweeps(t), nearHomeRingSweeps(_full));
      expect(_scoreRing(t, 1).opacity, lessThan(1.0));
      _expectUnmaskedDials(t);
      source.publish(homeRingDay(strain: 12));
      await t.pumpAndSettle();
      expect(
        homeRingSweeps(t),
        nearHomeRingSweeps([_full[0], 12 / 21, _full[2]]),
      );
    },
  );

  testWidgets(
    'absent strain after sync and refresh never retains a fabricated reading',
    (t) async {
      // why: the absent-reading rule requires absence to remove the prior scalar on every arrival path.
      // production: RingTrio sync and ShownScope refresh-resolve -> strain gap.
      // catches: preserve the last nonnull strain when the new reading is absent
      // reaches: when either sync or refresh resolves strain to null, then the settled sweep is zero and the caption says No strain.
      for (final refresh in [false, true]) {
        final source = HomeRingSource()..publish(homeRingDay());
        await showHomeRings(t, homeRingDay(), source: source);
        await t.pumpAndSettle();
        expect(homeRingSweeps(t)[1], closeTo(9 / 21, 1e-9));
        if (refresh) {
          source.publish(null);
          await t.pump();
          await t.pump(const Duration(milliseconds: 600));
        }
        source.publish(homeRingDay(strain: null));
        await t.pumpAndSettle();
        expect(homeRingSweeps(t)[1], 0);
        expect(find.text('No strain'), findsOneWidget);
        expect(find.text('9.0'), findsNothing);
        await t.pumpWidget(const SizedBox());
        source.dispose();
      }
    },
  );

  testWidgets('numeric captions retain default fade beside custom dial motion', (
    t,
  ) async {
    // why: sharing a section does not grant its numeric caption the ring override.
    // production: RingTrio's Slow regions around _Dial and _RingText.
    // catches: wrap the entire ring column in RingLoadMotion
    // reaches: when loaded Home builds dial and caption regions, then only the three dials use custom motion.
    await showHomeRings(t, homeRingDay());
    final dials = t
        .widgetList<Slow>(find.byType(Slow))
        .where((s) => LoadMotionRegion.of(s.child) is RingLoadMotion)
        .toList();
    expect(dials, hasLength(3));
    final captions = find.ancestor(
      of: find.text('82'),
      matching: find.byType(Slow),
    );
    expect(captions, findsWidgets);
    expect(
      t
          .widgetList<Slow>(captions)
          .every(
            (s) => identical(LoadMotionRegion.of(s.child), LoadMotion.fade),
          ),
      isTrue,
    );
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('the rings open empty and fill to their value over '
      'Motion.reveal', (t) async {
    await showHomeRings(t, homeRingDay());
    expect(homeRingSweeps(t), nearHomeRingSweeps([0, 0, 0]));

    await t.pump(Motion.reveal ~/ 2);
    final mid = homeRingSweeps(t);
    for (var i = 0; i < 3; i++) {
      expect(
        mid[i],
        allOf(greaterThan(0), lessThan(_full[i])),
        reason: 'ring $i half way through the fill',
      );
    }

    await t.pump(Motion.reveal ~/ 2);
    expect(homeRingSweeps(t), nearHomeRingSweeps(_full));
  });

  testWidgets('a rebuild with the same values does not fill again', (t) async {
    await showHomeRings(t, homeRingDay());
    await t.pumpAndSettle();
    // A sync rebuilds Home with an equal but new HomeData.
    await showHomeRings(t, homeRingDay());
    expect(homeRingSweeps(t), nearHomeRingSweeps(_full));
    await t.pump(Motion.reveal ~/ 2);
    expect(homeRingSweeps(t), nearHomeRingSweeps(_full));
  });

  for (final (from, to) in const [(9, 12), (12, 6)]) {
    testWidgets('strain $from -> $to moves from the old sweep, not from zero', (
      t,
    ) async {
      await showHomeRings(t, homeRingDay(strain: from));
      await t.pumpAndSettle();
      await showHomeRings(t, homeRingDay(strain: to));
      expect(homeRingSweeps(t)[1], closeTo(from / 21, 1e-9));
      // The other two rings did not change, so they do not move.
      expect([
        homeRingSweeps(t)[0],
        homeRingSweeps(t)[2],
      ], nearHomeRingSweeps([_full[0], _full[2]]));

      await t.pump(Motion.reveal ~/ 2);
      final mid = homeRingSweeps(t)[1];
      expect(
        mid,
        closeTo(
          from / 21 + (to - from) / 21 * Curves.easeOutCubic.transform(.5),
          1e-6,
        ),
      );

      await t.pump(Motion.reveal ~/ 2);
      expect(homeRingSweeps(t)[1], closeTo(to / 21, 1e-9));
    });
  }

  for (final strain in const [9, 6]) {
    testWidgets('another day fills from empty, not from the day before it '
        '(strain 9 -> $strain)', (t) async {
      await showHomeRings(t, homeRingDay());
      await t.pumpAndSettle();
      expect(homeRingSweeps(t), nearHomeRingSweeps(_full));

      await showHomeRings(t, homeRingDay(dayId: '2026-10-08', strain: strain));
      expect(homeRingSweeps(t), nearHomeRingSweeps([0, 0, 0]));
      await t.pump(Motion.reveal);
      expect(
        homeRingSweeps(t),
        nearHomeRingSweeps([_full[0], strain / 21, _full[2]]),
      );
      // Returning to a previously drawn identity must also start fresh,
      // including the equal-value case where both dates have strain nine.
      await showHomeRings(t, homeRingDay());
      expect(homeRingSweeps(t), nearHomeRingSweeps([0, 0, 0]));
      await t.pump(Motion.reveal);
      expect(homeRingSweeps(t), nearHomeRingSweeps(_full));
    });
  }

  testWidgets('a reading that goes away takes its arc with it at once, and '
      'fills from empty when it comes back', (t) async {
    await showHomeRings(t, homeRingDay());
    await t.pumpAndSettle();

    await showHomeRings(t, homeRingDay(scored: false));
    expect(homeRingSweeps(t), nearHomeRingSweeps([0, _full[1], _full[2]]));
    await t.pump(Motion.reveal ~/ 2);
    expect(homeRingSweeps(t), nearHomeRingSweeps([0, _full[1], _full[2]]));

    // Back before a drain would have ended: still from empty.
    await showHomeRings(t, homeRingDay());
    expect(homeRingSweeps(t), nearHomeRingSweeps([0, _full[1], _full[2]]));
    await t.pump(Motion.reveal);
    expect(homeRingSweeps(t), nearHomeRingSweeps(_full));
  });

  testWidgets('the fill waits for the placeholder to go, so all of it shows', (
    t,
  ) async {
    // why: the loading contract uses the shared exit window so none of the visible fill happens before the caption's fade-in.
    final source = HomeRingSource();
    addTearDown(source.dispose);
    await showHomeRings(t, homeRingDay(), source: source);
    await t.pump(const Duration(seconds: 1));

    // after the value lands the placeholder settles into the track for
    // the same 250 ms as the default exit; the visible arc waits for that exit.
    source.publish(homeRingDay());
    await t.pump();
    expect(homeRingSweeps(t), nearHomeRingSweeps([0, 0, 0]));
    _expectUnmaskedDials(t);
    await t.pump(Motion.loadingFade);
    expect(
      homeRingSweeps(t),
      nearHomeRingSweeps([0, 0, 0]),
      reason: 'the full default exit precedes visible fill',
    );

    await t.pump(Motion.reveal ~/ 2);
    for (final (i, v) in homeRingSweeps(t).indexed) {
      expect(v, allOf(greaterThan(0), lessThan(_full[i])));
    }
    await t.pump(Motion.reveal ~/ 2);
    expect(homeRingSweeps(t), nearHomeRingSweeps(_full));
  });

  for (final to in const [9, 12]) {
    testWidgets('a refresh that reads strain 9 -> $to does not empty the '
        'rings and fill them again', (t) async {
      // why: the old reading stays truthful until the default exit ends; an unchanged reading is the no-replay control.
      final source = HomeRingSource()..publish(homeRingDay());
      addTearDown(source.dispose);
      await showHomeRings(t, homeRingDay(), source: source);
      await t.pumpAndSettle();
      expect(homeRingSweeps(t), nearHomeRingSweeps(_full));

      // The read is slower than the fill, so a ring that drained would be empty.
      source.publish(null);
      await t.pump();
      expect(
        homeRingSweeps(t),
        nearHomeRingSweeps(_full),
        reason: 'same-day refresh holds the last supported reading',
      );
      await t.pump(const Duration(seconds: 1));
      expect(
        homeRingSweeps(t),
        nearHomeRingSweeps(_full),
        reason: 'the held arc stays visible throughout the read',
      );

      source.publish(homeRingDay(strain: to));
      await t.pump();
      expect(homeRingSweeps(t), nearHomeRingSweeps(_full));
      await t.pump(Motion.loadingFade);
      expect(
        homeRingSweeps(t),
        nearHomeRingSweeps(_full),
        reason: 'the held value lasts through the default exit',
      );
      await t.pump(Motion.reveal);
      expect(
        homeRingSweeps(t),
        nearHomeRingSweeps([_full[0], to / 21, _full[2]]),
      );
    });
  }

  testWidgets('leaving vitals only: the scores fill from empty, not from the '
      'nights counted on the dashed rings', (t) async {
    final d = HomeData(
      dayId: '2026-10-09',
      readiness: homeRingDay().readiness,
      strain: homeRingDay().strain,
      sleepMin: homeRingDay().sleepMin,
      sleepStages: homeRingDay().sleepStages,
      sleepAvgNights: 10,
      rhr: const Metric(value: 50, confidence: .8, tier: MetricTier.high),
      hrv: const Metric(value: 60, confidence: .8, tier: MetricTier.high),
      baselines: const {
        'resting_hr': {'n_valid': 10},
        'hrv': {'n_valid': 10},
      },
    );
    await showHomeRings(t, d, noScores: true);
    await t.pumpAndSettle();
    expect(
      find
          .byType(CustomPaint)
          .evaluate()
          .where((e) => (e.widget as CustomPaint).painter is DashedRing),
      hasLength(3),
    );

    await showHomeRings(t, d);
    expect(homeRingSweeps(t), nearHomeRingSweeps([0, 0, 0]));
    await t.pump(Motion.reveal);
    expect(homeRingSweeps(t), nearHomeRingSweeps(_full));
  });

  testWidgets('reduced motion: the rings are at their value on the first '
      'frame, and a change lands at once', (t) async {
    await showHomeRings(t, homeRingDay(), reduced: true);
    expect(homeRingSweeps(t), nearHomeRingSweeps(_full));

    await showHomeRings(t, homeRingDay(strain: 12), reduced: true);
    expect(homeRingSweeps(t)[1], closeTo(12 / 21, 1e-9));
  });

  testWidgets('absent and solid only nights keep their honest ring paths', (
    t,
  ) async {
    // why: the absence and missing-stage rules are numeric contracts, even with image goldens.
    // production: Home sleep model selects the measured or staged painter.
    // catches: route missing stages or absent sleep through invented stage arcs
    // reaches: when stages disappear, then measured sleep retains its .75 sweep and absent sleep draws zero; a staged night is the positive control.
    const stages = SleepStageMin(deep: 60, rem: 90, light: 180, awake: 30);
    await showHomeRings(
      t,
      homeRingDay(
        dayId: '2026-12-20',
        sleepMin: 360,
        sleepNeedMin: 480,
        stages: stages,
      ),
    );
    await t.pumpAndSettle();
    expect(
      find.byWidgetPredicate((w) => w is CustomPaint && w.painter is StageRing),
      findsOneWidget,
    );
    await showHomeRings(
      t,
      homeRingDay(
        dayId: '2026-12-20',
        sleepMin: 360,
        sleepNeedMin: 480,
        stages: null,
      ),
    );
    await t.pumpAndSettle();
    expect(
      find.byWidgetPredicate((w) => w is CustomPaint && w.painter is StageRing),
      findsNothing,
    );
    Ring sleep() => t
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((w) => w.painter)
        .whereType<Ring>()
        .last;
    expect(sleep().v * sleep().t, closeTo(.75, 1e-9));
    await showHomeRings(
      t,
      const HomeData(
        dayId: '2026-12-20',
        sleepNeedMin: Metric(value: 480, confidence: .9, tier: MetricTier.high),
      ),
    );
    await t.pumpAndSettle();
    expect(sleep().v * sleep().t, 0);
  });
}

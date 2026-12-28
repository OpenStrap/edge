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

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _target = {'value': 12.0, 'low': 10.0, 'high': 14.0};

Metric _m(num v) => Metric(value: v, confidence: .8, tier: MetricTier.high);

HomeData _day(
  double? strain, {
  Map<String, dynamic>? target = _target,
  String? note,
}) => HomeData(
  dayId: '2026-10-04',
  readiness: _m(68),
  strain: strain == null ? Metric(note: note) : _m(strain),
  sleepMin: _m(412),
  sleepNeedMin: _m(486),
  strainTarget: target,
);

Future<void> _pump(
  WidgetTester t,
  HomeData d, {
  double textScale = 1,
  Brightness theme = Brightness.light,
  bool noScores = false,
}) async {
  t.view.physicalSize = const Size(390 * 3, 1600 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    MaterialApp(
      theme: buildTheme(theme),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(390, 1600),
          textScaler: TextScaler.linear(textScale),
        ),
        child: Scaffold(
          body: SingleChildScrollView(
            child: RingTrio(d: d, noScores: noScores),
          ),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
}

/// Records every canvas call, in order.
class _Canvas implements Canvas {
  final calls = <Invocation>[];
  @override
  dynamic noSuchMethod(Invocation i) => calls.add(i);
}

/// One ring as drawn: its painter's calls at its laid-out size.
class _Drawn {
  final List<Invocation> calls;
  final Size size;
  _Drawn(this.calls, this.size);

  Offset get centre => size.center(Offset.zero);

  Iterable<Invocation> named(Symbol m) => calls.where((c) => c.memberName == m);

  // A Paint keeps its colour as 32-bit floats, so compare 8-bit channels.
  static bool _is(Paint p, Color c) => p.color.toARGB32() == c.toARGB32();

  Iterable<Invocation> lines(Color c) =>
      named(#drawLine).where((i) => _is(i.positionalArguments[2] as Paint, c));

  Iterable<Invocation> arcs(Color c) =>
      named(#drawArc).where((i) => _is(i.positionalArguments[4] as Paint, c));
}

/// Every ring on the card, in tree order: recovery, strain, sleep. With
/// [scoreRingsOnly], only the [Ring]s: the dashed calibrating rings of Vitals
/// only draw their own beads.
List<_Drawn> _rings(WidgetTester t, {bool scoreRingsOnly = false}) => [
  for (final e in find.byType(CustomPaint).evaluate())
    if ((e.widget as CustomPaint).painter case final CustomPainter p
        when p is Ring ||
            (!scoreRingsOnly && (p is StageRing || p is DashedRing)))
      () {
        final canvas = _Canvas();
        final size = (e.renderObject! as RenderBox).size;
        p.paint(canvas, size);
        return _Drawn(canvas.calls, size);
      }(),
];

P _p(WidgetTester t) => P.of(t.element(find.byType(RingTrio)));

/// Where [f] of a lap sits, as an angle from 12 o'clock, clockwise.
double _angle(double f) => -pi / 2 + 2 * pi * f;

double _norm(double a) => (a % (2 * pi) + 2 * pi) % (2 * pi);

/// The tick: a line in body ink across the whole stroke at [lap].
void _expectTick(
  WidgetTester t,
  _Drawn ring,
  double lap, {
  required double stroke,
}) {
  final p = _p(t);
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
    _norm((b - a).direction),
    closeTo(_norm(_angle(lap)), 1e-6),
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
  group("Home's strain ring shows the day's strain target", () {
    testWidgets('strain below the range: a tick at 12.0 and a zone 10.0–14.0', (
      t,
    ) async {
      await _pump(t, _day(9.2));
      final strain = _rings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      final zone = strain.arcs(_p(t).ink3).toList();
      expect(zone, hasLength(1), reason: 'one zone, in muted ink');
      final args = zone.single.positionalArguments;
      expect(args[1] as double, closeTo(_angle(10 / 21), 1e-9));
      expect(args[2] as double, closeTo(2 * pi * 4 / 21, 1e-9));
      expect((args[4] as Paint).style, PaintingStyle.stroke);
      expect(
        (args[4] as Paint).strokeWidth,
        lessThan(7),
        reason: 'a thin line along the track, not a second arc',
      );
    });

    testWidgets('dark theme: the same marks, in the dark inks', (t) async {
      await _pump(t, _day(9.2), theme: Brightness.dark);
      final strain = _rings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      expect(strain.arcs(_p(t).ink3), hasLength(1));
    });

    testWidgets('strain inside the range: the zone starts past the arc', (
      t,
    ) async {
      await _pump(t, _day(11.4));
      final strain = _rings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      final zone = strain.arcs(_p(t).ink3).single.positionalArguments;
      final start = zone[1] as double, sweep = zone[2] as double;
      expect(
        start,
        greaterThan(_angle(11.4 / 21)),
        reason: 'the arc covers the part of the zone it has passed',
      );
      expect(start + sweep, closeTo(_angle(14 / 21), 1e-9));
    });

    testWidgets('strain above the range: no zone, the tick on the arc', (
      t,
    ) async {
      await _pump(t, _day(15.3));
      final strain = _rings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      expect(strain.arcs(_p(t).ink3), isEmpty);
    });

    testWidgets('no strain reading yet: the whole target, on an empty ring', (
      t,
    ) async {
      await _pump(t, _day(null));
      expect(find.text('No strain'), findsOneWidget);
      final strain = _rings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      final zone = strain.arcs(_p(t).ink3).single.positionalArguments;
      expect(zone[1] as double, closeTo(_angle(10 / 21), 1e-9));
      expect(zone[2] as double, closeTo(2 * pi * 4 / 21, 1e-9));
    });

    testWidgets('calibrating: the dashes count days, so no mark', (t) async {
      await _pump(t, _day(null, note: 'need_baseline:have=3,need=7'));
      expect(find.text('No strain'), findsNothing);
      final strain = _rings(t)[1];
      expect(strain.lines(_p(t).ink), isEmpty);
      expect(
        strain
            .arcs(_p(t).ink3)
            .where((a) => (a.positionalArguments[4] as Paint).strokeWidth < 7),
        isEmpty,
      );
    });

    testWidgets('a target with no range: the tick alone', (t) async {
      await _pump(t, _day(9.2, target: const {'value': 12.0}));
      final strain = _rings(t)[1];
      _expectTick(t, strain, 12 / 21, stroke: 7);
      expect(strain.named(#drawArc), isEmpty);
    });

    testWidgets('large text: the small ring in the row layout has it too', (
      t,
    ) async {
      await _pump(t, _day(9.2), textScale: 3.1);
      expect(t.takeException(), isNull);
      final strain = _rings(t)[1];
      expect(strain.size.width, 56, reason: 'the row layout');
      _expectTick(t, strain, 12 / 21, stroke: 5);
      expect(strain.arcs(_p(t).ink3), hasLength(1));
    });

    testWidgets('no target (no plan): no mark on any ring', (t) async {
      await _pump(t, _day(9.2, target: null));
      for (final ring in _rings(t)) {
        expect(ring.named(#drawLine), isEmpty);
        expect(ring.named(#drawArc), isEmpty);
      }
    });

    testWidgets('only the strain ring is marked', (t) async {
      await _pump(t, _day(9.2));
      final rings = _rings(t);
      for (final i in [0, 2]) {
        expect(rings[i].named(#drawLine), isEmpty);
        expect(rings[i].named(#drawArc), isEmpty);
      }
    });

    testWidgets('Vitals only: no strain ring, so no target, even with one', (
      t,
    ) async {
      await _pump(t, _day(9.2), noScores: true);
      expect(find.text('Strain'), findsNothing);
      for (final ring in _rings(t, scoreRingsOnly: true)) {
        expect(ring.named(#drawLine), isEmpty);
        expect(ring.named(#drawArc), isEmpty);
      }
    });
  });

  group('odd targets', () {
    testWidgets('no value: nothing to aim at, so no mark', (t) async {
      await _pump(t, _day(9.2, target: const {'low': 10.0, 'high': 14.0}));
      expect(_rings(t)[1].named(#drawLine), isEmpty);
      expect(_rings(t)[1].named(#drawArc), isEmpty);
    });

    testWidgets('a range with one end, or the wrong way round: tick only', (
      t,
    ) async {
      for (final target in const [
        {'value': 12.0, 'low': 10.0},
        {'value': 12.0, 'low': 14.0, 'high': 10.0},
      ]) {
        await _pump(t, _day(9.2, target: target));
        final strain = _rings(t)[1];
        _expectTick(t, strain, 12 / 21, stroke: 7);
        expect(strain.named(#drawArc), isEmpty, reason: '$target');
      }
    });

    testWidgets('past 21: held at the end of the lap', (t) async {
      await _pump(
        t,
        _day(9.2, target: const {'value': 25.0, 'low': 20.0, 'high': 30.0}),
      );
      final strain = _rings(t)[1];
      _expectTick(t, strain, 1, stroke: 7);
      final zone = strain.arcs(_p(t).ink3).single.positionalArguments;
      // The arc's round start cap reaches half a stroke back past 12 o'clock.
      final r = strain.size.shortestSide / 2 - 7 / 2;
      final end = (zone[1] as double) + (zone[2] as double);
      expect(end, lessThan(_angle(1) - 7 / 2 / r));
      expect(end, greaterThan(_angle(1) - 7 / r));
    });

    testWidgets('past 21 with no arc: the zone runs to the end of the lap', (
      t,
    ) async {
      await _pump(
        t,
        _day(0, target: const {'value': 20.0, 'low': 19.0, 'high': 30.0}),
      );
      final zone = _rings(t)[1].arcs(_p(t).ink3).single.positionalArguments;
      expect(
        (zone[1] as double) + (zone[2] as double),
        closeTo(_angle(1), 1e-9),
      );
    });
  });
}

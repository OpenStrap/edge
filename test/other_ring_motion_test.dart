import 'support/bundled_fonts.dart';
import 'support/ring_harness.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<List<Color>> _mountedPoints(
  WidgetTester t,
  RingPlace place,
  List<Offset> local,
) {
  final boundary = t.renderObject<RenderRepaintBoundary>(
    find.byKey(const Key('other-ring-pixels')),
  );
  final box = ringCallerElement(place).renderObject! as RenderBox;
  return ringBoundaryPixels(t, boundary, [
    for (final p in local) box.localToGlobal(p, ancestor: boundary),
  ], ratio: 2);
}

Offset _point(RingPlace place, double lap) {
  final box = ringCallerElement(place).renderObject! as RenderBox;
  return box.size.center(Offset.zero) +
      Offset(math.sin(2 * math.pi * lap), -math.cos(2 * math.pi * lap)) *
          (box.size.width / 2 - callerRing(place).stroke / 2);
}

Future<Color> _mountedTrack(WidgetTester t, RingPlace place) async =>
    (await _mountedPoints(t, place, [_point(place, .95)])).single;

class _Repo extends RingCallerRepo {}

AppState _app(_Repo repo) => ringCallerApp(repo);
HomeLoad _homeModel(WidgetTester t) => homeCallerModel(t);

Widget _live(RingPlace place) => liveRingCaller(place);

dynamic _nearestMask(Element e) {
  dynamic result;
  e.visitAncestorElements((a) {
    if (a.widget.runtimeType.toString() == '_PendingMask') {
      result = a.widget;
      return false;
    }
    return true;
  });
  expect(result, isNotNull);
  return result;
}

Element _figure(String text) {
  final values = find
      .byWidgetPredicate((w) => w is Figure && w.text == text)
      .evaluate()
      .toList();
  expect(values, isNotEmpty, reason: 'the actual figure $text is mounted');
  return values.first;
}

Future<void> _reload(WidgetTester t, RingPlace place, LoadCause cause) async {
  if (place == RingPlace.homeSteps) {
    await _homeModel(t).refresh(cause);
    return;
  }
  final dynamic state = t.state(
    place == RingPlace.recovery
        ? find.byType(ReadinessDetail)
        : find.byType(MetricDetail),
  );
  await state.load(cause);
}

Future<_Repo> _pending(
  WidgetTester t,
  RingPlace place, {
  bool reduced = false,
  num? steps = 6400,
  num recovery = 82,
}) async {
  final repo = _Repo()
    ..steps = steps
    ..recovery = recovery
    ..gate = Completer<void>();
  final app = _app(repo);
  addTearDown(app.dispose);
  await mountRingCaller(t, _live(place), app: app, reduced: reduced);
  await t.pump();
  expect(repo.reads, greaterThan(0));
  return repo;
}

Future<_Repo> _ready(
  WidgetTester t,
  RingPlace place, {
  num? steps = 6400,
  num recovery = 82,
}) async {
  final repo = await _pending(t, place, steps: steps, recovery: recovery);
  repo.gate!.complete();
  await t.pump();
  await t.pump(const Duration(milliseconds: 200));
  await t.pumpAndSettle();
  return repo;
}

void main() {
  setUpAll(loadFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets('a Home Sync keeps Vitals gauge centre icons in their reading ink', (
    t,
  ) async {
    // why: a background Sync read must leave no visible flash in accepted readings.
    // production: HomeScreen with Vitals only enabled and twenty-night baselines.
    // catches: mute a kept gauge centre as soon as its section becomes unread
    // reaches: when a Sync answers after six hundred milliseconds, then both coloured gauge centres remain unchanged on every sampled frame.
    await Prefs.reload();
    VitalsOnlyMode.instance.set(true);
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    final repo = _Repo()
      ..vitals = true
      ..gate = Completer<void>();
    final app = _app(repo);
    addTearDown(app.dispose);
    await mountRingCaller(t, _live(RingPlace.homeSteps), app: app);
    await t.pump();
    Color icon(HomeRingKind kind) => t
        .widget<Icon>(
          find.descendant(
            of: find.byKey(ValueKey(kind)),
            matching: find.byType(Icon),
          ),
        )
        .color!;
    final p = P.of(t.element(find.byType(RingTrio)));
    for (final kind in [HomeRingKind.restingHr, HomeRingKind.hrv]) {
      expect(
        icon(kind).toARGB32(),
        p.ink3.toARGB32(),
        reason: 'a day with no accepted reading has a muted centre',
      );
    }
    repo.gate!.complete();
    await t.pumpAndSettle();
    expect(
      t
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((w) => w.painter)
          .whereType<BaselineGauge>(),
      hasLength(2),
    );
    final inks = [p.on(C.red).toARGB32(), p.on(C.green).toARGB32()];
    List<int> icons() => [
      for (final kind in [HomeRingKind.restingHr, HomeRingKind.hrv])
        icon(kind).toARGB32(),
    ];
    expect(icons(), inks);
    repo.gate = Completer<void>();
    final read = _homeModel(t).refresh(LoadCause.sync);
    await t.pump();
    var elapsed = 0;
    for (final at in [for (var ms = 0; ms < 600; ms += 16) ms, 600]) {
      await t.pump(Duration(milliseconds: at - elapsed));
      elapsed = at;
      expect(icons(), inks, reason: 'kept reading during Sync at ${at}ms');
    }
    repo.gate!.complete();
    await t.pump();
    await read;
    expect(
      icons(),
      inks,
      reason: 'the Sync answer does not recolour either centre',
    );
    for (var frame = 0; frame < 20; frame++) {
      await t.pump(const Duration(milliseconds: 16));
      expect(
        icons(),
        inks,
        reason: 'unchanged centre after release, frame $frame',
      );
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('Recovery state line lands under the same ink as its score', (
    t,
  ) async {
    // why: an explanation of a reading cannot appear before the masked score.
    // production: ReadinessDetail through its repository-backed initial load.
    // catches: mount the state-line Slow only when the answer arrives
    // reaches: when a provisional score lands, then its state line and score share the outgoing ink until their common release.
    final repo = _Repo()
      ..stateLine = true
      ..gate = Completer<void>();
    final app = _app(repo);
    addTearDown(app.dispose);
    await mountRingCaller(t, _live(RingPlace.recovery), app: app);
    await t.pump(const Duration(milliseconds: 300));
    repo.gate!.complete();
    await t.pump();
    expect(find.text('Finishing up'), findsOneWidget);
    for (final elapsed in [0, 100]) {
      await t.pump(Duration(milliseconds: elapsed));
      final dynamic score = _nearestMask(_figure('82'));
      final dynamic line = _nearestMask(
        find.text('Finishing up').evaluate().single,
      );
      expect(
        score.pending,
        isTrue,
        reason: 'positive control: the score is still under ink',
      );
      expect(
        line.pending,
        isTrue,
        reason: 'the line must remain under the same ink',
      );
      expect(line.outgoing, score.outgoing);
      expect(line.fade, score.fade);
    }
    await t.pumpAndSettle();
    expect(
      _nearestMask(find.text('Finishing up').evaluate().single).pending,
      isFalse,
    );
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('retry mounted Recovery holds its kept sweep without a fresh draw', (
    t,
  ) async {
    // why: remounting a known same-day reading is a refresh, not a new arrival.
    // production: ReadinessDetail failure card and its real Try again action.
    // catches: initialise a remounted held ring or its overflow plus at zero and animate to the kept value
    // reaches: when retry replaces a failed card with the kept Recovery or past-goal Steps reading, then its sweep and any plus are settled on that first frame and stay held.
    for (final (place, sweep) in [
      (RingPlace.recovery, .82),
      (RingPlace.detailSteps, 1.3),
    ]) {
      final repo = _Repo()..steps = 10400;
      final app = _app(repo);
      addTearDown(app.dispose);
      await mountRingCaller(t, _live(place), app: app);
      await t.pumpAndSettle();
      expect(callerSweep(place), closeTo(sweep, 1e-9));
      repo.fail = true;
      await _reload(t, place, LoadCause.pullToRefresh);
      await t.pumpAndSettle();
      expect(find.text('Try again'), findsOneWidget);
      expect(
        find
            .byType(CustomPaint)
            .evaluate()
            .where((e) => (e.widget as CustomPaint).painter is Ring),
        isEmpty,
      );
      repo
        ..fail = false
        ..gate = Completer<void>();
      await t.tap(find.text('Try again'));
      await t.pump();
      if (sweep > 1) {
        expect(
          callerRing(place).plus,
          1.0,
          reason:
              'a kept overflow reading has its settled plus on the first frame',
        );
      }
      expect(
        callerSweep(place),
        closeTo(sweep, 1e-9),
        reason: 'the kept reading does not arrive from zero',
      );
      await t.pump(const Duration(milliseconds: 100));
      expect(callerSweep(place), closeTo(sweep, 1e-9));
      await t.pump(const Duration(milliseconds: 250));
      expect(callerSweep(place), closeTo(sweep, 1e-9));
      await t.pump(const Duration(milliseconds: 450));
      expect(
        callerSweep(place),
        closeTo(sweep, 1e-9),
        reason: 'a long retry never draws the kept reading in again',
      );
      repo.gate!.complete();
      await t.pumpAndSettle();
      expect(callerSweep(place), closeTo(sweep, 1e-9));
      await t.pumpWidget(const SizedBox());
    }
  });

  testWidgets('each shipped dial isolates its animated paint', (t) async {
    // why: placeholder ticks must not repaint the surrounding card.
    // production: actual Home Steps, Steps detail and Recovery RingDial CustomPaint boundaries.
    // catches: omit the dedicated dial RepaintBoundary
    // reaches: when each shipped caller animates, then the nearest repaint boundary has exactly the dial dimensions.
    for (final place in RingPlace.values) {
      await _pending(t, place, recovery: 24);
      await t.pump(const Duration(milliseconds: 199));
      final element = ringCallerElement(place);
      Element? boundary;
      element.visitAncestorElements((e) {
        if (e.widget is RepaintBoundary) {
          boundary = e;
          return false;
        }
        return true;
      });
      expect(boundary, isNotNull);
      expect(
        (boundary!.renderObject! as RenderBox).size,
        Size.square(ringCallerSize(place)),
        reason:
            'the test root/card boundary cannot stand in for the dial boundary',
      );
      expect((element.widget as CustomPaint).painter, isA<Ring>());
      await t.pumpWidget(const SizedBox());
    }
  });

  testWidgets(
    'caller absence removes old readings and reduced loading lands on the settled track',
    (t) async {
      // why: fresh absence fixtures missed stale rings and a reduced-motion loading handoff.
      // production: real Steps model refresh plus both detail and Home reduced loading paths.
      // catches: retain an old absent value or retain placeholder ink with reduced motion
      // reaches: when a read removes steps, then the old ring disappears or becomes track; reduced loading is settled on its release frame.
      for (final place in [RingPlace.homeSteps, RingPlace.detailSteps]) {
        await t.pumpWidget(const SizedBox());
        final repo = await _ready(t, place);
        expect(callerSweep(place), closeTo(.8, 1e-9));
        repo.steps = null;
        final read = _reload(t, place, LoadCause.background);
        await t.pump();
        await read;
        await t.pumpAndSettle();
        final rings = find
            .byType(CustomPaint)
            .evaluate()
            .where(
              (e) =>
                  (e.widget as CustomPaint).painter is Ring &&
                  (e.renderObject! as RenderBox).size.width ==
                      ringCallerSize(place),
            )
            .toList();
        expect(rings, hasLength(place == RingPlace.homeSteps ? 0 : 1));
      }
      // The final iteration is the live detail transition, not a fresh absent fixture.
      expect(callerSweep(RingPlace.detailSteps), 0);
      expect(
        find.byWidgetPredicate(
          (w) => w is Text && (w.data ?? '').contains('%'),
        ),
        findsNothing,
      );
      expectRingColor(
        callerLapPixel(
          await paintCallerRing(t, RingPlace.detailSteps),
          .1,
          callerRing(RingPlace.detailSteps).stroke,
        ),
        callerRing(RingPlace.detailSteps).track,
        'removing an existing reading clears the old arc',
      );
      await t.pumpWidget(const SizedBox());
      await mountRingCaller(
        t,
        ringCallerScreen(RingPlace.detailSteps, null),
        reduced: true,
      );
      expect(callerSweep(RingPlace.detailSteps), 0);
      expectRingColor(
        callerLapPixel(
          await paintCallerRing(t, RingPlace.detailSteps),
          .1,
          callerRing(RingPlace.detailSteps).stroke,
        ),
        callerRing(RingPlace.detailSteps).track,
        'absent gauge has no old arc',
      );
      expect(find.text('0%'), findsNothing);
      await t.pumpWidget(const SizedBox());
      for (final place in RingPlace.values) {
        final repo = await _pending(t, place, reduced: true);
        repo.gate!.complete();
        await t.pump();
        expect(
          callerSweep(place),
          0,
          reason: 'the placeholder minimum still applies',
        );
        await t.pump(const Duration(milliseconds: 200));
        expect(
          callerSweep(place),
          closeTo(place == RingPlace.recovery ? .82 : .8, 1e-9),
        );
        expectRingColor(
          await _mountedTrack(t, place),
          P.of(ringCallerElement(place)).track,
          'reduced landing has settled track, not placeholder ink',
        );
        await t.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets(
    'detail rings snap to the reading when reduced motion is enabled during a fill',
    (t) async {
      // why: checking reduced motion only at mount misses a controller already running.
      // production: existing MetricDetail or ReadinessDetail ring and a changed MediaQuery setting.
      // catches: gate motion only in initState instead of observing a live accessibility change
      // reaches: when reduced motion turns on during a reveal, then each existing detail ring lands in that same frame.
      for (final place in [RingPlace.detailSteps, RingPlace.recovery]) {
        final reading = place == RingPlace.recovery ? 82 : 6400,
            target = place == RingPlace.recovery ? .82 : .8;
        await mountRingCaller(t, ringCallerScreen(place, reading));
        await t.pump();
        await t.pump(const Duration(milliseconds: 160));
        expect(callerSweep(place), greaterThan(0));
        expect(callerSweep(place), lessThan(target));
        await mountRingCaller(
          t,
          ringCallerScreen(place, reading),
          reduced: true,
        );
        expect(callerSweep(place), closeTo(target, 1e-9));
        expect(
          callerLapPixel(
            await paintCallerRing(t, place),
            .1,
            callerRing(place).stroke,
          ).toARGB32(),
          isNot(callerRing(place).track.toARGB32()),
        );
        await t.pumpWidget(const SizedBox());
      }
    },
  );
}

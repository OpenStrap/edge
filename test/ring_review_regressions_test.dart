import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'support/ring_harness.dart';
import 'support/loading_tabs_repo.dart';

List<Ring> rings(WidgetTester t) => t
    .widgetList<CustomPaint>(find.byType(CustomPaint))
    .map((w) => w.painter)
    .whereType<Ring>()
    .toList();

void main() {
  for (final dayChange in [false, true]) {
    testWidgets(
      'reduced motion finishes active ${dayChange ? "target" : "reading"} dim',
      (t) async {
        final data = targetRingDay(9);
        final source = HomeRingSource.target()..publish(data);
        addTearDown(source.dispose);
        await showHomeRings(t, data, source: source, settle: true);
        source.publish(null, identity: dayChange ? '2026-10-05' : data.dayId);
        await t.pump();
        await t.pump(const Duration(milliseconds: 100));
        double opacity() => dayChange
            ? rings(t).firstWhere((r) => r.target != null).target!.opacity
            : rings(t).first.opacity;
        expect(opacity(), greaterThan(.55));
        await showHomeRings(t, data, source: source, reduced: true);
        expect(opacity(), inInclusiveRange(.4499, .5501));
        final landed = opacity();
        await t.pump(const Duration(milliseconds: 50));
        expect(opacity(), closeTo(landed, 1e-9));
      },
    );
  }

  testWidgets(
    'single-color shrink trace retains the displayed band at retarget',
    (t) async {
      Future<void> show(double value, Color color) => mountRingSurface(
        t,
        RingDial(
          RingReading(color: color, frac: value),
          section: null,
          placeholder: C.green,
          stroke: 14,
          size: 150,
        ),
      );
      await show(.82, C.green);
      await t.pumpAndSettle();
      final old = rings(t).single.color;
      await show(.24, C.red);
      await t.pump(const Duration(milliseconds: 100));
      expect(rings(t).single.trace!.was, isNotNull);
      expect(rings(t).single.trace!.was!.single.color, old);
      final displayed = rings(t).single.color;
      await show(.1, C.orange);
      await t.pump(const Duration(milliseconds: 50));
      expect(rings(t).single.trace!.was!.single.color, displayed);
    },
  );

  testWidgets('background Sync revision preserves a pending pull request', (
    t,
  ) async {
    final repo = LoadingTabsRepo();
    final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    await t.pumpAndSettle();
    final model = homeCallerModel(t);
    final first = repo.hold('today');
    final pull = model.refresh(LoadCause.pullToRefresh);
    final done = Completer<void>();
    final sync = model.whileSyncing(() => done.future);
    final second = repo.hold('today');
    app.bumpInsights();
    await loadingFrames(t);
    final cause = model.section(HomeSection.core)!.cause;
    final third = repo.hold('today');
    final filter = model.refresh(LoadCause.filter);
    final explicit = model.section(HomeSection.core)!.cause;
    first.complete(repo.today());
    second.complete(repo.today());
    third.complete(repo.today());
    done.complete();
    await pull;
    await sync;
    await filter;
    await loadingFrames(t);
    expect(explicit, LoadCause.filter);
    expect(
      cause,
      LoadCause.pullToRefresh,
      reason: 'a Sync must not downgrade the pending requested read',
    );
    final next = repo.hold('today');
    final background = model.refresh(LoadCause.background);
    expect(model.section(HomeSection.core)!.cause, LoadCause.background);
    next.complete(repo.today());
    await background;
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a night whose stages add up to a hair under 100% is closed',
      (t) async {
    Future<List<int>> pixels(List<double> parts) async {
      final rec = ui.PictureRecorder();
      StageRing([
        for (final (i, v) in parts.indexed)
          RingArc([C.blue, C.green, C.orange, C.red][i], v),
      ], const Color(0xFF334455), background: const Color(0xFF101418))
          .paint(Canvas(rec), const Size.square(100));
      final image = await rec.endRecording().toImage(100, 100);
      final data = await image.toByteData();
      image.dispose();
      return data!.buffer.asUint8List();
    }

    const night = [60 / 491, 80 / 491, 340 / 491, 11 / 491];
    int off(List<int> a, List<int> b) =>
        [for (var i = 0; i < a.length; i++) (a[i] - b[i]).abs()].where((d) => d > 8).length;
    await t.runAsync(() async {
      final whole = await pixels(night);
      final hair = await pixels([...night.take(3), 11 / 491 - 1e-12]);
      final open = await pixels([...night.take(3), 11 / 491 - .01]);
      expect(off(whole, hair), 0);
      expect(off(whole, open), greaterThan(40), reason: '99% still shows its gap');
    });
  });

  testWidgets('a shrink trace keeps the colour a short tail was drawn in',
      (t) async {
    Future<void> show(num sleep, SleepStageMin stages) =>
        showHomeRings(t, homeRingDay(sleepMin: sleep, sleepNeedMin: 480, stages: stages));
    await show(400, const SleepStageMin(deep: 60, rem: 90, light: 250, awake: 10));
    await t.pumpAndSettle();
    StageRing night() => t
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((w) => w.painter)
        .whereType<StageRing>()
        .single;
    final drawn = shortTail(night().arcs).last.color;
    expect(drawn, isNot(night().arcs.last.color));
    await show(300, const SleepStageMin(deep: 45, rem: 68, light: 187, awake: 8));
    await t.pump(const Duration(milliseconds: 100));
    expect(night().trace!.was!.last.color, drawn);
  });

  testWidgets('Home is syncing until the last of two Syncs is done', (t) async {
    await mountLoadingTab(t, LoadingTabsRepo(), const HomeScreen(hour: 9));
    await t.pumpAndSettle();
    final model = homeCallerModel(t);
    for (final fails in [false, true]) {
      final first = Completer<void>();
      final running = model.whileSyncing(() => first.future);
      // The second finds the device busy and comes straight back.
      await model
          .whileSyncing(() async => fails ? throw StateError('busy') : null)
          .then<void>((_) {}, onError: (_) {});
      expect(model.syncing, isTrue);
      first.complete();
      await running;
      expect(model.syncing, isFalse);
      expect(model.section(HomeSection.sync), isNull);
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a ring scrolled away during a Sync stops pulsing', (t) async {
    final frames = <LoadMotionFrame>[];
    Widget page(bool pending) => MaterialApp(
          home: ListView(children: [
            PendingContent(
              pending: pending,
              refreshing: pending,
              query: 'night',
              child: LoadMotionRegion(
                motion: RingLoadMotion(onFrame: frames.add, syncing: true),
                child: const SizedBox(width: 96, height: 96),
              ),
            ),
            const SizedBox(height: 2000),
          ]),
        );
    await t.pumpWidget(page(false));
    await t.pumpWidget(page(true));
    await t.pumpWidget(page(false));
    await t.pump(const Duration(seconds: 1));
    frames.clear();
    await t.pump(const Duration(milliseconds: 300));
    expect(frames, isNotEmpty, reason: 'the dim outlasts the value under a Sync');
    // Just off the screen: still built, not seen.
    t.state<ScrollableState>(find.byType(Scrollable)).position.jumpTo(150);
    await t.pump();
    await t.pump();
    frames.clear();
    await t.pump(const Duration(milliseconds: 300));
    expect(frames, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a shrink that also loses its target keeps the target shades',
      (t) async {
    Future<void> show(double value, RingPlan? plan) => mountRingSurface(
          t,
          RingDial(
            RingReading(color: C.purple, frac: value, plan: plan),
            section: null,
            placeholder: C.green,
            stroke: 14,
            size: 150,
          ),
        );
    await show(.8, (at: .5, low: .4, high: .6));
    await t.pumpAndSettle();
    final shades = rings(t).single.sections!.map((a) => a.color).toList();
    expect(shades.length, greaterThan(1));
    await show(.5, null);
    await t.pump(const Duration(milliseconds: 100));
    expect(rings(t).single.trace!.was!.map((a) => a.color), shades);
  });

  testWidgets('a reading that changes as the Sync starts is still handed over',
      (t) async {
    final frames = <LoadMotionFrame>[];
    Widget page(int reading, bool syncing) => MaterialApp(
          home: PendingContent(
            pending: false,
            query: 'night',
            child: LoadMotionRegion(
              motion: RingLoadMotion(
                  onFrame: frames.add, reading: reading, syncing: syncing),
              child: const SizedBox(width: 96, height: 96),
            ),
          ),
        );
    await t.pumpWidget(page(1, false));
    await t.pumpWidget(page(2, true));
    await t.pump(const Duration(seconds: 1));
    expect(frames.where((f) => f.phase == LoadMotionPhase.reveal || f.revealed),
        hasLength(1));
    await t.pumpWidget(const SizedBox());
  });
}

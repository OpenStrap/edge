import 'dart:async';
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
}

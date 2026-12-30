import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'support/loading_tabs_repo.dart';
import 'support/ring_harness.dart';

List<double> _opacities(WidgetTester t) => [
  for (final paint in t.widgetList<CustomPaint>(find.byType(CustomPaint)))
    if (paint.painter case final Ring r)
      r.opacity
    else if (paint.painter case final StageRing r)
      r.opacity,
];
Matcher get _dimmed => everyElement(inInclusiveRange(.4499, .5501));
Matcher get _full => everyElement(closeTo(1, 1e-9));

void main() {
  testWidgets('a Sync dims every ring like a pull to refresh', (t) async {
    // catches: a different dim level, easing curve or pulse for Sync.
    Future<List<List<double>>> frames(LoadCause cause) async {
      final source = HomeRingSource()..publish(homeRingDay());
      addTearDown(source.dispose);
      await showHomeRings(t, homeRingDay(), source: source, settle: true);
      source.cause = cause;
      source.publish(null);
      await t.pump();
      final result = [_opacities(t)];
      for (var i = 0; i < 12; i++) {
        await t.pump(const Duration(milliseconds: 50));
        result.add(_opacities(t));
      }
      await t.pumpWidget(const SizedBox());
      return result;
    }

    final pull = await frames(LoadCause.pullToRefresh);
    final sync = await frames(LoadCause.sync);
    expect(sync.first, hasLength(3));
    expect(sync.first, _full);
    expect(sync[5], _dimmed);
    for (final (i, frame) in sync.indexed) {
      expect(
        frame,
        pairwiseCompare<double, double>(
          pull[i],
          (a, b) => (a - b).abs() < 1e-9,
          'the same dim',
        ),
        reason: '${i * 50} ms',
      );
    }
  });

  testWidgets(
    'failed or cancelled Syncs release the dim after the last owner',
    (t) async {
      // catches: clearing only on success, or using a flag instead of a count.
      final repo = LoadingTabsRepo();
      await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
      await t.pumpAndSettle();
      final model = homeCallerModel(t);
      expect(_opacities(t), hasLength(greaterThan(3)));
      for (final reason in ['failed', 'cancelled']) {
        final first = Completer<void>(), last = Completer<void>();
        Object? thrown;
        final a = model
            .whileSyncing(() => first.future)
            .then<void>((_) {}, onError: (Object e) => thrown = e);
        final b = model.whileSyncing(() => last.future);
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        expect(_opacities(t), _dimmed);
        // A client cancellation rejects its operation Future just like failure.
        first.completeError(StateError(reason));
        await a;
        expect(thrown, isStateError);
        await t.pump();
        await t.pump(const Duration(milliseconds: 500));
        expect(_opacities(t), _dimmed);
        last.complete();
        await b;
        await t.pump();
        await t.pump(const Duration(milliseconds: 125));
        expect(_opacities(t), everyElement(inExclusiveRange(.7, .8)));
        await t.pump(const Duration(milliseconds: 125));
        expect(_opacities(t), _full);
      }
      Object? thrown;
      await model
          .whileSyncing(() => throw StateError('no band'))
          .then<void>((_) {}, onError: (Object e) => thrown = e);
      expect(thrown, isStateError);
      await t.pumpAndSettle();
      expect(_opacities(t), _full);
      final done = Completer<void>();
      final outliving = model.whileSyncing(() => done.future);
      await t.pump();
      await t.pump(const Duration(milliseconds: 250));
      expect(_opacities(t), _dimmed);
      await t.pumpWidget(const SizedBox());
      done.complete();
      await outliving;
      expect(t.takeException(), isNull, reason: 'a disposed Home has no listener');
    },
  );
}

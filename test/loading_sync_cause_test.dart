import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'support/loading_tabs_repo.dart';

// Requested causes are day, range, picker, Retry,
// pull-to-refresh and Sync. A saved-data revision is background, unless an
// explicit Sync the wearer started fired it: then it is a requested read.

class _SyncingApp extends LoadingTabsApp {
  final syncing = Completer<void>();
  @override
  bool get isPaired => true;
  @override
  Future<void> syncNow() => syncing.future;
}

Finder get _masked =>
    find.byWidgetPredicate((w) => w is PendingContent && w.pending);

void main() {
  // why: a read begun before Sync cannot answer the new request.
  // # catches: clearing Sync waiters for every accepted read.
  testWidgets('a pre-Sync read does not consume the Sync answer', (t) async {
    final repo = LoadingTabsRepo();
    final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    selectLoadingDay(t, loadingYesterday);
    await loadingFrames(t);
    final model = t.widget<ShownScope>(find.byType(ShownScope).first).source as HomeLoad;
    final old = repo.hold('home:$loadingYesterday');
    app.bumpInsights();
    await loadingFrames(t);
    final done = Completer<void>();
    final sync = model.whileSyncing(() => done.future);
    old.complete({'readiness': 41});
    await loadingFrames(t);
    final requested = repo.hold('home:$loadingYesterday');
    app.bumpInsights();
    await loadingFrames(t);
    expect(model.section(HomeSection.core)!.cause, LoadCause.sync);
    requested.complete({'readiness': 42});
    done.complete();
    await sync;
    await loadingFrames(t);
    await t.pumpWidget(const SizedBox());
  });

  // A slow ring still answers the request after its neighbours have arrived.
  testWidgets('revisions in one Sync mask each section only until it arrives',
      (t) async {
    final repo = LoadingTabsRepo();
    final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    selectLoadingDay(t, loadingYesterday);
    await loadingFrames(t);
    final model =
        t.widget<ShownScope>(find.byType(ShownScope).first).source as HomeLoad;
    final done = Completer<void>();
    final sync = model.whileSyncing(() => done.future);
    final first = repo.hold('sleep:$loadingYesterday');
    app.bumpInsights();
    await loadingFrames(t);
    expect(model.section(HomeRingKind.sleep)!.cause, LoadCause.sync);
    expect(model.section(HomeRingKind.recovery), isA<SectionValue>());

    for (final sleepArrived in [false, true]) {
      final overview = repo.hold('home:$loadingYesterday');
      final sleep = repo.hold('sleep:$loadingYesterday');
      app.bumpInsights();
      await loadingFrames(t);
      expect(model.section(HomeRingKind.recovery), isA<SectionUnread>());
      expect(model.section(HomeRingKind.recovery)!.cause, LoadCause.background);
      expect(model.section(HomeRingKind.sleep)!.cause,
          sleepArrived ? LoadCause.background : LoadCause.sync);
      overview.complete({'readiness': 41});
      sleep.complete(repo.night());
      await loadingFrames(t);
    }
    first.complete(repo.night());
    done.complete();
    await sync;
    await loadingFrames(t);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a revision fired during an explicit Sync masks as requested',
      (t) async {
    final repo = LoadingTabsRepo();
    final app = _SyncingApp();
    await mountLoadingTab(t, repo, const HomeScreen(hour: 9), providedApp: app);
    expect(find.text('73'), findsOneWidget);
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(milliseconds: 500));

    final pull =
        t.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await loadingFrames(t);
    final duringSync = repo.hold('today');
    app.bumpInsights(); // the revision the Sync's derive fires
    await loadingFrames(t);
    expect(duringSync.isCompleted, isFalse);
    expect(_masked, findsWidgets,
        reason: 'a read the wearer asked for by syncing may show placeholders');

    duringSync.complete(repo.today());
    app.syncing.complete();
    await pull;
    await loadingFrames(t);
    await t.pump(const Duration(seconds: 1));

    final afterSync = repo.hold('today');
    app.bumpInsights(); // nobody asked for this one
    await loadingFrames(t);
    expect(afterSync.isCompleted, isFalse);
    expect(_masked, findsNothing,
        reason: 'once the Sync has ended a revision is background again');
    afterSync.complete(repo.today());
    await loadingFrames(t);
    await t.pumpWidget(const SizedBox());
  });

  test('Sync is a requested cause; background and lifecycle are not', () {
    expect(LoadCause.sync.requested, isTrue);
    expect(LoadCause.background.requested, isFalse);
    expect(LoadCause.lifecycle.requested, isFalse);
  });
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/sync_controller.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'support/loading_tabs_repo.dart';

// Sync revisions keep their provenance, but use background presentation.
// Pull-to-refresh remains a requested read that can show placeholders.

class _SyncingApp extends LoadingTabsApp {
  var syncing = Completer<void>();
  bool held = false;
  bool calculating = false;
  bool downloading = false;
  @override
  bool get deriving => calculating;
  @override
  bool get syncingNow => downloading;
  void refreshStatus() => notifyListeners();
  @override
  bool get derivePending => held;
  @override
  bool get isPaired => true;
  @override
  Future<void> syncNow() => syncing.future;
}

Finder get _masked =>
    find.byWidgetPredicate((w) => w is PendingContent && w.pending);

void main() {
  testWidgets('Home tracks a wearable sync past the pull indicator timeout',
      (t) async {
    final app = await mountLoadingTab(t, LoadingTabsRepo(), const HomeScreen(hour: 9));
    expect(app.isPaired, isFalse);
    final model =
        t.widget<ShownScope>(find.byType(ShownScope).first).source as HomeLoad;
    final wearable = Completer<void>();
    final task = syncTaskOf(
      t.element(find.byType(HomeScreen)),
      wearableSync: () => wearable.future,
    )!;
    final result = model.whileSyncing(task)..ignore();
    await t.pump(const Duration(seconds: 91));
    expect(model.section(HomeSection.sync), isA<SectionUnread>());
    wearable.complete();
    await result;
    expect(model.section(HomeSection.sync), isNull);
    await t.pumpWidget(const SizedBox());
  });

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
  testWidgets('revisions in one Sync keep each section cause until it arrives',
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

  testWidgets('a revision fired during Sync stays unmasked',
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
    // A quiet link or a held calculation can outlast the old tap timer.
    // # catches: dropping the pending card after twenty seconds.
    await t.pump(const Duration(seconds: 21));
    expect(find.byType(CircularProgressIndicator), findsWidgets);
    final duringSync = repo.hold('today');
    app.bumpInsights(); // the revision the Sync's derive fires
    await loadingFrames(t);
    expect(duringSync.isCompleted, isFalse);
    expect(_masked, findsNothing,
        reason: 'Sync revisions use background presentation even while syncing');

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

  // # catches: a failed request still showing the queued calculation spinner.
  testWidgets('a failed Sync releases the wait and retry can finish', (t) async {
    final app = _SyncingApp();
    await mountLoadingTab(t, LoadingTabsRepo(), const HomeScreen(hour: 9),
        providedApp: app);
    final pull =
        t.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await loadingFrames(t);
    expect(find.byType(CircularProgressIndicator), findsWidgets);
    app.held = true;
    app.syncing.completeError(DeriveSaveTimeout(
        const Duration(seconds: 90), Completer<bool>().future));
    await pull;
    await loadingFrames(t);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    const failure = 'The sync could not be completed. Please try syncing again.';
    expect(find.text(failure), findsOneWidget);
    app.held = false;
    app.syncing = Completer<void>();
    await t.tap(find.text('Try again'));
    await loadingFrames(t);
    expect(find.byType(CircularProgressIndicator), findsWidgets);
    app.syncing.complete();
    await loadingFrames(t);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text(failure), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a workout on an empty day does not hide a failed Sync',
      (t) async {
    final app = _SyncingApp();
    await mountLoadingTab(t, LoadingTabsRepo()..empty = true,
        const HomeScreen(hour: 9, workoutLive: true),
        providedApp: app);
    expect(find.text('Try again'), findsNothing);
    final pull =
        t.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await loadingFrames(t);
    app.syncing.completeError(DeriveSaveTimeout(
        const Duration(seconds: 90), Completer<bool>().future));
    await pull;
    await loadingFrames(t);
    expect(find.text('A workout is still running'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('active work takes precedence over a timed-out Sync', (t) async {
    final app = _SyncingApp();
    await mountLoadingTab(t, LoadingTabsRepo(), const HomeScreen(hour: 9),
        providedApp: app);
    final pull =
        t.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await loadingFrames(t);
    app.downloading = true;
    final saved = Completer<bool>();
    app.syncing.completeError(
      DeriveSaveTimeout(const Duration(seconds: 90), saved.future),
    );
    await pull;
    await loadingFrames(t);
    expect(find.text('Try again'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsWidgets);
    app.downloading = false;
    app.calculating = true;
    app.refreshStatus();
    await loadingFrames(t);
    expect(find.text('Try again'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsWidgets);
    app.calculating = false;
    app.refreshStatus();
    await loadingFrames(t);
    expect(find.text('Try again'), findsOneWidget);
    saved.complete(true);
    await loadingFrames(t);
    expect(find.text('Try again'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  test('Sync is background while pull-to-refresh remains requested', () {
    // why: syncing saved data must not hide accepted readings.
    // production: LoadCause.requested.
    // catches: classify Sync as a requested read
    // reaches: when a read is caused by Sync, then its presentation stays background.
    expect(LoadCause.sync.requested, isFalse);
    expect(LoadCause.pullToRefresh.requested, isTrue);
    expect(LoadCause.background.requested, isFalse);
    expect(LoadCause.lifecycle.requested, isFalse);
  });
}

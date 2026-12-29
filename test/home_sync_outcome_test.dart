// What Home says once a tapped Sync has ended, and about rings with nothing
// behind them.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/state/sync_controller.dart'
    show ManualSyncRefused;
import 'package:openstrap_edge/sync/paired_device.dart' show PairedDevice;
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

import 'support/loading_tabs_repo.dart';

class _OutOfRange extends LoadingTabsApp {
  @override
  Future<void> syncNow() async =>
      throw const ManualSyncRefused('the band is not connected');
}

/// The Sync is dropped while the band is still being connected.
class _StillConnecting extends LoadingTabsApp {
  bool downloading = false;
  @override
  bool get syncingNow => downloading;
  @override
  Future<void> syncNow() async => throw StateError('sync request retired');
  void refreshStatus() => notifyListeners();
}

void main() {
  testWidgets('connecting does not come back once records have landed',
      (t) async {
    final app = _StillConnecting()
      ..paired = PairedDevice('AA:BB:CC:DD:EE:FF', 'SER1');
    app.engine.state.connection = 'connecting';
    await mountLoadingTab(
        t, LoadingTabsRepo()..empty = true, const HomeScreen(hour: 9),
        providedApp: app);
    await t.tap(find.text('Sync your device'));
    await loadingFrames(t);
    expect(find.text('Connecting to your band'), findsOneWidget);
    for (final on in [true, false]) {
      app.downloading = on;
      app.refreshStatus();
      await loadingFrames(t);
    }
    expect(find.text('Connecting to your band'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a sync that ends unconnected says why, with no spinner',
      (t) async {
    final app = _OutOfRange()
      ..paired = PairedDevice('AA:BB:CC:DD:EE:FF', 'SER1');
    await mountLoadingTab(
        t, LoadingTabsRepo()..empty = true, const HomeScreen(hour: 9),
        providedApp: app);

    await t.tap(find.text('Sync your device'));
    await loadingFrames(t);

    expect(find.text('Connecting to your band'), findsNothing);
    expect(find.text('Not connected'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('rings missing for one reason share one row', (t) async {
    const why = 'Nothing from last night has reached the app yet.';
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: const Scaffold(
        body: RingTrio(
          d: HomeData(
            dayId: '2026-05-20',
            readiness: Metric(note: why),
            sleepMin: Metric(note: why),
            strain: Metric(value: 3.1, confidence: .6),
          ),
        ),
      ),
    ));

    expect(find.text('Recovery · Sleep'), findsOneWidget);
    expect(find.text(why), findsOneWidget);
  });

  testWidgets('a today read that fails says so', (t) async {
    final repo = LoadingTabsRepo();
    final today = repo.hold('today');
    await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    today.completeError(StateError('database locked'));
    await loadingFrames(t);

    expect(find.text('Today could not be read'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a day with no scored night leaves Sleep unticked', (t) async {
    final handle = t.ensureSemantics();
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(
        body: Builder(
          builder: (c) => firstWeekCard(c,
              days: 1, strainScored: false, nightSeen: false),
        ),
      ),
    ));

    expect(
        // The card reads as one node, one step per line; a done step would
        // start "Done: ".
        find.bySemanticsLabel(RegExp(
            r'^Sleep: the morning after your first night$',
            multiLine: true)),
        findsOneWidget);
    handle.dispose();
  });
}

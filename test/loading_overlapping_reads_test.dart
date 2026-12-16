import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'support/loading_tabs_repo.dart';

// A background read that starts while a requested read is still in flight
// takes over the read, but not the request: the wearer is still waiting for
// what they asked for. Home's hand-wired screen kept one `_cause` field, and
// the background read overwrote it, so the requested day lost its
// placeholders. Each section now carries its own cause.

Finder get _masked =>
    find.byWidgetPredicate((w) => w is PendingContent && w.pending);

Future<void> _settled(WidgetTester t) async {
  await t.pump(const Duration(seconds: 1));
  await t.pump(const Duration(milliseconds: 500));
}

void main() {
  testWidgets('a background read during a requested day load keeps its '
      'placeholders', (t) async {
    final repo = LoadingTabsRepo();
    final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    expect(find.text('73'), findsOneWidget);
    await _settled(t);

    final day = repo.hold('home:$loadingYesterday');
    selectLoadingDay(t, loadingYesterday);
    await loadingFrames(t);
    expect(_masked, findsWidgets);

    final background = repo.hold('home:$loadingYesterday');
    app.bumpInsights();
    await loadingFrames(t);
    expect(day.isCompleted, isFalse);
    expect(background.isCompleted, isFalse);
    expect(_masked, findsWidgets,
        reason: 'the day the wearer asked for has still not arrived');
    expect(find.text('73'), findsNothing,
        reason: "today's figure never shows under yesterday's header");

    day.complete({'readiness': 41});
    await loadingFrames(t);
    expect(_masked, findsWidgets,
        reason: 'the superseded read does not end the wait');
    background.complete({'readiness': 41});
    await loadingFrames(t);
    expect(_masked, findsNothing);
    expect(find.text('41'), findsOneWidget);
  });

  testWidgets('a background read during a requested same-day refresh keeps '
      'its placeholders', (t) async {
    final repo = LoadingTabsRepo();
    final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    expect(find.text('73'), findsOneWidget);
    await _settled(t);

    final pulled = repo.hold('today');
    final pull =
        t.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await loadingFrames(t);
    expect(_masked, findsWidgets, reason: 'pull-to-refresh is requested');

    final background = repo.hold('today');
    app.bumpInsights();
    await loadingFrames(t);
    expect(pulled.isCompleted, isFalse);
    expect(background.isCompleted, isFalse);
    expect(_masked, findsWidgets,
        reason: 'the background read must not cancel the requested wait');

    pulled.complete(repo.today());
    background.complete(repo.today(74));
    await pull;
    await loadingFrames(t);
    expect(_masked, findsNothing);
    expect(find.text('74'), findsOneWidget);

    await _settled(t);
    final quiet = repo.hold('today');
    app.bumpInsights();
    await loadingFrames(t);
    expect(_masked, findsNothing,
        reason: 'a background read with no request waiting stays quiet');
    quiet.complete(repo.today(74));
    await loadingFrames(t);
  });
}

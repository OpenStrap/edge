import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'support/loading_tabs_repo.dart';

void main() {
  // why: the quiet experiment cannot relabel yesterday's accepted figure as
  // the selected day's value, including while a different-day read is held
  // (owner Q-20). Adapted from dc8eb0dfb's test, Home only.
  // catches: suppressing masks alone leaves the previous query's values visible.
  testWidgets('Home quiet day removes stale figures', (t) async {
    final repo = LoadingTabsRepo();
    await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    expect(find.text('73'), findsOneWidget);
    await t.pump(const Duration(seconds: 1));
    final same = repo.hold('today');
    final refresh =
        t.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await loadingFrames(t);
    expect(same.isCompleted, false);
    expect(find.text('73'), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending),
        findsNothing);
    same.complete(repo.today());
    await refresh;
    await loadingFrames(t);
    await t.pump(const Duration(seconds: 1));
    final gate = repo.hold('home:$loadingYesterday');
    selectLoadingDay(t, loadingYesterday);
    await loadingFrames(t);
    expect(gate.isCompleted, false);
    expect(t.widget<DayNav>(find.byType(DayNav)).day, loadingYesterday);
    expect(find.text('73'), findsNothing);
    expect(find.text('—'), findsWidgets);
    expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending),
        findsNothing);
    gate.complete({'readiness': 41});
    await loadingFrames(t);
    expect(find.text('41'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  }, skip: !LoadingPolicy.enabled || !LoadingPolicy.quietAfterFirstLoad);
}

// An open streak screen re-reads the streak when the app comes back to the
// foreground, so a page left open overnight does not keep yesterday's numbers.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/streak/streak_loader.dart';
import 'package:openstrap_edge/ui2/streak/streak_sheet.dart';

import '../support/loading_tabs_repo.dart';

typedef _Starts = List<({int startTs, int? minutes})>;

/// One workout a day for the last [n] days, today included.
_Starts _run(int n) {
  final now = DateTime.now();
  return [
    for (var b = 0; b < n; b++)
      (
        startTs: DateTime(now.year, now.month, now.day - b, 7).millisecondsSinceEpoch ~/ 1000,
        minutes: 30,
      ),
  ];
}

class _StreakRepo extends LoadingTabsRepo {
  _Starts starts = [];
  @override
  Future<_Starts> workoutStartsForStreak() async => starts;
}

/// Background, then foreground: the sequence the platform sends, which ends
/// with the hidden to inactive step the screen listens for.
Future<void> _backgroundAndBack(WidgetTester t) async {
  for (final s in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    t.binding.handleAppLifecycleStateChanged(s);
  }
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('coming back to the foreground shows the new count', (t) async {
    final repo = _StreakRepo()..starts = _run(12);
    final snapshot = (await loadStreak(repo))!;
    expect(snapshot.days, 12);
    await mountLoadingTab(t, repo, StreakScreen(snapshot));
    expect(find.text('12'), findsOneWidget);

    repo.starts = _run(20);
    await _backgroundAndBack(t);
    expect(find.text('20'), findsOneWidget);
    expect(find.text('12'), findsNothing);
  });

  testWidgets('a failed read keeps the snapshot on screen', (t) async {
    final good = _StreakRepo()..starts = _run(12);
    final snapshot = (await loadStreak(good))!;
    // The base repository throws on this read, which loadStreak turns into null.
    await mountLoadingTab(t, LoadingTabsRepo(), StreakScreen(snapshot));
    expect(find.text('12'), findsOneWidget);

    await _backgroundAndBack(t);
    expect(find.text('12'), findsOneWidget);
  });
}

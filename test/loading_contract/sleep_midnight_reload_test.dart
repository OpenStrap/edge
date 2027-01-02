import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';

import '../support/loading_tabs_repo.dart';

class _BedtimeRepo extends LoadingTabsRepo {
  double bedMin = 21 * 60 + 45;
  int insightReads = 0;
  @override
  Future<Map<String, dynamic>> getInsights() async {
    insightReads++;
    return {
      'sleep_coach': {
        'bedtime': {
          'value': {'bedtime_min_of_day': bedMin},
          'confidence': .6,
          'tier': 'ESTIMATE',
        },
      },
    };
  }
}

void main() {
  // why: CodeRabbit on #1490: the target bedtime follows tomorrow morning's
  // alarm, so it changes overnight with no database change to say so.
  testWidgets('the Sleep tab re-reads the bedtime when the night turns', (t) async {
    final repo = _BedtimeRepo();
    await mountLoadingTab(t, repo, const SleepDetail(embedded: true));
    expect(find.textContaining('9:45'), findsWidgets);

    repo.bedMin = 23 * 60 + 30;
    await t.pump(const Duration(hours: 25));
    await loadingFrames(t);
    expect(find.textContaining('11:30'), findsWidgets);
    expect(find.textContaining('9:45'), findsNothing);
  });

  // The timer sleeps with the phone, but a short trip to another app on the
  // same day is not a new day.
  testWidgets('coming back on the same day reads nothing again', (t) async {
    final repo = _BedtimeRepo();
    await mountLoadingTab(t, repo, const SleepDetail(embedded: true));
    final reads = repo.insightReads;
    for (final s in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    await loadingFrames(t);
    expect(repo.insightReads, reads);
  });
}

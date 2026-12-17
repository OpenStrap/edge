import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';

import '../support/loading_tabs_repo.dart';

// Serves the stored night with whatever source the last correction left.
class _NightRepo extends LoadingTabsRepo {
  String source = 'manual';
  @override
  Future<Map<String, dynamic>> getDaySleepV2(String date) {
    final onset = DateTime.parse('${date}T22:00:00').millisecondsSinceEpoch ~/ 1000;
    return read('sleep:$date', {
      ...night(),
      'sleep_source': source,
      'onset_ts': onset,
      'wake_ts': onset + 30000,
    });
  }
}

// Like the real clear: the override row goes, the night re-derives as 'auto',
// and the tabs are told to reload before the call returns.
class _ClearingApp extends LoadingTabsApp {
  _ClearingApp(this.repo_);
  final _NightRepo repo_;
  @override
  Future<void> clearSleepOverride(String date) async {
    repo_.source = 'auto';
    bumpInsights();
  }
}

void main() {
  // why: CodeRabbit on #1213: the write's own reload marked the night unread
  // before the baseline was read, so the baseline came out 'auto' and matched
  // the cleared night. A clear that worked was reported as not applied.
  testWidgets('a successful Back to automatic reports no failure', (t) async {
    final repo = _NightRepo();
    await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: _ClearingApp(repo));
    await loadingFrames(t);
    expect(find.text('Back to automatic'), findsOneWidget);

    await t.ensureVisible(find.text('Back to automatic'));
    await t.tap(find.text('Back to automatic'));
    await loadingFrames(t);

    expect(find.text('That correction has not been applied'), findsNothing);
    expect(find.text('Back to automatic'), findsNothing);
  });
}

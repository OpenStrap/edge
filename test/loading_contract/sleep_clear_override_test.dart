import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';

import '../support/loading_tabs_repo.dart';

// Serves the stored night with whatever source the last correction left.
class _NightRepo extends LoadingTabsRepo {
  String source = 'manual';
  List<String>? days;
  bool failTimeline = false;
  String? failNight;
  @override
  Future<List<String>> availableDays() async => days ?? await super.availableDays();
  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async {
    if (failTimeline) throw StateError('timeline read failed');
    return {};
  }
  @override
  Future<Map<String, dynamic>> getDaySleepV2(String date) {
    if (date == failNight) return Future.error(StateError('night read failed'));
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
  Completer<void>? clearGate;
  bool missingRecordings = false;
  @override
  Future<bool> sleepCorrectable(String date, {String sleepSource = 'auto', int? onsetSec}) async => !missingRecordings;
  @override
  Future<bool> sleepRecordingsPruned(String date) async => false;
  @override
  Future<void> confirmSleep(String date) async {
    repo_.empty = true;
    missingRecordings = true;
    bumpInsights();
  }
  @override
  Future<void> clearSleepOverride(String date) async {
    await clearGate?.future;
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

  // why: a correction belongs to the edited night, even when the newly
  // selected night has not loaded a reading that could identify its date.
  // catches: checking only the loaded night's date after a superseded reload.
  testWidgets('clear status does not follow a switch to an unread night', (t) async {
    final repo = _NightRepo();
    final app = _ClearingApp(repo)..clearGate = Completer<void>();
    await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: app);
    expect(find.text('Back to automatic'), findsOneWidget);
    await t.ensureVisible(find.text('Back to automatic'));
    await t.tap(find.text('Back to automatic'));
    repo.failNight = loadingOlder;
    selectLoadingDay(t, loadingOlder);
    await loadingFrames(t);
    app.clearGate!.complete();
    await loadingFrames(t);
    expect(find.text('Try again'), findsWidgets);
    repo.failNight = null;
    final empty = repo.hold('sleep:$loadingOlder');
    app.bumpInsights();
    await loadingFrames(t);
    empty.complete({});
    await loadingFrames(t);
    expect(find.text('No night to show'), findsOneWidget);
    expect(find.text('Saved'), findsNothing);
    expect(find.text('If your band has this night stored, it scores after the next sync.'), findsNothing);
  });

  // why: publishing an already-scored fallback is not an acknowledgement of
  // the edited night; a failed timeline is still an incomplete reload.
  // catches: dismissing the saved waiting notice as soon as any night publishes.
  testWidgets('partial fallback reload keeps the saved waiting notice', (t) async {
    const waiting = 'If your band has this night stored, it scores after the next sync.';
    final repo = _NightRepo()..source = 'auto_fallback';
    final app = _ClearingApp(repo);
    await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: app);
    await t.ensureVisible(find.text('These times are right'));
    await t.tap(find.text('These times are right'));
    await loadingFrames(t);
    expect(find.text(waiting), findsOneWidget);

    repo.empty = false;
    app.missingRecordings = false;
    repo.days = [loadingYesterday];
    repo.failTimeline = true;
    app.bumpInsights();
    await loadingFrames(t);
    expect(find.text('Try again'), findsWidgets);
    expect(find.text(waiting), findsOneWidget);

    repo.days = [loadingOlder];
    app.bumpInsights();
    await loadingFrames(t);
    expect(find.text('Try again'), findsWidgets);
    expect(find.text(waiting), findsOneWidget);

    repo.failTimeline = false;
    repo.days = [loadingYesterday];
    app.bumpInsights();
    await loadingFrames(t);
    expect(find.text('7h 17m'), findsWidgets);
    expect(find.text(waiting), findsNothing);
  });

}

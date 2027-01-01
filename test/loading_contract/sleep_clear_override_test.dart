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
    return read('sleep:$date', stored(date));
  }

  Map<String, dynamic> stored(String date) {
    final onset = DateTime.parse('${date}T22:00:00').millisecondsSinceEpoch ~/ 1000;
    return {
      ...night(),
      'sleep_source': source,
      'onset_ts': onset,
      'wake_ts': onset + 30000,
    };
  }
}

// Like the real clear: the override row goes, the night re-derives as 'auto',
// and the tabs are told to reload before the call returns.
class _ClearingApp extends LoadingTabsApp {
  _ClearingApp(this.repo_);
  final _NightRepo repo_;
  Completer<void>? clearGate;
  bool missingRecordings = false;
  bool clearTakes = true;
  String? overrideDate;
  // The stored-row answer; null refuses the write.
  bool? overrideApplied;
  @override
  Future<bool> setSleepOverride(String date, DateTime onset, DateTime offset,
      {String source = 'manual', bool requireSubstrate = true}) {
    overrideDate = date;
    if (overrideApplied case final applied?) return Future.value(applied);
    return Future.error(StateError('override write refused'));
  }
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
    if (clearTakes) repo_.source = 'auto';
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

    // The fallback night is not the edited one, so the notice stays off it;
    // the edited night has still not been read in full when it comes back.
    repo.days = [loadingOlder];
    app.bumpInsights();
    await loadingFrames(t);
    expect(find.text('Try again'), findsWidgets);
    expect(find.text(waiting), findsNothing);

    repo.days = [loadingYesterday];
    app.bumpInsights();
    await loadingFrames(t);
    expect(find.text(waiting), findsOneWidget);

    repo.failTimeline = false;
    repo.days = [loadingYesterday];
    app.bumpInsights();
    await loadingFrames(t);
    expect(find.text('7h 17m'), findsWidgets);
    expect(find.text(waiting), findsNothing);
  });

  // why: CodeRabbit on #1211: new times that end on another day are saved
  // under that day, while the screen stays on the night being edited. A
  // refused write must still be reported there.
  // catches: treating a moved date key as the user leaving the night.
  testWidgets('a refused correction that moves its date is still reported', (t) async {
    final repo = _NightRepo();
    final app = _ClearingApp(repo);
    await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: app);
    await loadingFrames(t);
    await t.ensureVisible(find.text('Change the times'));
    await t.tap(find.text('Change the times'));
    await t.pumpAndSettle();
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    await t.tap(find.text('OK'));
    await loadingFrames(t);
    expect(app.overrideDate, isNot(loadingYesterday), reason: 'the new times end on the next day');
    expect(
        find.text('That correction may not have been saved. Check this night, then try again.'),
        findsOneWidget);
  });

  // why: times stored for a day whose re-derive failed are not waiting for a
  // sync: the next one doesn't fix them.
  // catches: dropping setSleepOverride's answer on the way to the verdict.
  for (final applied in [false, true]) {
    testWidgets('typed times on a day with no row, re-analysis '
        '${applied ? 'ran: waiting for a sync' : 'failed: not called waiting'}', (t) async {
      final repo = _NightRepo()
        ..empty = true
        ..days = [];
      final app = _ClearingApp(repo)..overrideApplied = applied;
      await mountLoadingTab(t, repo, const SleepDetail(embedded: true), providedApp: app);
      await loadingFrames(t);
      await t.ensureVisible(find.text('I was asleep'));
      await t.tap(find.text('I was asleep'));
      await t.pumpAndSettle();
      await t.tap(find.text('OK'));
      await t.pumpAndSettle();
      await t.tap(find.text('OK'));
      await loadingFrames(t);
      expect(app.overrideDate, isNotNull);
      expect(find.textContaining('this night wasn’t updated'),
          applied ? findsNothing : findsOneWidget);
      expect(find.textContaining('scores after the next sync'),
          applied ? findsOneWidget : findsNothing);
    });
  }

  // why: CodeRabbit on #1212 and #1213: a refresh that started while the time
  // pickers were open made the save return before writing, and nothing said
  // the confirmed times were dropped.
  // catches: discarding times confirmed during a background read.
  testWidgets('times confirmed during a background read are written once it lands', (t) async {
    final repo = _NightRepo();
    final app = _ClearingApp(repo);
    await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: app);
    await loadingFrames(t);
    await t.ensureVisible(find.text('Change the times'));
    await t.tap(find.text('Change the times'));
    await t.pumpAndSettle();
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    final gate = repo.hold('sleep:$loadingYesterday');
    app.bumpInsights();
    await loadingFrames(t);
    await t.tap(find.text('OK'));
    await loadingFrames(t);
    expect(app.overrideDate, isNull, reason: 'the write waits for the read');
    gate.complete(repo.stored(loadingYesterday));
    await loadingFrames(t);
    expect(app.overrideDate, isNotNull, reason: 'the confirmed times are written');
    expect(
        find.text('That correction may not have been saved. Check this night, then try again.'),
        findsOneWidget);
  });

  // why: CodeRabbit on #1211: when a newer load overtakes the correction's
  // reload, the edited night has not been read yet.
  // catches: judging the correction before the latest load lands, which
  // showed the waiting notice for a night that was never read.
  testWidgets('a reload overtaken by a newer load does not judge the correction', (t) async {
    final repo = _NightRepo();
    final app = _ClearingApp(repo)..clearGate = Completer<void>();
    await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: app);
    await loadingFrames(t);
    await t.ensureVisible(find.text('Back to automatic'));
    await t.tap(find.text('Back to automatic'));
    await loadingFrames(t);
    final gates = [for (var i = 0; i < 3; i++) repo.hold('sleep:$loadingYesterday')];
    app.clearGate!.complete();
    await loadingFrames(t);
    app.bumpInsights();
    await loadingFrames(t);
    expect(repo.gates['sleep:$loadingYesterday'], isEmpty,
        reason: 'the clear, its reload and the newer load each read the night');
    gates[0].complete(repo.stored(loadingYesterday));
    gates[1].complete(repo.stored(loadingYesterday));
    await loadingFrames(t);
    expect(find.textContaining('this night wasn’t updated'), findsNothing);
    expect(find.textContaining('scores after the next sync'), findsNothing);
    gates[2].complete(repo.stored(loadingYesterday));
    await loadingFrames(t);
    expect(find.textContaining('this night wasn’t updated'), findsNothing);
    expect(find.text('Back to automatic'), findsNothing);
  });

  // why: waiting for the latest load must still report a correction that did
  // not take, instead of dropping the verdict.
  // catches: skipping the verdict whenever a newer load overtook the reload.
  testWidgets('an overtaken reload still reports a correction that did not take', (t) async {
    final repo = _NightRepo();
    final app = _ClearingApp(repo)
      ..clearGate = Completer<void>()
      ..clearTakes = false;
    await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: app);
    await loadingFrames(t);
    await t.ensureVisible(find.text('Back to automatic'));
    await t.tap(find.text('Back to automatic'));
    await loadingFrames(t);
    final gates = [for (var i = 0; i < 3; i++) repo.hold('sleep:$loadingYesterday')];
    app.clearGate!.complete();
    await loadingFrames(t);
    app.bumpInsights();
    await loadingFrames(t);
    gates[0].complete(repo.stored(loadingYesterday));
    gates[1].complete(repo.stored(loadingYesterday));
    await loadingFrames(t);
    gates[2].complete(repo.stored(loadingYesterday));
    await loadingFrames(t);
    expect(find.textContaining('this night wasn’t updated'), findsOneWidget);
  });

  // why: the edit pins its night only until the reload lands; on the tab the
  // pin is then released so a newer night can take over without a tap.
  // catches: a correction notice kept as screen state and drawn under a newer
  // night nobody corrected.
  testWidgets('a correction notice stays with its night when a newer night arrives', (t) async {
    final repo = _NightRepo()..days = [loadingYesterday, loadingOlder];
    final app = _ClearingApp(repo)..clearTakes = false;
    await mountLoadingTab(t, repo, const SleepDetail(embedded: true), providedApp: app);
    await loadingFrames(t);
    await t.ensureVisible(find.text('Back to automatic'));
    await t.tap(find.text('Back to automatic'));
    await loadingFrames(t);
    expect(find.textContaining('this night wasn’t updated'), findsOneWidget);

    repo.days = [loadingToday, loadingYesterday, loadingOlder];
    app.bumpInsights();
    await loadingFrames(t);
    expect(repo.reads, contains('sleep:$loadingToday'), reason: 'the tab follows the newer night');
    expect(find.text('That correction has not been applied'), findsNothing);
    expect(find.textContaining('this night wasn’t updated'), findsNothing);
  });

  // why: CodeRabbit on #1212: a saved correction whose night then fails to
  // load cannot be called waiting for sync; the night offers its own retry.
  // catches: reading a failed reload as a night with nothing recorded yet.
  testWidgets('a correction whose night fails to load is not reported', (t) async {
    const waiting = 'If your band has this night stored, it scores after the next sync.';
    final repo = _NightRepo();
    final app = _ClearingApp(repo)..clearGate = Completer<void>();
    await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: app);
    await loadingFrames(t);
    await t.ensureVisible(find.text('Back to automatic'));
    await t.tap(find.text('Back to automatic'));
    await loadingFrames(t);
    repo.failNight = loadingYesterday;
    app.clearGate!.complete();
    await loadingFrames(t);
    expect(find.text('Try again'), findsWidgets);
    expect(find.text(waiting), findsNothing);
    expect(find.textContaining('this night wasn’t updated'), findsNothing);
  });
}

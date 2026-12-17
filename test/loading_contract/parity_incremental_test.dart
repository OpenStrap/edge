import 'dart:async';
import 'package:openstrap_edge/ui2/grammar.dart' show Scrubber;
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import '../support/loading_tabs_repo.dart';

class IncrementalRepo extends LoadingTabsRepo {
  @override
  Map<String, dynamic> night([int minutes = 437]) => {
    ...super.night(minutes),
    'onset_ts': 1790000000,
    'wake_ts': 1790000000 + minutes * 60,
  };
  @override
  Future<Map<String, dynamic>> getChart(
    String metric, {
    int? from,
    int? to,
    Set<String> signals = const {},
  }) => read('chart:$metric', {});
  @override
  Future<Map<String, dynamic>> getInsights() => read('insights', {});
  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) =>
      read('timeline:$date', {});
}

void main() {
  // why: aggregate loaders must not hold usable core readings behind unrelated work.
  // catches: M-401 publish-only-after-aggregate
  // reaches: actual core succeeds while the actual insights/timeline future remains held.
  testWidgets('Home and Sleep show real core while auxiliary read is held', (
    t,
  ) async {
    final observed = <bool>[];
    for (final (sleep, heldCore) in [
      (false, false),
      (true, false),
      (false, true),
      (true, true),
    ]) {
      final repo = IncrementalRepo();
      final core = heldCore
          ? repo.hold(sleep ? 'sleep:$loadingYesterday' : 'today')
          : null;
      final first = heldCore
          ? (sleep ? '7h 43m' : '67')
          : (sleep ? '7h 17m' : '73');
      final auxKey = sleep ? 'timeline:$loadingYesterday' : 'insights';
      final aux = repo.hold(auxKey);
      final app = await mountLoadingTab(
        t,
        repo,
        sleep
            ? SleepDetail(embedded: true, day: loadingYesterday)
            : const HomeScreen(hour: 9),
      );
      if (core != null) {
        expect(core.isCompleted, false);
        core.complete(sleep ? repo.night(463) : repo.today(67));
        await loadingFrames(t);
      }
      expect(repo.reads, contains(auxKey));
      expect(aux.isCompleted, false);
      observed.add(find.text(first).evaluate().isNotEmpty);
      aux.complete({});
      await loadingFrames(t);
      expect(find.text(first), findsOneWidget);
      final lateFailure = repo.hold(auxKey);
      app.bumpInsights();
      await loadingFrames(t);
      expect(repo.reads.where((key) => key == auxKey).length, 2);
      expect(lateFailure.isCompleted, false);
      expect(find.text(sleep ? '7h 17m' : '73'), findsOneWidget);
      lateFailure.completeError(StateError('current auxiliary failed'));
      await loadingFrames(t);
      expect(find.text(sleep ? '7h 17m' : '73'), findsOneWidget);
      expect(find.textContaining('could not be read'), findsNothing);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Updating'), findsNothing);
      await t.pumpWidget(const SizedBox());
    }
    expect(observed, [true, true, true, true]);
  });

  // why: lower independently ready data cannot wait for an upper repository gate.
  // catches: M-402 serialize-independent-core-reads
  // reaches: history overview is held while getDayStrain has literal9.8 ready.
  testWidgets('Home lower strain is usable before upper readiness resolves', (
    t,
  ) async {
    final repo = IncrementalRepo();
    await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    expect(find.text('73'), findsOneWidget);
    final upper = repo.hold('home:$loadingYesterday');
    selectLoadingDay(t, loadingYesterday);
    await loadingFrames(t);
    expect(repo.reads, contains('home:$loadingYesterday'));
    expect(upper.isCompleted, false);
    final lowerReady = find.text('9.8').evaluate().isNotEmpty;
    upper.complete({'readiness': 41, 'resting_hr': 59});
    await loadingFrames(t);
    expect(find.text('41'), findsOneWidget);
    expect(find.text('9.8'), findsOneWidget);
    expect(lowerReady, true);
    // Same independence fault in the real Sleep owner, after served-night
    // resolution: lower nonempty signals stay interactive behind held history.
    final sleep = IncrementalRepo();
    final history = sleep.hold('chart:sleep');
    final timeline = sleep.hold('timeline:$loadingYesterday');
    await mountLoadingTab(
      t,
      sleep,
      SleepDetail(embedded: true, day: loadingYesterday),
    );
    timeline.complete({
      'hr': [
        for (final (i, value) in [52, 61, 55, 49, 65, 57, 54, 59, 53].indexed)
          {'t': 1790000000 + i * 3000, 'v': value},
      ],
    });
    await loadingFrames(t);
    expect(sleep.reads, contains('chart:sleep'));
    expect(history.isCompleted, false);
    expect(find.text('7h 17m'), findsOneWidget);
    final pendingHistory = find.byWidgetPredicate(
      (w) => w is PendingContent && w.memoryId == 'sleep-history',
    );
    await t.scrollUntilVisible(find.text('Against your usual'), 250);
    expect(t.widget<PendingContent>(pendingHistory).pending, true);
    await t.scrollUntilVisible(find.text('Through the night'), 250);
    await loadingFrames(t);
    final signals = find.byWidgetPredicate(
      (w) => w is Scrubber && w.label == 'Through the night',
    );
    expect(signals, findsOneWidget);
    t.widget<Scrubber>(signals).onChanged(.25);
    await t.pump();
    expect(t.widget<Scrubber>(signals).value, closeTo(.25, .0001));
    history.complete({});
    await loadingFrames(t);
    expect(t.widget<Scrubber>(signals).value, closeTo(.25, .0001));
    await t.pumpWidget(const SizedBox());
  });

  // why: obsolete auxiliary success/error cannot publish old values or errors.
  // catches: M-403 intermediate-publication-bypasses-request-token
  // reaches: a newer day is settled before the old aggregate's auxiliary completes.
  testWidgets(
    'late auxiliary outcomes cannot replace a newer Home or Sleep day',
    (t) async {
      final arrivals = <bool>[];
      for (final sleep in [false, true]) {
        for (final failure in [false, true]) {
          final repo = IncrementalRepo();
          final app = await mountLoadingTab(
            t,
            repo,
            sleep
                ? SleepDetail(embedded: true, day: loadingYesterday)
                : const HomeScreen(hour: 9),
          );
          expect(find.byType(DayNav), findsOneWidget);
          final core = repo.hold(sleep ? 'sleep:$loadingYesterday' : 'today');
          final aux = repo.hold(
            sleep ? 'timeline:$loadingYesterday' : 'insights',
          );
          app.bumpInsights();
          await loadingFrames(t);
          core.complete(sleep ? repo.night(398) : repo.today(86));
          await loadingFrames(t);
          expect(
            repo.reads,
            contains(sleep ? 'timeline:$loadingYesterday' : 'insights'),
          );
          final earlyCore = find
              .text(sleep ? '6h 38m' : '86')
              .evaluate()
              .isNotEmpty;
          selectLoadingDay(t, loadingOlder);
          await loadingFrames(t);
          expect(find.text(sleep ? '4h 41m' : '29'), findsOneWidget);
          if (failure) {
            aux.completeError(StateError('obsolete auxiliary'));
          } else {
            aux.complete({});
          }
          await loadingFrames(t);
          expect(find.text(sleep ? '4h 41m' : '29'), findsOneWidget);
          expect(find.textContaining('could not be read'), findsNothing);
          await t.pumpWidget(const SizedBox());
          arrivals.add(earlyCore);
        }
      }
      expect(arrivals, [true, true, true, true]);
    },
  );
  // why: early night publication must never publish default-allowed corrections.
  // catches: M-404 couple-night-readiness-to-permission-or-default-allow
  // reaches: actual capability probe remains held after the literal night is decoded.
  testWidgets(
    'Sleep reading arrives before separate allowed or denied capability',
    (t) async {
      final early = <bool>[];
      for (final outcome in ['denied', 'allowed', 'throws']) {
        final allowed = outcome == 'allowed';
        final repo = IncrementalRepo();
        final app = PermissionApp();
        final permission = app.hold(loadingYesterday);
        final unrelated = outcome == 'throws'
            ? repo.hold('timeline:$loadingYesterday')
            : null;
        await mountLoadingTab(
          t,
          repo,
          SleepDetail(embedded: true, day: loadingYesterday),
          providedApp: app,
        );
        expect(app.probes, contains(loadingYesterday));
        early.add(find.text('7h 17m').evaluate().isNotEmpty);
        expect(permission.isCompleted, false);
        final enabled = find.byWidgetPredicate(
          (w) =>
              w is TextButton &&
              w.onPressed != null &&
              w.child is Text &&
              [
                'Set the times myself',
                'I was asleep',
                'Not sleep',
              ].contains((w.child as Text).data),
        );
        expect(enabled, findsNothing);
        if (outcome == 'throws') {
          permission.completeError(StateError('capability unavailable'));
        } else {
          permission.complete(allowed);
        }
        await loadingFrames(t);
        expect(find.text('7h 17m'), findsOneWidget);
        expect(enabled.evaluate().length, allowed ? 2 : 0);
        if (outcome == 'throws') {
          expect(repo.reads, contains('timeline:$loadingYesterday'));
          expect(unrelated!.isCompleted, false);
          unrelated.complete({});
          await loadingFrames(t);
          expect(find.text('7h 17m'), findsOneWidget);
          expect(
            enabled,
            findsNothing,
            reason:
                'unrelated timeline completion cannot grant failed capability',
          );
        }
        await t.pumpWidget(const SizedBox());
      }
      // Resolve a denied NEW night before allowing the OLD night.
      final repo = IncrementalRepo();
      final app = PermissionApp();
      await mountLoadingTab(
        t,
        repo,
        SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: app,
      );
      final old = app.hold(loadingYesterday);
      app.bumpInsights();
      await loadingFrames(t);
      final newer = app.hold(loadingOlder);
      selectLoadingDay(t, loadingOlder);
      await loadingFrames(t);
      expect(app.probes, contains(loadingOlder));
      newer.complete(false);
      await loadingFrames(t);
      expect(find.text('4h 41m'), findsOneWidget);
      old.complete(true);
      await loadingFrames(t);
      expect(find.text('4h 41m'), findsOneWidget);
      expect(find.text('Not sleep'), findsNothing);
      await t.pumpWidget(const SizedBox());
      expect(early, [true, true, true]);
    },
  );
}

class PermissionApp extends LoadingTabsApp {
  final gates = <String, Completer<bool>>{};
  final probes = <String>[];
  Completer<bool> hold(String day) => gates[day] = Completer<bool>();
  @override
  Future<bool> sleepCorrectable(
    String date, {
    String sleepSource = 'auto',
    int? onsetSec,
  }) {
    probes.add(date);
    return gates[date]?.future ?? Future.value(true);
  }

  @override
  Future<bool> sleepRecordingsPruned(String date) async => true;
}

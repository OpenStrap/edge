import 'dart:async';
import 'package:openstrap_edge/ui2/grammar.dart' show Scrubber;
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import '../loading_rework_test.dart' show paintFor;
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

/// A settled night of 442 min, read against a computed need of 462.
class _NeedRepo extends IncrementalRepo {
  @override
  Map<String, dynamic> today([int readiness = 73]) => {
    ...super.today(readiness),
    'sleep': {
      'duration_min': {'value': 442, 'confidence': .8, 'tier': 'HIGH'},
    },
  };
  @override
  Future<Map<String, dynamic>> getInsights() => read('insights', {
    'sleep_coach': {
      'need': {
        'value': {'need_sec': 462 * 60},
        'confidence': .6,
        'tier': 'ESTIMATE',
      },
    },
  });
}

void main() {
  // An unrelated read must not block the first reading or a revision.
  testWidgets('Home and Sleep show core readings before auxiliary results', (t) async {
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
      expect(find.text(first), findsOneWidget);
      aux.complete({});
      await loadingFrames(t);
      expect(find.text(first), findsOneWidget);
      final lateFailure = repo.hold(auxKey);
      app.bumpInsights();
      await loadingFrames(t);
      expect(repo.reads.where((key) => key == auxKey).length, 2);
      await t.pump(const Duration(milliseconds: 500));
      expect(lateFailure.isCompleted, false);
      if (!sleep) {
        expect(paintFor(t, find.text('73')), (pending: false, fade: 1.0));
      }
      expect(find.text(sleep ? '7h 17m' : '73'), findsOneWidget);
      lateFailure.completeError(StateError('current auxiliary failed'));
      await loadingFrames(t);
      expect(find.text(sleep ? '7h 17m' : '73'), findsOneWidget);
      expect(find.textContaining('could not be read'), findsNothing);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Updating'), findsNothing);
      await t.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a background reload of Home keeps the name and the sleep need',
      (t) async {
    final repo = _NeedRepo();
    final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    void complete() {
      expect(find.text('Good morning, Alex'), findsOneWidget);
      expect(find.textContaining('of 7h 42m'), findsOneWidget);
      expect(find.textContaining('default'), findsNothing);
    }

    complete();
    final held = repo.hold('insights');
    app.bumpInsights();
    await loadingFrames(t);
    await t.pump(const Duration(milliseconds: 500));
    expect(held.isCompleted, false);
    complete();
    held.completeError(StateError('insights read failed'));
    await loadingFrames(t);
    complete();
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a first load whose insights fail still shows the sleep it read',
      (t) async {
    final repo = _NeedRepo();
    final insights = repo.hold('insights');
    await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    insights.completeError(StateError('insights read failed'));
    await loadingFrames(t);
    await t.pump(const Duration(milliseconds: 500));
    expect(find.text('7h 22m'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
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

  // A late success or failure must not change the selected day's readings.
  testWidgets(
    'Home and Sleep ignore auxiliary results for a previous day',
    (t) async {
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
          await t.pump(const Duration(milliseconds: 500));
          expect(aux.isCompleted, isFalse);
          expect(find.text(sleep ? '6h 38m' : '86'), findsOneWidget);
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
          expect(find.text('Try again'), findsNothing);
          expect(t.widget<DayNav>(find.byType(DayNav)).day, loadingOlder);
          await t.pumpWidget(const SizedBox());
        }
      }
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

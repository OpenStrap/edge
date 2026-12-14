import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';

import 'support/loading_tabs_repo.dart';

void main() {
  for (final sleep in [false, true]) {
    final name = sleep ? 'Sleep' : 'Home';
    Widget screen() => sleep
        ? SleepDetail(embedded: true, day: loadingYesterday)
        : const HomeScreen(hour: 9);
    final firstKey = sleep ? 'sleep:$loadingYesterday' : 'today';
    final oldText = sleep ? '7h 17m' : '73';
    final nextKey = sleep ? 'sleep:$loadingOlder' : 'home:$loadingYesterday';
    final nextDay = sleep ? loadingOlder : loadingYesterday;
    final newText = sleep ? '4h 41m' : '41';
    Map<String, dynamic> nextResult(LoadingTabsRepo repo) =>
        sleep ? repo.night(281) : {'readiness': 41, 'resting_hr': 59};

    // why: first reads must render structural placeholders, not a pinwheel.
    // catches: leave the screen's original spinner-only branch in place.
    testWidgets('$name first actual read has shared pending presentation', (
      t,
    ) async {
      final repo = LoadingTabsRepo();
      final gate = repo.hold(firstKey);
      await mountLoadingTab(t, repo, screen());
      expect(repo.reads, contains(firstKey));
      expect(gate.isCompleted, isFalse);
      expect(
        find.byWidgetPredicate((w) => w is PendingContent && w.pending),
        findsWidgets,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      gate.complete(sleep ? repo.night() : repo.today());
      await loadingFrames(t);
      expect(find.text(oldText), findsOneWidget);
    });

    // why: changing day must retain structure while hiding unsupported measurements.
    // catches: spinner replaces Home's rings, or Sleep relabels the old night.
    testWidgets('$name day change retains date and masks old readings', (
      t,
    ) async {
      final semantics = t.ensureSemantics();
      try {
        final repo = LoadingTabsRepo();
        await mountLoadingTab(t, repo, screen());
        // Compare historical days: both retain the direct return control.
        // Today intentionally has no Back to today row.
        if (!sleep) {
          selectLoadingDay(t, loadingYesterday);
          await loadingFrames(t);
        }
        final displayedText = sleep ? oldText : '41';
        // A newly ready Sleep value can be 4h 41m; identify the old Recovery
        // reading rather than treating that unrelated current value as stale.
        final readingLabel = RegExp(
          sleep
              ? RegExp.escape(displayedText)
              : '^Recovery\\. ${RegExp.escape(displayedText)}\\.',
        );
        final changedDay = loadingOlder;
        final changedKey = sleep ? nextKey : 'home:$loadingOlder';
        expect(find.text(displayedText), findsOneWidget);
        expect(find.bySemanticsLabel(readingLabel), findsWidgets);
        final structure = sleep
            ? find.text('Total sleep')
            : find.byType(RingTrio);
        expect(structure, findsOneWidget);
        final structureBounds = t.getRect(structure);
        final gate = repo.hold(changedKey);
        selectLoadingDay(t, changedDay);
        await loadingFrames(t);
        expect(repo.reads, contains(changedKey));
        expect(gate.isCompleted, isFalse);
        expect(t.widget<DayNav>(find.byType(DayNav)).day, changedDay);
        expect(structure, findsOneWidget);
        expect(t.getRect(structure), structureBounds);
        expect(
          find.byWidgetPredicate((w) => w is PendingContent && w.pending),
          findsWidgets,
        );
        expect(find.bySemanticsLabel(readingLabel), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        gate.complete(
          sleep ? nextResult(repo) : {'readiness': 29, 'resting_hr': 59},
        );
        await loadingFrames(t);
        expect(find.text(sleep ? newText : '29'), findsOneWidget);
      } finally {
        semantics.dispose();
      }
    });

    // why: an actual revision read must identify retained same-query values as updating.
    // catches: a visible refresh eyebrow replaces the approved value transition.
    testWidgets(
      '$name same-query revision refresh retains values without a visible status label',
      (t) async {
        final repo = LoadingTabsRepo();
        final app = await mountLoadingTab(t, repo, screen());
        expect(find.text(oldText), findsOneWidget);
        final state = t.state(
          find.byWidgetPredicate(
            (w) => sleep ? w is SleepDetail : w is HomeScreen,
          ),
        );
        final reads = repo.reads.where((k) => k == firstKey).length;
        await t.pump(const Duration(seconds: 1));
        final gate = repo.hold(firstKey);
        app.bumpInsights();
        await t.pump();
        await t.pump();
        await t.pump(const Duration(milliseconds: 220));
        final region = find
            .ancestor(
              of: find.text(oldText),
              matching: find.byType(PendingContent),
            )
            .first;
        final dynamic paint = t.widget(
          find
              .descendant(
                of: region,
                matching: find.byWidgetPredicate(
                  (w) => w.runtimeType.toString() == '_PendingMask',
                ),
              )
              .first,
        );
        expect(paint.pending, false);
        expect(paint.outgoing, true);
        expect(paint.fade, closeTo(.12, .000001));
        expect(repo.reads.where((k) => k == firstKey).length, reads + 1);
        expect(gate.isCompleted, isFalse);
        expect(find.text(oldText), findsOneWidget);
        expect(find.text('Updating'), findsNothing);
        expect(find.byType(LoadingStatus), findsWidgets);
        gate.complete(sleep ? repo.night(281) : repo.today(86));
        await loadingFrames(t);
        expect(find.text(sleep ? '4h 41m' : '86'), findsOneWidget);
        expect(find.text('Updating'), findsNothing);
        expect(
          identical(
            t.state(
              find.byWidgetPredicate(
                (w) => sleep ? w is SleepDetail : w is HomeScreen,
              ),
            ),
            state,
          ),
          isTrue,
        );
      },
    );

    // why: obsolete success AND failure must not displace a newer settled query.
    // catches: remove Home's stillNewest or Sleep's generation guard.
    for (final lateFailure in [false, true]) {
      testWidgets(
        '$name newer day wins over obsolete ${lateFailure ? 'failure' : 'success'}',
        (t) async {
          final repo = LoadingTabsRepo();
          await mountLoadingTab(t, repo, screen());
          expect(find.text(oldText), findsOneWidget);
          final oldGate = repo.hold(nextKey);
          selectLoadingDay(t, nextDay);
          await loadingFrames(t);
          expect(repo.reads, contains(nextKey));
          final newerDay = sleep ? loadingYesterday : loadingOlder;
          final newerKey = sleep ? 'sleep:$newerDay' : 'home:$newerDay';
          final newerGate = repo.hold(newerKey);
          selectLoadingDay(t, newerDay);
          await loadingFrames(t);
          expect(repo.reads, contains(newerKey));
          newerGate.complete(
            sleep ? repo.night(398) : {'readiness': 88, 'resting_hr': 53},
          );
          await loadingFrames(t);
          expect(find.text(sleep ? '6h 38m' : '88'), findsOneWidget);
          if (lateFailure) {
            oldGate.completeError(StateError('obsolete database read'));
          } else {
            oldGate.complete(nextResult(repo));
          }
          await loadingFrames(t);
          expect(t.widget<DayNav>(find.byType(DayNav)).day, newerDay);
          expect(find.text(sleep ? '6h 38m' : '88'), findsOneWidget);
          expect(find.textContaining('could not be read'), findsNothing);
          expect(find.text(newText), findsNothing);
        },
      );
    }

    // why: a failed read is not empty; retry must invoke the same production read.
    // catches: false-empty error handling or a cosmetic retry that never loads.
    testWidgets('$name actual read error retries the selected query', (
      t,
    ) async {
      final repo = LoadingTabsRepo();
      await mountLoadingTab(t, repo, screen());
      expect(find.text(oldText), findsOneWidget);
      final failed = repo.hold(nextKey);
      selectLoadingDay(t, nextDay);
      await loadingFrames(t);
      expect(repo.reads, contains(nextKey));
      failed.completeError(StateError('database locked'));
      await loadingFrames(t);
      expect(find.textContaining('could not be read'), findsNothing);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('?'), sleep ? findsOneWidget : findsNWidgets(2));
      expect(
        find.text(sleep ? 'No night to show' : 'No nights scored yet'),
        findsNothing,
      );
      final count = repo.reads.where((k) => k == nextKey).length;
      final retry = repo.hold(nextKey);
      await t.tap(find.text('Try again'));
      await loadingFrames(t);
      expect(repo.reads.where((k) => k == nextKey).length, count + 1);
      retry.complete(nextResult(repo));
      await loadingFrames(t);
      expect(find.text(newText), findsOneWidget);
      expect(find.textContaining('could not be read'), findsNothing);
    });

    // why: settled missing input must stay absent rather than loading forever.
    // catches: treating a null measurement as evidence that the read is pending.
    testWidgets('$name settled empty is distinct from pending', (t) async {
      final repo = LoadingTabsRepo();
      final gate = repo.hold(firstKey);
      final app = await mountLoadingTab(t, repo, screen());
      expect(repo.reads, contains(firstKey));
      expect(gate.isCompleted, isFalse);
      expect(
        find.byWidgetPredicate((w) => w is PendingContent && w.pending),
        findsWidgets,
      );
      gate.complete({});
      await loadingFrames(t);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(
        find.byWidgetPredicate((w) => w is PendingContent && w.pending),
        findsNothing,
      );
      expect(
        find.text(sleep ? 'No night to show' : 'No band is paired'),
        findsOneWidget,
      );
      final refresh = repo.hold(firstKey);
      app.bumpInsights();
      await loadingFrames(t);
      expect(repo.reads.where((k) => k == firstKey).length, 2);
      expect(refresh.isCompleted, isFalse);
      expect(
        find.text(sleep ? 'No night to show' : 'No band is paired'),
        findsOneWidget,
      );
      expect(find.text('Updating'), findsNothing);
      expect(find.byType(LoadingStatus), findsWidgets);
      refresh.complete({});
      await loadingFrames(t);
      expect(find.text('Updating'), findsNothing);
      expect(
        find.text(sleep ? 'No night to show' : 'No band is paired'),
        findsOneWidget,
      );
    });
  }
}

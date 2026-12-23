import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

import 'support/loading_tabs_repo.dart';

void main() {
  // why: the CI locator mounts both shipped read owners directly, with repository reads held.
  // Extra launch case: the AST inventory needs one named executable proof for both migrations.
  // catches: a migration registered without an actual pending production read.
  testWidgets('Home and Sleep production reads expose a pending boundary', (t,
  ) async {
    t.view.physicalSize = const Size(1200, 4200);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    for (final sleep in [false, true]) {
      final repo = LoadingTabsRepo();
      final key = sleep ? 'sleep:$loadingYesterday' : 'today';
      final gate = repo.hold(key);
      final app = LoadingTabsApp()..repo = repo;
      addTearDown(app.dispose);
      await t.pumpWidget(MaterialApp(theme: buildTheme(Brightness.light),
        home: ChangeNotifierProvider<AppState>.value(value: app,
          child: Scaffold(body: sleep ? SleepDetail(embedded: true, day: loadingYesterday)
            : const HomeScreen(hour: 9),
            ),
          ),
        ),
      );
      await loadingFrames(t);
      expect(repo.reads, contains(key));
      expect(gate.isCompleted, isFalse);
      expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending), findsWidgets,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      gate.complete(sleep ? {...repo.night(), 'in_bed_min': 500, 'efficiency': .84} : repo.today(),
      );
      await loadingFrames(t);
      expect(find.text(sleep ? '7h 17m' : '73'), findsOneWidget);
      final nextKey = sleep ? 'sleep:$loadingOlder' : 'home:$loadingYesterday';
      final next = repo.hold(nextKey);
      selectLoadingDay(t, sleep ? loadingOlder : loadingYesterday);
      await loadingFrames(t);
      expect(repo.reads, contains(nextKey));
      expect(next.isCompleted, isFalse);
      expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending), findsWidgets,
      );
      expect(find.text(sleep ? 'IN BED' : 'Heart rate'), findsOneWidget);
      next.complete(sleep ? repo.night(281) : {'readiness': 41});
      await loadingFrames(t);
      expect(find.text(sleep ? '4h 41m' : '41'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    }
  });
  // why: white-box coverage for correction doors absent from the headline-only fixture.
  // Extra case beyond launch: each source exposes a different set of destructive/edit actions.
  // catches: a correction, undo or time editor remains usable for the previous selected night.
  testWidgets('Sleep correction doors are inaccessible while another night loads', (t) async {
    final semantics = t.ensureSemantics();
    try {
      for (final source in ['auto_fallback', 'manual', 'rejected']) {
        final repo = LoadingTabsRepo();
        final first = repo.hold('sleep:$loadingYesterday');
        await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday),
          );
        final onset = DateTime.parse('${loadingYesterday}T22:00:00',
              ).millisecondsSinceEpoch ~/ 1000;
        // A rejected stored night has no duration (SleepData.hasNight); the flag alone does not remove its window.
        first.complete({...repo.night(), 'has_sleep': source != 'rejected',
          'duration_min': source == 'rejected' ? null : 437,
          'sleep_source': source, 'onset_ts': onset, 'wake_ts': onset + 30000,
          });
        await loadingFrames(t);
        final labels = switch (source) {
          'auto_fallback' => ['These times are right', 'Set the times myself', 'Not sleep',
            ],
          'manual' => ['Change the times', 'Back to automatic', 'Not sleep'],
          _ => ['Undo — go back to automatic'],
        };
        final buttons = find.byWidgetPredicate((w) => w is TextButton && w.onPressed != null &&
          w.child is Text && labels.contains((w.child as Text).data),
          );
        expect(buttons, findsNWidgets(labels.length));
        final firstAction = find.text(labels.first);
        expect(find.bySemanticsLabel(RegExp(RegExp.escape(labels.first))), findsWidgets,
          );
        final oldTarget = t.getCenter(firstAction);
        final node = Focus.of(t.element(firstAction));
        expect(node.canRequestFocus, isTrue);
        node.requestFocus();
        await t.pump();
        expect(node.hasFocus, isTrue);
        final next = repo.hold('sleep:$loadingOlder');
        selectLoadingDay(t, loadingOlder);
        await loadingFrames(t);
        expect(repo.reads, contains('sleep:$loadingOlder'));
        expect(next.isCompleted, isFalse);
        expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending), findsWidgets,
          );
        expect(buttons, findsNothing);
        for (final label in labels) {
          expect(find.bySemanticsLabel(RegExp(RegExp.escape(label))), findsNothing,
            );
        }
        expect(node.hasFocus, isFalse);
        await t.tapAt(oldTarget);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await loadingFrames(t);
        expect(t.widget<DayNav>(find.byType(DayNav)).day, loadingOlder);
        expect(next.isCompleted, isFalse);
        next.complete(repo.night(281));
        await loadingFrames(t);
        expect(find.text('4h 41m'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
      }
    } finally { semantics.dispose(); }
  },
  );

  for (final sleep in [false, true]) {
    final name = sleep ? 'Sleep' : 'Home';
    Widget screen() => sleep ? SleepDetail(embedded: true, day: loadingYesterday)
        : const HomeScreen(hour: 9);
    final firstKey = sleep ? 'sleep:$loadingYesterday' : 'today';
    final nextKey = sleep ? 'sleep:$loadingOlder' : 'home:$loadingYesterday';

    // why: refreshing supported values must settle as an error, and repeated retry must read again.
    // catches: leave Updating forever on failure, or show a cosmetic retry.
    testWidgets('$name refresh failure and repeated retry settle honestly', (t,
    ) async {
      final repo = LoadingTabsRepo();
      final app = await mountLoadingTab(t, repo, screen());
      expect(find.text(sleep ? '7h 17m' : '73'), findsOneWidget);
      final refresh = repo.hold(firstKey);
      app.bumpInsights();
      await loadingFrames(t);
      expect(find.text('Updating'), findsNothing);
      expect(find.byType(LoadingStatus), findsWidgets);
      refresh.completeError(StateError('refresh failed'));
      await loadingFrames(t);
      expect(find.textContaining('could not be read'), findsNothing);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Updating'), findsNothing);
      for (var attempt = 0; attempt < 2; attempt++) {
        final count = repo.reads.where((k) => k == firstKey).length;
        final retry = repo.hold(firstKey);
        await t.tap(find.text('Try again'));
        await loadingFrames(t);
        expect(repo.reads.where((k) => k == firstKey).length, count + 1);
        expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending), findsWidgets,
        );
        retry.completeError(StateError('retry failed'));
        await loadingFrames(t);
        expect(find.textContaining('could not be read'), findsNothing);
        expect(find.text('Try again'), findsOneWidget);
      }
    });

    // why: retained navigation must preserve the caller's scope and exclusion while values load.
    // catches: reparent retained controls around a caller's ExcludeFocus.
    testWidgets('$name retained date respects caller focus ownership and still steps by pointer', (t) async {
      final repo = LoadingTabsRepo();
      final scope = FocusScopeNode();
      addTearDown(scope.dispose);
      await mountLoadingTab(t, repo, FocusScope(node: scope,
        child: ExcludeFocus(child: screen()),
          ),
        );
      final previous = find.byWidgetPredicate((w) => w is Pressable && w.semanticLabel == 'Previous day',
        );
      expect(previous, findsOneWidget);
      final gate = repo.hold(nextKey);
      await t.tap(previous);
      await loadingFrames(t);
      expect(repo.reads, contains(nextKey));
      expect(gate.isCompleted, isFalse);
      expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending), findsWidgets,
        );
      final next = find.byWidgetPredicate((w) => w is Pressable && w.semanticLabel == 'Next day',
        );
      final gesture = find.descendant(of: next, matching: find.byType(GestureDetector),
        );
      final element = t.element(gesture);
      expect(FocusScope.of(element), same(scope));
      expect(Focus.of(element).canRequestFocus, isFalse);
      final reads = repo.reads.length;
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await loadingFrames(t);
      expect(repo.reads.length, reads);
      await t.tap(next);
      await loadingFrames(t);
      expect(repo.reads.length, greaterThan(reads));
      expect(find.text(sleep ? '7h 17m' : '73'), findsOneWidget);
      gate.complete(sleep ? repo.night(281) : {'readiness': 41});
      await loadingFrames(t);
      expect(find.text(sleep ? '7h 17m' : '73'), findsOneWidget);
    },
    );

    // why: a real caller must put every dependent focus/action under the mask; date navigation stays usable.
    // catches: masking only the first reading while leaving the remaining actions reachable.
    testWidgets('$name dependent actions lose focus and pointer access on day change', (t) async {
      final semantics = t.ensureSemantics();
      try {
      final repo = LoadingTabsRepo();
      await mountLoadingTab(t, repo, screen());
      final action = sleep ? find.text('Naps') : find.descendant(
          of: find.byType(RingTrio), matching: find.byWidgetPredicate((w) =>
            w is Pressable && (w.semanticLabel?.startsWith('Recovery') ?? false),
                      ),
                    ).first;
      expect(action, findsOneWidget);
      final readingLabels = sleep ? [RegExp('7h 17m'), RegExp('0 of 7 nights')] : [
        RegExp('73'), RegExp(r'^51$|51\s+bpm', multiLine: true), RegExp('1,234')];
      for (final label in readingLabels) {
        expect(find.bySemanticsLabel(label), findsWidgets,
            reason: '$label not in ${find.bySemanticsLabel(RegExp(r'\S')).evaluate().map((e) => e.renderObject?.debugSemantics?.label.replaceAll('\n', ' / ')).toSet()}');
      }
      await t.pump();
      final actionElement = sleep ? t.element(action) : t.element(find.descendant(
          of: action, matching: find.byType(GestureDetector),
                      ).first,
                );
      final node = Focus.of(actionElement);
      expect(node.canRequestFocus, isTrue);
      node.requestFocus();
      await t.pump();
      expect(node.hasFocus, isTrue);
      final gate = repo.hold(nextKey);
      selectLoadingDay(t, sleep ? loadingOlder : loadingYesterday);
      await loadingFrames(t);
      expect(repo.reads, contains(nextKey));
      expect(gate.isCompleted, isFalse);
      for (final label in readingLabels) {
        expect(find.bySemanticsLabel(label), findsNothing);
      }
      final masks = find.byWidgetPredicate((w) => w is PendingContent && w.pending,
          );
      expect(masks, findsWidgets);
      final captions = sleep ? [find.text('Total sleep')] : [
        find.text('RECOVERY'), find.text('STRAIN'), find.text('SLEEP'),
                ];
      for (final caption in captions) {
        expect(caption, findsOneWidget);
        expect(find.bySemanticsLabel(RegExp(t.widget<Text>(caption).data!, caseSensitive: false),
              ), findsWidgets,
            );
        expect(find.ancestor(of: caption, matching: masks), findsNothing);
      }
      final ringActions = find.descendant(of: find.byType(RingTrio), matching: find.byType(Pressable),
          );
      final napAction = find.widgetWithText(TextButton, 'Naps');
      expect(sleep ? t.widget<TextButton>(napAction).onPressed :
        t.widget<Pressable>(ringActions.first).onTap, isNull,
          );
      expect(node.hasFocus, isFalse);
      await t.tap(action, warnIfMissed: false);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await loadingFrames(t);
      expect(find.byType(sleep ? SleepDetail : HomeScreen), findsOneWidget);
      expect(find.byType(DayNav), findsOneWidget);
      gate.complete(sleep ? repo.night(281) : {'readiness': 41});
      await loadingFrames(t);
      expect(find.text(sleep ? '4h 41m' : '41'), findsOneWidget);
      // Positive controls use the same production action after the query settles.
      await t.tap(action);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      final destination = find.byType(sleep ? NapsScreen : ReadinessDetail);
      expect(destination, findsOneWidget);
      Navigator.of(t.element(destination)).pop();
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      final settledElement = sleep ? t.element(action) : t.element(find.descendant(
          of: action, matching: find.byType(GestureDetector),
                      ).first,
                );
      final settledNode = Focus.of(settledElement);
      settledNode.requestFocus();
      await t.pump();
      expect(settledNode.hasFocus, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(destination, findsOneWidget);
      } finally { semantics.dispose(); }
    },
    );
  }
}

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';
import 'package:openstrap_edge/ui2/screens/detected_activities.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/skeleton/load_memory.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/loading_tabs_repo.dart';

// Inspect the production paint boundary, not Text presence: masked Text remains
// in the element tree, so the check reads the paint properties of the mask.
// Composed over every boundary: a field's own boundary nearest the text hid a
// region mask above it, so a fade could start before the value arrived.
dynamic paintFor(WidgetTester t, Finder field) {
  final masks = t.widgetList(find.ancestor(of: field,
    matching: find.byWidgetPredicate((w) =>
      w.runtimeType.toString() == '_PendingMask' ||
      w.runtimeType.toString() == '_PendingPaint'))).cast<dynamic>();
  expect(masks, isNotEmpty, reason: 'inspect the composed production paint');
  return (fade: masks.fold<double>(1, (fade, mask) => fade * (mask.fade as double)),
    pending: masks.any((mask) => mask.pending as bool));
}

class CountedActivitiesRepo extends LoadingTabsRepo {
  final order = <String>[];
  final rows = Completer<List<ActivitySuggestion>>();
  // Existing repository count seam; the screen currently skips it.
  @override
  Future<int> pendingActivityCount() async {
    order.add('count');
    return 3;
  }

  @override
  Future<List<ActivitySuggestion>> pendingActivities() {
    order.add('rows');
    return rows.future;
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  for (final sleep in [false, true]) {
    final name = sleep ? 'Sleep' : 'Home';
    Widget screen() => sleep
        ? SleepDetail(embedded: true, day: loadingYesterday)
        : const HomeScreen(hour: 9);
    final query = sleep ? 'sleep:$loadingYesterday' : 'today';
    final oldText = sleep ? '7h 17m' : '73';

    // why: each section owns its own loading state; the primary read must
    // not hide known labels. A Text finder alone misses the broad paint mask.
    // catches: use _corePending for every label on the screen.
    testWidgets('$name slow primary read leaves fast labels visible', (
      t,
    ) async {
      final repo = LoadingTabsRepo();
      final gate = repo.hold(query);
      await mountLoadingTab(t, repo, screen());
      expect(repo.reads, contains(query));
      expect(gate.isCompleted, isFalse);
      final label = find.text(sleep ? 'Total sleep' : 'RECOVERY');
      expect(
        label,
        findsWidgets,
        reason: 'known fast label must exist before the read',
      );
      final masks = find.ancestor(
        of: label,
        matching: find.byWidgetPredicate(
          (w) => w is PendingContent && w.pending,
        ),
      );
      gate.complete(sleep ? repo.night() : repo.today());
      expect(
        masks,
        findsNothing,
        reason: 'fast section label must render before the held slow read',
      );
      await loadingFrames(t);
    });

    // why: unchanged displayed text never fades on a revision read.
    // catches: start the region exit animation when pending becomes true.
    testWidgets('$name unchanged unrequested read has no fade', (t) async {
      final repo = LoadingTabsRepo();
      final app = await mountLoadingTab(t, repo, screen());
      expect(find.text(oldText), findsOneWidget);
      await t.pump(const Duration(seconds: 1));
      // The 1 s frame fires the first-load release timers; let its fade end.
      await t.pump(const Duration(milliseconds: 500));
      final gate = repo.hold(query);
      app.bumpInsights();
      await t.pump();
      await t.pump();
      await t.pump(const Duration(milliseconds: 125));
      final paint = paintFor(t, find.text(oldText));
      gate.complete(sleep ? repo.night() : repo.today());
      expect(
        paint.fade,
        1.0,
        reason: 'the read has produced no changed displayed text',
      );
      expect(paint.pending, isFalse);
      for (final elapsed in [0, 125, 125, 250]) {
        await t.pump(Duration(milliseconds: elapsed));
        expect(paintFor(t, find.text(oldText)).fade, 1.0,
          reason: 'unchanged formatted text stays opaque after completion too');
      }
      await loadingFrames(t);
    });

    // why: a requested day change may show placeholders. Positive
    // control for the no-placeholder tests; a global disable must fail here.
    // catches: disable every PendingContent to implement quiet reloads.
    testWidgets('$name requested day change masks unsupported readings', (
      t,
    ) async {
      final repo = LoadingTabsRepo();
      await mountLoadingTab(t, repo, screen());
      expect(find.text(oldText), findsOneWidget);
      final key = sleep ? 'sleep:$loadingOlder' : 'home:$loadingYesterday';
      final gate = repo.hold(key);
      selectLoadingDay(t, sleep ? loadingOlder : loadingYesterday);
      await loadingFrames(t);
      expect(repo.reads, contains(key));
      expect(gate.isCompleted, isFalse);
      expect(
        find.byWidgetPredicate((w) => w is PendingContent && w.pending),
        findsWidgets,
      );
      gate.complete(sleep ? repo.night(281) : {'readiness': 41});
      await loadingFrames(t);
    });
  }

  // why: the fade compares formatted text, and fades only the changed field after
  // a read completes. Distinct labels catch one broad transition boundary.
  // catches: refreshing fades both the changed value and its stable neighbour.
  testWidgets('changed text fades for 250 out plus 250 in only after arrival', (
    t,
  ) async {
    final repo = LoadingTabsRepo();
    final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    expect(find.text('73'), findsOneWidget);
    expect(find.text('6.2'), findsOneWidget);
    await t.pump(const Duration(seconds: 1));
    // The 1 s frame fires the first-load release timers; let its fade end.
    await t.pump(const Duration(milliseconds: 500));
    final gate = repo.hold('today');
    app.bumpInsights();
    await t.pump();
    await t.pump();
    await t.pump(const Duration(milliseconds: 125));
    final before = paintFor(t, find.text('73'));
    gate.complete(repo.today(86));
    expect(before.fade, 1.0, reason: 'no value has arrived yet');
    await t.pump();
    await t.pump();
    await t.pump(const Duration(milliseconds: 125));
    expect(
      paintFor(t, find.text('6.2')).fade,
      1.0,
      reason: 'the neighbouring displayed strain did not change',
    );
    expect(find.text('73'), findsOneWidget);
    expect(paintFor(t, find.text('73')).fade, closeTo(.5, .01));
    await t.pump(const Duration(milliseconds: 125));
    expect(find.text('86'), findsOneWidget);
    expect(paintFor(t, find.text('86')).fade, 0.0);
    await t.pump(const Duration(milliseconds: 125));
    expect(paintFor(t, find.text('86')).fade, closeTo(.5, .01));
    await t.pump(const Duration(milliseconds: 125));
    expect(paintFor(t, find.text('86')).fade, 1.0);
  });

  // why: switching to a loaded tab cannot start a placeholder or value fade.
  // catches: start a transition when the retained tab becomes visible.
  testWidgets('returning to a loaded tab has zero placeholders and fades', (
    t,
  ) async {
    Widget host(int tab) => MaterialApp(
      home: Scaffold(
        body: IndexedStack(
          index: tab,
          children: [
            PendingContent(
              pending: false,
              query: 'loaded',
              child: const Text('73'),
            ),
            const Text('Other tab'),
          ],
        ),
      ),
    );
    await t.pumpWidget(host(0));
    expect(find.text('73'), findsOneWidget);
    await t.pumpWidget(host(1));
    expect(find.text('Other tab'), findsOneWidget);
    await t.pumpWidget(host(0));
    for (final elapsed in [0, 125, 125, 250]) {
      await t.pump(Duration(milliseconds: elapsed));
      expect(
        find.byWidgetPredicate((w) => w is PendingContent && w.pending),
        findsNothing,
      );
      expect(paintFor(t, find.text('73')).fade, 1.0);
    }
  });

  // why: available dates belong to the switcher even before a first night
  // arrives. A late answer must not follow the wearer onto another day.
  // catches: waiting for the duration to publish dates or accepting an old read.
  testWidgets('Sleep can step away from the first unfinished night', (t) async {
    final repo = LoadingTabsRepo();
    final first = repo.hold('sleep:$loadingYesterday');
    final next = repo.hold('sleep:$loadingOlder');
    await mountLoadingTab(t, repo, SleepDetail(embedded: true, day: loadingYesterday));
    expect(repo.reads, contains('sleep:$loadingYesterday'));
    expect(first.isCompleted, isFalse);
    await t.tap(find.bySemanticsLabel('Previous day'));
    await loadingFrames(t);
    expect(repo.reads, contains('sleep:$loadingOlder'));
    next.complete(repo.night(281));
    await loadingFrames(t);
    expect(find.text('4h 41m'), findsOneWidget);
    first.complete(repo.night());
    await t.pumpAndSettle();
    expect(find.text('4h 41m'), findsOneWidget);
    expect(find.text('7h 17m'), findsNothing);
  });

  // why: both fixed labels are known before the measurements arrive.
  // catches: omit IN BED and ASLEEP OF THAT while values are unavailable.
  testWidgets('structural row count is two before the slow sleep read', (
    t,
  ) async {
    final repo = LoadingTabsRepo();
    final gate = repo.hold('sleep:$loadingYesterday');
    await mountLoadingTab(
      t,
      repo,
      SleepDetail(embedded: true, day: loadingYesterday),
    );
    expect(gate.isCompleted, isFalse);
    gate.complete(repo.night());
    for (final label in ['IN BED', 'ASLEEP OF THAT']) {
      expect(
        find.text(label),
        findsOneWidget,
        reason: 'both structural slots exist before any measurements',
      );
    }
    await loadingFrames(t);
  });

  // why: the signed detected-list fix is an early cheap count, not a spinner
  // until the full proposal read completes. Count 3 differs from empty/unknown.
  // catches: dispatch the slow list read without requesting its count first.
  testWidgets('cheap proposal count precedes the slow row read', (t) async {
    final repo = CountedActivitiesRepo();
    await mountLoadingTab(t, repo, const DetectedActivitiesScreen());
    expect(repo.rows.isCompleted, isFalse);
    repo.rows.complete([]);
    expect(
      repo.order,
      ['count', 'rows'],
      reason: 'reserve three proposal rows before dispatching their read',
    );
    await loadingFrames(t);
  });

  // why: the remembered-count fix needs a row count before the slow read,
  // and must not cluster adjacent counts using the three-pixel size tolerance.
  // catches: treat :rows as a size sample with tolerance 3.
  test(
    'remembered row count is available before read with integer tolerance',
    () {
      final memory = LoadMemory(userKey: () => 'synthetic-profile');
      for (final rows in [1.0, 1.0, 1.0, 1.0, 2.0, 2.0, 3.0, 3.0]) {
        memory.record('home:glance:day:rows', rows);
      }
      expect(
        memory.estimate('home:glance:day:rows'),
        1.0,
        reason:
            'four observations of one row agree; adjacent counts are different shapes',
      );
    },
  );
}

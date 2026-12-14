import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import '../support/loading_tabs_repo.dart';
import 'parity_incremental_test.dart' show IncrementalRepo, PermissionApp;
import 'parity_fixture.dart' show rgba, spokenAction;
import 'package:openstrap_edge/ui2/skeleton/reading_actions.dart';
import 'package:openstrap_edge/ui2/grammar.dart' show Scrubber;

dynamic phaseOf(WidgetTester t, String reading) {
  final boundary = find
      .ancestor(of: find.text(reading), matching: find.byType(PendingContent))
      .first;
  return t.widget(
    find
        .descendant(
          of: boundary,
          matching: find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_PendingMask',
          ),
        )
        .first,
  );
}

Future<List<int>> readingPixels(WidgetTester t, String reading) async {
  const key = ValueKey('loading-tab-capture');
  final rect = t.getRect(find.text(reading)).shift(-t.getTopLeft(find.byKey(key)));
  return rgba(t, frameKey: key, rgbCrop: rect);
}

void main() {
  // why: actual same-query reads must enter the warm outgoing phase before
  // any repository result; a later core publication cannot restart it as initial.
  testWidgets('real Home and Sleep owners retain warm section identity', (
    t,
  ) async {
    // catches: M-R03 real-screen-refresh-uses-initial-placeholder [patch: tool/loading_contract/faults/warm-retention.patch]
    // catches: M-R08 enabling ring navigation remounts its fade [patch: tool/loading_contract/faults/ring-remount.patch]
    for (final (sleep, large, delay) in [(false, false, 80), (false, false, 220), (true, false, 220), (false, true, 220)]) {
      final repo = IncrementalRepo();
      final app = await mountLoadingTab(
        t,
        repo,
        Builder(builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(large ? 1.6 : 1),
          ),
          child: sleep
              ? SleepDetail(embedded: true, day: loadingYesterday)
              : const HomeScreen(hour: 9),
        )),
      );
      await t.pump(const Duration(seconds: 1));
      final note = find.byKey(const ValueKey('home-note:gap:sleep'));
      final noteBounds = sleep ? null : t.getRect(note);
      final gate = repo.hold(sleep ? 'sleep:$loadingYesterday' : 'today');
      app.bumpInsights();
      await t.pump();
      await t.pump();
      final sections = t
          .widgetList<PendingContent>(find.byType(PendingContent))
          .where((w) => w.pending && w.refreshing)
          .toList();
      expect(sections, isNotEmpty);
      expect(find.text(sleep ? '7h 17m' : '73'), findsOneWidget);
      final oldReading = sleep ? '7h 17m' : '73';
      expect(phaseOf(t, oldReading).pending, false);
      expect(phaseOf(t, oldReading).outgoing, true);
      final oldBoundary = find.ancestor(
        of: find.text(oldReading), matching: find.byType(PendingContent),
      ).first;
      final oldState = t.state(oldBoundary);
      await t.pump(Duration(milliseconds: delay));
      expect(phaseOf(t, oldReading).pending, false);
      expect(phaseOf(t, oldReading).fade, closeTo(1 - delay / 250, .000001));
      if (!sleep) {
        expect(t.getRect(note), noteBounds);
        final icons = find.descendant(of: find.byType(RingTrio), matching: find.byType(Icon));
        expect(icons, findsWidgets);
        expect(find.ancestor(of: icons, matching: find.byType(PendingContent)), findsNothing);
      }
      gate.complete(sleep ? repo.night(398) : repo.today(86));
      await t.pump();
      await t.pump(Duration(milliseconds: 250 - delay));
      final incoming = sleep ? '6h 38m' : '86';
      expect(phaseOf(t, incoming).pending, false);
      expect(phaseOf(t, incoming).outgoing, false);
      // A newly mounted ready boundary would incorrectly start at full opacity.
      expect(t.state(find.ancestor(
        of: find.text(incoming), matching: find.byType(PendingContent),
      ).first), same(oldState));
      expect(phaseOf(t, incoming).fade, closeTo(0, .000001));
      if (!sleep) {
        final masks = t.widgetList(find.descendant(
          of: find.byType(RingTrio),
          matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == '_PendingMask'),
        ));
        expect(masks.map((w) => (w as dynamic).pending), everyElement(false));
      }
      final startPixels = await readingPixels(t, incoming);
      await t.pump(const Duration(milliseconds: 125));
      expect(phaseOf(t, incoming).fade, closeTo(.5, .000001));
      final middlePixels = await readingPixels(t, incoming);
      final values = find.text(sleep ? '6h 38m' : '86');
      await t.pump(const Duration(milliseconds: 600));
      expect(values, findsOneWidget);
      final finalPixels = await readingPixels(t, incoming);
      expect(startPixels, isNot(orderedEquals(finalPixels)));
      expect(middlePixels, isNot(orderedEquals(finalPixels)));
      expect(find.text('Updating'), findsNothing);
      if (large) {
        final otherDay = repo.hold('home:$loadingYesterday');
        selectLoadingDay(t, loadingYesterday);
        await t.pump();
        await t.pump();
        final caption = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_RingText').first;
        final boundary = find.descendant(of: caption, matching: find.byType(PendingContent)).first;
        final props = t.widget<PendingContent>(boundary);
        expect(props.query, loadingYesterday);
        expect(props.refreshing, false);
        final mask = t.widget(find.descendant(of: boundary,
          matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == '_PendingMask')).first) as dynamic;
        expect(mask.pending, true);
        expect(mask.fade, 1);
        otherDay.complete({'readiness': 57, 'resting_hr': 58});
        await t.pump();
        await t.pump(const Duration(seconds: 1));
        expect(find.text('57'), findsOneWidget);
      }
      await t.pumpWidget(const SizedBox());
    }
  });

  // why: partial publications must not restart another section's outgoing fade,
  // and a never-accepted ring must not acquire warm eligibility from its neighbor.
  // catches: M-R04 partial-publication-discards-retained-ring
  // catches: M-R05 matching-day-warms-never-accepted-ring
  testWidgets('Home sections retain independent accepted read ownership', (
    t,
  ) async {
    final repo = IncrementalRepo();
    final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    selectLoadingDay(t, loadingYesterday);
    await loadingFrames(t);
    await t.pump(const Duration(seconds: 1));
    expect(find.text('41'), findsOneWidget);
    final upper = repo.hold('home:$loadingYesterday');
    final night = repo.hold('sleep:$loadingYesterday');
    app.bumpInsights();
    await t.pump();
    await t.pump();
    final recovery = find.byWidgetPredicate(
      (w) => w is PendingContent && w.memoryId == 'home-ring-recovery',
    );
    final strain = find.byWidgetPredicate(
      (w) => w is PendingContent && w.memoryId == 'home-ring-strain',
    );
    expect(t.widget<PendingContent>(recovery).refreshing, true);
    expect(t.widget<PendingContent>(recovery).pending, true);
    expect(t.widget<PendingContent>(strain).pending, false);
    expect(find.text('9.8'), findsOneWidget);
    await t.pump(const Duration(milliseconds: 220));
    expect(phaseOf(t, '41').pending, false);
    expect(phaseOf(t, '41').fade, closeTo(.12, .000001));
    night.complete(repo.night(398));
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    expect(t.widget<PendingContent>(recovery).pending, true);
    expect(t.widget<PendingContent>(strain).pending, false);
    expect(phaseOf(t, '41').pending, true);
    await t.pump(const Duration(milliseconds: 930));
    expect(upper.isCompleted, false);
    expect(phaseOf(t, '41').pending, true);
    expect(find.text('9.8'), findsOneWidget);
    upper.complete({'readiness': 57, 'resting_hr': 58});
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(find.text('57'), findsOneWidget);
    await t.pumpWidget(const SizedBox());

    final initial = IncrementalRepo();
    final first = initial.hold('home:$loadingYesterday');
    final initialApp = await mountLoadingTab(
      t,
      initial,
      const HomeScreen(hour: 9),
    );
    selectLoadingDay(t, loadingYesterday);
    await loadingFrames(t);
    expect(t.widget<PendingContent>(recovery).pending, true);
    expect(find.text('9.8'), findsOneWidget);
    final second = initial.hold('home:$loadingYesterday');
    initialApp.bumpInsights();
    await t.pump();
    await t.pump();
    expect(t.widget<PendingContent>(recovery).refreshing, false);
    expect(t.widget<PendingContent>(recovery).pending, true);
    second.complete({'readiness': 64, 'resting_hr': 62});
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(find.text('64'), findsOneWidget);
    first.complete({'readiness': 88, 'resting_hr': 67});
    await loadingFrames(t);
    expect(find.text('64'), findsOneWidget);
    expect(find.text('88'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  // why: a new core night cannot erase an outgoing same-night signal section;
  // capability uncertainty must revoke edit actions before that core is replaced.
  // catches: M-R06 sleep-partial-overwrites-outgoing-signals
  // catches: M-R07 retain-edit-permission-until-core-acceptance
  testWidgets('Sleep refresh retains signals but revokes uncertain actions', (
    t,
  ) async {
    final semantics = t.ensureSemantics();
    try {
      final signalData = {
        'hr': [
          for (final (i, value) in [52, 61, 55, 49, 65, 57, 54, 59, 53].indexed)
            {'t': 1790000000 + i * 3000, 'v': value},
        ],
      };
      final repo = _SignalRepo(signalData);
      final app = _PermissionEffects();
      final first = repo.hold('timeline:$loadingYesterday');
      await mountLoadingTab(
        t,
        repo,
        SleepDetail(embedded: true, day: loadingYesterday),
        providedApp: app,
      );
      first.complete(signalData);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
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
      expect(enabled, findsNWidgets(2));
      await t.ensureVisible(find.text('Not sleep'));
      await t.pump(const Duration(seconds: 1));
      expect(spokenAction(t, 'Not sleep'), true);
      await t.tap(find.text('Not sleep'));
      await t.pumpAndSettle();
      expect(app.rejections, 1);
      final night = repo.hold('sleep:$loadingYesterday');
      final timeline = repo.hold('timeline:$loadingYesterday');
      final history = repo.hold('chart:sleep');
      final capability = app.hold(loadingYesterday);
      app.bumpInsights();
      await t.pump();
      await t.pump();
      expect(spokenAction(t, 'Not sleep'), false);
      await t.tap(find.text('Not sleep'), warnIfMissed: false);
      await t.pump();
      expect(app.rejections, 1);
      night.complete(repo.night(398));
      await t.pump();
      await t.pump(const Duration(milliseconds: 220));
      await t.scrollUntilVisible(find.text('Overnight signals'), 250);
      final signals = find.byWidgetPredicate(
        (w) => w is PendingContent && w.memoryId == 'sleep-signals',
      );
      expect(t.widget<PendingContent>(signals).pending, true);
      expect(t.widget<PendingContent>(signals).refreshing, true);
      expect(
        find.byWidgetPredicate(
          (w) => w is Scrubber && w.label == 'Through the night',
        ),
        findsOneWidget,
      );
      expect(spokenAction(t, 'Through the night'), false);
      timeline.complete(signalData);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(history.isCompleted, false);
      expect(t.widget<PendingContent>(signals).pending, false);
      expect(spokenAction(t, 'Through the night'), true);
      final scrubber = find.byWidgetPredicate(
        (w) => w is Scrubber && w.label == 'Through the night',
      );
      t.widget<Scrubber>(scrubber).onChanged(.25);
      await t.pump();
      expect(t.widget<Scrubber>(scrubber).value, closeTo(.25, .0001));
      capability.completeError(StateError('refresh capability unavailable'));
      history.complete({});
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(enabled, findsNothing);
      await t.scrollUntilVisible(find.text('Total sleep'), -250);
      expect(find.text('6h 38m'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    } finally {
      semantics.dispose();
    }
  });

  // why: the one page-level retry replaces navigation without moving content
  // and its callback must re-enter the real selected-night repository read.
  // catches: M-R08 sleep-component-retry-or-shifting-page-action
  testWidgets('Sleep reserves one themed page action for retry and return', (
    t,
  ) async {
    final repo = IncrementalRepo();
    final app = await mountLoadingTab(
      t,
      repo,
      SleepDetail(embedded: true, day: loadingYesterday),
    );
    selectLoadingDay(t, loadingOlder);
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    final action = find.byType(ReadingActions);
    final slot = t.getRect(action);
    expect(slot.height, 48);
    final back = find.widgetWithText(TextButton, 'Back to today');
    expect(back, findsOneWidget);
    final normalColor = t
        .widget<TextButton>(back)
        .style!
        .foregroundColor!
        .resolve({});
    final failed = repo.hold('sleep:$loadingOlder');
    app.bumpInsights();
    await t.pump();
    failed.completeError(StateError('night read unavailable'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(t.getRect(action), slot);
    expect(find.text('Back to today'), findsNothing);
    final retry = find.widgetWithText(TextButton, 'Try again');
    expect(retry, findsOneWidget);
    expect(
      t.widget<TextButton>(retry).style!.foregroundColor!.resolve({}),
      isNot(normalColor),
    );
    final gate = repo.hold('sleep:$loadingOlder');
    final before = repo.reads.where((k) => k == 'sleep:$loadingOlder').length;
    await t.tap(retry);
    await t.pump();
    expect(
      repo.reads.where((k) => k == 'sleep:$loadingOlder').length,
      before + 1,
    );
    gate.complete(repo.night(301));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(find.text('5h 01m'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    expect(t.getRect(action), slot);
    await t.pumpWidget(const SizedBox());
  });
  // why: a real retry after partial success is a user action, not a revision.
  // catches: M-R01 supported-error-retry-drops-user-intent
  // reaches: accepted73, failed insights, actual Try again tap and successful read.
  testWidgets('Home retry beside accepted data announces its completion', (
    t,
  ) async {
    final semantics = t.ensureSemantics();
    try {
      final repo = IncrementalRepo();
      final first = repo.hold('insights');
      await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
      expect(find.text('73'), findsOneWidget);
      first.completeError(StateError('insights read failed'));
      await loadingFrames(t);
      expect(find.text('Try again'), findsOneWidget);
      final retry = repo.hold('insights');
      await t.tap(find.text('Try again'));
      await t.pump();
      expect(repo.reads.where((key) => key == 'insights').length, 2);
      retry.complete({});
      var completed = 0;
      for (var i = 0; i < 30; i++) {
        await t.pump(const Duration(milliseconds: 20));
        completed += find
            .bySemanticsLabel(RegExp('^Loaded, '))
            .evaluate()
            .length;
      }
      expect(find.text('73'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
      await t.pumpWidget(const SizedBox());
      expect(completed, 1);
    } finally {
      semantics.dispose();
    }
  });

  // why: a failed upper section cannot keep loading after the owner terminates.
  // catches: M-R02 historical-ring-error-remains-pending
  // reaches: real lower strain succeeds while real historical overview fails.
  testWidgets('failed historical rings settle while ready neighbors survive', (
    t,
  ) async {
    final repo = IncrementalRepo();
    await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    expect(find.text('73'), findsOneWidget);
    final upper = repo.hold('home:$loadingYesterday');
    selectLoadingDay(t, loadingYesterday);
    await loadingFrames(t);
    expect(find.text('9.8'), findsOneWidget);
    expect(upper.isCompleted, false);
    upper.completeError(StateError('overview read failed'));
    await loadingFrames(t);
    final recovery = find.byWidgetPredicate(
      (w) => w is PendingContent && w.memoryId == 'home-ring-recovery',
    );
    expect(recovery, findsOneWidget);
    expect(t.widget<PendingContent>(recovery).pending, false);
    expect(find.text('?'), findsNWidgets(2));
    expect(find.text('This could not be read'), findsNothing);
    expect(find.text('9.8'), findsOneWidget);
    final retry = repo.hold('home:$loadingYesterday');
    await t.tap(find.text('Try again'));
    await t.pump();
    retry.complete({'readiness': 57, 'resting_hr': 58});
    await loadingFrames(t);
    expect(find.text('57'), findsOneWidget);
    expect(find.text('This could not be read'), findsNothing);
    expect(find.text('9.8'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}

// The mutation boundary records intent; no storage or re-derivation is run.
class _PermissionEffects extends PermissionApp {
  int rejections = 0;
  @override
  Future<void> rejectSleep(String date) async {
    rejections++;
  }
}

class _SignalRepo extends IncrementalRepo {
  _SignalRepo(this.signals);
  final Map<String, dynamic> signals;
  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) =>
      read('timeline:$date', signals);
}

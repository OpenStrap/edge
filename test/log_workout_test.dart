// THE TWO SCREENS THE UI REBUILD LEFT OUT, RENDERED.
//
// Reading a widget tree does not find layout bugs — this project has paid for
// that three times over (a negative margin asserts, an OverflowBox blanks a
// whole tab, Expanded and Flexible in one Row split it 50/50). Both of these
// are pumped at a real phone width, and both are driven: the form's validation
// is exercised through the controls a thumb would use, not by calling the pure
// function underneath it.
//
// Neither screen gets an AppState here on purpose. `repoOf`/`appOf` return
// null without one, which is exactly the golden case — a screen that cannot
// reach the repository must still render its own absence rather than throw.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/compute/manual_session.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/screens/log_workout.dart';
import 'package:openstrap_edge/ui2/screens/detected_activities.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';

/// A save that the repository refuses: a retime over a pruned substrate, or
/// any write that throws.
class _RefusingRepo extends LocalRepository {
  final Object error;
  _RefusingRepo(this.error);
  @override
  Future<Map<String, dynamic>> setWorkoutWindow(String id,
          {required int startTs, required int endTs}) async =>
      throw error;
}

class _UnscoredRepo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> setWorkoutWindow(String id,
          {required int startTs, required int endTs}) async =>
      {'workout_id': id, 'unscored': true};
}

/// A save that finishes when the test says so.
class _SlowRepo extends LocalRepository {
  final saved = Completer<Map<String, dynamic>>();
  @override
  Future<Map<String, dynamic>> setWorkoutWindow(String id,
          {required int startTs, required int endTs}) =>
      saved.future;
}

class _SuggestionRepo extends LocalRepository {
  _SuggestionRepo(this.rows);
  final List<ActivitySuggestion> rows;
  @override
  Future<List<ActivitySuggestion>> pendingActivities() async => rows;
}

/// A real phone, and tall enough that nothing under test is below the fold —
/// the default 800x600 harness hides the very controls these tests are about.
Future<void> _pump(WidgetTester t, Widget w) async {
  t.view.physicalSize = const Size(390 * 3, 2400 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    home: w,
  ));
  await t.pumpAndSettle();
}

/// 18:30–19:31 on a fixed day, as the detector would have reported it.
final _now = DateTime(2026, 8, 19, 21);
final _start = DateTime(2026, 8, 19, 18, 30);
final _end = DateTime(2026, 8, 19, 19, 31);

Suggestion _sug({String id = 'a', int? avg = 148, int? peak = 171}) =>
    Suggestion(
      id: id,
      startTs: _start.millisecondsSinceEpoch ~/ 1000,
      endTs: _end.millisecondsSinceEpoch ~/ 1000,
      sport: 'running',
      avgBpm: avg,
      peakBpm: peak,
    );

void main() {
  // why: CLAIM(workout-suggestion-read-seam). Activity bypassed the configured
  // repository, causing a legacy migration write on its first guide-driven
  // visit. Literal rows also pin filtering and the authoritative time window.
  test('workout suggestions read the repository and exclude naps and invalid windows', () async {
    final repo = _SuggestionRepo(const [
      ActivitySuggestion(id: 'nap', kind: ActivityKind.nap,
          startTs: 100, endTs: 200, revision: 0),
      ActivitySuggestion(id: 'workout', kind: ActivityKind.workout,
          startTs: 300, endTs: 900, revision: 2,
          details: {'id': 'stale', 'start_ts': 1, 'end_ts': 2,
            'sport': 'running', 'avg_bpm': 148, 'peak_bpm': 171}),
      ActivitySuggestion(id: 'invalid', kind: ActivityKind.workout,
          startTs: 900, endTs: 900, revision: 0),
    ]);
    final suggestions = await activeSuggestions(repo);
    expect(suggestions, hasLength(1));
    final suggestion = suggestions.single;
    expect(suggestion.id, 'workout');
    expect(suggestion.startTs, 300);
    expect(suggestion.endTs, 900);
    expect(suggestion.durationMin, 10);
    expect(suggestion.sport, 'running');
    expect(suggestion.avgBpm, 148);
    expect(suggestion.peakBpm, 171);
    expect(await activeSuggestions(_SuggestionRepo(const [])), isEmpty);
  });

  group('the detected-activity review', () {
    testWidgets('draws the bout, its window and all three answers', (t) async {
      await _pump(t, WorkoutSuggestionScreen(preloaded: [_sug()]));

      expect(find.text('Detected activities'), findsOneWidget);
      expect(find.text('Possible workout'), findsOneWidget);
      // The WINDOW, not just a start time — the whole reason to open this
      // screen is to see whether the detector clipped it.
      expect(find.textContaining('6:30 PM'), findsOneWidget);
      expect(find.textContaining('7:31 PM'), findsOneWidget);
      expect(find.text('61 min · Running'), findsOneWidget);
      // Every answer is reachable, including the one that matters most.
      expect(find.text('Confirm'), findsOneWidget);
      expect(find.text('Change sport'), findsOneWidget);
      expect(find.text('Not a workout'), findsOneWidget);
      // and it never prints a strain or a calorie figure it has not scored
      expect(find.textContaining('strain'), findsNothing);
    });

    testWidgets('an empty review says so, and never as a bare dash', (t) async {
      await _pump(t, WorkoutSuggestionScreen(preloaded: []));
      expect(find.text('Nothing to review'), findsOneWidget);
      expect(find.text('—'), findsNothing);
    });

    testWidgets('a reviewed notification target leaves pending items visible', (t) async {
      await _pump(t, WorkoutSuggestionScreen(
        preloaded: [_sug(), _sug(id: 'b')],
        focusId: 'gone',
      ));
      expect(find.text('Confirm'), findsNWidgets(2));
      expect(find.text('Nothing to review'), findsNothing);
      final cards = t.widgetList<ActivityProposalCard>(find.byType(ActivityProposalCard));
      expect(cards.any((c) => c.highlighted), isFalse);
    });

    testWidgets('notification highlights the bout and keeps the other pending items',
        (t) async {
      await _pump(
        t,
        WorkoutSuggestionScreen(
          preloaded: [_sug(), _sug(id: 'b', avg: 96, peak: 110)],
          focusId: 'b',
        ),
      );
      expect(find.text('Confirm'), findsNWidgets(2));
      final cards = t.widgetList<ActivityProposalCard>(find.byType(ActivityProposalCard)).toList();
      expect(cards.singleWhere((c) => c.highlighted).suggestion.id, 'b');
    });

    testWidgets('nothing overflows at 2x text', (t) async {
      t.view.physicalSize = const Size(390 * 3, 3000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(2)),
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: WorkoutSuggestionScreen(preloaded: [_sug(), _sug(id: 'b')]),
        ),
      ));
      await t.pumpAndSettle();
      // An overflow paints its stripe and reports through the harness rather
      // than failing the pump, so it has to be taken to be seen.
      expect(t.takeException(), isNull);
    });
  });

  group('the manual-entry form', () {
    testWidgets('opens on a valid window and offers to save it', (t) async {
      await _pump(t, LogWorkout(now: _now));
      expect(find.text('Log a past workout'), findsOneWidget);
      // Defaults to the last whole hour, which is a WINDOW — a form that opens
      // on "now to now" opens invalid.
      expect(find.text('60 min'), findsOneWidget);
      expect(find.text('That window will not save'), findsNothing);
      expect(find.text('Log it'), findsOneWidget);
    });

    testWidgets('a window that overlaps one already logged is refused', (
      t,
    ) async {
      await _pump(
        t,
        LogWorkout(
          now: _now,
          start: _start,
          end: _end,
          spans: [
            SessionSpan(
              'manual:1',
              _start.millisecondsSinceEpoch ~/ 1000 + 600,
              _end.millisecondsSinceEpoch ~/ 1000 + 600,
            ),
          ],
        ),
      );
      expect(find.text('That window will not save'), findsOneWidget);
      expect(
        find.text('That overlaps a workout already in your log.'),
        findsOneWidget,
      );
    });

    testWidgets('scoring an import never writes over a session at its start '
        '(#325)', (t) async {
      final s = _start.millisecondsSinceEpoch ~/ 1000;
      final e = _end.millisecondsSinceEpoch ~/ 1000;
      final same = [SessionSpan(manualSessionId(s), s, e)];
      await _pump(t, LogWorkout(now: _now, start: _start, end: _end, spans: same));
      expect(find.text('That window will not save'), findsNothing,
          reason: 're-logging the same window updates that row');
      await _pump(
        t,
        LogWorkout(
            now: _now, start: _start, end: _end, spans: same, importedUuid: 'x'),
      );
      expect(find.text('That window will not save'), findsOneWidget);
    });

    testWidgets('a retime keeps the type and does not offer to change it', (
      t,
    ) async {
      await _pump(
        t,
        LogWorkout(
          sessionId: 'manual:123',
          now: _now,
          start: _start,
          end: _end,
          activity: activityByName('running'),
          title: 'Fix the times',
        ),
      );
      expect(find.text('Fix the times'), findsWidgets);
      expect(find.text('Save the new times'), findsOneWidget);
      // The row that would change the activity is absent: a retime is about
      // the window, and the type belongs to the row already.
      expect(find.text('Activity'), findsNothing);
    });

    for (final (name, error, body) in [
      (
        'a retime the score cannot follow',
        const ManualWindowException(ManualWindowError.scoreNotRecomputable),
        ManualWindowError.scoreNotRecomputable.message,
      ),
      ('a write that throws', StateError('db'), 'Could not save that — try again.'),
    ]) {
      testWidgets('$name is shown as a refusal, never under a check', (t) async {
        final app = AppState.forTesting();
        addTearDown(app.dispose);
        app.repo = _RefusingRepo(error);
        t.view.physicalSize = const Size(390 * 3, 2400 * 3);
        t.view.devicePixelRatio = 3;
        addTearDown(t.view.reset);
        await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
          value: app,
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: LogWorkout(
              sessionId: 'manual:123',
              now: _now,
              start: _start,
              end: _end,
              spans: const [],
              activity: activityByName('running'),
              title: 'Fix the times',
            ),
          ),
        ));
        await t.pumpAndSettle();
        await t.tap(find.text('Save the new times'));
        await t.pumpAndSettle();
        expect(find.text(body), findsOneWidget);
        expect(find.text('Not saved'), findsOneWidget);
        expect(find.text('Times updated'), findsNothing,
            reason: 'nothing was saved');
      });
    }

    for (final (name, settled) in [
      ('while the screen is still sliding away', false),
      ('after the screen is gone', true),
    ]) {
      testWidgets('a save that lands $name leaves the screen below', (t) async {
        SharedPreferences.setMockInitialValues({});
        final app = AppState.forTesting();
        addTearDown(app.dispose);
        final repo = _SlowRepo();
        app.repo = repo;
        t.view.physicalSize = const Size(390 * 3, 2400 * 3);
        t.view.devicePixelRatio = 3;
        addTearDown(t.view.reset);
        await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
          value: app,
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: Builder(
              builder: (c) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.of(c).push(MaterialPageRoute<void>(
                    builder: (_) => LogWorkout(
                      sessionId: 'manual:123',
                      now: _now,
                      start: _start,
                      end: _end,
                      spans: const [],
                      activity: activityByName('running'),
                    ),
                  )),
                  child: const Text('root'),
                ),
              ),
            ),
          ),
        ));
        await t.tap(find.text('root'));
        await t.pumpAndSettle();
        await t.tap(find.text('Save the new times'));
        await t.pump();
        t.state<NavigatorState>(find.byType(Navigator)).pop();
        await t.pump();
        if (settled) await t.pump(const Duration(seconds: 1));
        repo.saved.complete({'workout_id': 'manual:123', 'unscored': false});
        await t.pump();
        await t.pump(const Duration(seconds: 1));
        expect(find.byType(LogWorkout), findsNothing);
        expect(find.text('root'), findsOneWidget);
      });
    }

    testWidgets('once saved, the times are read-only', (t) async {
      SharedPreferences.setMockInitialValues({});
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      app.repo = _UnscoredRepo();
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: LogWorkout(
            sessionId: 'manual:123',
            now: _now,
            start: _start,
            end: _end,
            spans: const [],
            activity: activityByName('running'),
          ),
        ),
      ));
      await t.pumpAndSettle();
      await t.tap(find.text('Save the new times'));
      await t.pumpAndSettle();
      await t.tap(find.text('Started'));
      await t.pumpAndSettle();
      expect(find.byType(TimePickerDialog), findsNothing);
      expect(find.text('Done'), findsOneWidget);
    });

    testWidgets('picking an end time before the start rolls to the next day', (
      t,
    ) async {
      // 23:40 → 00:20 is an ordinary late run, not an invalid window.
      final late = DateTime(2026, 8, 19, 23, 40);
      await _pump(
        t,
        LogWorkout(
          now: DateTime(2026, 8, 20, 8),
          start: late,
          end: late.add(Motion.tick * 2400),
          activity: activityByName('running'),
        ),
      );
      expect(find.text('40 min'), findsOneWidget);
      expect(find.text('the next morning'), findsOneWidget);
      expect(find.text('That window will not save'), findsNothing);
    });
  });

  group('the day label', () {
    final now = DateTime(2026, 8, 19, 12);
    test('names today and yesterday, then the date', () {
      expect(dayLabel(DateTime(2026, 8, 19, 6), now: now), 'Today');
      expect(dayLabel(DateTime(2026, 8, 18, 23), now: now), 'Yesterday');
      expect(dayLabel(DateTime(2026, 8, 11, 9), now: now), 'Tue 11 Aug');
    });

    test('counts calendar days, not 24-hour blocks', () {
      // 23:59 yesterday to 00:01 today is two minutes and one day. An
      // `inDays` on the difference calls it "Today".
      expect(dayLabel(DateTime(2026, 8, 18, 23, 59),
          now: DateTime(2026, 8, 19, 0, 1)), 'Yesterday');
    });
  });
}

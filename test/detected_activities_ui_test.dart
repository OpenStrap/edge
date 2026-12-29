import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/compute/manual_session.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/detected_activities.dart';
import 'package:openstrap_edge/ui2/screens/log_workout.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';

ActivitySuggestion proposal(
  String id,
  ActivityKind kind, {
  int revision = 0,
  int shift = 0,
}) => ActivitySuggestion(
  id: id,
  kind: kind,
  startTs: 1787157000 + shift,
  endTs: 1787158800 + shift,
  revision: revision,
  details: const {'sport': 'unrecognized'},
);

class _Repo extends LocalRepository {
  List<ActivitySuggestion> items = [
    proposal('nap', ActivityKind.nap),
    proposal('workout', ActivityKind.workout),
  ];
  bool fail = false;
  Object? confirmError;
  String? savedType;
  String? savedId;
  int? savedStart, savedEnd;
  List<String>? mergedWith;
  @override
  Future<List<ActivitySuggestion>> pendingActivities() async {
    if (fail) throw StateError('offline database');
    return items.toList();
  }

  @override
  Future<int> pendingActivityCount() async {
    if (fail) throw StateError('offline database');
    return items.length;
  }

  @override
  Future<List<SessionSpan>> savedSessionSpans() async => [];
  @override
  Future<void> discardActivity(ActivitySuggestion s) async {
    items.removeWhere((i) => i.id == s.id);
  }

  @override
  Future<void> confirmActivity(
    ActivitySuggestion s, {
    int? startTs,
    int? endTs,
    String? workoutType,
    List<ActivitySuggestion> mergeWith = const [],
  }) async {
    if (confirmError case final e?) throw e;
    for (final want in [s, ...mergeWith]) {
      final have = items.where((i) => i.id == want.id).firstOrNull;
      if (have == null) {
        throw const ActivityReviewException('No longer available.');
      }
      if (have.revision != want.revision) {
        throw const ActivityReviewException(
          'The proposal changed. Review the new times.',
        );
      }
    }
    mergedWith = [for (final m in mergeWith) m.id];
    savedType = workoutType;
    savedId = s.id;
    savedStart = startTs;
    savedEnd = endTs;
    items.removeWhere(
        (i) => i.id == s.id || mergeWith.any((m) => m.id == i.id));
  }
}

void main() {
  setUp(
    () => SharedPreferences.setMockInitialValues({'notify_auto_detect': false}),
  );
  Future<_Repo> pump(
    WidgetTester t, {
    bool fail = false,
    Widget? home,
    List<ActivitySuggestion>? items,
  }) async {
    t.view.physicalSize = const Size(1170, 6000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final repo = _Repo()..fail = fail;
    if (items != null) repo.items = items;
    app.repo = repo;
    await t.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider<ThemeController>(
            create: (_) =>
                ThemeController.seed(AppThemeChoice.light, Brightness.light),
          ),
        ],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: home ?? const DetectedActivitiesScreen(),
        ),
      ),
    );
    await t.pumpAndSettle();
    return repo;
  }

  testWidgets('load failure offers retry and does not claim an empty list', (
    t,
  ) async {
    final repo = await pump(t, fail: true);
    expect(find.text('Could not load activities. Try again.'), findsOneWidget);
    expect(find.text('Nothing to review'), findsNothing);
    repo.fail = false;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(find.text('Possible nap'), findsOneWidget);
    expect(find.text('Possible workout'), findsOneWidget);
  });

  testWidgets('confirm and discard remove only the selected item', (t) async {
    final repo = await pump(t);
    await t.tap(find.text('Confirm').first);
    await t.pumpAndSettle();
    expect(repo.items.single.id, 'workout');
    await t.tap(find.text('Not a workout'));
    await t.pumpAndSettle();
    await t.tap(find.text('Keep it'));
    await t.pumpAndSettle();
    expect(repo.items, hasLength(1));
    await t.tap(find.text('Not a workout'));
    await t.pumpAndSettle();
    await t.tap(find.text('Discard'));
    await t.pumpAndSettle();
    expect(repo.items, isEmpty);
    expect(find.text('Nothing to review'), findsOneWidget);
  });

  testWidgets('cancelling a nap edit leaves it pending', (t) async {
    final repo = await pump(t);
    await t.tap(find.text('Edit').first);
    await t.pumpAndSettle();
    expect(find.text('Save and confirm'), findsOneWidget);
    Navigator.of(t.element(find.byType(NapProposalEditor))).pop();
    await t.pumpAndSettle();
    expect(repo.items, hasLength(2));
  });

  testWidgets(
    'unknown workout stays Other; stale edit shows new proposal before a second save',
    (t) async {
      final repo = await pump(t);
      await t.tap(find.text('Change sport'));
      await t.pumpAndSettle();
      expect(find.text('Other'), findsOneWidget);
      repo.items[1] = proposal(
        'workout',
        ActivityKind.workout,
        revision: 1,
        shift: 600,
      );
      await t.tap(find.text('Save and confirm'));
      await t.pumpAndSettle();
      expect(repo.items, hasLength(2));
      expect(
        find.text('The proposal changed. Review the new times.'),
        findsOneWidget,
      );
      await t.tap(find.text('Save and confirm'));
      await t.pumpAndSettle();
      expect(repo.items.single.id, 'nap');
      expect(repo.savedType, 'other');
    },
  );

  testWidgets('failed stale-proposal reload does not leave save stuck', (
    t,
  ) async {
    final repo = await pump(t);
    await t.tap(find.text('Change sport'));
    await t.pumpAndSettle();
    repo.items[1] = proposal(
      'workout',
      ActivityKind.workout,
      revision: 1,
      shift: 600,
    );
    repo.fail = true;
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.items, hasLength(2));
    repo.fail = false;
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.items.single.id, 'nap');
  });

  testWidgets('a refused confirm shows the reason, not the exception class', (
    t,
  ) async {
    final repo = await pump(t);
    repo.confirmError = const ManualWindowException(
      ManualWindowError.overlapsExisting,
    );
    await t.tap(find.text('Confirm').last);
    await t.pumpAndSettle();
    expect(
      find.text('That overlaps a workout already in your log.'),
      findsOneWidget,
    );
    expect(find.textContaining('ManualWindowException'), findsNothing);
    expect(repo.items, hasLength(2));

    repo.confirmError = StateError('database is locked');
    await t.tap(find.text('Confirm').last);
    await t.pumpAndSettle();
    expect(find.text('Could not save that — try again.'), findsOneWidget);
    expect(find.textContaining('StateError'), findsNothing);
    expect(find.textContaining('database is locked'), findsNothing);
  });

  testWidgets('two workouts a short stop apart merge into one', (t) async {
    // Newest first, as the store lists them: 30 min, a 20 min stop, 30 min.
    final repo = await pump(
      t,
      items: [
        proposal('after', ActivityKind.workout, shift: 3000),
        proposal('before', ActivityKind.workout),
      ],
    );
    expect(find.text('Merge into one workout'), findsOneWidget);
    expect(find.text('20 min apart'), findsOneWidget);

    await t.tap(find.text('Merge into one workout'));
    await t.pumpAndSettle();
    expect(find.text('2 workouts → 1 workout'), findsOneWidget);
    expect(find.text('20 min stop'), findsOneWidget);
    await t.tap(find.text('Merge 2 workouts'));
    await t.pumpAndSettle();
    expect(find.text('Merge workouts'), findsOneWidget);
    expect(find.text('80 min'), findsOneWidget);

    // Backing out saves nothing.
    Navigator.of(t.element(find.byType(LogWorkout))).pop();
    await t.pumpAndSettle();
    expect(repo.savedId, isNull);
    expect(repo.items, hasLength(2));

    // Still joined after backing out.
    await t.tap(find.text('Merge 2 workouts'));
    await t.pumpAndSettle();
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.savedId, 'before');
    expect(repo.savedStart, 1787157000);
    expect(repo.savedEnd, 1787158800 + 3000);
    expect(repo.mergedWith, ['after']);
  });

  testWidgets('a merge across midnight shows the date on the next day\'s rows',
      (t) async {
    int ts(int d, int h, int m) =>
        DateTime(2026, 12, d, h, m).millisecondsSinceEpoch ~/ 1000;
    ActivitySuggestion at(String id, int a, int b) => ActivitySuggestion(
          id: id,
          kind: ActivityKind.workout,
          startTs: a,
          endTs: b,
          revision: 0,
          details: const {'sport': 'unrecognized'},
        );
    await pump(t, items: [
      at('after', ts(19, 0, 10), ts(19, 0, 40)),
      at('before', ts(18, 23, 20), ts(18, 23, 50)),
    ]);
    await t.tap(find.text('Merge into one workout'));
    await t.pumpAndSettle();
    expect(find.textContaining('Dec 19 12:10'), findsWidgets);
    // The first bout is on the group's own day: time only.
    expect(find.textContaining('Dec 18 11:20'), findsNothing);
    expect(find.textContaining('11:20 PM – 11:50 PM'), findsOneWidget);
  });

  testWidgets('a merge whose later workout grew keeps both on reload', (
    t,
  ) async {
    final repo = await pump(
      t,
      items: [
        proposal('after', ActivityKind.workout, shift: 3000),
        proposal('before', ActivityKind.workout),
      ],
    );
    await t.tap(find.text('Merge into one workout'));
    await t.pumpAndSettle();
    await t.tap(find.text('Merge 2 workouts'));
    await t.pumpAndSettle();
    // More band data arrives and the later detection runs 10 min longer.
    repo.items[0] = ActivitySuggestion(
      id: 'after',
      kind: ActivityKind.workout,
      startTs: 1787157000 + 3000,
      endTs: 1787158800 + 3600,
      revision: 1,
      details: const {'sport': 'unrecognized'},
    );
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.savedId, isNull);
    expect(find.text('The proposal changed. Review the new times.'),
        findsOneWidget);
    // Still the whole stretch, now to the new end, not one detection's times.
    expect(find.text('90 min'), findsOneWidget);

    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.savedId, 'before');
    expect(repo.mergedWith, ['after']);
    expect(repo.savedStart, 1787157000);
    expect(repo.savedEnd, 1787158800 + 3600);
    expect(repo.items, isEmpty);
  });

  testWidgets('a merge whose other half is gone closes without saving', (
    t,
  ) async {
    final repo = await pump(
      t,
      items: [
        proposal('after', ActivityKind.workout, shift: 3000),
        proposal('before', ActivityKind.workout),
      ],
    );
    await t.tap(find.text('Merge into one workout'));
    await t.pumpAndSettle();
    await t.tap(find.text('Merge 2 workouts'));
    await t.pumpAndSettle();
    repo.items.removeAt(0);
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.savedId, isNull);
    expect(find.byType(LogWorkout), findsNothing);
    expect(find.text('Merge into one workout'), findsNothing);
    expect(find.textContaining('Merge 2'), findsNothing);
    expect(find.text('Possible workout'), findsOneWidget);
  });

  testWidgets('three workouts joined link by link merge into one', (t) async {
    // Newest first: three 30 min bouts, 20 min apart.
    final repo = await pump(
      t,
      items: [
        proposal('last', ActivityKind.workout, shift: 6000),
        proposal('mid', ActivityKind.workout, shift: 3000),
        proposal('first', ActivityKind.workout),
      ],
    );
    expect(find.text('Merge into one workout'), findsNWidgets(2));
    expect(find.textContaining('workouts'), findsNothing);

    await t.tap(find.text('Merge into one workout').first);
    await t.pumpAndSettle();
    // The joined pair shows as one card; the other link stays outside it.
    expect(find.text('2 workouts → 1 workout'), findsOneWidget);
    expect(find.text('Possible workout'), findsOneWidget);
    expect(find.text('Merge 2 workouts'), findsOneWidget);
    await t.tap(find.text('Merge into one workout'));
    await t.pumpAndSettle();
    expect(find.text('3 workouts → 1 workout'), findsOneWidget);
    expect(find.text('Possible workout'), findsNothing);
    expect(find.text('Merge into one workout'), findsNothing);
    expect(find.text('Merge 3 workouts'), findsOneWidget);

    // Splitting at the top stop drops the newest; joining it again restores it.
    await t.tap(find.bySemanticsLabel('Split here').first);
    await t.pumpAndSettle();
    expect(find.text('2 workouts → 1 workout'), findsOneWidget);
    expect(find.text('Merge 2 workouts'), findsOneWidget);
    await t.tap(find.text('Merge into one workout'));
    await t.pumpAndSettle();

    await t.tap(find.text('Merge 3 workouts'));
    await t.pumpAndSettle();
    expect(find.text('130 min'), findsOneWidget);
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.savedId, 'first');
    expect(repo.mergedWith, ['mid', 'last']);
    expect(repo.savedStart, 1787157000);
    expect(repo.savedEnd, 1787158800 + 6000);
    expect(repo.items, isEmpty);
  });

  test('joining links grows, shrinks and restarts the run', () {
    // Rows are newest first; link k joins rows k and k + 1.
    expect(joinedAfterTap(1, null), (1, 2));
    expect(joinedAfterTap(0, (1, 2)), (0, 2)); // above: extend
    expect(joinedAfterTap(2, (1, 2)), (1, 3)); // below: extend
    expect(joinedAfterTap(1, (1, 2)), isNull); // the only link: clear
    expect(joinedAfterTap(0, (0, 3)), (1, 3)); // top link: drop top
    expect(joinedAfterTap(2, (0, 3)), (0, 2)); // bottom link: drop bottom
    expect(joinedAfterTap(1, (0, 3)), (0, 1)); // inside: keep the part above
    expect(joinedAfterTap(4, (0, 2)), (4, 5)); // elsewhere: start again
  });

  test('only nearby, non-overlapping workouts can merge', () {
    final a = proposal('a', ActivityKind.workout);
    expect(
      canMergeWorkouts([a, proposal('b', ActivityKind.workout, shift: 1800)]),
      isTrue,
    );
    expect(
      canMergeWorkouts([a, proposal('b', ActivityKind.workout, shift: 3000)]),
      isTrue,
    );
    // Further apart than a stop.
    expect(
      canMergeWorkouts([a, proposal('b', ActivityKind.workout, shift: 1800 + kMergeMaxGapSec + 60)],
      ),
      isFalse,
    );
    // Overlapping, the wrong way round, or a nap.
    expect(
      canMergeWorkouts([a, proposal('b', ActivityKind.workout, shift: 600)]),
      isFalse,
    );
    expect(
      canMergeWorkouts([proposal('b', ActivityKind.workout, shift: 3000), a]),
      isFalse,
    );
    expect(
      canMergeWorkouts([a, proposal('b', ActivityKind.nap, shift: 3000)]),
      isFalse,
    );
    // A pending nap reaching into the joined window, but not one beside it.
    final b = proposal('b', ActivityKind.workout, shift: 3000);
    expect(
      canMergeWorkouts([a, b],
          pending: [b, proposal('n', ActivityKind.nap, shift: -600), a]),
      isFalse,
    );
    expect(
      canMergeWorkouts([a, b],
          pending: [b, a, proposal('n', ActivityKind.nap, shift: -1800)]),
      isTrue,
    );
  });

  test('no merge is offered over another pending workout', () {
    final a = proposal('a', ActivityKind.workout);
    final b = proposal('b', ActivityKind.workout, shift: 3000);
    // A short bout detected inside the stop: merging would swallow it.
    final c = proposal('c', ActivityKind.workout, shift: 2000);
    expect(canMergeWorkouts([a, b], pending: [b, c, a]), isFalse);
    // The pair itself, and a workout well clear of the window, do not block.
    expect(
      canMergeWorkouts([a, b],
          pending: [proposal('d', ActivityKind.workout, shift: 9000), b, a]),
      isTrue,
    );
  });

  test('a run merges only if every stop and the whole stretch allow it', () {
    final a = proposal('a', ActivityKind.workout);
    final b = proposal('b', ActivityKind.workout, shift: 3000);
    final c = proposal('c', ActivityKind.workout, shift: 6000);
    expect(canMergeWorkouts([a, b, c]), isTrue);
    expect(canMergeWorkouts([a]), isFalse);
    // Out of order, or a stop too long between the last two.
    expect(canMergeWorkouts([a, c, b]), isFalse);
    expect(
      canMergeWorkouts([
        a,
        b,
        proposal('c', ActivityKind.workout, shift: 3000 + 1800 + kMergeMaxGapSec + 60),
      ]),
      isFalse,
    );
    // A nap reaching only into the last bout still blocks the run.
    expect(
      canMergeWorkouts([a, b, c],
          pending: [proposal('n', ActivityKind.nap, shift: 7000)]),
      isFalse,
    );
    // Longer than a workout can be, though each stop is short.
    final long = [
      for (var i = 0; i < 26; i++)
        proposal('w$i', ActivityKind.workout, shift: i * 3600),
    ];
    expect(canMergeWorkouts(long.sublist(0, 2)), isTrue);
    expect(canMergeWorkouts(long), isFalse);
  });

  test('no merge is offered over a saved session in the gap', () {
    final a = proposal('a', ActivityKind.workout);
    final b = proposal('b', ActivityKind.workout, shift: 3000);
    // A workout logged by hand during the stop.
    expect(
      canMergeWorkouts([a, b],
          saved: [SessionSpan('s', a.endTs + 300, a.endTs + 900)]),
      isFalse,
    );
    // One that ended before the first bout does not block it.
    expect(
      canMergeWorkouts([a, b],
          saved: [SessionSpan('s', a.startTs - 900, a.startTs)]),
      isTrue,
    );
  });

  Widget opener(LogWorkout editor) => Builder(
        builder: (c) => TextButton(
          onPressed: () => Navigator.of(c)
              .push(MaterialPageRoute<bool>(builder: (_) => editor)),
          child: const Text('open'),
        ),
      );

  testWidgets('a merge trimmed off the later workout will not save', (
    t,
  ) async {
    final before = proposal('before', ActivityKind.workout);
    final after = proposal('after', ActivityKind.workout, shift: 3000);
    final repo = await pump(
      t,
      items: [after, before],
      home: opener(LogWorkout(
        suggestion: before,
        mergeWith: [after],
        start: DateTime.fromMillisecondsSinceEpoch(before.startTs * 1000),
        // Ends in the stop, before the ride home starts.
        end: DateTime.fromMillisecondsSinceEpoch((before.endTs + 600) * 1000),
        spans: const [],
        now: DateTime(2026, 12, 1),
      )),
    );
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(
      find.text('Keep part of the first and last workouts inside these times to merge them.'),
      findsOneWidget,
    );
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.savedId, isNull);
    expect(repo.items, hasLength(2));
  });

  testWidgets('a stale merge keeps times the user moved', (t) async {
    final before = proposal('before', ActivityKind.workout);
    final after = proposal('after', ActivityKind.workout, shift: 3000);
    final repo = await pump(
      t,
      items: [after, before],
      home: opener(LogWorkout(
        suggestion: before,
        mergeWith: [after],
        // The warm-up trimmed off: five minutes later than detected.
        start:
            DateTime.fromMillisecondsSinceEpoch((before.startTs + 300) * 1000),
        end: DateTime.fromMillisecondsSinceEpoch(after.endTs * 1000),
        spans: const [],
        now: DateTime(2026, 12, 1),
      )),
    );
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(find.text('75 min'), findsOneWidget);
    // The later detection grows by 10 minutes while the editor is open.
    repo.items[0] = ActivitySuggestion(
      id: 'after',
      kind: ActivityKind.workout,
      startTs: after.startTs,
      endTs: after.endTs + 600,
      revision: 1,
      details: const {'sport': 'unrecognized'},
    );
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.savedId, isNull);
    // The moved start and end stay; only the revision is refreshed.
    expect(find.text('75 min'), findsOneWidget);
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.savedId, 'before');
    expect(repo.mergedWith, ['after']);
    expect(repo.savedStart, before.startTs + 300);
    expect(repo.savedEnd, after.endTs);
  });

  testWidgets('no merge is offered between a nap and a workout', (t) async {
    await pump(t);
    expect(find.text('Merge into one workout'), findsNothing);
  });

  testWidgets('the list inside a logging screen says when it fails', (t) async {
    await pump(
      t,
      fail: true,
      home: const Scaffold(
          body: SingleChildScrollView(
              child: DetectedActivitiesScreen.inline(ActivityKind.workout))),
    );
    expect(find.text('Could not load activities. Try again.'), findsOneWidget);
  });
}

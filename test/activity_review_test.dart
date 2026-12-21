import 'dart:async';
import 'dart:io';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/activity_store.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';
import 'package:openstrap_edge/notify/tap_router.dart';

void main() {
  late Database db;
  late ActivityStore store;
  late LocalRepositoryImpl repo;
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final start = now - 7200;
  final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(start * 1000));
  Map<String, dynamic> nap([int delta = 0]) => {
    'start': start + delta,
    'end': start + 1800 + delta,
    'duration_min': 24,
    'in_bed_min': 30,
    'confidence': 0.6,
  };

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'activity_review_test.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    db = await LocalDb.instance;
    await db.update('activity_review_meta', {'activated_at': start - 1});
    store = ActivityStore(db);
    repo = LocalRepositoryImpl(getProfileMap: () => {});
  });
  tearDown(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  Future<ActivitySuggestion> detectNap() async =>
      (await store.reconcile(ActivityKind.nap, [nap()])).single;

  Future<void> dayResult({
    int? version,
    List<dynamic> naps = const [],
    String? source = 'band',
    Map<String, num>? mainWindow,
  }) async {
    await LocalDb.putDayResult(
      dayId: day,
      algoVersion: version ?? kAlgoVersion,
      payloadJson: jsonEncode({
        if (mainWindow != null) 'sleep': {'window': {'value': mainWindow}},
        'scalars': {'rhr': 53, 'readiness': 74, 'nap_min': 0},
        'naps': {'value': naps, 'count': naps.length},
        'sleep_periods': {
          'periods': [
            {'is_main': true, 'duration_min': 420},
          ],
          'total_asleep_min': 420,
        },
      }),
      windowJson: '{}',
      finalized: true,
      source: source,
      rhr: 53,
      readiness: 74,
      series: {'rhr': 53, 'readiness': 74, 'nap_min': 0},
    );
  }

  test('a workout confirmation rechecks overlapping accepted naps', () async {
    final workout = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    await LocalDb.putNapEdit(
      dayId: day,
      startTs: start + 300,
      endTs: start + 1500,
      source: 'manual',
    );
    await expectLater(
      repo.confirmActivity(workout),
      throwsA(isA<ActivityReviewException>()),
    );
    expect(await db.query('sessions'), isEmpty);
    expect((await store.get(workout.id))!.status, ActivityReviewStatus.pending);
  });

  test('schema repair is idempotent and cutoff is stable', () async {
    await ActivityStore.create(db);
    await ActivityStore.create(db);
    expect(
      (await db.query('activity_review_meta')).single['activated_at'],
      start - 1,
    );
    expect(
      (await db.rawQuery(
        'PRAGMA table_info(sleep_nap)',
      )).any((r) => r['name'] == 'payload_json'),
      isTrue,
    );
  });

  test(
    'schema 55 upgrades additively and retains dismissed legacy workouts',
    () async {
      await db.insert('workout_suggestions', {
        'id': 'legacy-upgrade',
        'date': day,
        'start_ts': start,
        'end_ts': start + 1800,
        'dismissed': 1,
        'created_at': 1,
      });
      for (final table in [
        'activity_suggestions',
        'activity_review_days',
        'activity_review_meta',
      ]) {
        await db.execute('DROP TABLE $table');
      }
      await db.execute('PRAGMA user_version = 55');
      await LocalDb.close();
      db = await LocalDb.instance;
      store = ActivityStore(db);
      expect(await db.getVersion(), LocalDb.schemaVersion);
      expect(await store.pending(), isEmpty);
      expect(
        (await store.get('legacy-upgrade'))!.status,
        ActivityReviewStatus.discarded,
      );
      expect(await db.query('workout_suggestions'), hasLength(1));
    },
  );

  test('a logged legacy nap wins before its first recompute', () async {
    await dayResult(version: kAlgoVersion - 1, naps: [nap()], source: null);
    expect(await LocalDb.napEdits(day), isEmpty);
    expect(
      await store.reconcile(ActivityKind.workout, [
        {'start_ts': start + 300, 'end_ts': start + 1500},
      ]),
      isEmpty,
    );
  });

  test('imported recordings cannot alert on a later normal derive', () async {
    final proposal = await detectNap();
    expect(await store.mayNotifyNew(proposal, nowTs: now), isTrue);
    final dir = Directory.systemTemp.createTempSync('activity-review-alert-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = p.join(dir.path, 'backup.db');
    await db.execute('VACUUM INTO ?', [path]);
    await LocalDb.importFromDbFile(path);
    expect(await store.mayNotifyNew(proposal, nowTs: now), isFalse);
    expect(await store.pending(), hasLength(1));
  });

  test('an unanswered suggestion leaves the review list after a week',
      () async {
    await detectNap();
    expect(await store.pending(nowTs: now), hasLength(1));
    final later = now + ActivityStore.pendingShownForSec + 7200;
    expect(await store.pending(nowTs: later), isEmpty);
    expect(await store.pendingCount(nowTs: later), 0);
  });

  test(
    'review refresh replaces a same-day cached input and survives failure',
    () async {
      await dayResult();
      final proposal = await detectNap();
      await LocalDb.putBaseline(
        'crossday_input',
        jsonEncode({
          'algo_version': kAlgoVersion,
          'built_for_day': todayLabel(),
          'review_revision': await LocalDb.activityReviewRevision(),
          'days': [
            {'date': day, 'nap_min': 0},
          ],
        }),
      );
      await repo.confirmActivity(proposal);
      // Fail the rollup read after the accepted day has been written. The job
      // must survive and the next run must replace, not reuse, the old cache.
      await db.execute('ALTER TABLE baselines RENAME TO unavailable_baselines');
      expect(
        await DerivationEngine().refreshActivityReviews(const Profile()),
        isFalse,
      );
      expect(await db.query('activity_review_days'), isNotEmpty);
      await db.execute('ALTER TABLE unavailable_baselines RENAME TO baselines');
      expect(
        await DerivationEngine().refreshActivityReviews(const Profile()),
        isTrue,
      );
      final input = jsonDecode(
        (await LocalDb.baseline('crossday_input'))!['payload_json'] as String,
      );
      expect((input['days'] as List).single['nap_min'], 24);
      expect(input['review_revision'], await LocalDb.activityReviewRevision());
      expect(await db.query('activity_review_days'), isEmpty);
    },
  );

  test('a failed import rollup does not fail the import', () async {
    for (var i = 1; i <= 3; i++) {
      await LocalDb.putDayResult(
        dayId: dayLabelOf(
          DateTime.fromMillisecondsSinceEpoch((start - i * 86400) * 1000),
        ),
        algoVersion: kAlgoVersion,
        payloadJson: jsonEncode({
          'scalars': {'rhr': 53, 'readiness': 74},
        }),
        windowJson: '{}',
        finalized: true,
        source: 'band',
        rhr: 53,
        readiness: 74,
        series: {'rhr': 53, 'readiness': 74},
      );
    }
    await db.execute('ALTER TABLE cycle_log RENAME TO unavailable_cycle_log');
    await DerivationEngine().finalizeImport(const Profile());
    expect(await LocalDb.baseline('crossday'), isNull);
  });

  test(
    'an evening proposal cannot overlap next morning\'s main sleep',
    () async {
      final date = DateTime.now().subtract(const Duration(days: 3));
      final evening = DateTime(date.year, date.month, date.day, 23);
      final wake = DateTime(date.year, date.month, date.day + 1, 7);
      final s = evening.millisecondsSinceEpoch ~/ 1000;
      await db.update('activity_review_meta', {'activated_at': s - 1});
      await LocalDb.putDayResult(
        dayId: dayLabelOf(wake),
        algoVersion: kAlgoVersion,
        source: 'band',
        windowJson: '{}',
        payloadJson: jsonEncode({
          'sleep': {
            'window': {
              'value': {
                'onset_ms': evening.millisecondsSinceEpoch,
                'offset_ms': wake.millisecondsSinceEpoch,
              },
            },
          },
        }),
      );
      expect(
        await store.reconcile(ActivityKind.nap, [
          {'start': s + 300, 'end': s + 1800},
        ]),
        isEmpty,
      );
    },
  );

  test('a corrupt stored day payload does not block a band rewrite', () async {
    await LocalDb.putDayResult(
      dayId: '2026-01-05',
      algoVersion: kAlgoVersion,
      source: 'band',
      windowJson: '{}',
      payloadJson: '{}',
    );
    await db.update('day_result', {'payload_json': '{"scalars":'},
        where: 'day_id = ?', whereArgs: ['2026-01-05']);
    await LocalDb.putDayResult(
      dayId: '2026-01-05',
      algoVersion: kAlgoVersion,
      source: 'band',
      windowJson: '{}',
      payloadJson: jsonEncode({'scalars': {'rhr': 52}}),
    );
    final rows = await db.query('day_result', where: 'day_id = ?', whereArgs: ['2026-01-05']);
    expect(rows.single['payload_json'] as String, contains('52'));
  });

  test('cutoff uses activity time, not time imported', () async {
    await db.update('activity_review_meta', {'activated_at': now});
    expect(await store.reconcile(ActivityKind.nap, [nap()]), isEmpty);
    expect(await store.pending(), isEmpty);
  });

  test(
    'accepted snapshot survives missing day and raw records without invented metrics',
    () async {
      final suggestion = await detectNap();
      await repo.confirmActivity(suggestion);
      await LocalDb.applyPendingActivityReviews();
      final row = (await LocalDb.dayResult(day))!;
      final bundle = jsonDecode(row['payload_json'] as String);
      expect(bundle['scalars']['nap_min'], 24);
      expect(row['partial'], 1);
      expect(row['rhr'], isNull);
      expect(row['readiness'], isNull);
      expect(bundle['sleep_periods']['total_asleep_min'], isNull);
    },
  );

  test(
    'pending naps do not enter totals; confirm preserves estimated asleep minutes',
    () async {
      await dayResult();
      final s = await detectNap();
      await dayResult(
        naps: [nap()],
      ); // A stale compute must not count its detection.
      var bundle = jsonDecode(
        (await LocalDb.dayResult(day))!['payload_json'] as String,
      );
      expect(bundle['scalars']['nap_min'], 0);
      expect(await LocalDb.napEdits(day), isEmpty);
      await repo.confirmActivity(s);
      await LocalDb.applyPendingActivityReviews();
      bundle = jsonDecode(
        (await LocalDb.dayResult(day))!['payload_json'] as String,
      );
      expect(bundle['scalars']['nap_min'], 24);
      expect(bundle['sleep_periods']['total_asleep_min'], 444);
      expect(bundle['scalars']['rhr'], 53);
      expect(bundle['scalars']['readiness'], 74);
      expect(await store.pending(), isEmpty);
    },
  );

  test(
    'edit saves a user-reported window without invented confidence',
    () async {
      final s = await detectNap();
      await repo.confirmActivity(s, startTs: start + 300, endTs: start + 2700);
      final saved = (await LocalDb.napEdits(day)).single;
      expect(saved['source'], 'manual');
      expect(saved['payload_json'], isNull);
      expect(saved['end_ts'], start + 2700);
    },
  );

  test('discard survives changed bounds, sync and restart', () async {
    final s = await detectNap();
    await store.discard(s);
    expect(await store.reconcile(ActivityKind.nap, [nap(60)]), isEmpty);
    await LocalDb.close();
    store = ActivityStore(await LocalDb.instance);
    expect(await store.pending(), isEmpty);
    expect((await store.get(s.id))!.status, ActivityReviewStatus.discarded);
  });

  test(
    'pending keeps its ID, updates bounds and rejects a stale confirmation',
    () async {
      final before = await detectNap();
      expect(await store.reconcile(ActivityKind.nap, [nap(60)]), isEmpty);
      final after = (await store.pending()).single;
      expect(after.id, before.id);
      expect(after.startTs, start + 60);
      await expectLater(
        repo.confirmActivity(before),
        throwsA(isA<ActivityReviewException>()),
      );
      expect(await LocalDb.napEdits(day), isEmpty);
      await repo.confirmActivity(after);
      expect(await store.pending(), isEmpty);
    },
  );

  // #1173: the review screen awaits confirm/discard before it re-reads the
  // list, so neither may wait on the post-decision review, which can sit
  // behind a heavy derive for up to 90 s. A failing review must not turn a
  // committed decision into an error either.
  test('confirm and discard return before the post-decision review', () async {
    final review = Completer<void>();
    var calls = 0;
    final r = LocalRepositoryImpl(
      getProfileMap: () => {},
      onActivitiesChanged: () {
        calls++;
        return review.future;
      },
    );
    await r
        .confirmActivity(await detectNap())
        .timeout(const Duration(seconds: 5));
    expect(await store.pending(), isEmpty);
    expect(await LocalDb.napEdits(day), hasLength(1));

    await db.delete('sleep_nap');
    await db.delete('activity_suggestions');
    await r
        .discardActivity(await detectNap())
        .timeout(const Duration(seconds: 5));
    expect(await store.pending(), isEmpty);
    expect(calls, 2);

    review.completeError(StateError('rollup failed'));
    await pumpEventQueue();
  });

  test('a review callback that throws synchronously does not fail the '
      'confirm (#1174 review)', () async {
    final r = LocalRepositoryImpl(
      getProfileMap: () => {},
      onActivitiesChanged: () => throw StateError('no engine'),
    );
    await r.confirmActivity(await detectNap());
    expect(await store.pending(), isEmpty);
    expect(await LocalDb.napEdits(day), hasLength(1));
  });

  test('concurrent confirmations save exactly one nap', () async {
    final s = await detectNap();
    await Future.wait([repo.confirmActivity(s), repo.confirmActivity(s)]);
    expect(await LocalDb.napEdits(day), hasLength(1));
  });

  test('overlap or invalid times leave the suggestion pending', () async {
    final s = await detectNap();
    await expectLater(
      repo.confirmActivity(s, endTs: now + 3600),
      throwsA(isA<ActivityReviewException>()),
    );
    await db.insert('sleep_nap', {
      'day_id': day,
      'start_ts': start + 60,
      'end_ts': start + 900,
      'source': 'manual',
      'created_at': now,
    });
    await expectLater(
      repo.confirmActivity(s),
      throwsA(isA<ActivityReviewException>()),
    );
    expect(await store.pending(), hasLength(1));
  });

  test('a manually logged nap supersedes the pending detection', () async {
    final s = await detectNap();
    await LocalDb.putNapEdit(
      dayId: day,
      startTs: start + 60,
      endTs: start + 900,
      source: 'manual',
    );
    expect(await store.pending(), isEmpty);
    await expectLater(
      repo.confirmActivity(s),
      throwsA(isA<ActivityReviewException>()),
    );
    expect(await LocalDb.napEdits(day), hasLength(1));
  });

  test('a superseded suggestion refuses confirm and discard', () async {
    final s = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    await db.update('activity_suggestions', {'status': 'superseded'});
    await expectLater(
      store.confirm(s, startTs: start, endTs: start + 1800,
        session: {'id': 'suggestion:${s.id}', 'start_ts': start}),
      throwsA(isA<ActivityReviewException>()),
    );
    await expectLater(store.discard(s), throwsA(isA<ActivityReviewException>()));
    expect(await db.query('sessions'), isEmpty);
  });

  test('a manually logged workout supersedes pending detections', () async {
    await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ]);
    await repo.logManualWorkout(
      startTs: start,
      endTs: start + 1800,
      type: 'other',
    );
    expect(await store.pending(), isEmpty);
    expect(
      await store.reconcile(ActivityKind.workout, [
        {'start_ts': start + 60, 'end_ts': start + 1900},
      ]),
      isEmpty,
    );
  });

  test('merging two detected workouts saves one session over both', () async {
    // A ride, a 20 minute cafe stop, then the ride home.
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ])).single;
    await repo.confirmActivity(
      first,
      startTs: first.startTs,
      endTs: second.endTs,
      workoutType: 'cycling',
      mergeWith: [second],
    );
    final row = (await db.query('sessions')).single;
    expect(row['start_ts'], start);
    expect(row['end_ts'], start + 4800);
    expect(await store.pending(), isEmpty);
    expect((await store.get(first.id))!.status, ActivityReviewStatus.confirmed);
    expect((await store.get(second.id))!.status, ActivityReviewStatus.superseded);
    // The detector finding the ride home again does not bring it back.
    expect(
      await store.reconcile(ActivityKind.workout, [
        {'start_ts': start + 3000, 'end_ts': start + 4900},
      ]),
      isEmpty,
    );
    expect(await store.pending(), isEmpty);
  });

  test('merging three detected workouts saves one session over all', () async {
    Future<ActivitySuggestion> bout(int s) async =>
        (await store.reconcile(ActivityKind.workout, [
          {'start_ts': start + s, 'end_ts': start + s + 1200},
        ])).single;
    // 20 minute bouts, 10 minute stops; [start] is two hours ago.
    final a = await bout(0);
    final b = await bout(1800);
    final c = await bout(3600);
    // Out of order: the chain must run forward in time.
    await expectLater(
      repo.confirmActivity(a,
          startTs: a.startTs, endTs: c.endTs, mergeWith: [c, b]),
      throwsA(isA<ActivityReviewException>().having(
          (e) => e.code, 'code', ActivityReviewError.mergeOverlapping)),
    );
    // Leaving the middle bout out: the window would bury it.
    await expectLater(
      repo.confirmActivity(a,
          startTs: a.startTs, endTs: c.endTs, mergeWith: [c]),
      throwsA(isA<ActivityReviewException>()),
    );
    // Trimmed off the last bout entirely.
    await expectLater(
      repo.confirmActivity(a,
          startTs: a.startTs, endTs: c.startTs, mergeWith: [b, c]),
      throwsA(isA<ActivityReviewException>().having(
          (e) => e.code, 'code', ActivityReviewError.mergeWindowMissesOne)),
    );
    expect(await db.query('sessions'), isEmpty);
    expect(await store.pending(), hasLength(3));

    await repo.confirmActivity(a,
        startTs: a.startTs, endTs: c.endTs, workoutType: 'cycling',
        mergeWith: [b, c]);
    final row = (await db.query('sessions')).single;
    expect(row['start_ts'], start);
    expect(row['end_ts'], start + 4800);
    expect(await store.pending(), isEmpty);
    expect((await store.get(a.id))!.status, ActivityReviewStatus.confirmed);
    for (final s in [b, c]) {
      expect((await store.get(s.id))!.status, ActivityReviewStatus.superseded);
    }
    // An exact retry (follow-up work failed after the commit) is a no-op.
    await repo.confirmActivity(a,
        startTs: a.startTs, endTs: c.endTs, workoutType: 'cycling',
        mergeWith: [b, c]);
    expect(await db.query('sessions'), hasLength(1));
  });

  test('a merge trimmed off one workout is refused, both stay pending',
      () async {
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ])).single;
    Matcher missesOne() => throwsA(isA<ActivityReviewException>().having(
        (e) => e.code, 'code', ActivityReviewError.mergeWindowMissesOne));
    // The end pulled back into the stop: only the first ride would be saved.
    await expectLater(
      repo.confirmActivity(first,
          startTs: first.startTs, endTs: second.startTs, mergeWith: [second]),
      missesOne(),
    );
    // The start pushed past the first ride: only the second would be saved.
    await expectLater(
      repo.confirmActivity(first,
          startTs: first.endTs, endTs: second.endTs, mergeWith: [second]),
      missesOne(),
    );
    expect(await db.query('sessions'), isEmpty);
    expect(await store.pending(), hasLength(2));
    // Trimming within the bouts is still a merge.
    await repo.confirmActivity(first,
        startTs: first.startTs + 300,
        endTs: second.endTs - 300,
        mergeWith: [second]);
    expect((await store.get(second.id))!.status,
        ActivityReviewStatus.superseded);
    expect(await store.pending(), isEmpty);
  });

  test('a merge refuses overlapping or non-workout detections by name',
      () async {
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ]);
    final secondId = (await store.pending())
        .firstWhere((s) => s.id != first.id)
        .id;
    // Re-detection moved the later bout's start back over the first.
    await db.update('activity_suggestions', {'start_ts': start + 1500},
        where: 'id = ?', whereArgs: [secondId]);
    final second = (await store.get(secondId))!;
    await expectLater(
      repo.confirmActivity(first,
          startTs: first.startTs, endTs: second.endTs, mergeWith: [second]),
      throwsA(isA<ActivityReviewException>().having(
          (e) => e.code, 'code', ActivityReviewError.mergeOverlapping)),
    );
    final n = await detectNap();
    await db.update('activity_suggestions',
        {'start_ts': start + 3000, 'end_ts': start + 4800},
        where: 'id = ?', whereArgs: [n.id]);
    final napLater = (await store.get(n.id))!;
    await expectLater(
      repo.confirmActivity(first,
          startTs: first.startTs, endTs: napLater.endTs, mergeWith: [napLater]),
      throwsA(isA<ActivityReviewException>().having(
          (e) => e.code, 'code', ActivityReviewError.mergeNotWorkouts)),
    );
    expect(await db.query('sessions'), isEmpty);
  });

  test('a merge over another pending workout is refused by name', () async {
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ])).single;
    final third = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 5400, 'end_ts': start + 6000},
    ])).single;
    await expectLater(
      repo.confirmActivity(first,
          startTs: first.startTs, endTs: third.endTs, mergeWith: [second]),
      throwsA(isA<ActivityReviewException>().having((e) => e.code, 'code',
          ActivityReviewError.mergeOverlapsPendingWorkout)),
    );
    expect(await db.query('sessions'), isEmpty);
    expect(await store.pending(), hasLength(3));
  });

  test('a merge retried with another type is refused by name', () async {
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ])).single;
    await repo.confirmActivity(first,
        startTs: first.startTs,
        endTs: second.endTs,
        workoutType: 'cycling',
        mergeWith: [second]);
    await expectLater(
      repo.confirmActivity(first,
          startTs: first.startTs,
          endTs: second.endTs,
          workoutType: 'running',
          mergeWith: [second]),
      throwsA(isA<ActivityReviewException>().having(
          (e) => e.code, 'code', ActivityReviewError.mergeSavedOtherType)),
    );
    expect((await db.query('sessions')).single['type'], 'cycling');
  });

  test('a merge over midnight marks both days changed', () async {
    final n = DateTime.now();
    final midnight =
        DateTime(n.year, n.month, n.day - 1).millisecondsSinceEpoch ~/ 1000;
    await db.update('activity_review_meta', {'activated_at': midnight - 7200});
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': midnight - 3600, 'end_ts': midnight - 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': midnight + 600, 'end_ts': midnight + 2400},
    ])).single;
    String label(int ts) =>
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(ts * 1000));
    expect(label(first.startTs), isNot(label(second.startTs)));
    await db.delete('activity_review_days');
    await repo.confirmActivity(first,
        startTs: first.startTs, endTs: second.endTs, mergeWith: [second]);
    final days = {
      for (final r in await db.query('activity_review_days'))
        r['day_id'] as String,
    };
    expect(days, containsAll([label(first.startTs), label(second.startTs)]));
  });

  test('saving a workout retires the pending nap it covers', () async {
    final workout = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final n = await detectNap();
    await repo.confirmActivity(workout);
    expect((await store.get(n.id))!.status, ActivityReviewStatus.superseded);
    expect(await store.pending(), isEmpty);
  });

  test('a merged workout retires a pending nap inside the combined window',
      () async {
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ])).single;
    // A doze over the cafe stop, inside neither detection on its own.
    final n = (await store.reconcile(ActivityKind.nap, [
      {...nap(), 'start': start + 1900, 'end': start + 2900},
    ])).single;
    await repo.confirmActivity(
      first,
      startTs: first.startTs,
      endTs: second.endTs,
      mergeWith: [second],
    );
    expect((await store.get(n.id))!.status, ActivityReviewStatus.superseded);
    expect(await store.pending(), isEmpty);
  });

  test('a merge refuses a later workout that changed since it was shown',
      () async {
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ])).single;
    // More data arrives: the ride home ran on past what the editor shows.
    await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
      {'start_ts': start + 3000, 'end_ts': start + 5400},
    ]);
    expect((await store.get(second.id))!.revision, isNot(second.revision));
    await expectLater(
      repo.confirmActivity(
        first,
        startTs: first.startTs,
        endTs: second.endTs,
        mergeWith: [second],
      ),
      throwsA(isA<ActivityReviewException>()),
    );
    // Nothing saved; both still wait for review, the tail included.
    expect(await db.query('sessions'), isEmpty);
    expect(await store.pending(), hasLength(2));
  });

  test('repeating a saved merge exactly is a no-op, a changed one refuses',
      () async {
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ])).single;
    Future<void> merge(int endTs) => repo.confirmActivity(
          first,
          startTs: first.startTs,
          endTs: endTs,
          mergeWith: [second],
        );
    await merge(second.endTs);
    // A retry after the follow-up work failed: same window, nothing new.
    await merge(second.endTs);
    final row = (await db.query('sessions')).single;
    expect(row['end_ts'], start + 4800);
    expect((await store.get(second.id))!.status, ActivityReviewStatus.superseded);
    // A different window is not a replay of what was saved.
    await expectLater(
      merge(second.endTs - 60),
      throwsA(isA<ActivityReviewException>()),
    );
    expect((await db.query('sessions')).single['end_ts'], start + 4800);
  });

  test('retrying a saved merge under another type says it is already saved',
      () async {
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ])).single;
    Future<void> merge(String type) => repo.confirmActivity(
          first,
          startTs: first.startTs,
          endTs: second.endTs,
          workoutType: type,
          mergeWith: [second],
        );
    await merge('running');
    await expectLater(
      merge('cycling'),
      throwsA(isA<ActivityReviewException>().having(
          (e) => e.message, 'message', contains('already saved'))),
    );
    expect((await db.query('sessions')).single['type'], 'running');
  });

  test('a merge refuses when the first workout was confirmed meanwhile',
      () async {
    final first = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start, 'end_ts': start + 1800},
    ])).single;
    final second = (await store.reconcile(ActivityKind.workout, [
      {'start_ts': start + 3000, 'end_ts': start + 4800},
    ])).single;
    // Confirmed from the review list while the merge editor was open.
    await repo.confirmActivity(first);
    await expectLater(
      repo.confirmActivity(
        first,
        startTs: first.startTs,
        endTs: second.endTs,
        mergeWith: [second],
      ),
      throwsA(isA<ActivityReviewException>()),
    );
    // The later detection is not retired by a merge that saved nothing.
    expect((await store.get(second.id))!.status, ActivityReviewStatus.pending);
    final row = (await db.query('sessions')).single;
    expect(row['end_ts'], start + 1800);
  });

  test(
    'workout confirmation after raw expiry saves times with absent metrics',
    () async {
      final s = (await store.reconcile(ActivityKind.workout, [
        {'start_ts': start, 'end_ts': start + 1800},
      ])).single;
      await repo.confirmActivity(s);
      final row = (await db.query('sessions')).single;
      expect(row['type'], 'other');
      expect(row['strain'], isNull);
      expect(row['calories'], isNull);
      await repo.confirmActivity(s);
      expect(await db.query('sessions'), hasLength(1));
    },
  );

  test(
    'legacy workout migration preserves IDs and decisions without new alerts',
    () async {
      await db.insert('workout_suggestions', {
        'id': 'legacy',
        'date': day,
        'start_ts': start,
        'end_ts': start + 1800,
        'dismissed': 1,
        'created_at': 1,
      });
      await store.migrateLegacy();
      expect(
        (await store.get('legacy'))!.status,
        ActivityReviewStatus.discarded,
      );
      expect(await store.pending(), isEmpty);
      expect(
        await store.reconcile(ActivityKind.workout, [
          {'start_ts': start + 120, 'end_ts': start + 1800},
        ]),
        isEmpty,
      );
    },
  );

  test('pre-upgrade logged naps survive an algorithm bump', () async {
    await db.update('activity_review_meta', {'activated_at': now});
    await dayResult(version: kAlgoVersion - 1, naps: [nap()], source: null);
    await dayResult();
    final bundle = jsonDecode(
      (await LocalDb.dayResult(day))!['payload_json'] as String,
    );
    expect(bundle['scalars']['nap_min'], 24);
    expect((await LocalDb.napEdits(day)).single['source'], 'legacy');
    expect(await store.pending(), isEmpty);
  });

  test('a corrected main window excludes a captured legacy nap on every write', () async {
    await db.update('activity_review_meta', {'activated_at': now});
    await dayResult(version: kAlgoVersion - 1, naps: [nap()], source: null);
    await dayResult(mainWindow: {
      'onset_ms': (start - 6 * 3600) * 1000,
      'offset_ms': (start + 3600) * 1000,
    });
    Future<void> check() async {
      final saved = jsonDecode((await LocalDb.dayResult(day))!['payload_json'] as String);
      expect(saved['naps']['value'], isEmpty);
      expect(saved['scalars']['nap_min'], 0);
      expect(saved['sleep_periods']['total_asleep_min'], 420);
      expect((await LocalDb.metricSeries('nap_min')).single['value'], 0);
      expect((await LocalDb.napEdits(day)).single['source'], 'legacy');
    }
    await check();
    // The durable review path has no raw input and must compose identically.
    await ActivityStore.markDayChanged(db, day);
    await LocalDb.applyPendingActivityReviews();
    await check();
  });

  test('a partially overlapping captured nap survives persistence and review', () async {
    await db.update('activity_review_meta', {'activated_at': now});
    await dayResult(version: kAlgoVersion - 1, naps: [nap()], source: null);
    await dayResult(mainWindow: {
      'onset_ms': (start - 6 * 3600) * 1000,
      'offset_ms': (start + 900) * 1000,
    });
    Future<void> check() async {
      final saved = jsonDecode((await LocalDb.dayResult(day))!['payload_json'] as String);
      expect(saved['naps']['value'], hasLength(1));
      expect(saved['scalars']['nap_min'], 24);
      expect(saved['sleep_periods']['total_asleep_min'], 444);
      expect((await LocalDb.metricSeries('nap_min')).single['value'], 24);
      expect((await LocalDb.napEdits(day)).single['source'], 'legacy');
    }
    await check();
    await ActivityStore.markDayChanged(db, day);
    await LocalDb.applyPendingActivityReviews();
    await check();
  });

  test('putting a legacy nap back records an explicit confirmation', () async {
    await db.update('activity_review_meta', {'activated_at': now});
    await dayResult(version: kAlgoVersion - 1, naps: [nap()], source: null);
    await dayResult(mainWindow: {
      'onset_ms': (start - 6 * 3600) * 1000,
      'offset_ms': (start + 3600) * 1000,
    });
    await LocalDb.putNapEdit(dayId: day, startTs: start, endTs: start + 1800, source: 'rejected');
    await LocalDb.deleteNapEdit(day, start);
    await LocalDb.applyPendingActivityReviews();
    final saved = jsonDecode((await LocalDb.dayResult(day))!['payload_json'] as String);
    expect((await LocalDb.napEdits(day)).single['source'], 'confirmed');
    expect(saved['naps']['value'], hasLength(1));
    expect(saved['scalars']['nap_min'], 24);
  });

  test('older refresh cannot clear a newer durable review job', () async {
    final s = await detectNap();
    await store.discard(s);
    final first = await LocalDb.applyPendingActivityReviews();
    await ActivityStore.markDayChanged(db, day);
    await LocalDb.finishActivityReviews(first);
    expect(await db.query('activity_review_days'), hasLength(1));
  });

  test(
    'backup round trip preserves decisions, snapshots, cutoff and refresh jobs',
    () async {
      await dayResult();
      final accepted = await detectNap();
      await repo.confirmActivity(accepted);
      final discarded = (await store.reconcile(ActivityKind.nap, [
        nap(3600),
      ])).single;
      await store.discard(discarded);
      final pending = (await store.reconcile(ActivityKind.workout, [
        {'start_ts': start + 6000, 'end_ts': start + 6600, 'sport': 'other'},
      ])).single;
      final before = await db.query('activity_suggestions', orderBy: 'id');
      final snapshot = Directory.systemTemp.createTempSync(
        'activity-review-restore-',
      );
      addTearDown(() => snapshot.deleteSync(recursive: true));
      final path = p.join(snapshot.path, 'backup.db');
      await db.execute('VACUUM INTO ?', [path]);
      await LocalDb.wipeAll();
      await LocalDb.importFromDbFile(path);
      expect(await db.query('activity_suggestions', orderBy: 'id'), before);
      expect((await store.pending()).single.id, pending.id);
      expect(
        (await store.get(accepted.id))!.status,
        ActivityReviewStatus.confirmed,
      );
      expect(
        (await db.query('activity_review_meta')).single['activated_at'],
        start - 1,
      );
      expect(
        (await LocalDb.napEdits(day)).single['payload_json'],
        contains('24'),
      );
      expect(await db.query('activity_review_days'), isNotEmpty);
      await LocalDb.applyPendingActivityReviews();
      expect(
        jsonDecode(
          (await LocalDb.dayResult(day))!['payload_json'] as String,
        )['scalars']['nap_min'],
        24,
      );
    },
  );

  test(
    'restoring an older pending snapshot cannot undo a local decision',
    () async {
      final suggestion = await detectNap();
      final dir = Directory.systemTemp.createTempSync('activity-review-stale-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = p.join(dir.path, 'before.db');
      await db.execute('VACUUM INTO ?', [path]);
      await store.discard(suggestion);
      await LocalDb.importFromDbFile(path);
      expect(
        (await store.get(suggestion.id))!.status,
        ActivityReviewStatus.discarded,
      );
      expect(await store.pending(), isEmpty);
    },
  );

  test(
    'pending duplicates consolidate, stay resolved after shifts, and never expire',
    () async {
      final first = await detectNap();
      final second = (await store.reconcile(ActivityKind.nap, [
        nap(2400),
      ])).single;
      await store.reconcile(ActivityKind.nap, [
        {...nap(), 'end': start + 4200},
      ]);
      expect((await store.pending()).single.id, first.id);
      expect(
        (await store.get(second.id))!.status,
        ActivityReviewStatus.superseded,
      );
      await store.reconcile(ActivityKind.nap, [
        {...nap(60), 'end': start + 4260},
      ]);
      expect((await store.pending()).single.id, first.id);
      await store.reconcile(ActivityKind.nap, []);
      expect(await store.pending(), hasLength(1));
      await store.discard((await store.pending()).single);
      await store.reconcile(ActivityKind.nap, [nap(3000)]);
      expect(await store.pending(), isEmpty);
    },
  );

  test('stale cross-day output cannot overwrite a newer review', () async {
    final revision = await LocalDb.activityReviewRevision();
    await store.discard(await detectNap());
    expect(
      await LocalDb.putReviewedBaseline('crossday', '{}', revision),
      isFalse,
    );
    expect(await LocalDb.baseline('crossday'), isNull);
    expect(
      await LocalDb.putReviewedBaseline(
        'crossday',
        '{}',
        await LocalDb.activityReviewRevision(),
      ),
      isTrue,
    );
  });

  test(
    'midnight edits and a DST fold use elapsed seconds and local day labels',
    () async {
      tz_data.initializeTimeZones();
      final rome = tz.getLocation('Europe/Rome');
      // Anchors are UTC instants, not wall times: on the Rome fall-back day
      // (2025-10-26) the wall hour 01:00-01:59 occurs twice, and whether a
      // TZDateTime picks the first or second occurrence differs between
      // tzdata versions (CI vs Windows ICU) — elapsed-time math must not
      // depend on it. 22:30Z == 00:30 CEST local; +2 h crosses the fold.
      final st = DateTime.utc(2025, 10, 25, 22, 30).millisecondsSinceEpoch ~/
          1000;
      final en = st + 2 * 3600; // 2 h elapsed across the fold (01:30 CET local)
      expect(en - st, 2 * 3600); // repeated hour is real elapsed sleep time
      expect(tz.TZDateTime(rome, 2025, 10, 26, 0, 30).millisecondsSinceEpoch ~/
              1000,
          st); // sanity: the UTC anchor really is 00:30 local in Rome
      await db.update('activity_review_meta', {'activated_at': st - 86400});
      final proposal = (await store.reconcile(ActivityKind.nap, [
        {'start': st, 'end': en, 'duration_min': 120},
      ])).single;
      await repo.confirmActivity(proposal, startTs: st - 3600, endTs: en);
      final label = dayLabelOf(
        DateTime.fromMillisecondsSinceEpoch((st - 3600) * 1000),
      );
      final row = (await LocalDb.napEdits(label)).single;
      expect((row['end_ts'] as int) - (row['start_ts'] as int), 3 * 3600);
      // both the detected and the edited start's local day get revised; they
      // are two days only where the host zone puts midnight between them
      final days = (await db.query('activity_review_days'))
          .map((r) => r['day_id'])
          .toSet();
      expect(days, {
        label,
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(st * 1000)),
      });
    },
  );

  test(
    'raw cleanup never removes pending items, decisions or accepted naps',
    () async {
      final accepted = await detectNap();
      await repo.confirmActivity(accepted);
      await store.reconcile(ActivityKind.nap, [nap(3600)]);
      await LocalDb.pruneDecodedBeforeRecTs(now);
      await LocalDb.close();
      store = ActivityStore(await LocalDb.instance);
      expect(await store.pending(), hasLength(1));
      expect(
        (await store.get(accepted.id))!.status,
        ActivityReviewStatus.confirmed,
      );
      expect(await LocalDb.napEdits(day), hasLength(1));
    },
  );

  test(
    'alerts are optional, independent of weekly lookback, and respect quiet hours',
    () {
      NotificationEvent event(String kind) => NotificationEvent(
        dedupeKey: kind,
        category: NotifCategory.reminders,
        priority: NotifPriority.normal,
        title: '',
        body: '',
        date: day,
        route: activitySuggestionRoute('a', kind),
      );
      const defaults = NotificationPrefs(
        remindersEnabled: false,
        quietEnabled: false,
      );
      expect(defaults.shouldFireOs(event('workout'), 720), isTrue);
      expect(defaults.shouldFireOs(event('nap'), 720), isFalse);
      expect(
        defaults
            .copyWith(napDetectEnabled: true)
            .shouldFireOs(event('nap'), 720),
        isTrue,
      );
      expect(
        defaults
            .copyWith(quietEnabled: true)
            .shouldFireOs(event('workout'), 23 * 60),
        isFalse,
      );
      expect(
        resolveTapRoute(activitySuggestionRoute('a', 'nap')).screen,
        contains('id=a'),
      );
    },
  );
}

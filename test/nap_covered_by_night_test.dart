// A sleep begun before midnight is stored under the next date, while a nap it
// covers is filed under the date it started on. Storing the night queues that
// earlier day for a recompose, and the compose step can find the night.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/activity_store.dart';
import 'package:openstrap_edge/compute/nap_overlap_cleanup.dart' show kNapReviewQueueKey, queueAutoLoggedNapDaysOnce;
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/derive_coordinator.dart';

void main() {
  late Database db;
  int at(int d, int h, int m) =>
      DateTime(2026, 11, d, h, m).millisecondsSinceEpoch ~/ 1000;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'nap_covered_by_night_test.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    db = await LocalDb.instance;
  });
  tearDown(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  Future<void> nap(String day, int s, int e, {required bool auto}) =>
      db.insert('sleep_nap', {
        'day_id': day,
        'start_ts': s,
        'end_ts': e,
        'source': 'confirmed',
        'created_at': s,
        'payload_json': jsonEncode({'start': s, 'end': e, if (auto) 'auto_logged': true}),
      });

  Map<String, dynamic> night(int onset, int offset) => {
        'sleep': {
          'window': {'value': {'onset_ms': onset * 1000, 'offset_ms': offset * 1000}}
        }
      };

  Future<List<String>> queued() async => [
        for (final r in await db.query('activity_review_days')) r['day_id'] as String
      ];

  test('storing the night queues the earlier day whose auto-logged nap it covers', () async {
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    expect(await queued(), ['2026-11-10']);
  });

  test('a nap the user logged is not queued', () async {
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: false);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    expect(await queued(), isEmpty);
  });

  test('a nap the night barely touches is not queued', () async {
    await nap('2026-11-10', at(10, 21, 0), at(10, 23, 40), auto: true);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    expect(await queued(), isEmpty);
  });

  Future<void> stored(String day, int onset, int offset) => db.insert('day_result', {
        'day_id': day,
        'algo_version': 1,
        'payload_json': jsonEncode(night(onset, offset)),
        'window_json': '{}',
        'computed_at': 0,
      });

  test('the compose step can see the night stored under the next date', () async {
    await stored('2026-11-11', at(10, 23, 30), at(11, 7, 30));
    final w = await ActivityStore.nextNightWindows(db, '2026-11-10');
    expect(w, hasLength(1));
    expect(w.single.onsetMs, at(10, 23, 30) * 1000);
  });

  test('the day being composed contributes no window of its own', () async {
    // its stored row may be the one the incoming bundle replaces
    await stored('2026-11-10', at(10, 0, 30), at(10, 7, 0));
    expect(await ActivityStore.nextNightWindows(db, '2026-11-10'), isEmpty);
  });

  test('a night that moves off an absorbed nap queues the earlier day again', () async {
    await nap('2026-11-10', at(10, 23, 5), at(10, 23, 45), auto: true);
    // the stored night began at 22:00; the replacement begins at 00:00
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(11, 0, 0), at(11, 7, 30)),
        previous: night(at(10, 22, 0), at(11, 7, 30)));
    expect(await queued(), ['2026-11-10']);
  });

  test('a night that loses its window queues the days its old window covered', () async {
    await nap('2026-11-10', at(10, 23, 5), at(10, 23, 45), auto: true);
    await ActivityStore.queueNapsCoveredBy(db, '2026-11-11', const {},
        previous: night(at(10, 22, 0), at(11, 7, 30)));
    expect(await queued(), ['2026-11-10']);
  });

  test('putting a rejected auto-logged nap back makes it the user\'s own', () async {
    final s = at(10, 23, 32), e = at(11, 1, 31);
    await db.insert('sleep_nap', {
      'day_id': '2026-11-10',
      'start_ts': s,
      'end_ts': e,
      'source': 'rejected',
      'created_at': s,
      'payload_json': jsonEncode(
          {'start': s, 'end': e, 'source': 'confirmed', 'auto_logged': true}),
    });
    await LocalDb.deleteNapEdit('2026-11-10', s);
    final row = (await db.query('sleep_nap')).single;
    expect(row['source'], 'confirmed');
    expect((jsonDecode(row['payload_json'] as String) as Map).containsKey('auto_logged'), isFalse);
  });

  test('every listener hears a queued day, and none when nothing is queued', () async {
    var a = 0, b = 0;
    void la() => a++;
    void lb() => b++;
    ActivityStore.addNapDaysQueuedListener(la);
    ActivityStore.addNapDaysQueuedListener(lb);
    addTearDown(() {
      ActivityStore.removeNapDaysQueuedListener(la);
      ActivityStore.removeNapDaysQueuedListener(lb);
    });
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    await Future<void>.delayed(Duration.zero);
    expect([a, b], [1, 1]);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-12', night(at(11, 23, 30), at(12, 7, 30)));
    await Future<void>.delayed(Duration.zero);
    expect([a, b], [1, 1]);
  });

  test('the real coordinator starts review processing when a day is queued', () async {
    var reviews = 0;
    DeriveCoordinator make() => DeriveCoordinator(
          derive: () => throw StateError('derive should stay lazy'),
          profile: () => const Profile(),
          repo: () => null,
          background: () => false,
          disposed: () => false,
          log: (_) {},
          notify: () {},
          refreshPhoneStepsToday: () async {},
          maybeNotifyRecoveryReady: () async {},
          runHealthExport: () async => 0,
          healthSyncEnabled: () => false,
          telemetryConsent: () => false,
          healthShareConsent: () => false,
          maybeReclaimDiskSpace: () async {},
        );
    final first = make()..debugRefreshActivityReviews = (_) async { reviews++; return true; };
    final second = make()..debugRefreshActivityReviews = (_) async { reviews += 10; return true; };
    addTearDown(first.dispose);
    var secondDisposed = false;
    addTearDown(() {
      if (!secondDisposed) second.dispose();
    });
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(reviews, 11, reason: 'both live coordinators start their review');
    second.dispose();
    secondDisposed = true;
    reviews = 0;
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(reviews, 1, reason: 'a disposed coordinator stops listening');
  });

  test('deleting a night queues the day whose nap it had absorbed', () async {
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
    await stored('2026-11-11', at(10, 23, 30), at(11, 7, 30));
    await LocalDb.deleteDays({'2026-11-11'});
    expect(await queued(), ['2026-11-10']);
  });

  test('an unreadable stored payload does not stop the delete', () async {
    await db.insert('day_result', {
      'day_id': '2026-11-11',
      'algo_version': 1,
      'payload_json': '{not json',
      'window_json': '{}',
      'computed_at': 0,
    });
    await LocalDb.deleteDays({'2026-11-11'});
    expect(await db.query('day_result'), isEmpty);
  });


  test('an unreadable neighbour payload or day id is no window, not an error', () async {
    await db.insert('day_result', {
      'day_id': '2026-11-11',
      'algo_version': 1,
      'payload_json': '{',
      'window_json': '{}',
      'computed_at': 0,
    });
    expect(await ActivityStore.nextNightWindows(db, '2026-11-10'), isEmpty);
    expect(await ActivityStore.nextNightWindows(db, 'not-a-day'), isEmpty);
  });

  test('an unreadable nap snapshot is skipped and the valid ones still queue', () async {
    await db.insert('sleep_nap', {
      'day_id': '2026-11-10',
      'start_ts': at(10, 22, 0),
      'end_ts': at(10, 23, 50),
      'source': 'confirmed',
      'created_at': 0,
      'payload_json': '{',
    });
    await nap('2026-11-09', at(10, 23, 32), at(11, 1, 31), auto: true);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    expect(await queued(), ['2026-11-09']);
  });

  test('a night stored from an import queues the earlier day too', () async {
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
    await LocalDb.putDayResult(
      dayId: '2026-11-11',
      algoVersion: 1,
      payloadJson: jsonEncode(night(at(10, 23, 30), at(11, 7, 30))),
      windowJson: '{}',
      source: 'whoop_export',
    );
    expect(await queued(), ['2026-11-10']);
  });

  test('the one-shot queues every day holding an auto-logged nap, once', () async {
    // a nap inside its own day's night, one a night covers from the next date,
    // and a tapped one that must not be queued
    await nap('2026-11-10', at(10, 1, 0), at(10, 2, 0), auto: true);
    await nap('2026-11-12', at(12, 23, 32), at(13, 1, 31), auto: true);
    await nap('2026-11-14', at(14, 13, 0), at(14, 14, 0), auto: false);
    expect(await queueAutoLoggedNapDaysOnce(), 2);
    expect(await queued(), ['2026-11-10', '2026-11-12']);
    expect(await LocalDb.computeFreshness(kNapReviewQueueKey), isNotNull);
    expect(await queueAutoLoggedNapDaysOnce(), 0);
  });

  test('an unreadable nap snapshot keeps its window and does not stop the batch', () async {
    await db.insert('sleep_nap', {
      'day_id': '2026-11-10',
      'start_ts': at(10, 13, 0),
      'end_ts': at(10, 14, 0),
      'source': 'confirmed',
      'created_at': 0,
      'payload_json': '{',
    });
    final edits = await ActivityStore.napEdits(db, '2026-11-10');
    expect(edits, hasLength(1));
    expect(edits.single.startSec, at(10, 13, 0));
    expect(edits.single.snapshot, isNull);
  });

  test('a review that had to wait starts when the engine is released', () async {
    var calls = 0;
    bool busy = true;
    final c = DeriveCoordinator(
      derive: () => throw StateError('derive should stay lazy'),
      profile: () => const Profile(),
      repo: () => null,
      background: () => false,
      disposed: () => false,
      log: (_) {},
      notify: () {},
      refreshPhoneStepsToday: () async {},
      maybeNotifyRecoveryReady: () async {},
      runHealthExport: () async => 0,
      healthSyncEnabled: () => false,
      telemetryConsent: () => false,
      healthShareConsent: () => false,
      maybeReclaimDiskSpace: () async {},
    )..debugRefreshActivityReviews = (_) async {
        calls++;
        return busy ? false : true;
      };
    addTearDown(c.dispose);
    c.resumeWantedNapReviews();
    expect(calls, 0, reason: 'nothing queued, nothing to resume');
    await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
    await ActivityStore.queueNapsCoveredBy(
        db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(calls, 1);
    busy = false;
    c.resumeWantedNapReviews(); // the long derive finished
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(calls, 2);
    c.resumeWantedNapReviews(); // landed: nothing left to wait for
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(calls, 2);
  });

  test('no review starts during a heavy pass\'s rescan, and one starts when it ends', () async {
    var reviews = 0;
    var inRescan = 0;
    var explicitDone = false;
    Future<void>? explicitEdit;
    final c = DeriveCoordinator(
      derive: () => throw StateError('derive should stay lazy'),
      profile: () => const Profile(),
      repo: () => null,
      background: () => false,
      disposed: () => false,
      log: (_) {},
      notify: () {},
      refreshPhoneStepsToday: () async {},
      maybeNotifyRecoveryReady: () async {},
      runHealthExport: () async => 0,
      healthSyncEnabled: () => false,
      telemetryConsent: () => false,
      healthShareConsent: () => false,
      maybeReclaimDiskSpace: () async {},
    );
    c.debugDeriveRun = (_, {bool heavy = false, onDayDone}) async => 0;
    c.debugRefreshActivityReviews = (_) async {
      reviews++;
      return true;
    };
    c.debugRescanRecent = (_) async {
      // a night is stored while the rescan holds the engine
      await nap('2026-11-10', at(10, 23, 32), at(11, 1, 31), auto: true);
      await ActivityStore.queueNapsCoveredBy(
          db, '2026-11-11', night(at(10, 23, 30), at(11, 7, 30)));
      // and so is a nap edit, which asks for a review without the retry flag;
      // its caller reloads when it returns, so it must wait for the review
      explicitEdit = c.refreshActivityReviews().then((_) => explicitDone = true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      inRescan = reviews;
      return 0;
    };
    addTearDown(c.dispose);
    await c.afterDrain(heavy: true);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(inRescan, 0, reason: 'the review waited for the rescan');
    expect(reviews, 1, reason: 'and started once the pass was over');
    await explicitEdit;
    expect(explicitDone, isTrue, reason: 'the nap edit returns once its review ran');
  });

  test('a deferred nap edit is not released by a resume that ran no review', () async {
    var background = false;
    var done = false;
    var reviews = 0;
    Future<void>? edit;
    final c = DeriveCoordinator(
      derive: () => throw StateError('derive should stay lazy'),
      profile: () => const Profile(),
      repo: () => null,
      background: () => background,
      disposed: () => false,
      log: (_) {},
      notify: () {},
      refreshPhoneStepsToday: () async {},
      maybeNotifyRecoveryReady: () async {},
      runHealthExport: () async => 0,
      healthSyncEnabled: () => false,
      telemetryConsent: () => false,
      healthShareConsent: () => false,
      maybeReclaimDiskSpace: () async {},
    );
    c.debugDeriveRun = (_, {bool heavy = false, onDayDone}) async => 0;
    c.debugRefreshActivityReviews = (_) async {
      reviews++;
      return true;
    };
    c.debugRescanRecent = (_) async {
      edit = c.refreshActivityReviews().then((_) => done = true);
      background = true; // the app goes to the background mid-rescan
      return 0;
    };
    addTearDown(c.dispose);
    await c.afterDrain(heavy: true);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(reviews, 0, reason: 'backgrounded: no review ran');
    expect(done, isFalse, reason: 'so the edit is still waiting for one');
    background = false;
    c.resumeWantedNapReviews(); // the app comes back
    await edit;
    expect(reviews, 1);
    expect(done, isTrue);
  });
}

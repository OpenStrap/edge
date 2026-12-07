// Atomic cross-isolate OS-notification-id slot allocation.
//
// The sibling suite (notification_ids_test.dart) runs with no sqlite factory
// and covers the degraded SharedPreferences fallback. THIS suite runs the
// real LocalDb via sqflite_common_ffi, so it exercises the path that
// actually ships: NotificationIds._slotFor → LocalDb.claimNotifSlot → one
// atomic INSERT OR IGNORE against a UNIQUE(category, slot) index.
//
// What this suite actually proves — and what it doesn't: the race being
// fixed is two derivation isolates racing to FIRST-allocate a slot for two
// DIFFERENT dedupeKeys in the same category band (e.g. derivation_engine
// .dart's same-day plain/escalated exception pair, '$date:exception' and
// '$date:exception:medical'). A unit test can't spawn a second real OS
// isolate/process, and `Future.wait` here does NOT force the two
// `claimNotifSlot` transactions to interleave at the SQLite level — one
// transaction holds sqflite's write lock and runs to completion before the
// other starts, same as it would running fully sequentially. What this DOES
// verify: `claimNotifSlot`'s UNIQUE(category, slot) claim is the primitive
// that makes the *sequential* case (any writer, from any isolate, arriving
// after another has already committed a slot) collision-free — which is what
// actually eliminates the bug, since the old SharedPreferences code could
// misallocate even without true interleaving (a stale read is enough). The
// true concurrent-isolate case is exercised on real devices, not here.

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_ids.dart';

final String kToday = todayLabel();

NotificationEvent _ev(String key, [NotifCategory c = NotifCategory.health]) =>
    NotificationEvent(
      dedupeKey: key,
      category: c,
      title: 't',
      body: 'b',
      date: kToday,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_notif_ids_atomic_test.db';
  });

  setUp(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    SharedPreferences.setMockInitialValues({});
    NotificationIds.instance.resetForTest();
  });

  tearDownAll(() async => LocalDb.close());

  test('pruneNotifFired frees old dated slot rows, keeps recent and undated',
      () async {
    const old = '2000-01-01:exception';
    await LocalDb.claimNotifSlot('health', old, startAt: 1, bandSize: 100);
    await LocalDb.claimNotifSlot('health', '$kToday:exception',
        startAt: 2, bandSize: 100);
    await LocalDb.claimNotifSlot('health', 'band_low:20:123',
        startAt: 3, bandSize: 100);
    await LocalDb.pruneNotifFired('2001-01-01');
    final db = await LocalDb.instance;
    final keys = (await db.query('notif_slots'))
        .map((r) => r['dedupe_key'])
        .toSet();
    expect(keys, {'$kToday:exception', 'band_low:20:123'});
  });

  test('pruneNotifFired frees embedded-date morning_brief slot rows and the '
      'matching fired claims in one call', () async {
    const oldA = 'morning_brief_announced:2000-01-01';
    const oldS = 'morning_brief_slot:2000-01-01';
    final newA = 'morning_brief_announced:$kToday';
    final newS = 'morning_brief_slot:$kToday';
    var n = 1;
    for (final k in [oldA, oldS, newA, newS]) {
      await LocalDb.claimNotifSlot('reminders', k,
          startAt: n++, bandSize: 100);
      await LocalDb.claimNotifFired(k);
    }
    await LocalDb.pruneNotifFired('2001-01-01');
    final db = await LocalDb.instance;
    Set<Object?> col(List<Map<String, Object?>> r, String c) =>
        r.map((e) => e[c]).toSet();
    expect(col(await db.query('notif_slots'), 'dedupe_key'), {newA, newS});
    expect(col(await db.query('notif_fired'), 'key'), {newA, newS});
  });

  test('pruneNotifFired keeps the slot of the key being emitted', () async {
    const old = '2000-01-01:backfill';
    await LocalDb.claimNotifSlot('health', old, startAt: 1, bandSize: 100);
    await LocalDb.pruneNotifFired('2001-01-01', keep: old);
    final db = await LocalDb.instance;
    final keys = (await db.query('notif_slots'))
        .map((r) => r['dedupe_key'])
        .toSet();
    expect(keys, contains(old));
  });

  test(
      'two concurrent first-time allocations for different dedupeKeys in the '
      'same category never collide on the same id — the derivation_engine.dart '
      'plain/escalated same-day exception shape', () async {
    // No NotificationCenter lock here — that lock only orders emits WITHIN
    // one isolate. `Future.wait` doesn't force true interleaving at the
    // SQLite level (see file header), but it does prove the two claims,
    // whatever order they actually run in, never land on the same slot.
    final results = await Future.wait([
      NotificationIds.instance.idFor(_ev('$kToday:exception')),
      NotificationIds.instance.idFor(_ev('$kToday:exception:medical')),
    ]);
    expect(results[0], isNot(equals(results[1])),
        reason: 'a collision here means one of the two health exceptions '
            'silently replaces the other in the shade');
  });

  test('a larger batch of concurrent distinct-key allocations stays fully '
      'distinct', () async {
    final results = await Future.wait([
      for (var i = 0; i < 50; i++)
        NotificationIds.instance.idFor(_ev('$kToday:race$i')),
    ]);
    expect(results.toSet().length, results.length);
  });

  test('the same dedupeKey allocated concurrently converges on one id',
      () async {
    final results = await Future.wait([
      for (var i = 0; i < 8; i++)
        NotificationIds.instance.idFor(_ev('$kToday:same')),
    ]);
    expect(results.toSet(), hasLength(1));
  });

  test('an allocation survives a process restart via the DB, not just prefs',
      () async {
    final first = await NotificationIds.instance.idFor(_ev('$kToday:illness'));
    NotificationIds.instance.resetForTest();
    // Wipe the prefs mirror too — only the DB should be needed to recover it.
    SharedPreferences.setMockInitialValues({});
    final again = await NotificationIds.instance.idFor(_ev('$kToday:illness'));
    expect(again, equals(first));
  });

  test(
      'a stale dated allocation is pruned from the prefs mirror on the '
      'DB-success path, not only the DB-failure fallback', () async {
    final cat = NotifCategory.health.name;
    final oldDay = dayLabelOf(
        DateTime.now().subtract(Duration(days: NotificationIds.retentionDays + 5)));
    final staleKey = 'notif_osid:$cat:$oldDay:old';

    // Seed a stale dated allocation directly into the prefs mirror, as if it
    // had been written by a real allocation long ago.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(staleKey, 42);

    // A brand-new allocation via the healthy DB path (never touches the
    // catch(err) fallback) should still sweep the stale entry.
    await NotificationIds.instance.idFor(_ev('$kToday:fresh'));

    expect(prefs.getInt(staleKey), isNull,
        reason: '_prune must run on the DB-success path too, not only when '
            'LocalDb.claimNotifSlot throws');
  });

  test('re-allocating an already-mirrored, unchanged dedupeKey does not '
      're-trigger a prune sweep', () async {
    final cat = NotifCategory.health.name;
    final oldDay = dayLabelOf(
        DateTime.now().subtract(Duration(days: NotificationIds.retentionDays + 5)));
    final staleKey = 'notif_osid:$cat:$oldDay:old2';

    await NotificationIds.instance.idFor(_ev('$kToday:repeat'));

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(staleKey, 7);

    // Repeat call for the SAME dedupeKey: slotKey is already mirrored, so
    // isFresh is false and no prune should run.
    await NotificationIds.instance.idFor(_ev('$kToday:repeat'));

    expect(prefs.getInt(staleKey), equals(7),
        reason: 'an unchanged dedupeKey must not turn every claim into a '
            'per-call sweep');
  });

  test('a diverged SharedPreferences mirror never wins over the DB', () async {
    final real = await NotificationIds.instance.idFor(_ev('$kToday:drift'));
    NotificationIds.instance.resetForTest();
    // Corrupt the mirror to point at a DIFFERENT slot than the DB actually
    // owns for this key — the exact shape a partial/failed prefs write, or a
    // pre-migration leftover, would leave behind.
    final cat = NotifCategory.health.name;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('notif_osid:$cat:$kToday:drift', real + 1);
    final resolved = await NotificationIds.instance.idFor(_ev('$kToday:drift'));
    expect(resolved, equals(real),
        reason: 'the DB is the source of truth on every read, not only on '
            'first allocation — a stale prefs value must never override it');
  });
}

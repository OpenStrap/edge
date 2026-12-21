// Migration 49→50: the `alarm_schedule` table. CREATE TABLE IF NOT EXISTS,
// no backfill, no rewrite — see db.dart's v50 rung doc for why that additive
// shape is what keeps a throw here from bricking the whole upgrade ladder
// (invariant 11). Run against REAL sqflite_ffi, same idiom as
// db_migration_ladder_test.dart.

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/sync/background_sync.dart' show loadPersistedAlarms;

Future<String> _dbPath(String name) async =>
    p.join(await databaseFactory.getDatabasesPath(), name);

/// A v49 database with no tables at all — `_repairOpenSchema`'s self-heal
/// (every `_create*` is CREATE TABLE IF NOT EXISTS) backfills everything else
/// this ladder needs, so an empty seed is enough to isolate the v50 rung.
Future<void> _seedEmptyV49Db(String name) async {
  final path = await _dbPath(name);
  await databaseFactory.deleteDatabase(path);
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(version: 49, onCreate: (db, _) async {}),
  );
  await db.close();
}

/// Open [name] through LocalDb (running the real ladder) and hand back the
/// resulting `PRAGMA user_version`.
Future<int> _openThroughLocalDb(String name) async {
  await LocalDb.close();
  LocalDb.lastRebuild = null;
  LocalDb.dbName = name;
  final db = await LocalDb.instance;
  // THE LADDER, not the quarantine-and-rebuild safety net — see
  // db_migration_ladder_test.dart's identical guard for why this matters.
  expect(LocalDb.lastRebuild, isNull,
      reason: 'the upgrade bricked and fell back to quarantine-and-rebuild: '
          '${LocalDb.lastRebuild?.cause}');
  final rows = await db.rawQuery('PRAGMA user_version');
  return (rows.first.values.first as num?)?.toInt() ?? -1;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final created = <String>[];

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDownAll(() async {
    await LocalDb.close();
    for (final name in created) {
      await databaseFactory.deleteDatabase(await _dbPath(name));
    }
  });

  test(
      'upgrade from v49 reaches the current schemaVersion and creates '
      'alarm_schedule keyed on weekday', () async {
    const name = 'openstrap_alarm_schedule_migration_test.db';
    created.add(name);
    await _seedEmptyV49Db(name);
    final version = await _openThroughLocalDb(name);
    // The v50 rung is what this file isolates; later rungs (v51 multi-device
    // attribution, v52 the WHOOP MG ECG store) ride the same open, so the
    // ladder's top is a floor here, not a number this test owns.
    expect(LocalDb.schemaVersion, greaterThanOrEqualTo(50));
    expect(version, LocalDb.schemaVersion);

    final db = await LocalDb.instance;
    final cols = await db.rawQuery('PRAGMA table_info(alarm_schedule)');
    final names = cols.map((c) => c['name'] as String).toSet();
    expect(names,
        {'weekday', 'hour', 'minute', 'enabled', 'smart_window_minutes'});
    final weekdayCol = cols.firstWhere((c) => c['name'] == 'weekday');
    expect((weekdayCol['pk'] as num).toInt(), 1,
        reason: 'weekday must be the PRIMARY KEY');

    final health = await LocalDb.schemaHealth();
    expect(health['ok'], isTrue, reason: '$health');
  });

  test('a fresh install (onCreate) also has alarm_schedule', () async {
    const name = 'openstrap_alarm_schedule_fresh_test.db';
    created.add(name);
    await databaseFactory.deleteDatabase(await _dbPath(name));
    await LocalDb.close();
    LocalDb.lastRebuild = null;
    LocalDb.dbName = name;
    final db = await LocalDb.instance;
    final cols = await db.rawQuery('PRAGMA table_info(alarm_schedule)');
    expect(cols, isNotEmpty);
  });

  test(
      'setAlarmScheduleDay / alarmScheduleRows / clearAlarmSchedule round-trip '
      'through the real table, upserting rather than duplicating a weekday',
      () async {
    const name = 'openstrap_alarm_schedule_crud_test.db';
    created.add(name);
    await databaseFactory.deleteDatabase(await _dbPath(name));
    await LocalDb.close();
    LocalDb.lastRebuild = null;
    LocalDb.dbName = name;
    await LocalDb.instance;

    await LocalDb.setAlarmScheduleDay(
        weekday: 0, hour: 7, minute: 30, enabled: true);
    await LocalDb.setAlarmScheduleDay(
        weekday: 3, hour: 6, minute: 0, enabled: false);
    var rows = await LocalDb.alarmScheduleRows();
    expect(rows.length, 2);

    // Re-setting weekday 0 upserts (PRIMARY KEY (weekday)) — it must not
    // leave a stale second row behind.
    await LocalDb.setAlarmScheduleDay(
        weekday: 0, hour: 8, minute: 0, enabled: true);
    rows = await LocalDb.alarmScheduleRows();
    expect(rows.length, 2);
    final mon = rows.firstWhere((r) => r['weekday'] == 0);
    expect(mon['hour'], 8);
    expect(mon['minute'], 0);
    expect(mon['enabled'], 1);

    await LocalDb.clearAlarmSchedule();
    expect(await LocalDb.alarmScheduleRows(), isEmpty);
  });

  test(
      'v52 rung: an existing row from before smart_window_minutes existed '
      'defaults to 0 (off) — existing fixed-time alarms are unaffected',
      () async {
    const name = 'openstrap_alarm_schedule_v51_upgrade_test.db';
    created.add(name);
    final path = await _dbPath(name);
    await databaseFactory.deleteDatabase(path);
    // Seed a v51 database with a row in the OLD (pre-smart-wake) shape.
    final seed = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 51,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE alarm_schedule (
              weekday INTEGER NOT NULL,
              hour    INTEGER NOT NULL,
              minute  INTEGER NOT NULL,
              enabled INTEGER NOT NULL DEFAULT 1,
              PRIMARY KEY (weekday)
            )
          ''');
          await db.insert('alarm_schedule',
              {'weekday': 0, 'hour': 7, 'minute': 0, 'enabled': 1});
        },
      ),
    );
    await seed.close();

    await LocalDb.close();
    LocalDb.lastRebuild = null;
    LocalDb.dbName = name;
    await LocalDb.instance;
    expect(LocalDb.lastRebuild, isNull,
        reason: 'the upgrade bricked and fell back to quarantine-and-rebuild: '
            '${LocalDb.lastRebuild?.cause}');

    final rows = await LocalDb.alarmScheduleRows();
    final mon = rows.firstWhere((r) => r['weekday'] == 0);
    expect(mon['hour'], 7, reason: 'the existing fixed wake time is untouched');
    expect(mon['minute'], 0);
    expect(mon['enabled'], 1);
    expect(mon['smart_window_minutes'], 0,
        reason: 'smart wake defaults OFF on an upgraded row — existing '
            'alarms keep firing exactly as before');
  });

  test(
      'disableSpentOneTimeAlarms updates conditionally without overwriting '
      'unrelated fields or disarming preserveArmedEpoch', () async {
    const name = 'openstrap_alarms_conditional_expiry_test.db';
    created.add(name);
    await databaseFactory.deleteDatabase(await _dbPath(name));
    await LocalDb.close();
    LocalDb.lastRebuild = null;
    LocalDb.dbName = name;
    await LocalDb.instance;

    await LocalDb.upsertAlarm({
      'id': 'spent',
      'hour': 7,
      'minute': 0,
      'weekdays_mask': 0,
      'once_date': '2026-12-17',
      'label': 'Edited label',
      'enabled': 1,
      'smart_window_minutes': 0,
      'updated_at': 100,
    });
    await LocalDb.upsertAlarm({
      'id': 'armed_now',
      'hour': 11,
      'minute': 0,
      'weekdays_mask': 0,
      'once_date': '2026-12-17',
      'label': 'Slow strap',
      'enabled': 1,
      'smart_window_minutes': 0,
      'updated_at': 100,
    });

    final armedEpoch = DateTime(2026, 12, 17, 11, 0).millisecondsSinceEpoch ~/ 1000;
    final changed = await LocalDb.disableSpentOneTimeAlarms(
      DateTime(2026, 12, 17, 11, 0, 20),
      preserveArmedEpoch: armedEpoch,
    );
    expect(changed, 1);

    final rows = {
      for (final r in await LocalDb.alarmRows()) r['id'] as String: r,
    };
    expect(rows['spent']!['enabled'], 0);
    expect(rows['spent']!['label'], 'Edited label');
    expect(rows['armed_now']!['enabled'], 1,
        reason: 'armed epoch within skew grace must stay enabled');
  });

  test(
      'external restore skips one-time alarms and converts legacy-only '
      'alarm_schedule backups into alarms', () async {
    const srcUnified = 'openstrap_alarms_restore_src_unified.db';
    const srcLegacy = 'openstrap_alarms_restore_src_legacy.db';
    const dst = 'openstrap_alarms_restore_dst.db';
    created.addAll([srcUnified, srcLegacy, dst]);
    for (final n in [srcUnified, srcLegacy, dst]) {
      await databaseFactory.deleteDatabase(await _dbPath(n));
    }

    // 1) Source backup with both recurring + one-time alarms.
    await LocalDb.close();
    LocalDb.dbName = srcUnified;
    await LocalDb.instance;
    await LocalDb.upsertAlarm({
      'id': 'rec_work',
      'hour': 6,
      'minute': 30,
      'weekdays_mask': 0x1F,
      'once_date': null,
      'label': 'Work',
      'enabled': 1,
      'smart_window_minutes': 15,
      'updated_at': 500,
    });
    await LocalDb.upsertAlarm({
      'id': 'once_flight',
      'hour': 4,
      'minute': 45,
      'weekdays_mask': 0,
      'once_date': '2026-12-24',
      'label': 'Flight',
      'enabled': 1,
      'smart_window_minutes': 0,
      'updated_at': 500,
    });
    final srcUnifiedPath = await _dbPath(srcUnified);

    // 2) Legacy-only source backup (only alarm_schedule, no alarms rows).
    await LocalDb.close();
    LocalDb.dbName = srcLegacy;
    await LocalDb.instance;
    await LocalDb.setAlarmScheduleDay(
        weekday: 5, hour: 8, minute: 30, enabled: true); // Sat
    final srcLegacyPath = await _dbPath(srcLegacy);

    // 3) Destination already migrated (`alarms_migrated_v1` set).
    await LocalDb.close();
    LocalDb.dbName = dst;
    await LocalDb.instance;
    await LocalDb.setCursor('alarms_migrated_v1', '1');

    // Restore unified backup: recurring imports, one-time is excluded.
    SharedPreferences.setMockInitialValues({});
    await LocalDb.importFromDbFile(srcUnifiedPath);
    var rows = await LocalDb.alarmRows();
    expect(rows.map((r) => r['id']), ['rec_work']);

    // Restore legacy-only backup: Saturday converts into alarms without
    // clobbering existing Mon-Fri recurring alarm.
    await LocalDb.importFromDbFile(srcLegacyPath);
    rows = await LocalDb.alarmRows();
    expect(rows.length, 2);
    expect(rows.any((r) => r['id'] == 'rec_work'), isTrue);
    expect(
      rows.any((r) =>
          r['weekdays_mask'] == (1 << 5) &&
          r['hour'] == 8 &&
          r['minute'] == 30),
      isTrue,
    );
  });

  test(
      'restore does not resurrect deleted migrated alarms from stale '
      'destination alarm_schedule or modern empty-alarms backups', () async {
    const srcLegacy = 'openstrap_alarms_no_resurrect_legacy.db';
    const srcModernEmpty = 'openstrap_alarms_no_resurrect_modern_empty.db';
    const dst = 'openstrap_alarms_no_resurrect_dst.db';
    created.addAll([srcLegacy, srcModernEmpty, dst]);
    for (final n in [srcLegacy, srcModernEmpty, dst]) {
      await databaseFactory.deleteDatabase(await _dbPath(n));
    }

    // Legacy backup containing ONLY Wed 08:00.
    await LocalDb.close();
    LocalDb.dbName = srcLegacy;
    await LocalDb.instance;
    await LocalDb.setAlarmScheduleDay(
        weekday: 2, hour: 8, minute: 0, enabled: true);
    final srcLegacyPath = await _dbPath(srcLegacy);

    // Modern backup whose user migrated and deleted all alarms (alarms table
    // empty, alarms_migrated_v1 set, stale Fri 06:00 left in alarm_schedule).
    await LocalDb.close();
    LocalDb.dbName = srcModernEmpty;
    await LocalDb.instance;
    await LocalDb.setAlarmScheduleDay(
        weekday: 4, hour: 6, minute: 0, enabled: true);
    await LocalDb.setCursor('alarms_migrated_v1', '1');
    final srcModernEmptyPath = await _dbPath(srcModernEmpty);

    // Destination had Mon 05:30 before migration, migrated, then deleted it
    // (leaving stale Mon 05:30 in destination alarm_schedule).
    await LocalDb.close();
    LocalDb.dbName = dst;
    await LocalDb.instance;
    await LocalDb.setAlarmScheduleDay(
        weekday: 0, hour: 5, minute: 30, enabled: true);
    await LocalDb.setCursor('alarms_migrated_v1', '1');

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    expect(await loadPersistedAlarms(prefs), isEmpty);
    // 1) Importing modern empty backup must NOT convert stale Fri or Mon rows.
    await LocalDb.importFromDbFile(srcModernEmptyPath);
    expect(await LocalDb.alarmRows(), isEmpty);

    // 2) Importing legacy backup with only Wed 08:00 imports ONLY Wed,
    //    never resurrecting destination's stale Mon 05:30, and counts the row.
    final summary = await LocalDb.importFromDbFile(srcLegacyPath);
    expect(summary['alarms'], 1);
    final rows = await LocalDb.alarmRows();
    expect(rows.length, 1);
    expect(rows.single['weekdays_mask'], 1 << 2);
    expect(rows.single['hour'], 8);
    expect(rows.single['minute'], 0);

    // 3) Delete the restored Wed alarm, then restore the same legacy backup
    //    again: local deletion tombstone must prevent resurrection.
    await LocalDb.deleteAlarm(rows.single['id'] as String);
    expect(await loadPersistedAlarms(prefs), isEmpty);
    final replaySummary = await LocalDb.importFromDbFile(srcLegacyPath);
    expect(await loadPersistedAlarms(prefs), isEmpty,
        reason: 'restored rows must never look like edits from an older app');
    expect(replaySummary['alarms'] ?? 0, 0);
    expect(await LocalDb.alarmRows(), isEmpty);
  });

  test('older unified backup does not resurrect a locally deleted alarm',
      () async {
    const srcOlder = 'openstrap_alarms_tombstone_src.db';
    const dst = 'openstrap_alarms_tombstone_dst.db';
    created.addAll([srcOlder, dst]);
    for (final n in [srcOlder, dst]) {
      await databaseFactory.deleteDatabase(await _dbPath(n));
    }

    await LocalDb.close();
    LocalDb.dbName = srcOlder;
    await LocalDb.instance;
    await LocalDb.upsertAlarm({
      'id': 'rec_morning',
      'hour': 6,
      'minute': 45,
      'weekdays_mask': 0x1F,
      'once_date': null,
      'label': 'Morning',
      'enabled': 1,
      'smart_window_minutes': 15,
      'updated_at': 1000,
    });
    final srcPath = await _dbPath(srcOlder);

    // Destination had `rec_morning`, then deleted it at t=2000.
    await LocalDb.close();
    LocalDb.dbName = dst;
    await LocalDb.instance;
    await LocalDb.upsertAlarm({
      'id': 'rec_morning',
      'hour': 6,
      'minute': 45,
      'weekdays_mask': 0x1F,
      'once_date': null,
      'label': 'Morning',
      'enabled': 1,
      'smart_window_minutes': 15,
      'updated_at': 1000,
    });
    await LocalDb.deleteAlarm('rec_morning', deletedAtMs: 2000);

    SharedPreferences.setMockInitialValues({});
    await LocalDb.importFromDbFile(srcPath);
    expect(await LocalDb.alarmRows(), isEmpty,
        reason: 'older backup (updated_at=1000 <= deletedAt=2000) must not resurrect');
  });

  test('replaceLegacyWeeklyAlarms removes migrated_rec_* groups atomically',
      () async {
    const name = 'openstrap_alarms_replace_legacy_test.db';
    created.add(name);
    await databaseFactory.deleteDatabase(await _dbPath(name));
    await LocalDb.close();
    LocalDb.lastRebuild = null;
    LocalDb.dbName = name;
    await LocalDb.instance;

    await LocalDb.upsertAlarm({
      'id': 'migrated_rec_31_0600_s0',
      'hour': 6,
      'minute': 0,
      'weekdays_mask': 0x1F,
      'once_date': null,
      'label': '',
      'enabled': 1,
      'smart_window_minutes': 0,
      'updated_at': 100,
    });
    await LocalDb.replaceLegacyWeeklyAlarms(
      scheduleRows: [
        for (var w = 0; w < 7; w++)
          {
            'weekday': w,
            'hour': 7,
            'minute': 0,
            'enabled': w < 5 ? 1 : 0,
            'smart_window_minutes': 0,
          },
      ],
      alarmRows: [
        for (var w = 0; w < 7; w++)
          {
            'id': 'legacy_wd_$w',
            'hour': 7,
            'minute': 0,
            'weekdays_mask': 1 << w,
            'once_date': null,
            'label': '',
            'enabled': w < 5 ? 1 : 0,
            'smart_window_minutes': 0,
            'updated_at': 200,
          },
      ],
    );
    final rows = await LocalDb.alarmRows();
    expect(rows.any((r) => (r['id'] as String).startsWith('migrated_rec_')),
        isFalse);
    expect(rows.where((r) => r['enabled'] == 1).every((r) => r['hour'] == 7),
        isTrue);
  });

  test('replaceLegacyWeekday is one transaction: a failed insert leaves the '
      'migrated group and the schedule row as they were', () async {
    const name = 'openstrap_alarms_weekday_txn_test.db';
    created.add(name);
    await databaseFactory.deleteDatabase(await _dbPath(name));
    await LocalDb.close();
    LocalDb.lastRebuild = null;
    LocalDb.dbName = name;
    await LocalDb.instance;
    Map<String, Object?> row(String id, int mask) => {
          'id': id,
          'hour': 7,
          'minute': 0,
          'weekdays_mask': mask,
          'once_date': null,
          'label': '',
          'enabled': 1,
          'smart_window_minutes': 0,
          'updated_at': 100,
        };
    // Mon + Wed migrated group.
    await LocalDb.upsertAlarm(row('migrated_rec_a', (1 << 0) | (1 << 2)));

    await expectLater(
      LocalDb.replaceLegacyWeekday(
        scheduleRow: {
          'weekday': 2,
          'hour': 6,
          'minute': 30,
          'enabled': 1,
          'smart_window_minutes': 0,
        },
        deleteAlarmIds: const [],
        upsertAlarmRows: [
          row('migrated_rec_a', 1 << 0), // strip Wednesday from the group
          {'id': 'legacy_wd_2', 'no_such_column': 1}, // this insert fails
        ],
      ),
      throwsA(anything),
    );

    final group = (await LocalDb.alarmRows())
        .firstWhere((r) => r['id'] == 'migrated_rec_a');
    expect(group['weekdays_mask'], (1 << 0) | (1 << 2),
        reason: 'Wednesday is still in the group after the failed write');
    expect(
        (await LocalDb.alarmScheduleRows()).where((r) => r['weekday'] == 2),
        isEmpty,
        reason: 'the legacy schedule row rolled back too');

    await LocalDb.replaceLegacyWeekday(
      scheduleRow: {
        'weekday': 2,
        'hour': 6,
        'minute': 30,
        'enabled': 1,
        'smart_window_minutes': 0,
      },
      deleteAlarmIds: const [],
      upsertAlarmRows: [
        row('migrated_rec_a', 1 << 0),
        row('legacy_wd_2', 1 << 2),
      ],
    );
    final after = await LocalDb.alarmRows();
    expect(
        after.firstWhere((r) => r['id'] == 'migrated_rec_a')['weekdays_mask'],
        1 << 0);
    expect(after.where((r) => ((r['weekdays_mask'] as int) >> 2) & 1 == 1),
        hasLength(1),
        reason: 'one Wednesday occurrence after a successful call');
  });
}

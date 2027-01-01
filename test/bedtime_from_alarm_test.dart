// The recommended bedtime is worked back from the wake time. With an alarm set
// for tomorrow morning that wake is known, so the bedtime follows the alarm
// instead of the usual wake: same time in bed, moved.

import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String path;

  // 06:00 every day, so the test does not depend on the weekday it runs on.
  const six = AlarmItem(
    id: 'six',
    hour: 6,
    minute: 0,
    weekdaysMask: kAlarmEveryDayMask,
  );

  // Bed 23:30, wake 07:45: 8 h 15 min in bed.
  const learned = {
    'bedtime': {
      'value': {'bedtime_min_of_day': 1410.0},
      'confidence': 0.6,
    },
    'wake': {
      'value': {'wake_min_of_day': 465.0},
      'confidence': 0.55,
    },
  };

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'bedtime_from_alarm_test.db';
    path = p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName);
    await databaseFactory.deleteDatabase(path);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final db = await LocalDb.instance;
    await db.delete('alarms');
    await db.delete('sync_cursor');
  });
  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(path);
  });

  Future<void> store(Map<String, Object?> coach) => LocalDb.putBaseline(
        'crossday',
        jsonEncode({
          'algo_version': kAlgoVersion,
          'built_for_day': todayLabel(),
          'sleep_coach': coach,
        }),
      );

  Future<(Object?, Object?)> shown() async {
    final cd =
        await LocalRepositoryImpl(getProfileMap: () => const {}).getInsights();
    final coach = cd['sleep_coach'] as Map;
    return (
      ((coach['bedtime'] as Map)['value'] as Map?)?['bedtime_min_of_day'],
      ((coach['wake'] as Map)['value'] as Map?)?['wake_min_of_day'],
    );
  }

  test('an alarm tomorrow morning moves the bedtime and the target wake',
      () async {
    await store(learned);
    await LocalDb.upsertAlarm(six.toRow());
    expect(await shown(), (21 * 60 + 45, 6 * 60));
  });

  test('without an enabled alarm the learned times stand', () async {
    await store(learned);
    await LocalDb.upsertAlarm(six.copyWith(enabled: false).toRow());
    expect(await shown(), (1410, 465));
  });

  test('an unreadable alarm table leaves the learned times', () async {
    await store(learned);
    final db = await LocalDb.instance;
    await db.execute('ALTER TABLE alarms RENAME TO alarms_gone');
    addTearDown(
        () => db.execute('ALTER TABLE alarms_gone RENAME TO alarms'));
    expect(await shown(), (1410, 465));
  });

  test('an alarm never makes up a bedtime that was not learned', () async {
    await store(const {
      'bedtime': {'value': null, 'note': 'need_input:sleep_need'},
      'wake': {'value': null, 'note': 'need_input:sleep_need'},
    });
    await LocalDb.upsertAlarm(six.toRow());
    expect(await shown(), (null, null));
  });

  test('saving or deleting an alarm moves the evening slot and refreshes the '
      'screens', () async {
    await store(learned);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    expect(await app.eveningSlotMin(), 22 * 60 + 30);

    var seen = app.insightsRevision.value;
    await app.saveAlarm(six);
    expect(await app.eveningSlotMin(), 20 * 60 + 45);
    expect(app.insightsRevision.value, greaterThan(seen));

    seen = app.insightsRevision.value;
    await app.deleteAlarm(six.id);
    expect(await app.eveningSlotMin(), 22 * 60 + 30);
    expect(app.insightsRevision.value, greaterThan(seen));
  });
}

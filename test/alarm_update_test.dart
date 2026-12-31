import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/integrations/hue.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/background_sync.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RejectFirst extends BleEngine {
  _RejectFirst() : super(onRecord: (_, _) async {}, onState: (_) {});
  final attempts = <DateTime>[];
  final retried = Completer<void>();
  @override
  Future<({DateTime? armed, bool echoed})> armAlarm(
    DateTime when, {
    int index = 0,
    List<int>? haptics,
  }) async {
    attempts.add(when);
    if (attempts.length == 1) return (armed: null, echoed: false);
    if (!retried.isCompleted) retried.complete();
    return (armed: when, echoed: true);
  }
}

class _Accepts extends BleEngine {
  _Accepts() : super(onRecord: (_, _) async {}, onState: (_) {});
  final attempts = <DateTime>[];
  final armed = Completer<void>();
  @override
  Future<({DateTime? armed, bool echoed})> armAlarm(
    DateTime when, {
    int index = 0,
    List<int>? haptics,
  }) async {
    attempts.add(when);
    if (!armed.isCompleted) armed.complete();
    return (armed: when, echoed: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferences prefs;
  late String path;
  const work = AlarmItem(
    id: 'work',
    hour: 7,
    minute: 0,
    weekdaysMask: 31,
    label: 'Work',
    smartWindowMinutes: 15,
  );
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'alarm_update_test.db';
    path = p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName);
    await databaseFactory.deleteDatabase(path);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    final db = await LocalDb.instance;
    await db.delete('alarms');
    await db.delete('alarm_schedule');
    await db.delete('sync_cursor');
  });
  tearDown(() => HueBridge.testClient = null);
  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(path);
  });

  test('Siri applies only Monday and respects a queued edit', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final paused = work.copyWith(enabled: false);
    await app.saveAlarm(paused);
    final edit = app.saveAlarm(paused.copyWith(hour: 9, label: 'Later'));
    final request = app.enableSiriAlarm(null, 0);
    await edit;
    await request;
    final active = app.alarms.singleWhere((a) => a.enabled);
    expect(active.weekdaysMask, 1);
    expect(active.hour, 9);
    expect(active.label, 'Later');
    expect(active.smartWindowMinutes, 15);
    expect(app.alarms.singleWhere((a) => !a.enabled).weekdaysMask, 30);
    await app.enableSiriAlarm(null, 0);
    expect(app.alarms, hasLength(2));
  });

  test('Siri cannot revive a deleted record or erase its tombstone', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.saveAlarm(work.copyWith(enabled: false));
    final deletion = app.deleteAlarm('work');
    final request = app.enableSiriAlarm(null, 0);
    await deletion;
    await request;
    expect(app.alarms, isEmpty);
    expect(await LocalDb.alarmRow('work'), isNull);
    expect(await LocalDb.getCursor('alarm_deleted:work'), isNotNull);
  });

  test('expiry retries a rejected band write without another change', () async {
    final band = _RejectFirst();
    final app = AppState.forTesting(engine: band);
    addTearDown(app.dispose);
    await app.saveAlarm(work);
    await LocalDb.upsertAlarm(
      const AlarmItem(
        id: 'spent',
        hour: 7,
        minute: 0,
        onceDate: '2000-01-01',
      ).toRow(),
    );
    app.device.connection = 'connected';
    await app.expireSpentOneTimeAlarms();
    expect(band.attempts, hasLength(1));
    expect((await LocalDb.alarmRow('spent'))!['enabled'], 0);
    await band.retried.future.timeout(const Duration(seconds: 10));
    expect(band.attempts.last.hour, 7);
    await app.expireSpentOneTimeAlarms();
    expect(band.attempts, hasLength(2));
  });

  test('an alarm saved just after another rang is armed once the grace ends',
      () async {
    final band = _Accepts();
    final app = AppState.forTesting(engine: band);
    addTearDown(app.dispose);
    // Went off 57 s ago, and the band has not reported it yet.
    final rang = DateTime.now().subtract(const Duration(seconds: 57));
    final next = DateTime.now().add(const Duration(minutes: 10));
    await app.saveAlarm(AlarmItem(
      id: 'rang',
      hour: rang.hour,
      minute: rang.minute,
      weekdaysMask: kAlarmEveryDayMask,
    ));
    await prefs.setInt('alarm_epoch', rang.millisecondsSinceEpoch ~/ 1000);
    app.device.connection = 'connected';
    await app.saveAlarm(AlarmItem(
      id: 'snooze',
      hour: next.hour,
      minute: next.minute,
      onceDate: dayLabelOf(next),
    ));
    expect(band.attempts, isEmpty, reason: 'a slow band may still ring');
    await band.armed.future.timeout(const Duration(seconds: 10));
    expect(band.attempts.single,
        DateTime(next.year, next.month, next.day, next.hour, next.minute));
  });

  test(
    'offline Disable All clears Hue and retries after a headless disarm',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        'hue.bridge': '{"ip":"192.0.2.1","user":"u","fp":"x"}',
        'hue.schedules': '{"sunrise":"9"}',
      });
      await prefs.setString('hue_room', '1');
      final deletes = <String>[];
      HueBridge.testClient = MockClient((r) async {
        if (r.method == 'DELETE') deletes.add(r.url.path);
        if (deletes.length == 1) {
          return http.Response(
            '[{"error":{"type":7,"description":"offline"}}]',
            200,
          );
        }
        return http.Response('[{"success":"gone"}]', 200);
      });
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      await app.saveAlarm(work);
      await app.disableAllAlarms();
      await hueWindDownAt(null); // join the Hue queue
      expect(deletes, ['/api/u/schedules/9']);
      app.device.connection = 'connected';
      await app.disableAllAlarms(); // no armed epoch left to disable
      await hueWindDownAt(null);
      expect(deletes, ['/api/u/schedules/9', '/api/u/schedules/9']);
    },
  );

  test('an alarm a background sync armed gets its sunrise, once', () async {
    FlutterSecureStorage.setMockInitialValues({
      'hue.bridge': '{"ip":"192.0.2.1","user":"u","fp":"x"}',
    });
    await prefs.setString('hue_room', '1');
    var created = 0;
    HueBridge.testClient = MockClient((r) async {
      if (r.method == 'POST') created++;
      return http.Response('[{"success":{"id":"4"}}]', 200);
    });
    final band = _RejectFirst();
    final app = AppState.forTesting(engine: band);
    addTearDown(app.dispose);
    // Two hours out, so the ramp has not begun whenever this runs.
    final soon = DateTime.now().add(const Duration(hours: 2));
    final daily = AlarmItem(
      id: 'daily',
      hour: soon.hour,
      minute: soon.minute,
      weekdaysMask: kAlarmEveryDayMask,
    );
    await app.saveAlarm(daily); // offline
    await hueWindDownAt(null);
    expect(created, 0);
    final next = nextAlarmHit(app.alarms, DateTime.now())!.at;
    await prefs.setInt('alarm_epoch', next.millisecondsSinceEpoch ~/ 1000);
    await prefs.setBool('alarm_epoch_confirmed', true);
    app.device.connection = 'connected';

    await app.saveAlarm(daily);
    await app.saveAlarm(daily);
    await hueWindDownAt(null);
    expect(band.attempts, isEmpty, reason: 'the band already holds it');
    expect(created, 1);
  });

  test(
    'a corrupt rollback snapshot and cancel-all cannot suppress a new alarm',
    () async {
      await LocalDb.upsertAlarm(work.toRow());
      await LocalDb.setCursor(LocalDb.alarmSnapshot, '{');
      expect(await loadPersistedAlarms(prefs), [work]);
      await LocalDb.clearAlarms();
      expect(await LocalDb.alarmScheduleRows(), isEmpty);
      await LocalDb.upsertAlarm(work.toRow());
      expect(await loadPersistedAlarms(prefs), [work]);
    },
  );

  test(
    'rollback reads the latest times, and re-upgrade only changes edited slots',
    () async {
      final now = DateTime(2030, 1, 1);
      final first = DateTime(2030, 1, 2, 9).millisecondsSinceEpoch ~/ 1000;
      final second = DateTime(2030, 1, 3, 10).millisecondsSinceEpoch ~/ 1000;
      await LocalDb.setAlarmScheduleDay(
        weekday: 0,
        hour: 6,
        minute: 0,
        enabled: true,
      );
      await saveOnceAlarms(prefs, [first]);
      final migrated = await loadPersistedAlarms(prefs, now: now);
      final original = migrated.singleWhere((a) => a.isRecurring);
      await LocalDb.deleteAlarm(original.id);
      await LocalDb.deleteAlarm(migrated.singleWhere((a) => a.isOneTime).id);
      await LocalDb.upsertAlarm(work.toRow());
      await LocalDb.upsertAlarm(work.copyWith(id: 'late', hour: 16).toRow());
      await LocalDb.upsertAlarm(
        const AlarmItem(
          id: 'once',
          hour: 10,
          minute: 0,
          onceDate: '2030-01-03',
        ).toRow(),
      );
      await loadPersistedAlarms(prefs, now: now);
      final rows = await LocalDb.alarmScheduleRows();
      expect(rows, hasLength(5));
      expect(rows.every((r) => r['hour'] == 7), isTrue);
      expect(parseOnceAlarms(prefs.getString(kOnceAlarmsKey), now), [second]);

      // Simulate the previous app editing just Tuesday and replacing the one-off.
      await LocalDb.setAlarmScheduleDay(
        weekday: 1,
        hour: 8,
        minute: 30,
        enabled: true,
      );
      await saveOnceAlarms(prefs, [first]);
      final updated = await loadPersistedAlarms(prefs, now: now);
      expect(updated.singleWhere((a) => a.id == 'work').weekdaysMask, 29);
      expect(updated.singleWhere((a) => a.id == 'late').weekdaysMask, 31);
      expect(updated.singleWhere((a) => a.hour == 8).weekdaysMask, 2);
      expect(updated.singleWhere((a) => a.id == 'once').enabled, isFalse);
      expect(updated.singleWhere((a) => a.enabled && a.isOneTime).hour, 9);
      expect(await loadPersistedAlarms(prefs, now: now), updated);
      await LocalDb.clearAlarmSchedule();
      await prefs.setBool('alarm_schedule_cleared', true);
      await prefs.remove(kOnceAlarmsKey);
      expect(await loadPersistedAlarms(prefs, now: now), isEmpty);
    },
  );
}

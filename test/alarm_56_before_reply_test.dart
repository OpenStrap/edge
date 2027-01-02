// A WHOOP 5.0 (firmware 50.43.1.0, 2 January 2027) sent its ALARM_SET event
// ahead of the SET_ALARM_TIME reply, 1 ms apart, on both writes of that
// capture. The app only records the arm once the reply is back, and that used
// to wipe the confirmation the event had just given: the alarm stayed on
// "waiting for the band" for the whole grace window and was then sent again.
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/ble/ble_state.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/state/app_state.dart';

/// Takes the alarm, and has the band's 56 come in before the reply does.
class _EventFirstEngine extends BleEngine {
  _EventFirstEngine() : super(onRecord: (_, _) async {}, onState: (_) {});
  late AppState app;
  final armed = <DateTime>[];

  /// False: the reply comes back with no 56 before it.
  bool eventFirst = true;

  /// Stamp for the 56; null stamps it now.
  int? eventTsSec;

  /// True: the 56 comes in during the clock bootstrap, before the SET write.
  bool eventBeforeWrite = false;

  void _event() =>
      // No body check, as on a WHOOP 5 today.
      app.debugHandleAlarmEvent(56, tsSec: eventTsSec, bodyVerified: false);

  @override
  Future<({DateTime? armed, bool echoed})> armAlarm(DateTime when,
      {int index = 0, List<int>? haptics}) async {
    armed.add(when);
    lastAlarmSetWriteMs = null;
    if (eventBeforeWrite) {
      _event();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    lastAlarmSetWriteMs = DateTime.now().millisecondsSinceEpoch;
    await Future<void>.delayed(Duration.zero);
    if (eventFirst && !eventBeforeWrite) _event();
    await Future<void>.delayed(Duration.zero);
    return (armed: when, echoed: false);
  }
}

void main() {
  // Times of the capture: SET written and 56 stamped at 08:29:12 local, wake
  // time 08:59:00.
  const sentSec = 1798874952;
  const wake = 1798876740;
  const sentMs = sentSec * 1000;

  group('AlarmConfirmation: a 56 that beats the SET reply', () {
    test('without the write time, set() still starts unconfirmed', () {
      final a = AlarmConfirmation();
      a.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150, tsSec: sentSec);
      a.set(wake, sentMs + 151);
      expect(a.confirmed, isFalse);
      expect(a.isPending(sentMs + 1000), isTrue);
    });

    test('with the write time, the 56 that came in since confirms the arm',
        () {
      final a = AlarmConfirmation();
      // Nothing armed yet: the machine takes the 56 as it always did.
      expect(
          a.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150, tsSec: sentSec),
          AlarmEffect.confirmed);
      a.set(wake, sentMs + 151, sentAtMs: sentMs);
      expect(a.confirmed, isTrue);
      expect(a.targetEpoch, wake);
      expect(a.isPending(sentMs + 1000), isFalse);
      expect(a.isUnconfirmed(sentMs + 31000), isFalse);
    });

    test('a replacement arm keeps its own early 56, not the old arm\'s state',
        () {
      AlarmConfirmation oldArmConfirmed() {
        final a = AlarmConfirmation()..set(wake - 3600, sentMs - 600000);
        a.onEvent(AlarmConfirmation.kEvtSet, sentMs - 599000,
            tsSec: sentSec - 599);
        expect(a.confirmed, isTrue);
        return a;
      }

      // Without a 56 of its own the replacement does not inherit the old
      // arm's confirmation.
      final bare = oldArmConfirmed()
        ..set(wake, sentMs + 151, sentAtMs: sentMs);
      expect(bare.confirmed, isFalse);
      expect(bare.targetEpoch, wake);

      // New SET goes out; its 56 lands while the old arm is still held.
      final a = oldArmConfirmed();
      a.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150, tsSec: sentSec);
      a.set(wake, sentMs + 151, sentAtMs: sentMs);
      expect(a.confirmed, isTrue);
      expect(a.targetEpoch, wake);
    });

    test('a clear after the early 56 drops it: 56, 59, then the reply', () {
      final a = AlarmConfirmation();
      a.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150, tsSec: sentSec);
      expect(
          a.onEvent(AlarmConfirmation.kEvtDisabled, sentMs + 160,
              tsSec: sentSec),
          AlarmEffect.cleared);
      a.set(wake, sentMs + 170, sentAtMs: sentMs);
      expect(a.confirmed, isFalse);
      expect(a.isPending(sentMs + 1000), isTrue);

      final b = AlarmConfirmation();
      b.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150, tsSec: sentSec);
      b.disable();
      b.set(wake, sentMs + 170, sentAtMs: sentMs);
      expect(b.confirmed, isFalse);
    });

    test('a 56 from before the write does not confirm', () {
      final a = AlarmConfirmation();
      a.onEvent(AlarmConfirmation.kEvtSet, sentMs - 5000, tsSec: sentSec - 5);
      a.set(wake, sentMs + 151, sentAtMs: sentMs);
      expect(a.confirmed, isFalse);
    });

    test('a replayed 56 delivered after the write does not confirm', () {
      final a = AlarmConfirmation();
      // Came in after the write, but the band stamped it ten minutes earlier.
      a.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150,
          tsSec: sentSec - 600);
      a.set(wake, sentMs + 151, sentAtMs: sentMs);
      expect(a.confirmed, isFalse);
    });

    test('a body naming another wake time does not confirm, one naming this '
        'arm does', () {
      final a = AlarmConfirmation();
      a.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150,
          tsSec: sentSec, payloadEpoch: wake + 3600);
      a.set(wake, sentMs + 151, sentAtMs: sentMs);
      expect(a.confirmed, isFalse);

      final b = AlarmConfirmation();
      // Old stamp, right wake time: the body decides, as for a late 56.
      b.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150,
          tsSec: sentSec - 600, payloadEpoch: wake);
      b.set(wake, sentMs + 151, sentAtMs: sentMs);
      expect(b.confirmed, isTrue);
    });

    test('an early 56 is used once: the next arm needs its own', () {
      final a = AlarmConfirmation();
      a.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150, tsSec: sentSec);
      a.set(wake, sentMs + 151, sentAtMs: sentMs);
      expect(a.confirmed, isTrue);
      a.set(wake + 3600, sentMs + 200, sentAtMs: sentMs);
      expect(a.confirmed, isFalse);
    });

    test('an unplaceable stamp is taken as current, as a later 56 is', () {
      final a = AlarmConfirmation();
      a.onEvent(AlarmConfirmation.kEvtSet, sentMs + 150, tsSec: 0);
      a.set(wake, sentMs + 151, sentAtMs: sentMs);
      expect(a.confirmed, isTrue);
    });
  });

  group('AppState: the band answers the SET after its event 56', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      LocalDb.dbName = 'openstrap_alarm_56_before_reply_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });
    tearDownAll(() async {
      await LocalDb.close();
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });
    final originalSink = NotificationCenter.instance.presentSink;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      NotificationCenter.instance.presentSink =
          (NotificationEvent e, {bool allowPermissionPrompt = true}) async =>
              true;
    });
    tearDown(() => NotificationCenter.instance.presentSink = originalSink);

    ({AppState app, _EventFirstEngine engine}) rig() {
      final engine = _EventFirstEngine();
      final app = AppState.forTesting(engine: engine);
      engine.app = app;
      app.device.connection = 'connected';
      addTearDown(() async {
        // Let the fire-and-forget tails of the arm land before dispose.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        app.dispose();
      });
      return (app: app, engine: engine);
    }

    test('setAlarm: confirmed at once, not pending, persisted as confirmed',
        () async {
      final r = rig();
      final when = DateTime.now().add(const Duration(hours: 8));

      await r.app.setAlarm(when);

      expect(r.engine.armed, hasLength(1));
      expect(r.app.alarmEpoch, when.millisecondsSinceEpoch ~/ 1000);
      expect(r.app.alarmConfirmed, isTrue);
      expect(r.app.alarmPending, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('alarm_epoch_confirmed'), isTrue);
      // No pending-warning state is left behind for a relaunch to act on.
      expect(prefs.getStringList('alarm_latch_alert'), isNull);
    });

    test('a schedule save: confirmed at once as well', () async {
      final r = rig();

      expect(await r.app.setScheduleDay(weekday: 2, enabled: true), isTrue);

      expect(r.engine.armed, hasLength(1));
      expect(r.app.alarmConfirmed, isTrue);
      expect(r.app.alarmPending, isFalse);
    });

    test('no 56 before the reply: the arm waits for it, as before', () async {
      final r = rig();
      r.engine.eventFirst = false;

      await r.app.setAlarm(DateTime.now().add(const Duration(hours: 8)));

      expect(r.app.alarmConfirmed, isFalse);
      expect(r.app.alarmPending, isTrue);
      r.app.debugHandleAlarmEvent(56, bodyVerified: false);
      expect(r.app.alarmConfirmed, isTrue);
    });

    test('a 56 from the clock bootstrap, before the SET write, does not '
        'confirm', () async {
      final r = rig();
      r.engine.eventBeforeWrite = true;

      await r.app.setAlarm(DateTime.now().add(const Duration(hours: 8)));

      expect(r.app.alarmConfirmed, isFalse);
      expect(r.app.alarmPending, isTrue);
    });

    test('a replayed 56 during the write does not confirm the new arm',
        () async {
      final r = rig();
      r.engine.eventTsSec =
          DateTime.now().millisecondsSinceEpoch ~/ 1000 - 600;

      await r.app.setAlarm(DateTime.now().add(const Duration(hours: 8)));

      expect(r.app.alarmConfirmed, isFalse);
      expect(r.app.alarmPending, isTrue);
    });
  });
}

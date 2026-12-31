// Sync area: the ways a sync is started over a live link
// (forceResync, foregroundCatchUp, syncNow, the burst loop they share), the
// single-flight rule, and what each leaves behind: the derive trigger, the data
// edge, the log and the notify count. Through AppState with a [SyncFakeEngine].
//
// IosBgTask.foregroundPull is assigned only by the real AppState constructor
// (forTesting does not), so that hook is only checked to be unwired here.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_state.dart' show AlarmConfirmation;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/state/sync_controller.dart';
import 'package:openstrap_edge/sync/ios_bg_task.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/app_state_sync_harness.dart';

const _db = 'app_state_sync_triggers.db';

bool _logged(SyncRig rig, String text) =>
    rig.app.logLines.any((l) => l.contains(text));

/// A connected, drained foreground session with a clean slate behind it.
Future<void> _open(SyncRig rig) async {
  await rig.openAndSettle();
  await rig.clearJobs();
  rig.engine.events.clear();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => deriveDbSetUp(_db));
  tearDown(() => deriveDbTearDown(_db));

  test('forTesting leaves the BGTask hook unwired', () {
    expect(IosBgTask.foregroundPull, isNull);
  });

  group('forceResync', () {
    test('with no link it does nothing at all', syncCase((rig, timers) async {
      final ticks = TickCounter(rig.app);
      await rig.app.forceResync();
      expect(rig.engine.events, isEmpty);
      expect(ticks.ticks, 0);
      expect(await rig.jobTypes(), isEmpty);
      ticks.stop();
    }));

    test('over a live link: a KICKED offload (history request, then the '
        'drain), then a light derive and a notify', syncCase((rig, timers) async {
      await _open(rig);
      final ticks = TickCounter(rig.app);
      await rig.app.forceResync();
      expect(rig.engine.events, ['requestHistorySync', 'runSync:180']);
      await rig.jobQueued('derive_light');
      await rig.settleDerive(const Duration(seconds: 8));
      await rig.quiesce();
      expect(await rig.jobTypes(), ['derive_light']);
      expect(ticks.ticks, 4,
          reason: 'the completed drain, its own notify and two from the '
              'scheduler queueing the job');
      ticks.stop();
    }));

    test('a drain that moved nothing still asks for the light derive',
        syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.syncScript.add(SyncReport(0, 0, false));
      await rig.app.forceResync();
      await rig.jobQueued('derive_light');
    }));

    test('it waits out a burst already in flight, then runs its own',
        syncCase((rig, timers) async {
      rig.engine.syncGate = Completer<void>();
      await rig.app.openSession();
      await rig.waitFor(() => rig.engine.count('runSync') == 1);
      rig.engine.events.clear();
      var done = false;
      final resync = rig.app.forceResync().then((_) => done = true);
      await rig.quiesce();
      expect(rig.engine.count('requestHistorySync'), 0);
      expect(done, isFalse);
      rig.engine.syncGate!.complete();
      await resync;
      expect(rig.engine.count('requestHistorySync'), 1);
      expect(rig.engine.count('runSync'), 1, reason: 'its own, after the first one finished');
      await rig.quiesce();
    }));

    test('a failure is logged, never thrown, and the single-flight latch is '
        'clear for the next call', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.requestSyncThrows = StateError('no link');
      final ticks = TickCounter(rig.app);
      await rig.app.forceResync();
      expect(_logged(rig, 'Resync failed: Bad state: no link'), isTrue);
      expect(ticks.ticks, 0);
      await rig.quiesce();
      expect(await rig.jobTypes(), isEmpty);
      rig.engine.requestSyncThrows = null;
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), 1);
      ticks.stop();
    }));

    test('if the burst it waits on fails, that failure is its own: logged as '
        'a failed resync, with no offload of its own and no light derive',
        syncCase((rig, timers) async {
      rig.engine.syncGate = Completer<void>();
      rig.engine.syncScript.add(StateError('first burst failed'));
      await rig.app.openSession();
      await rig.waitFor(() => rig.engine.count('runSync') == 1);
      final resync = rig.app.forceResync();
      rig.engine.syncGate!.complete();
      await resync;
      expect(_logged(rig, 'Resync failed: Bad state: first burst failed'), isTrue);
      await rig.waitFor(() => _logged(rig, 'Background sync burst failed: Bad state: first burst failed'));
      await rig.quiesce();
      expect(rig.engine.count('requestHistorySync'), 0);
      expect(rig.engine.count('runSync'), 1);
      expect(await rig.jobTypes(), isEmpty);
    }));
  });

  group('foregroundCatchUp', () {
    test('with no link it does nothing', syncCase((rig, timers) async {
      await rig.app.foregroundCatchUp();
      expect(rig.engine.events, isEmpty);
    }));

    test('a granted catch-up JOINS the offload (no history request) and '
        'queues a light derive when records came', syncCase((rig, timers) async {
      await _open(rig);
      final ticks = TickCounter(rig.app);
      await rig.app.foregroundCatchUp();
      expect(rig.engine.events, ['requestForegroundSync', 'runSync:180']);
      expect(_logged(rig, 'Foreground catch-up: 3 records pulled.'), isTrue);
      await rig.jobQueued('derive_light');
      await rig.settleDerive(const Duration(seconds: 8));
      await rig.quiesce();
      expect(ticks.ticks, 4,
          reason: 'the completed drain, its own notify and two from the '
              'scheduler queueing the job');
      ticks.stop();
    }));

    test('a catch-up that brought nothing queues nothing and only '
        'notifies that the drain completed',
        syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.syncScript.add(SyncReport(0, 1, true));
      final ticks = TickCounter(rig.app);
      await rig.app.foregroundCatchUp();
      await rig.quiesce();
      expect(await rig.jobTypes(), isEmpty);
      expect(ticks.ticks, 1);
      expect(_logged(rig, 'Foreground catch-up: 0 records pulled.'), isTrue);
      ticks.stop();
    }));

    test('an alarm a background sync armed and the band never confirmed is '
        'sent once more', syncCase((rig, timers) async {
      const alarm = AlarmItem(
        id: 'unconfirmed',
        hour: 7,
        minute: 0,
        weekdaysMask: kAlarmEveryDayMask,
        enabled: true,
      );
      await _open(rig);
      final epoch = nextAlarmHit([alarm], DateTime.now())!
              .at
              .millisecondsSinceEpoch ~/
          1000;
      await LocalDb.upsertAlarm(alarm.toRow());
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('alarm_epoch', epoch);
      await prefs.setInt('alarm_set_at_ms', 0);
      await prefs.setBool('alarm_epoch_confirmed', false);

      await rig.app.foregroundCatchUp();
      expect(rig.engine.count('armAlarm'), 0, reason: 'already armed');
      timers
          .activeOneShot(alarmGraceTimerDelay(AlarmConfirmation.kDefaultGraceMs,
              retryLeft: true))
          .single
          .fire();
      await rig.waitFor(() => rig.engine.count('armAlarm') > 0);
      expect(rig.engine.only('armAlarm'), ['armAlarm:$epoch']);
      await rig.waitFor(() => rig.app.alarmConfirmed);
    }));

    test('floored by the engine (90 s): asked, nothing else', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.foregroundSyncAllowed = false;
      await rig.app.foregroundCatchUp();
      expect(rig.engine.events, ['requestForegroundSync']);
    }));

    test('a burst already in flight: it does not even ask the engine',
        syncCase((rig, timers) async {
      rig.engine.syncGate = Completer<void>();
      await rig.app.openSession();
      await rig.waitFor(() => rig.engine.count('runSync') == 1);
      rig.engine.events.clear();
      await rig.app.foregroundCatchUp();
      expect(rig.engine.events, isEmpty);
    }));

    test('a stale link is torn down instead (which re-arms the reconnect '
        'through the disconnect edge)', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.liveArmed = true;
      rig.engine.quiet = const Duration(seconds: 31);
      await rig.app.foregroundCatchUp();
      expect(rig.engine.count('disconnect'), 1);
      expect(rig.engine.count('requestForegroundSync'), 0);
      await rig.waitFor(() => rig.engine.count('markReconnecting') >= 1);
      await rig.quiesce();
    }));

    test('a failing drain is logged', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.syncScript.add(StateError('burst failed'));
      await rig.app.foregroundCatchUp();
      expect(_logged(rig, 'Foreground catch-up sync failed: Bad state: burst failed'), isTrue);
      expect(await rig.jobTypes(), isEmpty);
    }));
  });

  group('the burst loop (every trigger shares it)', () {
    test('no batch acknowledged: one session and out', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.syncScript.add(SyncReport(0, 0, false));
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), 1);
      expect(_logged(rig, 'Backfill stop — no batch ACKs; trim did not advance.'), isTrue);
    }));

    test('complete with no backlog: out after one session',
        syncCase((rig, timers) async {
      await _open(rig);
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), 1);
      expect(_logged(rig, 'Backfill stop — history complete acknowledged by strap.'), isTrue);
    }));

    test('a frontier that did not move with nothing behind it ends the loop',
        syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.syncScript.add(SyncReport(2, 1, false));
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), 1);
      expect(_logged(rig, 'Backfill stop — frontier did not advance and no backlog remains'), isTrue);
    }));

    test('while the frontier advances and the strap still reports newer data, '
        'it continues: a history request before EVERY session, the data edge '
        'follows the frontier and each advance notifies',
        syncCase((rig, timers) async {
      await _open(rig);
      const newest = 1800000000;
      rig.engine.newestTs = newest;
      var n = 0;
      rig.engine.onRunSync = () async {
        n++;
        await LocalDb.setCursor('rec_ts_hw', '${newest - 1000 + n * 300}');
      };
      rig.engine.syncScript.addAll([
        SyncReport(5, 1, false),
        SyncReport(5, 1, false),
        SyncReport(5, 1, true),
      ]);
      final ticks = TickCounter(rig.app);
      await rig.app.forceResync();
      expect(rig.engine.events.where((e) => e.startsWith('request') || e.startsWith('runSync')).toList(), [
        'requestHistorySync', 'runSync:180',
        'requestHistorySync', 'runSync:180',
        'requestHistorySync', 'runSync:180',
      ]);
      expect(rig.app.lastRecordAt,
          DateTime.fromMillisecondsSinceEpoch((newest - 1000 + 3 * 300) * 1000));
      expect(_logged(rig, 'Backfill continuation 1/20 — frontier still behind strap newest'), isTrue);
      await rig.quiesce();
      expect(ticks.ticks, greaterThanOrEqualTo(4), reason: 'three advances plus the final notify');
      ticks.stop();
    }));

    test('a frontier stuck on a stale-timestamp block with a backlog behind '
        'it is drained THROUGH, bounded at 20 sessions',
        syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.newestTs = 1800000000;
      await LocalDb.setCursor('rec_ts_hw', '1700000000');
      rig.engine.syncScript.addAll([for (var i = 0; i < 30; i++) SyncReport(1, 1, false)]);
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), 20);
      expect(_logged(rig, 'Backfill continuation 1/20 — frontier stuck on a stale-timestamp block'), isTrue);
      await rig.quiesce();
    }));

    test('a task that hit its terminal is not waited on again, even while '
        'the claim is still held', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.offloading = true;
      rig.engine.syncScript.addAll(
          [for (var i = 0; i < 5; i++) SyncReport(0, 0, false, ended: true)]);
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), 1);
      expect(_logged(rig, 'Backfill stop — no batch ACKs; trim did not advance.'), isTrue);
    }));

    test('batches with no records behind a stuck frontier end the loop',
        syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.newestTs = 1800000000;
      await LocalDb.setCursor('rec_ts_hw', '1700000000');
      rig.engine.syncScript.addAll([for (var i = 0; i < 5; i++) SyncReport(0, 1, true)]);
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), 1);
      expect(_logged(rig, 'Backfill stop — batches carried no records'), isTrue);
      await rig.quiesce();
    }));

    test('gate-dropped batches behind a stuck frontier keep draining',
        syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.newestTs = 1800000000;
      await LocalDb.setCursor('rec_ts_hw', '1700000000');
      rig.engine.onRunSync = () async => rig.engine.gateDrops += 50;
      rig.engine.syncScript.addAll([for (var i = 0; i < 3; i++) SyncReport(0, 1, true)]);
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), greaterThan(1));
      expect(_logged(rig, 'Backfill stop — batches carried no records'), isFalse);
      await rig.quiesce();
    }));

    test('a terminal Stuck connection runs no session at all',
        syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.stuck = true;
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), 0);
      expect(_logged(rig, 'Backfill stop — history is terminal (Stuck) for this connection'), isTrue);
    }));

    test('the data edge never moves backwards', syncCase((rig, timers) async {
      await _open(rig);
      await LocalDb.setCursor('rec_ts_hw', '1750000500');
      rig.engine.onRunSync = () async {};
      await rig.app.forceResync();
      expect(rig.app.lastRecordAt,
          DateTime.fromMillisecondsSinceEpoch(1750000500 * 1000));
      await LocalDb.setCursor('rec_ts_hw', '1750000100');
      await rig.app.forceResync();
      expect(rig.app.lastRecordAt,
          DateTime.fromMillisecondsSinceEpoch(1750000500 * 1000));
      await rig.quiesce();
    }));

    test('the link dropping mid-loop ends it with the last report',
        syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.newestTs = 1800000000;
      rig.engine.onRunSync = () async => rig.engine.link = false;
      rig.engine.syncScript.addAll([SyncReport(1, 1, false), SyncReport(1, 1, false)]);
      await rig.app.forceResync();
      expect(rig.engine.count('runSync'), 1);
      await rig.quiesce();
    }));
  });

  group('syncNow', () {
    Future<void> finishSave(SyncRig rig, SyncTimers timers) async {
      await rig.jobQueued('derive_heavy');
      await rig.settleDerive();
      timers.activeOneShot(const Duration(seconds: 2)).single.fire();
    }

    test('over a live link in the foreground: the engine\'s floored pull, '
        'then a light derive mark and the heavy request on top (one heavy '
        'job queued)', syncCase((rig, timers) async {
      await _open(rig);
      final sync = rig.app.syncNow();
      await finishSave(rig, timers);
      await sync;
      expect(rig.engine.events, ['requestForegroundSync', 'runSync:180']);
      expect(await rig.jobTypes(), isEmpty);
      expect(rig.passes, [true]);
    }));

    test('the pull is refused by the engine: asked, no drain, and the heavy '
        'derive is still requested', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.foregroundSyncAllowed = false;
      final sync = rig.app.syncNow();
      await finishSave(rig, timers);
      await expectLater(sync, throwsA(isA<ManualSyncRefused>()));
      expect(rig.engine.events, ['requestForegroundSync']);
    }));

    test('a pull refused because the engine is already transferring joins '
        'that transfer', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.foregroundSyncAllowed = false;
      rig.engine.offloading = true;
      final sync = rig.app.syncNow();
      await finishSave(rig, timers);
      await sync;
      expect(rig.engine.events, ['requestForegroundSync', 'runSync:180']);
    }));

    for (final batches in [0, 1]) {
      test('the band says complete with $batches empty batches while its newest '
          'timestamp is ahead: the sync succeeded', syncCase((rig, timers) async {
        await _open(rig);
        rig.engine.newestTs = 1800000000;
        await LocalDb.setCursor('rec_ts_hw', '1700000000');
        rig.engine.syncScript.add(SyncReport(0, batches, true));
        final sync = rig.app.syncNow();
        await finishSave(rig, timers);
        await sync;
        expect(rig.engine.count('runSync'), 1);
      }));
    }

    test('a refused follow-up request while the band is still ahead is not a '
        'finished sync', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.newestTs = 1800000000;
      await LocalDb.setCursor('rec_ts_hw', '1700000000');
      rig.engine.onRunSync = () => LocalDb.setCursor('rec_ts_hw', '1700000500');
      // The second report is the first task's COMPLETE: no request went out.
      rig.engine.offloading = false;
      rig.engine.syncScript
          .addAll([SyncReport(5, 1, true), SyncReport(0, 0, true)]);
      final sync = rig.app.syncNow();
      await finishSave(rig, timers);
      await expectLater(sync, throwsA(isA<ManualSyncIncomplete>()));
      expect(rig.engine.count('runSync'), 2);
    }));

    test('a burst already in flight is awaited, not joined by a second pull: '
        'the engine is not asked and the heavy derive follows',
        syncCase((rig, timers) async {
      rig.engine.syncGate = Completer<void>();
      await rig.app.openSession();
      await rig.waitFor(() => rig.engine.count('runSync') == 1);
      rig.engine.events.clear();
      var done = false;
      final sync = rig.app.syncNow().then((_) => done = true);
      await rig.quiesce();
      expect(done, isFalse);
      expect(rig.engine.events, isEmpty);
      rig.engine.syncGate!.complete();
      await finishSave(rig, timers);
      await sync;
      // The opener refreshes the wake window before the save completes.
      expect(rig.engine.events, ['prompt:false']);
    }));

    test('a failure is logged, reported, and the heavy derive is still '
        'requested', syncCase((rig, timers) async {
      await _open(rig);
      rig.engine.syncScript.add(StateError('burst failed'));
      final sync = rig.app.syncNow();
      await finishSave(rig, timers);
      await expectLater(sync, throwsStateError);
      expect(_logged(rig, 'Sync failed: Bad state: burst failed'), isTrue);
    }));

    test('with the link down it is openSession: connect, join the burst it '
        'starts, no pull of its own and one saved calculation',
        syncCase((rig, timers) async {
      final sync = rig.app.syncNow();
      await finishSave(rig, timers);
      await sync;
      expect(rig.engine.count('connect'), 1);
      expect(rig.engine.count('requestForegroundSync'), 0);
      expect(rig.engine.count('requestHistorySync'), 0);
      await rig.waitFor(() => rig.engine.count('runSync') == 1);
      await rig.quiesce();
    }));

    test('backgrounded it is openSession too, even over a live link: the '
        'foreground reclaim and one pull', syncCase((rig, timers) async {
      await _open(rig);
      await rig.app.pauseForBackground();
      rig.engine.events.clear();
      final sync = rig.app.syncNow();
      await finishSave(rig, timers);
      await sync;
      expect(rig.engine.events.first, 'setBackground:false');
      expect(rig.app.debugLiveOwners.foreground, isTrue);
      expect(rig.engine.count('requestForegroundSync'), 1);
      await rig.quiesce();
    }));
  });
}

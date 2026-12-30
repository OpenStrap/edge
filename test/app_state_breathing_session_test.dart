// The guided-breathing session and its quiet windows through AppState: start /
// stop / window transitions, the frame buffer (only R-R-bearing frames, only
// while a session or window is open, capped at 8000), the 20 s coherence
// recompute, the Live Activity, history, the cues over the band, and the
// notify counts.
//
// The buffer is private; what it holds is read through what the recompute
// hands the repo. A session shorter than 60 s is never banked (a wall-clock
// rule, so the banked path has its own file: app_state_breathing_banked_test.dart).

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/stress/breath_phases.dart';

import 'support/app_state_workout_harness.dart';

const _db = 'app_state_workout_breathing.db';

String _hr28() => hr28Frame(1);
String _r10() => r10Frame(2);
String _r21() => r21Frame(3);
String _imu33() => imu33Frame(4);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late PlatformSpies spies;
  setUp(() async {
    BleEngine.resetBandClaimForTest();
    await workoutDbSetUp(_db);
    spies = PlatformSpies();
  });
  tearDown(() async {
    // Fire-and-forget device-row writes of the fake link settle first.
    await settleMs(300);
    spies.dispose();
    BleEngine.resetBandClaimForTest();
    await workoutDbTearDown(_db);
  });

  Future<AppState> connected({BreathRepo? repo}) async {
    final app = AppState.forTesting();
    app.device.connection = 'connected';
    if (repo != null) app.repo = repo;
    return app;
  }

  void feed(AppState app, String hex, int pt, [int n = 1]) {
    for (var i = 0; i < n; i++) {
      app.debugOnLiveFrame(pt, hex, 1790000000 + i);
    }
  }

  group('session start / stop', () {
    test('without a band: an error, one notify, nothing started', () async {
      final app = AppState.forTesting();
      final ticks = TickCounter(app);
      await app.startBreathingSession();
      expect(app.breathingActive, isFalse);
      expect(app.breathingError, 'Connect your band first.');
      expect(app.breathingStartedAt, isNull);
      expect(ticks.ticks, 1);
      expect(spies.breathingActivity, isEmpty);
      ticks.stop();
      await finish(app);
    });

    test('a refused start drops the previous result', () async {
      final app = AppState.forTesting();
      app.breathingResult = {'ok': true, 'score': 72.0};
      final box = kBreathPatternsByKey['box']!;
      await app.startBreathingSession(pattern: box);
      expect(app.breathingResult, isNull);
      expect(app.breathingPattern, same(box));
      await finish(app);
    });

    test('a window without a band is the same refusal', () async {
      final app = AppState.forTesting();
      final ticks = TickCounter(app);
      await app.openBreathingWindow();
      expect(app.breathingWindowOpen, isFalse);
      expect(app.breathingError, 'Connect your band first.');
      expect(ticks.ticks, 1);
      ticks.stop();
      await finish(app);
    });

    test('start: active, pattern and target held, result and error cleared, '
        'one notify, Live Activity started with "calibrating"', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = await connected();
        app.breathingError = 'old error';
        app.breathingResult = {'ok': true, 'score': 1.0};
        final ticks = TickCounter(app);
        final before = DateTime.now();
        final box = kBreathPatternsByKey['box']!;
        await app.startBreathingSession(
            pattern: box, target: const Duration(minutes: 5));
        expect(app.breathingActive, isTrue);
        expect(app.breathingPattern, same(box));
        expect(app.breathingTarget, const Duration(minutes: 5));
        expect(app.breathingResult, isNull);
        expect(app.breathingError, isNull);
        expect(app.breathingStartedAt!.isBefore(before), isFalse);
        expect(ticks.ticks, 1);
        expect(spies.breathingMethods, ['start']);
        expect((spies.breathingActivity.single.args as Map)['coherenceScore'],
            -1.0);
        expect(probe.active(kBreathRecompute), hasLength(1));
        ticks.stop();
        await finish(app);
      });
    });

    test('with no pattern given the last pattern is kept (it starts as the '
        'first one)', () async {
      final app = await connected();
      expect(app.breathingPattern, same(kBreathPatterns.first));
      await app.startBreathingSession();
      expect(app.breathingPattern, same(kBreathPatterns.first));
      await app.stopBreathingSession();
      final box = kBreathPatternsByKey['box']!;
      await app.startBreathingSession(pattern: box);
      await app.stopBreathingSession();
      await app.startBreathingSession();
      expect(app.breathingPattern, same(box),
          reason: 'sticky across sessions');
      await finish(app);
    });

    test('a second start while active is a no-op', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = await connected();
        await app.startBreathingSession(target: const Duration(minutes: 2));
        final startedAt = app.breathingStartedAt;
        final ticks = TickCounter(app);
        await app.startBreathingSession(target: const Duration(minutes: 9));
        expect(app.breathingStartedAt, startedAt);
        expect(app.breathingTarget, const Duration(minutes: 2));
        expect(ticks.ticks, 0);
        expect(spies.breathingMethods, ['start']);
        // The coherence recompute and the lock screen stop poll, once each.
        expect(probe.active(kBreathRecompute), hasLength(1));
        expect(probe.active(kTick), hasLength(1));
        expect(probe.periodics, hasLength(2));
        ticks.stop();
        await finish(app);
      });
    });

    test('stop under a minute: ended and cleared, one notify, Live Activity '
        'ended, and NOT banked', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = await connected();
        await app.startBreathingSession(target: const Duration(minutes: 3));
        final ticks = TickCounter(app);
        await app.stopBreathingSession();
        expect(app.breathingActive, isFalse);
        expect(app.breathingStartedAt, isNull);
        expect(app.breathingTarget, isNull);
        expect(probe.active(kBreathRecompute), isEmpty);
        expect(ticks.ticks, 1);
        expect(spies.breathingMethods, ['start', 'end']);
        expect(await app.breathingHistory(), isEmpty,
            reason: 'shorter than a minute is not a session');
        ticks.stop();
        await finish(app);
      });
    });

    test('stop with nothing active is a no-op', () async {
      final app = AppState.forTesting();
      final ticks = TickCounter(app);
      await app.stopBreathingSession();
      expect(ticks.ticks, 0);
      expect(spies.breathingActivity, isEmpty);
      ticks.stop();
      await finish(app);
    });

    test('the last result survives stop (the screen shows it after the end)',
        () async {
      final app = await connected(repo: BreathRepo());
      await app.startBreathingSession();
      app.breathingResult = {'ok': true, 'score': 55.0};
      await app.stopBreathingSession();
      expect(app.breathingResult, {'ok': true, 'score': 55.0});
      await app.startBreathingSession();
      expect(app.breathingResult, isNull, reason: 'cleared by the next start');
      await finish(app);
    });
  });

  group('the quiet window', () {
    test('open: flag set, error and buffer reset, one notify; a repeat is a '
        'no-op', () async {
      final app = await connected();
      final ticks = TickCounter(app);
      await app.openBreathingWindow();
      expect(app.breathingWindowOpen, isTrue);
      expect(ticks.ticks, 1);
      await app.openBreathingWindow();
      expect(ticks.ticks, 1);
      ticks.stop();
      await finish(app);
    });

    test('a window cannot open while a session is active', () async {
      final app = await connected();
      await app.startBreathingSession();
      final ticks = TickCounter(app);
      await app.openBreathingWindow();
      expect(app.breathingWindowOpen, isFalse);
      expect(ticks.ticks, 0);
      ticks.stop();
      await finish(app);
    });

    test('close: flag cleared, one notify; closing with none open is a no-op',
        () async {
      final app = await connected();
      await app.closeBreathingWindow();
      await app.openBreathingWindow();
      final ticks = TickCounter(app);
      await app.closeBreathingWindow();
      expect(app.breathingWindowOpen, isFalse);
      expect(ticks.ticks, 1);
      await app.closeBreathingWindow();
      expect(ticks.ticks, 1);
      ticks.stop();
      await finish(app);
    });

    test('stop with a window open keeps the window open and notifies once',
        () async {
      final app = await connected();
      await app.openBreathingWindow();
      await app.startBreathingSession();
      final ticks = TickCounter(app);
      await app.stopBreathingSession();
      expect(app.breathingActive, isFalse);
      expect(app.breathingWindowOpen, isTrue);
      expect(ticks.ticks, 1);
      ticks.stop();
      await finish(app);
    });
  });

  group('the frame buffer (read through what the recompute hands the repo)',
      () {
    test('only R-R-bearing frames are kept: 0x28 and an R10 0x2B; not a '
        'rev-21 IMU 0x2B, not 0x33', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final repo = BreathRepo();
        final app = await connected(repo: repo);
        await app.startBreathingSession();
        feed(app, _hr28(), 0x28);
        feed(app, _r10(), 0x2B);
        feed(app, _r21(), 0x2B);
        feed(app, _imu33(), 0x33);
        probe.active(kBreathRecompute).single.fire();
        await settleMs(50);
        expect(repo.coherenceCalls, hasLength(1));
        expect(repo.coherenceCalls.single.frames, [_hr28(), _r10()]);
        await finish(app);
      });
    });

    test('frames outside a session or window are not buffered, and an empty '
        'buffer is not handed to the repo', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final repo = BreathRepo();
        final app = await connected(repo: repo);
        feed(app, _hr28(), 0x28, 3); // nobody listening
        await app.startBreathingSession();
        probe.active(kBreathRecompute).single.fire();
        await settleMs(50);
        expect(repo.coherenceCalls, isEmpty,
            reason: 'an empty buffer is not handed over');
        feed(app, _hr28(), 0x28, 2);
        probe.active(kBreathRecompute).single.fire();
        await settleMs(50);
        expect(repo.coherenceCalls.single.frames, hasLength(2));
        await finish(app);
      });
    });

    test('a window buffers too, and a session that starts inside it clears '
        'the buffer (the window\'s frames become the pre window)', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final repo = BreathRepo();
        final app = await connected(repo: repo);
        await app.openBreathingWindow();
        feed(app, _hr28(), 0x28, 4);
        await app.startBreathingSession();
        feed(app, _hr28(), 0x28, 1);
        probe.active(kBreathRecompute).single.fire();
        await settleMs(50);
        expect(repo.coherenceCalls.single.frames, hasLength(1));
        await finish(app);
      });
    });

    test('the buffer stops growing at 8000 frames', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final repo = BreathRepo();
        final app = await connected(repo: repo);
        await app.startBreathingSession();
        feed(app, _hr28(), 0x28, 8005);
        probe.active(kBreathRecompute).single.fire();
        await settleMs(100);
        expect(repo.coherenceCalls.single.frames, hasLength(8000));
        await finish(app);
      });
    });

    test('feeding frames never notifies (the buffer is not UI state)',
        () async {
      final app = await connected();
      await app.startBreathingSession();
      final ticks = TickCounter(app);
      feed(app, _hr28(), 0x28, 20);
      expect(ticks.ticks, 0);
      ticks.stop();
      await finish(app);
    });
  });

  group('the 20 s recompute', () {
    test('hands the repo the frames so far and the pattern\'s own paced '
        'frequency, stores the answer, notifies once and pushes the score',
        () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final repo = BreathRepo();
        final app = await connected(repo: repo);
        final box = kBreathPatternsByKey['box']!;
        await app.startBreathingSession(pattern: box);
        feed(app, _hr28(), 0x28, 3);
        final ticks = TickCounter(app);
        probe.active(kBreathRecompute).single.fire();
        await until(() => spies.breathingMethods.length >= 2);
        expect(repo.coherenceCalls.single.pacedHz, box.pacedHz);
        expect(app.breathingResult, repo.result);
        expect(ticks.ticks, 1);
        expect(spies.breathingMethods, ['start', 'update']);
        expect((spies.breathingActivity.last.args as Map)['coherenceScore'],
            72.0);
        // The FULL series so far, not a window: a second fire sees more.
        feed(app, _hr28(), 0x28, 2);
        probe.active(kBreathRecompute).single.fire();
        await settleMs(50);
        expect(repo.coherenceCalls.last.frames, hasLength(5));
        ticks.stop();
        await finish(app);
      });
    });

    test('a not-ok answer is shown, and pushes "calibrating" (-1), never a '
        'made-up score', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final repo = BreathRepo()..result = {'ok': false, 'note': 'too few'};
        final app = await connected(repo: repo);
        await app.startBreathingSession();
        feed(app, _hr28(), 0x28);
        probe.active(kBreathRecompute).single.fire();
        await until(() => spies.breathingMethods.length >= 2);
        expect(app.breathingResult, {'ok': false, 'note': 'too few'});
        expect((spies.breathingActivity.last.args as Map)['coherenceScore'],
            -1.0);
        await finish(app);
      });
    });

    test('a repo that throws keeps the last good result and does not notify',
        () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final repo = BreathRepo();
        final app = await connected(repo: repo);
        await app.startBreathingSession();
        feed(app, _hr28(), 0x28);
        probe.active(kBreathRecompute).single.fire();
        await settleMs(50);
        final good = app.breathingResult;
        repo.throwsOnCoherence = StateError('boom');
        final ticks = TickCounter(app);
        probe.active(kBreathRecompute).single.fire();
        await settleMs(50);
        expect(app.breathingResult, good);
        expect(ticks.ticks, 0);
        ticks.stop();
        await finish(app);
      });
    });

    test('an answer that lands after the session ended is dropped', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final repo = BreathRepo()..gate = Completer<void>();
        final app = await connected(repo: repo);
        await app.startBreathingSession();
        feed(app, _hr28(), 0x28);
        probe.active(kBreathRecompute).single.fire();
        await settleMs(30);
        expect(repo.coherenceCalls, hasLength(1));
        await app.stopBreathingSession();
        final updates =
            spies.breathingMethods.where((m) => m == 'update').length;
        final ticks = TickCounter(app);
        repo.gate!.complete();
        await settleMs(50);
        expect(app.breathingResult, isNull);
        expect(ticks.ticks, 0);
        expect(spies.breathingMethods.where((m) => m == 'update').length, updates);
        ticks.stop();
        await finish(app);
      });
    });

    test('with no repo the timer fires and nothing happens', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = await connected();
        await app.startBreathingSession();
        feed(app, _hr28(), 0x28);
        final ticks = TickCounter(app);
        probe.active(kBreathRecompute).single.fire();
        await settleMs(30);
        expect(app.breathingResult, isNull);
        expect(ticks.ticks, 0);
        ticks.stop();
        await finish(app);
      });
    });

    test('a start after a stop arms a fresh timer; the old one stays '
        'cancelled', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = await connected();
        await app.startBreathingSession();
        final first = probe.active(kBreathRecompute).single;
        await app.stopBreathingSession();
        expect(first.cancelled, isTrue);
        await app.startBreathingSession();
        final live = probe.active(kBreathRecompute);
        expect(live, hasLength(1));
        expect(identical(live.single, first), isFalse);
        await finish(app);
      });
    });
  });

  group('history and Live Activity flags', () {
    test('breathingHistory reads the stored sessions newest first, with a '
        'limit', () async {
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      for (var i = 1; i <= 3; i++) {
        await LocalDb.putBreathingSession(
            startedAt: i * 1000,
            endedAt: i * 1000 + 90000,
            pattern: 'box',
            seconds: 90);
      }
      final all = await app.breathingHistory();
      expect([for (final r in all) r['started_at']], [3000, 2000, 1000]);
      final one = await app.breathingHistory(limit: 1);
      expect(one.single['started_at'], 3000);
    });

    test('the Live Activity "end" flag stops a session AND closes its '
        'window, and is consumed', () async {
      final app = await connected();
      await app.openBreathingWindow();
      await app.startBreathingSession();
      spies.widgetFlags['end_breathing_session'] = true;
      await app.maybeStopBreathingFromLiveActivity();
      expect(app.breathingActive, isFalse);
      expect(app.breathingWindowOpen, isFalse);
      expect(spies.widgetFlags['end_breathing_session'], false);
      await finish(app);
    });

    test('a second ask during the read waits for the stop', () async {
      final app = await connected();
      await app.startBreathingSession();
      spies.widgetFlags['end_breathing_session'] = true;
      final first = app.maybeStopBreathingFromLiveActivity();
      await app.maybeStopBreathingFromLiveActivity();
      expect(app.breathingActive, isFalse);
      await first;
      await finish(app);
    });

    test('with the flag unset nothing is touched (the window stays)',
        () async {
      final app = await connected();
      await app.openBreathingWindow();
      await app.startBreathingSession();
      await app.maybeStopBreathingFromLiveActivity();
      expect(app.breathingActive, isTrue);
      expect(app.breathingWindowOpen, isTrue);
      await finish(app);
    });

    test('a set flag with nothing running is consumed and does nothing',
        () async {
      final app = AppState.forTesting();
      spies.widgetFlags['end_breathing_session'] = true;
      final ticks = TickCounter(app);
      await app.maybeStopBreathingFromLiveActivity();
      expect(spies.widgetFlags['end_breathing_session'], false);
      expect(ticks.ticks, 0);
      ticks.stop();
      await finish(app);
    });

    test('the workout Live Activity flag stops the workout; a flag with no '
        'workout is consumed and the NEXT workout is not ended by it',
        () async {
      final app = AppState.forTesting();
      spies.widgetFlags['end_session'] = true;
      await app.maybeFinishFromLiveActivity();
      expect(spies.widgetFlags['end_session'], false);
      app.startWorkout(workoutId: 'w4-la1', type: 'strength');
      backdate(app, const Duration(minutes: 2));
      await app.maybeFinishFromLiveActivity();
      expect(app.activeWorkout, isNotNull, reason: 'the stale tap was spent');
      spies.widgetFlags['end_session'] = true;
      await app.maybeFinishFromLiveActivity();
      expect(app.activeWorkout, isNull);
      expect((await sessionRow('w4-la1'))!['status'], 'done');
      await finish(app);
    });

    test('the lock-screen Finish ends a backgrounded workout from the tick, '
        'without waiting for the app to be opened', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-la2', type: 'strength');
      backdate(app, const Duration(minutes: 2));
      app.debugTickWorkout();
      await settleMs(50);
      expect(app.activeWorkout, isNotNull);
      spies.widgetFlags['end_session'] = true;
      app.debugTickWorkout();
      for (var i = 0; i < 100 && app.activeWorkout != null; i++) {
        await settleMs(20);
      }
      expect(app.activeWorkout, isNull);
      expect(spies.widgetFlags['end_session'], false);
      expect((await sessionRow('w4-la2'))!['status'], 'done');
      await finish(app);
    });

    test('a Finish tapped before a relaunch ends the session the relaunch '
        'brings back, even when the resume lands mid-reconcile', () async {
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await LocalDb.putSession({
        'id': 'w4-la3',
        'start_ts': nowSec - 600,
        'end_ts': null,
        'type': 'run',
        'status': 'live',
        'source': 'manual',
        'created_at': (nowSec - 600) * 1000,
      });
      final app = AppState.forTesting();
      spies.widgetFlags['end_session'] = true;
      final reconcile = app.debugReconcileOrphanedLiveWorkout();
      await app.maybeFinishFromLiveActivity();
      await reconcile;
      expect(app.activeWorkout, isNull,
          reason: 'the resume must not spend the tap before the reconcile '
              'has put the session back');
      expect(spies.widgetFlags['end_session'], false);
      expect((await sessionRow('w4-la3'))!['status'], 'done');
      await finish(app);
    });

    test('a Finish read hours later ends the workout when it was tapped; one '
        'from before it began does not end it', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-la5', type: 'strength');
      backdate(app, const Duration(hours: 3));
      final start = app.activeWorkout!.startTime;
      spies.widgetFlags['end_session_at_ms'] =
          start.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch;
      spies.widgetFlags['end_session'] = true;
      await app.maybeFinishFromLiveActivity();
      expect(app.activeWorkout, isNotNull);
      final tapped = start.add(const Duration(minutes: 30));
      spies.widgetFlags['end_session_at_ms'] = tapped.millisecondsSinceEpoch;
      spies.widgetFlags['end_session'] = true;
      await app.maybeFinishFromLiveActivity();
      expect(app.activeWorkout, isNull);
      final row = (await sessionRow('w4-la5'))!;
      expect(row['end_ts'], tapped.millisecondsSinceEpoch ~/ 1000);
      expect(row['duration_min'], inInclusiveRange(29, 30));
      await finish(app);
    });

    test('a resume that lands before start-up reaches the reconcile keeps '
        'the Finish for the session it brings back', () async {
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await LocalDb.putSession({
        'id': 'w4-la4',
        'start_ts': nowSec - 600,
        'end_ts': null,
        'type': 'run',
        'status': 'live',
        'source': 'manual',
        'created_at': (nowSec - 600) * 1000,
      });
      final app = AppState.forTesting();
      app.debugMarkReconcilePending();
      spies.widgetFlags['end_session'] = true;
      await app.maybeFinishFromLiveActivity();
      expect(spies.widgetFlags['end_session'], true,
          reason: 'nothing to finish yet: the tap waits');
      await app.debugReconcileOrphanedLiveWorkout();
      expect(app.activeWorkout, isNotNull);
      await app.maybeFinishFromLiveActivity();
      expect(app.activeWorkout, isNull);
      expect(spies.widgetFlags['end_session'], false);
      expect((await sessionRow('w4-la4'))!['status'], 'done');
      await finish(app);
    });
  });

  group('session cues over the band', () {
    Future<(AppState, RecordingEngine)> linked({bool connected = true}) async {
      final engine = RecordingEngine();
      final app = AppState.forTesting(engine: engine);
      if (connected) app.device.connection = 'connected';
      return (app, engine);
    }

    test('connected: each phase kind maps to a haptic pattern id (inhale and '
        'work 1, exhale and rest 0, both holds 2) and the session-complete '
        'cue is its own, 4', () async {
      final (app, engine) = await linked();
      for (final kind in BreathPhaseKind.values) {
        app.buzzBreathPhase(kind);
      }
      app.buzzSessionComplete();
      await settleMs(20);
      expect(engine.buzzes, [
        for (final kind in BreathPhaseKind.values)
          switch (kind) {
            BreathPhaseKind.inhale || BreathPhaseKind.work => 1,
            BreathPhaseKind.exhale || BreathPhaseKind.rest => 0,
            BreathPhaseKind.holdIn || BreathPhaseKind.holdOut => 2,
          },
        4,
      ]);
      await finish(app);
    });

    test('disconnected: a phase cue and the session-complete cue write '
        'nothing', () async {
      final (app, engine) = await linked(connected: false);
      app.buzzBreathPhase(BreathPhaseKind.inhale);
      app.buzzSessionComplete();
      await settleMs(50);
      expect(engine.buzzes, isEmpty);
      await finish(app);
    });

    test('a cue the band fails to play never throws into the caller (a frame '
        'callback)', () async {
      final engine = _FailingBuzzEngine();
      final app = AppState.forTesting(engine: engine);
      app.device.connection = 'connected';
      expect(() => app.buzzBreathPhase(BreathPhaseKind.exhale), returnsNormally);
      expect(app.buzzSessionComplete, returnsNormally);
      await settleMs(50);
      expect(engine.attempts, 2);
      await finish(app);
    });
  });

  group('the engine is asked to reconcile at every owner change', () {
    test('open, start, stop and close each nudge the engine; a start whose '
        'reconcile throws is swallowed and the session still arms its timer',
        () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final engine = RecordingEngine();
        final app = AppState.forTesting(engine: engine);
        final frozen = DateTime.utc(2026, 10, 5, 8);
        app.breathingNow = () => frozen;
        app.device.connection = 'connected';
        await app.openBreathingWindow();
        expect(engine.reconciles, 1);
        expect(app.debugLiveOwners.breathing, isTrue);
        await app.startBreathingSession();
        expect(engine.reconciles, 2);
        await app.stopBreathingSession();
        expect(engine.reconciles, 3);
        expect(app.debugLiveOwners.breathing, isTrue,
            reason: 'the open window still owns HR');
        await app.closeBreathingWindow();
        expect(engine.reconciles, 4);
        expect(app.debugLiveOwners.breathing, isFalse);

        engine.reconcileThrows = StateError('no link');
        await app.startBreathingSession();
        expect(app.breathingActive, isTrue);
        expect(probe.active(kBreathRecompute), hasLength(1));
        engine.reconcileThrows = null; // the nudge on stop is not awaited
        await finish(app);
      });
    });
  });
}

class _FailingBuzzEngine extends RecordingEngine {
  int attempts = 0;
  @override
  Future<void> buzzPattern(int pattern) {
    attempts++;
    return Future.error(StateError('write failed'));
  }
}

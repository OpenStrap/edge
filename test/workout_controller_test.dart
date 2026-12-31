// WorkoutController built straight from its constructor, with every host
// callback recording into one trace. The AppState-level suites
// (app_state_workout_*_test) pin the same behaviour through the facade; this
// file pins the controller's own contract: the order it calls its host in, what
// it leaves alone when a stop fails, what delete tears down before it touches
// the row, and what dispose does not do.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/ble/hrs_link.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart'
    show wearableEnabledCursor;
import 'package:openstrap_edge/compute/manual_session.dart' show pauseSpansOf, pausedSecIn;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/workout_controller.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart' show activityByName;
import 'package:openstrap_edge/ui2/activity/live.dart'
    show LiveDraft, loggedSetsFromDraft;
import 'package:openstrap_edge/ui2/screens/workout_screen.dart'
    show fillDraftSets;

import 'support/app_state_workout_harness.dart';

const _db = 'workout_controller.db';

/// Records the workout calls the controller forwards to the repository, and
/// what the controller looked like when each one arrived.
class _Repo extends LocalRepository {
  _Repo(this.onDelete);
  final void Function(String id) onDelete;
  Object? deleteThrows;

  @override
  Future<void> deleteWorkout(String id) async {
    onDelete(id);
    if (deleteThrows != null) throw deleteThrows!;
  }

  @override
  Future<Map<String, dynamic>> getToday() async => const {};
}

/// A controller plus the host it is wired to. Every callback that reaches the
/// host appends to [trace] in call order.
class _Rig {
  _Rig() {
    repo = _Repo((id) => trace.add('repo.delete:$id'));
    c = WorkoutController(
      user: () => {'age': 30, 'weight_kg': 70.0, 'height_cm': 175.0,
        'sex': 'male', 'resting_hr': 55},
      linkDeviceFamily: () => family,
      clearRadioFallbackAndReconcile: () async => trace.add('radio'),
      nudgeLive: () => trace.add('nudge'),
      retainHrHold: () {},
      releaseHrHold: () {},
      setWorkoutActive: (on) => trace.add('hold:$on'),
      notify: () => trace.add('notify'),
      log: logs.add,
      liveHr: () => hr,
      liveHrFresh: () => hr,
      liveRaw: () => raw,
      zoneAlertEnabled: () => false,
      zoneAlertTargetZone: () => 3,
      refreshNightlyRhr: () async => trace.add('rhr'),
      restingHr: () => 55,
      liveRestingHr: () => 55,
      observedCeilingBpm: () => null,
      rhr28: () => const [],
      bumpInsights: () => trace.add('bump'),
      forceResync: () async => trace.add('resync'),
      dismissSupersededSuggestions: ({required startSec, required endSec}) async =>
          trace.add('dismiss:$startSec-$endSec'),
      healthSyncEnabled: () => false,
      exportToHealth: (_) async => false,
      buzz: () async => trace.add('buzz'),
      repo: () => repoOverride ?? repo,
      hostDisposed: () => hostDisposed,
      needsKeepAlive: () => true,
      autoPause: () => autoPause,
    );
  }

  final trace = <String>[];
  final logs = <String>[];
  int? hr;
  int raw = 0;
  String? family;
  bool hostDisposed = false;
  bool autoPause = false;
  late final _Repo repo;
  _Repo? repoOverride;
  late final WorkoutController c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late PlatformSpies spies;

  setUp(() async {
    await workoutDbSetUp(_db);
    spies = PlatformSpies();
  });
  tearDown(() async {
    spies.dispose();
    await workoutDbTearDown(_db);
  });

  Future<Future<void> Function()> breakSessionWrites() async {
    final db = await LocalDb.instance;
    await db.execute('ALTER TABLE sessions RENAME TO sessions_hidden');
    return () => db.execute('ALTER TABLE sessions_hidden RENAME TO sessions');
  }

  Future<void> started(_Rig r, String id, {String type = 'strength'}) async {
    r.c.startWorkout(workoutId: id, type: type);
    await sessionLanded(id);
  }

  // A stop keeps no session under a minute with nothing typed in it, so a test
  // of what a stop banks makes its session older than that first.
  void backdateRig(_Rig r, Duration ago) =>
      r.c.activeWorkout = backdated(r.c.activeWorkout!, ago);

  test('a fresh controller is inert', () {
    final r = _Rig();
    expect(r.c.activeWorkout, isNull);
    expect(r.c.workoutStepsMeasured, isNull);
    expect(r.c.liveZone, isNull);
    expect(r.c.liveDistanceKm, isNull);
    expect(r.c.routeTracking, isFalse);
    r.c.debugTickWorkout();
    r.c.dispose();
    expect(r.trace, isEmpty);
  });

  group('start', () {
    test('calls its host in order, arms one tick timer, and snapshots the '
        'raw step base', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final r = _Rig()..raw = 100;
        r.c.startWorkout(workoutId: 'wc-start', type: 'strength');
        expect(r.trace, ['rhr', 'hold:true', 'radio', 'notify']);
        expect(r.logs, ['Live session started. Goal: 300 kcal']);
        expect(probe.active(kTick), hasLength(1));
        expect(r.c.activeWorkout!.workoutId, 'wc-start');
        await until(() => spies.liveActivityMethods.contains('start'));
        expect(spies.keepAwake, [true]);

        // No accel sample yet: unmeasured, not zero.
        r.raw = 160;
        expect(r.c.workoutStepsMeasured, isNull);
        r.c.noteWorkoutSample(nowMs());
        expect(r.c.workoutStepsMeasured, (60 * ana.StepParams.gain).round());

        // A second start while one is live changes nothing.
        r.trace.clear();
        r.c.startWorkout(workoutId: 'wc-other');
        expect(r.trace, isEmpty);
        expect(r.c.activeWorkout!.workoutId, 'wc-start');

        await sessionLanded('wc-start');
        await r.c.stopWorkout();
      });
    });
  });

  group('stop', () {
    test('succeeds in order: release the hold, write, bump, then clear the '
        'live state, notify, end the Live Activity and nudge', () async {
      final r = _Rig();
      await started(r, 'wc-stop');
      r.trace.clear();
      backdateRig(r, const Duration(minutes: 2));
      await r.c.stopWorkout();
      expect([
        for (final e in r.trace) e.startsWith('dismiss:') ? 'dismiss' : e
      ], [
        'hold:false',
        'bump',
        'dismiss',
        'notify',
        'nudge',
        'resync',
      ]);
      expect(r.c.activeWorkout, isNull);
      expect((await sessionRow('wc-stop'))!['status'], 'done');
      expect(r.logs.last, startsWith('Live session ended.'));
      await until(() => spies.liveActivityMethods.contains('end'));
      expect(spies.keepAwake, [true, false]);
    });

    // B7: History showed "Volleyball · 00:00 · 0.0 strain · 0 kcal". Logging a
    // past workout refuses a window under kMinManualWorkoutSec as a mis-tap;
    // the live stop banked one.
    test('a session stopped under a minute is not stored', () async {
      final r = _Rig();
      await started(r, 'wc-short', type: 'volleyball');
      backdateRig(r, const Duration(seconds: 30));
      await r.c.stopWorkout();
      expect(r.c.activeWorkout, isNull, reason: 'the session still ends');
      expect(
        await sessionRow('wc-short'),
        isNull,
        reason:
            'neither a done row nor a live row the relaunch reconcile '
            'would finalize',
      );
    });

    // `droppedSessionId` holds only the last one; Finish asks about its own.
    test('each dropped session is still reported after another is dropped',
        () async {
      final r = _Rig();
      await started(r, 'wc-drop-1', type: 'volleyball');
      backdateRig(r, const Duration(seconds: 30));
      await r.c.stopWorkout();
      await started(r, 'wc-drop-2', type: 'volleyball');
      backdateRig(r, const Duration(seconds: 30));
      await r.c.stopWorkout();
      expect(r.c.droppedSessionId, 'wc-drop-2');
      expect(r.c.wasDropped('wc-drop-1'), isTrue);
      expect(r.c.wasDropped('wc-drop-2'), isTrue);
      expect(r.c.wasDropped('wc-never'), isFalse);
    });

    test('a session of exactly a minute is stored', () async {
      final r = _Rig();
      await started(r, 'wc-minute', type: 'volleyball');
      backdateRig(r, const Duration(seconds: 60));
      await r.c.stopWorkout();
      expect((await sessionRow('wc-minute'))!['status'], 'done');
    });

    test('a short session with a typed set is stored, sets and all', () async {
      final r = _Rig();
      await started(r, 'wc-typed');
      await LocalDb.saveStrengthSets('wc-typed', [
        {
          'exercise_key': 'bench_press',
          'set_index': 1,
          'reps': 5,
          'load_kg': 60.0,
          'at_ts': nowMs() ~/ 1000,
        },
      ]);
      await r.c.stopWorkout();
      expect((await sessionRow('wc-typed'))!['status'], 'done');
      expect(await LocalDb.strengthSets('wc-typed'), hasLength(1));
    });

    // The set bank swallows a failed write (Finish writes the whole log
    // again), so the draft can hold a set the table does not.
    test(
      'a short session whose set reached only the draft is stored',
      () async {
        final r = _Rig();
        await started(r, 'wc-draft-set', type: 'weight_training');
        addTearDown(LiveDraft.clear);
        LiveDraft.begin(activityByName('weight_training')!).put('sets', [
          {'k': 'bench_press', 'reps': 5, 'kg': 60.0, 'at': nowMs()},
        ]);
        backdateRig(r, const Duration(seconds: 30));
        await r.c.stopWorkout();
        expect((await sessionRow('wc-draft-set'))?['status'], 'done');
        final sets = await LocalDb.strengthSets('wc-draft-set');
        expect(sets.single['load_kg'], 60.0);
        expect(r.c.droppedSessionId, isNull);
      },
    );

    test('a session reopened without a draft keeps its stored sets', () async {
      final r = _Rig();
      await started(r, 'wc-reopen', type: 'weight_training');
      addTearDown(LiveDraft.clear);
      await LocalDb.saveStrengthSets('wc-reopen', [
        {
          'exercise_key': 'bench_press',
          'set_index': 1,
          'reps': 5,
          'load_kg': 60.0,
          'at_ts': nowMs() ~/ 1000,
        },
      ]);
      final d = LiveDraft.begin(activityByName('weight_training')!);
      await fillDraftSets(d, 'wc-reopen');
      final sets = loggedSetsFromDraft(d.data['sets']);
      expect((sets.single.exerciseKey, sets.single.loadKg), ('bench_press', 60.0));
      await r.c.stopWorkout();
      expect(await LocalDb.strengthSets('wc-reopen'), hasLength(1));
    });

    test('a stop still reading the sets of a session that was replaced '
        'leaves the new session running', () async {
      final r = _Rig();
      await started(r, 'wc-old');
      await LocalDb.saveStrengthSets('wc-old', [
        {
          'exercise_key': 'bench_press',
          'set_index': 1,
          'reps': 5,
          'at_ts': nowMs() ~/ 1000,
        },
      ]);
      backdateRig(r, const Duration(seconds: 30));
      final stop = r.c.stopWorkout();
      // Inside the set read: a delete or a reset ended it, and a new session
      // started.
      r.c.activeWorkout = null;
      r.c.startWorkout(workoutId: 'wc-new', type: 'volleyball');
      await stop;
      expect(r.c.activeWorkout?.workoutId, 'wc-new');
      await sessionLanded('wc-new');
      expect((await sessionRow('wc-new'))!['status'], 'live');
      backdateRig(r, const Duration(minutes: 2));
      await r.c.stopWorkout();
    });

    test('the tallies hold at the stop time while the set read waits', () async {
      final r = _Rig()..hr = 140;
      await started(r, 'wc-hold', type: 'volleyball');
      backdateRig(r, const Duration(seconds: 30));
      final w = r.c.activeWorkout!;
      double zoneTotal() => w.zoneSeconds.fold(0.0, (a, b) => a + b);
      final before = zoneTotal();
      final elapsedBefore = w.elapsed;
      final stop = r.c.stopWorkout();
      // Inside the set read: a tick lands.
      r.c.debugTickWorkout();
      expect(zoneTotal(), before,
          reason: 'what accrues in the wait would be saved past end_ts');
      expect(w.elapsed, elapsedBefore,
          reason: 'the clock and any auto-pause hold at the stop time too');
      await stop;
    });

    // The read can wait long enough for a set to be typed. The draft has it
    // before the table does, so the drop has to look again.
    // A Pause tapped while the stop waits must not add time: its pausedAt would
    // fall after the stop time and read back as a negative open pause.
    test('a pause that starts during the stop does not lengthen the session',
        () async {
      final r = _Rig();
      await started(r, 'wc-pause-late', type: 'volleyball');
      addTearDown(LiveDraft.clear);
      final draft = LiveDraft.begin(activityByName('volleyball')!);
      backdateRig(r, const Duration(seconds: 120));
      final stop = r.c.stopWorkout();
      // Inside the set read: a pause that begins two minutes after the stop.
      draft.pausedAt = DateTime.now().add(const Duration(seconds: 120));
      await stop;
      expect((await sessionRow('wc-pause-late'))!['duration_min'], 2);
    });

    test('the stop saves the pauses, the open one ending at the stop',
        () async {
      final r = _Rig();
      await started(r, 'wc-pauses', type: 'volleyball');
      addTearDown(LiveDraft.clear);
      final draft = LiveDraft.begin(activityByName('volleyball')!);
      backdateRig(r, const Duration(minutes: 30));
      final now = DateTime.now();
      draft
        ..pausedAt = now.subtract(const Duration(minutes: 20))
        ..setPaused(false)
        ..pausedAt = now.subtract(const Duration(minutes: 5));
      // The first pause ran to now; make it five minutes long.
      draft.pausedSec = 300;
      final from = now.subtract(const Duration(minutes: 20));
      draft.data['pauses'] = [
        [
          from.millisecondsSinceEpoch,
          from.add(const Duration(minutes: 5)).millisecondsSinceEpoch
        ]
      ];
      await r.c.stopWorkout();
      final row = (await sessionRow('wc-pauses'))!;
      expect(row['duration_min'], 20);
      final spans = pauseSpansOf(row['pauses_json']);
      expect(spans, hasLength(2));
      final start = row['start_ts'] as int, end = row['end_ts'] as int;
      expect(pausedSecIn(spans, start, end), closeTo(600, 2));
    });

    // The first stop's clean-up can still be running when a new session is
    // accepted; a stop asked for that session is not the first one's.
    test('a stop for a session that started during another stop is its own',
        () async {
      final r = _Rig();
      await started(r, 'wc-first', type: 'volleyball');
      backdateRig(r, const Duration(minutes: 2));
      final first = r.c.stopWorkout();
      // Inside the first stop: it is over for that session, and a new one is
      // accepted.
      r.c.activeWorkout = null;
      r.c.startWorkout(workoutId: 'wc-second', type: 'volleyball');
      expect(r.c.activeWorkout?.workoutId, 'wc-second');
      final second = r.c.stopWorkout();
      await first;
      await second;
      expect(r.c.activeWorkout, isNull,
          reason: 'the second stop was answered by the first one finishing');
    });

    // The hold belongs to the session that is being stopped: the one that
    // starts while it clears up keeps its clock and tallies running.
    test('a session that starts during another stop is not held by it',
        () async {
      final r = _Rig()..hr = 140;
      await started(r, 'wc-held', type: 'volleyball');
      backdateRig(r, const Duration(minutes: 2));
      final first = r.c.stopWorkout();
      r.c.activeWorkout = null;
      r.c.startWorkout(workoutId: 'wc-free', type: 'volleyball');
      final w = r.c.activeWorkout!;
      r.c.debugTickWorkout();
      expect(w.zoneSeconds.fold(0.0, (a, b) => a + b), greaterThan(0),
          reason: 'the new session ticks while the first stop clears up');
      await first;
      await r.c.stopWorkout();
    });

    test('a set typed while the stop reads the sets keeps the session',
        () async {
      final r = _Rig();
      await started(r, 'wc-late-set', type: 'weight_training');
      addTearDown(LiveDraft.clear);
      final draft = LiveDraft.begin(activityByName('weight_training')!);
      backdateRig(r, const Duration(seconds: 30));
      final stop = r.c.stopWorkout();
      // Inside the set read.
      draft.put('sets', [
        {'k': 'bench_press', 'reps': 5, 'kg': 60.0, 'at': nowMs()},
      ]);
      await stop;
      expect((await sessionRow('wc-late-set'))?['status'], 'done');
      expect(r.c.droppedSessionId, isNull);
      expect(LiveDraft.dropping, isFalse);
    });


    test(
      'a failed delete keeps a short session live, and a retry drops it',
      () async {
        final r = _Rig();
        await started(r, 'wc-undeletable', type: 'volleyball');
        backdateRig(r, const Duration(seconds: 30));
        final db = await LocalDb.instance;
        await db.execute(
          'CREATE TRIGGER sessions_keep BEFORE DELETE ON sessions '
          "BEGIN SELECT RAISE(ABORT, 'disk'); END",
        );
        await expectLater(r.c.stopWorkout(), throwsA(anything));
        expect(
          r.c.activeWorkout?.workoutId,
          'wc-undeletable',
          reason: 'a dropped stop that did not land is a failed stop',
        );
        expect((await sessionRow('wc-undeletable'))!['status'], 'live');
        expect(r.c.droppedSessionId, isNull);
        expect(LiveDraft.dropping, isFalse,
            reason: 'the session is live again: sets may be logged');
        await db.execute('DROP TRIGGER sessions_keep');
        await r.c.stopWorkout();
        expect(r.c.activeWorkout, isNull);
        expect(await sessionRow('wc-undeletable'), isNull);
        expect(r.c.droppedSessionId, 'wc-undeletable');
      },
    );

    test('a short session with a typed set ends when stop was pressed, not '
        'when its set read came back', () async {
      final r = _Rig();
      await started(r, 'wc-slow-read');
      await LocalDb.saveStrengthSets('wc-slow-read', [
        {
          'exercise_key': 'bench_press',
          'set_index': 1,
          'reps': 5,
          'at_ts': nowMs() ~/ 1000,
        },
      ]);
      backdateRig(r, const Duration(seconds: 30));
      // Another write holds the database, so the set read waits behind it.
      final db = await LocalDb.instance;
      final gate = Completer<void>();
      final held = db.transaction((_) => gate.future);
      await settleMs(50);
      final pressedMs = nowMs();
      final stop = r.c.stopWorkout();
      await settleMs(2500);
      gate.complete();
      await held;
      await stop;
      final row = (await sessionRow('wc-slow-read'))!;
      expect(row['status'], 'done');
      expect((row['end_ts'] as int) * 1000, lessThanOrEqualTo(pressedMs + 500));
    });

    test('a failed write keeps the session live and leaves the Live '
        'Activity, step base and zone alert alone; a retry then finishes it',
        () async {
      // A linked band, so the stop reaches the write itself (an unlinked one
      // first reads the stamped family back from the row).
      final r = _Rig()
        ..raw = 10
        ..family = 'gen4';
      await started(r, 'wc-fail');
      await until(() => spies.liveActivityMethods.contains('start'));
      r.c.noteWorkoutSample(nowMs());
      r.raw = 50;
      final steps = r.c.workoutStepsMeasured;
      expect(steps, greaterThan(0));
      final restore = await breakSessionWrites();
      r.trace.clear();
      backdateRig(r, const Duration(minutes: 2));
      await expectLater(r.c.stopWorkout(), throwsA(anything));
      // Teardown ran, the write failed, so the session went live again and
      // nothing was cleared.
      expect(r.trace, ['hold:false', 'hold:true', 'notify']);
      expect(r.c.activeWorkout, isNotNull);
      expect(r.c.workoutStepsMeasured, steps,
          reason: 'the raw base is only reset after the write lands');
      expect(spies.liveActivityMethods, ['start'],
          reason: 'the Live Activity ends only after a successful write');
      expect(r.logs.last, contains('keeping it live'));

      await restore();
      r.trace.clear();
      await r.c.stopWorkout();
      expect(r.c.activeWorkout, isNull);
      expect(r.c.workoutStepsMeasured, isNull);
      expect(r.trace, contains('bump'));
      await until(() => spies.liveActivityMethods.contains('end'));
      expect((await sessionRow('wc-fail'))!['steps'], steps);
    });

    test('a retry for the first stop time keeps that end and its steps',
        () async {
      final r = _Rig()
        ..raw = 10
        ..family = 'gen4';
      await started(r, 'wc-late-retry');
      r.c.noteWorkoutSample(nowMs());
      r.raw = 50;
      final steps = r.c.workoutStepsMeasured;
      backdateRig(r, const Duration(minutes: 2));
      final restore = await breakSessionWrites();
      final at = DateTime.now();
      await expectLater(r.c.stopWorkout(endedAt: at), throwsA(anything));
      await restore();
      // Walked on before trying again.
      r.raw = 500;
      r.c.noteWorkoutSample(nowMs());
      await settleMs(1100);
      await r.c.stopWorkout(endedAt: at);
      final row = (await sessionRow('wc-late-retry'))!;
      expect(row['end_ts'], at.millisecondsSinceEpoch ~/ 1000);
      expect(row['steps'], steps);
    });

    test('step coverage is judged at stop entry, before the teardown it '
        'awaits', () async {
      final r = _Rig();
      r.c.startWorkout(workoutId: 'wc-entry', type: 'walking');
      await sessionLanded('wc-entry');
      await until(() => r.c.routeTracker != null && spies.geoListening,
          what: 'the route tracker to listen');
      spies.emitFix(51.0, 0.0);
      await until(() => r.c.routeTracker!.pointCount >= 1);
      // Covered at stop entry (last gait sample 29.5 s ago, window 30 s);
      // stale once the blocked route flush has waited a little over 0.5 s.
      r.c.noteWorkoutSample(nowMs() - 29500);
      r.raw = 80;
      expect(r.c.workoutStepsMeasured, greaterThan(0));
      final hold = await DbHold.acquire();
      addTearDown(hold.release);
      backdateRig(r, const Duration(minutes: 2));
      final stopping = r.c.stopWorkout();
      await settleMs(1200);
      expect(r.c.activeWorkout, isNotNull, reason: 'still tearing down');
      expect(r.c.workoutStepsMeasured, isNull,
          reason: 'read now, the same stream is over 30 s old');
      await hold.release();
      await stopping;
      expect((await sessionRow('wc-entry'))!['steps'], greaterThan(0));
    });

    test('"delete everything" during a stop discards the session instead of '
        'crashing or saving it into the wiped store', () async {
      addTearDown(ResetGate.resetForTest);
      final r = _Rig();
      r.c.startWorkout(workoutId: 'wc-reset', type: 'walking');
      await sessionLanded('wc-reset');
      await until(() => r.c.routeTracker != null && spies.geoListening,
          what: 'the route tracker to listen');
      spies.emitFix(51.0, 0.0);
      await until(() => r.c.routeTracker!.pointCount >= 1);
      final hold = await DbHold.acquire();
      addTearDown(hold.release);
      backdateRig(r, const Duration(minutes: 2));
      final stopping = r.c.stopWorkout();
      await settleMs(200);
      expect(r.c.activeWorkout, isNotNull, reason: 'still flushing the route');
      ResetGate.enter();
      final discarding = r.c.discardForReset();
      await hold.release();
      await discarding;
      await stopping; // returns rather than throwing on the nulled session
      ResetGate.leave();
      expect(r.c.activeWorkout, isNull);
      expect((await sessionRow('wc-reset'))!['status'], isNot('done'),
          reason: 'the stop must not finalize a session the reset discarded');
    });

    test('a gap over 30 s, or a late first frame, makes session steps '
        'absent', () async {
      final late = _Rig();
      await started(late, 'wc-late');
      // First frame 31 s after the start: a stream that only came up late.
      late.c.noteWorkoutSample(
          late.c.activeWorkout!.startTime.millisecondsSinceEpoch + 31000);
      late.raw = 50;
      expect(late.c.workoutStepsMeasured, isNull);
      backdateRig(late, const Duration(minutes: 2));
      await late.c.stopWorkout();
      expect((await sessionRow('wc-late'))!['steps'], isNull);
    });

    test('the pedometer rebases the base before it zeroes the counter, so '
        'steps carry through a reconnect; minute steps are workout-scoped',
        () async {
      final r = _Rig();
      r.c.addWorkoutMinuteSteps(120); // no workout yet: dropped
      await started(r, 'wc-rebase');
      r.c.noteWorkoutSample(nowMs());
      r.raw = 100;
      final before = r.c.workoutStepsMeasured!;
      expect(before, greaterThan(0));
      r.c.rebaseWorkoutSteps();
      r.raw = 0; // the connection-level counter is zeroed
      expect(r.c.workoutStepsMeasured, before);
      r.raw = 20;
      expect(r.c.workoutStepsMeasured, greaterThan(before));
      backdateRig(r, const Duration(minutes: 2));
      await r.c.stopWorkout();
      expect((await sessionRow('wc-rebase'))!['cadence_spm'], isNull,
          reason: 'the pre-start minute was never banked');
    });
  });

  group('delete', () {
    test('a live workout is torn down before its row is deleted, and the '
        'host hears about it even when the delete throws', () async {
      final r = _Rig();
      await started(r, 'wc-del', type: 'walking');
      await until(() => r.c.routeTracker != null && spies.geoListening);
      // The repo sees the controller as the delete arrives: teardown is done.
      var sawLive = true;
      var sawTracker = true;
      final repo = _Repo((id) {
        r.trace.add('repo.delete:$id');
        sawLive = r.c.activeWorkout != null;
        sawTracker = r.c.routeTracker != null;
      })..deleteThrows = StateError('disk gone');
      r.repoOverride = repo;
      r.trace.clear();
      await expectLater(r.c.deleteWorkout('wc-del'), throwsStateError);
      expect(r.trace, [
        'hold:false',
        'nudge',
        'repo.delete:wc-del',
        'notify',
      ], reason: 'teardown, then the row, then the notify from the finally');
      expect(sawLive, isFalse);
      expect(sawTracker, isFalse);
      expect(r.c.activeWorkout, isNull);
      expect(r.c.routeTracker, isNull);
      expect(spies.keepAwake, [true, false]);
      await until(() => spies.liveActivityMethods.contains('end'));
    });

    test('deleting some other row touches no live state and does not notify',
        () async {
      final r = _Rig();
      await started(r, 'wc-keep');
      r.trace.clear();
      await r.c.deleteWorkout('someone-else');
      expect(r.trace, ['repo.delete:someone-else']);
      expect(r.c.activeWorkout, isNotNull);
      await r.c.stopWorkout();
    });

    test('the delete waits for a tally save the last tick left in flight, '
        'then the tally row is gone', () async {
      final r = _Rig()..hr = 120;
      await started(r, 'wc-pending');
      final hold = await DbHold.acquire();
      addTearDown(hold.release);
      r.c.debugTickWorkout(); // dispatches the first snapshot, blocked on the db
      r.trace.clear();
      final deleting = r.c.deleteWorkout('wc-pending');
      await settleMs(300);
      expect(r.trace, isNot(contains('repo.delete:wc-pending')),
          reason: 'the delete must not race the pending save');
      await hold.release();
      await deleting;
      expect(r.trace, contains('repo.delete:wc-pending'));
      await settleMs(200);
      expect(await LocalDb.liveWorkoutTally('wc-pending'), isNull);
    });
  });

  group('the 1 Hz tick', () {
    test('a sensor that is not connected is tried again every 30 s, until the '
        'stop', () async {
      await LocalDb.setCursor(wearableEnabledCursor('ble_hrs'), '1');
      var tries = 0;
      // No sensor row: each attempt reads it and gives up.
      HrsLink.instance.afterRowReadForTest = () async => tries++;
      addTearDown(() => HrsLink.instance.afterRowReadForTest = null);
      final r = _Rig();
      await started(r, 'wc-rearm');
      await until(() => tries == 1, what: 'the arm at the start');
      await settleMs(50);
      r.c.debugTickWorkout();
      await settleMs(50);
      expect(tries, 1, reason: 'the last attempt is under 30 s old');
      r.c.debugAgeSensorArm(const Duration(seconds: 31));
      r.c.debugTickWorkout();
      await until(() => tries == 2, what: 'the second attempt');
      await settleMs(50);
      backdateRig(r, const Duration(minutes: 5));
      r.c.debugAgeSensorArm(const Duration(seconds: 31));
      final stop = r.c.stopWorkout();
      r.c.debugTickWorkout();
      await stop;
      r.c.debugTickWorkout();
      await settleMs(50);
      expect(tries, 2, reason: 'a stopped workout connects nothing');
      r.c.dispose();
    });

    test('a paused session holds its clock: no tally, no '
        'notify', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final r = _Rig()..hr = 130;
        await started(r, 'wc-pause');
        addTearDown(LiveDraft.clear);
        final w = r.c.activeWorkout!;
        final draft = LiveDraft.begin(activityByName('running')!)
          ..pausedSec = 20 * 60;
        draft.setPaused(true);
        draft.pausedAt = DateTime.now().subtract(const Duration(minutes: 5));
        r.trace.clear();
        r.c.debugTickWorkout();
        expect(r.trace, isEmpty, reason: 'a paused tick does not notify');
        expect(w.zoneSeconds.every((s) => s == 0), isTrue);
        expect(w.currentHr, isNull, reason: 'the HR is not read while paused');
        expect(await LocalDb.liveWorkoutTally('wc-pause'), isNull);
        draft.setPaused(false);
        await r.c.stopWorkout();
      });
    });

    test('auto-pause gives back its pause when the session runs an interval '
        'plan, and keeps it without one', () async {
      final r = _Rig()..autoPause = true;
      await started(r, 'wc-plan', type: 'running');
      addTearDown(LiveDraft.clear);
      final run = activityByName('running')!;
      LiveDraft.begin(run).setPaused(true, auto: true);
      r.c.debugTickWorkout();
      expect(LiveDraft.current!.pausedAt, isNotNull);
      LiveDraft.begin(run, workSec: 60, restSec: 60, rounds: 10)
          .setPaused(true, auto: true);
      r.c.debugTickWorkout();
      expect(LiveDraft.current!.pausedAt, isNull);
      await r.c.stopWorkout();
    });

    test('bills a fresh reading once, notifies once, and throttles the '
        'tally snapshot and the Live Activity push', () async {
      final r = _Rig()..hr = 130;
      await started(r, 'wc-tick');
      await until(() => spies.liveActivityMethods.contains('start'));
      r.trace.clear();
      r.c.debugTickWorkout();
      expect(r.trace, ['notify']);
      expect(r.c.activeWorkout!.currentHr, 130);
      await tallyLanded('wc-tick');
      final first = (await LocalDb.liveWorkoutTally('wc-tick'))!['updated_ts'];
      await settleMs(50);
      r.c.debugTickWorkout();
      await settleMs(100);
      expect((await LocalDb.liveWorkoutTally('wc-tick'))!['updated_ts'], first,
          reason: 'within 30 s the second tick writes no snapshot');
      await until(() => spies.liveActivityMethods.contains('update'));
      expect(spies.liveActivityMethods.where((m) => m == 'update'), hasLength(1),
          reason: 'within 4 s the second tick pushes nothing');
      expect(r.trace, ['notify', 'notify']);

      r.hr = null;
      r.c.debugTickWorkout();
      expect(r.c.activeWorkout!.currentHr, isNull,
          reason: 'an absent reading stays absent');
      await r.c.stopWorkout();
    });
  });

  group('cold-start reconcile', () {
    Future<void> live(String id, {required int ageSec}) => LocalDb.putSession({
          'id': id,
          'start_ts': DateTime.now().millisecondsSinceEpoch ~/ 1000 - ageSec,
          'end_ts': null,
          'type': 'strength',
          'status': 'live',
          'source': 'manual',
          'created_at': DateTime.now().millisecondsSinceEpoch - ageSec * 1000,
        });

    Future<void> snapshot(String id, int updatedMs) => LocalDb.saveLiveWorkoutTally({
          'workout_id': id,
          'updated_ts': updatedMs,
          'per_minute_hr': jsonEncode([100.0, 110.0]),
          'zone_seconds': jsonEncode([0.0, 60.0, 0.0, 0.0, 0.0, 0.0]),
          'seconds_by_bpm': jsonEncode({'100': 60.0}),
          'max_hr_seen': 110,
        });

    test('a stale row ends at its last tally snapshot, flagged fabricated, '
        'and the supersede sweep sees the same bounds', () async {
      final r = _Rig();
      await live('wc-stale', ageSec: 10 * 3600);
      final startSec = (await sessionRow('wc-stale'))!['start_ts'] as int;
      await snapshot('wc-stale', (startSec + 3600) * 1000);
      await r.c.reconcileOrphanedLiveWorkout();
      final row = (await sessionRow('wc-stale'))!;
      expect(row['status'], 'done');
      expect(row['end_ts'], startSec + 3600);
      expect(row['end_ts_fabricated'], 1);
      expect(r.trace, ['dismiss:$startSec-${startSec + 3600}']);
      expect(r.c.activeWorkout, isNull);
      await settleMs(100);
      expect(await LocalDb.liveWorkoutTally('wc-stale'), isNull,
          reason: 'an orphaned snapshot is deleted');
    });

    test('a lock-screen Finish tapped after the kill is a stale row\'s real '
        'end; the older row and a tap before the start keep the snapshot',
        () async {
      final r = _Rig();
      await live('wc-tap', ageSec: 10 * 3600);
      await live('wc-tap-old', ageSec: 20 * 3600);
      final startSec = (await sessionRow('wc-tap'))!['start_ts'] as int;
      await snapshot('wc-tap', (startSec + 600) * 1000);
      spies.widgetFlags['end_session'] = true;
      spies.widgetFlags['end_session_at_ms'] = (startSec + 3600) * 1000;
      await r.c.reconcileOrphanedLiveWorkout();
      final row = (await sessionRow('wc-tap'))!;
      expect(row['end_ts'], startSec + 3600);
      expect(row['end_ts_fabricated'], 0);
      expect(row['duration_min'], 60);
      expect((await sessionRow('wc-tap-old'))!['end_ts_fabricated'], 1);
      expect(spies.widgetFlags['end_session'], false);

      await live('wc-tap-before', ageSec: 8 * 3600);
      spies.widgetFlags['end_session'] = true;
      await r.c.reconcileOrphanedLiveWorkout();
      final before = (await sessionRow('wc-tap-before'))!;
      expect(before['end_ts'], before['start_ts']);
      expect(before['end_ts_fabricated'], 1);
    });

    test('a lock-screen Finish survives a failed save of the stale row, and '
        'the next reconcile ends the row at the tap', () async {
      final r = _Rig();
      await live('wc-tap-fail', ageSec: 10 * 3600);
      final startSec = (await sessionRow('wc-tap-fail'))!['start_ts'] as int;
      spies.widgetFlags['end_session'] = true;
      spies.widgetFlags['end_session_at_ms'] = (startSec + 3600) * 1000;
      final db = await LocalDb.instance;
      await db.execute('CREATE TRIGGER no_save BEFORE INSERT ON sessions '
          "BEGIN SELECT RAISE(ABORT, 'disk'); END");
      r.c.reconcilePending = true;
      final reconcile = r.c.reconcileOrphanedLiveWorkout();
      await r.c.maybeFinishFromLiveActivity(); // the cold-launch resume
      await reconcile;
      await db.execute('DROP TRIGGER no_save');
      expect((await sessionRow('wc-tap-fail'))!['status'], 'live');
      expect(spies.widgetFlags['end_session'], true);

      await r.c.reconcileOrphanedLiveWorkout();
      final row = (await sessionRow('wc-tap-fail'))!;
      expect(row['status'], 'done');
      expect(row['end_ts'], startSec + 3600);
      expect(row['end_ts_fabricated'], 0);
      expect(r.c.reconcilePending, isFalse);
    });

    test('a session started after that failed save still ends from the lock '
        'screen', () async {
      final r = _Rig();
      r.c.reconcilePending = true;
      await started(r, 'wc-tap-next');
      backdateRig(r, const Duration(minutes: 5));
      spies.widgetFlags['end_session'] = true;
      spies.widgetFlags['end_session_at_ms'] = nowMs();
      await r.c.maybeFinishFromLiveActivity();
      expect(r.c.activeWorkout, isNull);
      expect((await sessionRow('wc-tap-next'))!['status'], 'done');
    });

    test('no snapshot, a malformed one, or one before the start fall back '
        'to the start; one from the future is capped at now', () async {
      final r = _Rig();
      await live('wc-none', ageSec: 9 * 3600);
      await live('wc-bad', ageSec: 9 * 3600);
      await live('wc-early', ageSec: 9 * 3600);
      await live('wc-future', ageSec: 9 * 3600);
      await LocalDb.saveLiveWorkoutTally({
        'workout_id': 'wc-bad',
        'updated_ts': 'garbage',
        'per_minute_hr': '[]',
        'zone_seconds': '[]',
        'seconds_by_bpm': '{}',
        'max_hr_seen': 0,
      });
      final startSec = (await sessionRow('wc-early'))!['start_ts'] as int;
      await snapshot('wc-early', (startSec - 600) * 1000);
      final before = nowMs() ~/ 1000;
      await snapshot('wc-future', nowMs() + 5 * 3600 * 1000);
      await r.c.reconcileOrphanedLiveWorkout();
      for (final id in ['wc-none', 'wc-bad', 'wc-early']) {
        final row = (await sessionRow(id))!;
        expect(row['end_ts'], row['start_ts'], reason: id);
        expect(row['end_ts_fabricated'], 1, reason: id);
      }
      final f = (await sessionRow('wc-future'))!;
      expect(f['end_ts'] as int, inInclusiveRange(before, nowMs() ~/ 1000));
    });

    test('a recent row is resumed with its tallies restored, steps held '
        'absent, one tick timer and the host holds', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final r = _Rig();
        await live('wc-resume', ageSec: 600);
        await snapshot('wc-resume', nowMs() - 5000);
        await r.c.reconcileOrphanedLiveWorkout();
        final w = r.c.activeWorkout!;
        expect(w.workoutId, 'wc-resume');
        expect(w.zoneSeconds[1], 60);
        expect(probe.active(kTick), hasLength(1));
        expect(r.trace, ['rhr', 'hold:true', 'nudge', 'notify']);
        await until(() => spies.keepAwake.isNotEmpty);
        expect(spies.keepAwake, [true]);
        expect(spies.liveActivityMethods, isEmpty,
            reason: 'a resume does not restart the Live Activity');
        r.c.noteWorkoutSample(nowMs());
        r.raw = 50;
        expect(r.c.workoutStepsMeasured, isNull,
            reason: 'the relaunch left a hole in the count');
        await r.c.stopWorkout();
      });
    });
  });

  group('dispose', () {
    test('cancels the tick timer and nothing else: the session stays live, '
        'the display hold, route recorder and Live Activity are untouched',
        () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final r = _Rig();
        r.c.startWorkout(workoutId: 'wc-dispose', type: 'walking');
        await sessionLanded('wc-dispose');
        await until(() => r.c.routeTracker != null && spies.geoListening);
        await until(() => spies.liveActivityMethods.contains('start'));
        expect(probe.active(kTick), hasLength(1));
        final tracker = r.c.routeTracker;
        r.trace.clear();
        r.c.dispose();
        expect(probe.active(kTick), isEmpty);
        expect(r.trace, isEmpty, reason: 'no host call at dispose');
        expect(r.c.activeWorkout, isNotNull);
        expect(r.c.routeTracker, same(tracker));
        expect(r.c.routeTracking, isTrue);
        expect(spies.keepAwake, [true]);
        expect(spies.liveActivityMethods, ['start']);
        expect((await sessionRow('wc-dispose'))!['status'], 'live');
        // Clean up the way a test must: the controller no longer ticks.
        await r.c.stopWorkout();
      });
    });

    test('a permission answer that lands after the host is disposed starts '
        'no route recorder and notifies nobody', () async {
      final r = _Rig();
      spies.geoGate = Completer<void>();
      r.c.startWorkout(workoutId: 'wc-late-perm', type: 'walking');
      await sessionLanded('wc-late-perm');
      await until(() => spies.geolocator.isNotEmpty);
      r.hostDisposed = true;
      r.trace.clear();
      spies.geoGate!.complete();
      await settleMs(200);
      expect(r.c.routeTracker, isNull);
      expect(r.trace, isEmpty);
      r.hostDisposed = false;
      await r.c.stopWorkout();
    });
  });
}

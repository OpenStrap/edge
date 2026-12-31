// The live workout's start / stop / delete transitions through AppState: what
// each persists, releases and announces, how many times it notifies, what a
// failed stop leaves behind, and the order teardown and persistence run in.
//
// There is no pause or resume here: a workout is live or it is not. (A
// "resume" is only the cold-start reconcile, app_state_workout_reconcile_test;
// a pause is the live screen's draft, app_state_workout_tick_test.)

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/gps/screen_wake.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart' show LiveDraft, liveFor;
import 'package:openstrap_edge/ui2/activity/summary.dart'
    show ActivityResult, ActivitySummary, IntervalRound, LoggedSet, StrengthLog;
import 'package:openstrap_edge/ui2/screens/workout_screen.dart'
    show activityHost, roundsRunBy;

import 'support/app_state_workout_harness.dart';

const _db = 'app_state_workout_lifecycle.db';

/// A repo that records the workout calls AppState forwards to it, and what
/// the app looked like at the moment each one arrived.
class _WorkoutRepo extends LocalRepository {
  _WorkoutRepo(this.onDelete);
  final void Function(String id) onDelete;
  final calls = <String>[];
  Object? deleteThrows;
  Completer<void>? deleteGate;

  @override
  Future<void> deleteWorkout(String id) async {
    calls.add('delete:$id');
    onDelete(id);
    if (deleteGate != null) await deleteGate!.future;
    if (deleteThrows != null) throw deleteThrows!;
  }

  @override
  Future<Map<String, dynamic>> getToday() async => const {};
}

const _user = {
  'age': 30,
  'weight_kg': 70.0,
  'height_cm': 175.0,
  'sex': 'male',
  'resting_hr': 55,
};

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

  /// Rename the sessions table away so the next write to it fails, like a
  /// failing disk; [restore] puts it back.
  Future<Future<void> Function()> breakSessionWrites() async {
    final db = await LocalDb.instance;
    await db.execute('ALTER TABLE sessions RENAME TO sessions_hidden');
    return () => db.execute('ALTER TABLE sessions_hidden RENAME TO sessions');
  }

  /// Refuse every insert into sessions, so the stop's row cannot be written
  /// while the table still reads; [restore] drops the refusal.
  Future<Future<void> Function()> breakSessionInserts() async {
    final db = await LocalDb.instance;
    await db.execute('CREATE TRIGGER sessions_refuse BEFORE INSERT ON sessions '
        "BEGIN SELECT RAISE(ABORT, 'sessions refuses the write'); END");
    return () => db.execute('DROP TRIGGER sessions_refuse');
  }

  group('a fresh app', () {
    test('has no workout, no breathing session and no route state', () {
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      expect(app.activeWorkout, isNull);
      expect(app.workoutStepsMeasured, isNull);
      expect(app.liveZone, isNull);
      expect(app.liveDistanceKm, isNull);
      expect(app.routeTracker, isNull);
      expect(app.routeTracking, isFalse);
      expect(app.routeLocationIssue, isNull);
      expect(app.breathingActive, isFalse);
      expect(app.breathingWindowOpen, isFalse);
      expect(app.breathingResult, isNull);
      expect(app.breathingError, isNull);
      expect(app.breathingStartedAt, isNull);
      expect(app.breathingTarget, isNull);
      expect(app.debugLiveOwners.activeWorkout, isFalse);
    });
  });

  group('startWorkout', () {
    test('builds the live state from its arguments and the profile, and '
        'notifies twice (hold + start)', () async {
      final app = AppState.forTesting();
      app.user = {..._user};
      app.engine.state.generation = 'gen4';
      final ticks = TickCounter(app);
      final before = DateTime.now();
      app.startWorkout(workoutId: 'w4-start', type: 'strength', targetKcal: 450);
      final w = app.activeWorkout!;
      expect(w.workoutId, 'w4-start');
      expect(w.type, 'strength');
      expect(w.targetKcal, 450);
      expect(w.startTime.isBefore(before), isFalse);
      expect(w.elapsed, Duration.zero);
      expect(w.currentHr, isNull);
      expect(w.profile.weightKg, 70.0);
      expect(w.hrMax, isNotNull, reason: 'age 30 on a stamped gen4 band');
      expect(w.zoneSet, isNotNull);
      expect(w.restingHr, 55, reason: 'the profile RHR until a night lands');
      // Two, synchronously: the scheduler's hold announces itself through its
      // onChanged (= notifyListeners), then startWorkout's own notify.
      expect(ticks.ticks, 2);
      await sessionLanded('w4-start');
      ticks.stop();
      await finish(app);
    });

    test('an unlinked, profile-less start pins no ceiling and no zone set '
        '(absent, never a default)', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-bare');
      await sessionLanded('w4-bare');
      final w = app.activeWorkout!;
      expect(w.type, 'other');
      expect(w.targetKcal, 300);
      expect(w.hrMax, isNull);
      expect(w.zoneSet, isNull);
      expect(w.restingHr, isNull);
      expect(app.liveZone, isNull);
      await finish(app);
    });

    test('an omitted id becomes w<start epoch ms>', () async {
      final app = AppState.forTesting();
      app.startWorkout();
      final w = app.activeWorkout!;
      expect(w.workoutId, 'w${w.startTime.millisecondsSinceEpoch}');
      await sessionLanded(w.workoutId!);
      await finish(app);
    });

    test('a second start while one is live is a no-op: same state, no notify, '
        'no second timer, no second Live Activity', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        app.startWorkout(workoutId: 'w4-first', type: 'strength');
        await sessionLanded('w4-first');
        final first = app.activeWorkout;
        final ticks = TickCounter(app);
        final timers = probe.periodics.length;
        final activity = spies.liveActivity.length;
        app.startWorkout(workoutId: 'w4-second', type: 'running');
        expect(identical(app.activeWorkout, first), isTrue);
        expect(app.activeWorkout!.workoutId, 'w4-first');
        expect(ticks.ticks, 0);
        expect(probe.periodics.length, timers);
        expect(spies.liveActivity.length, activity);
        ticks.stop();
        await finish(app);
      });
    });

    test('arms a 1 s tick, holds the display, starts the Live Activity and '
        'logs the goal', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        app.startWorkout(workoutId: 'w4-arms', type: 'strength', targetKcal: 410);
        await sessionLanded('w4-arms');
        expect(probe.active(kTick), hasLength(1));
        expect(app.logLines, contains('Live session started. Goal: 410 kcal'));
        await until(() =>
            spies.keepAwake.isNotEmpty && spies.liveActivity.isNotEmpty);
        expect(spies.keepAwake, [true]);
        expect(spies.liveActivityMethods, ['start']);
        final args = spies.liveActivity.single.args as Map;
        expect(args['targetKcal'], 410);
        expect(args['hr'], 0);
        expect(args['strain'], isNull, reason: 'nothing measured yet');
        expect(args['calories'], isNull);
        await finish(app);
      });
    });

    test('holds derivation for the session: the scheduler says so, and says '
        'so again when it ends', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-hold', type: 'strength');
      await sessionLanded('w4-hold');
      expect(app.logLines,
          contains('[derive-scheduler] workout live — holding derive work'));
      expect(
          app.logLines,
          isNot(contains('[derive-scheduler] workout ended — derive may run')));
      await app.stopWorkout();
      const release = '[derive-scheduler] workout ended — derive may run';
      expect(app.logLines, contains(release));
      // logLines is newest first: the summary line comes after the release.
      expect(
          app.logLines.indexWhere((l) => l.startsWith('Live session ended')),
          lessThan(app.logLines.indexOf(release)));
      await finish(app);
    });

    test('writes the live session row: status live, no end, the strap stamp',
        () async {
      final app = AppState.forTesting();
      app.engine.state.generation = 'gen5';
      final started = DateTime.now();
      app.startWorkout(workoutId: 'w4-row', type: 'running');
      await sessionLanded('w4-row');
      final row = (await sessionRow('w4-row'))!;
      expect(row['status'], 'live');
      expect(row['end_ts'], isNull);
      expect(row['type'], 'running');
      expect(row['source'], 'manual');
      expect(row['device_family'], 'gen5');
      expect(row['start_ts'],
          inInclusiveRange(started.millisecondsSinceEpoch ~/ 1000 - 1,
              started.millisecondsSinceEpoch ~/ 1000 + 1));
      expect(row['created_at'],
          (app.activeWorkout!.startTime.millisecondsSinceEpoch));
      expect(row['calories'], isNull);
      await finish(app);
    });

    test('an unlinked start stamps no strap family (unknown, not gen4)',
        () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-nofam', type: 'strength');
      await sessionLanded('w4-nofam');
      expect((await sessionRow('w4-nofam'))!['device_family'], isNull);
      await finish(app);
    });

    test('the workout is a live-stream owner from the first line, even '
        'offline, and a start clears the sticky radio fallback', () async {
      final engine = RecordingEngine();
      final app = AppState.forTesting(engine: engine);
      app.startWorkout(workoutId: 'w4-own', type: 'strength');
      expect(app.debugLiveOwners.activeWorkout, isTrue);
      expect(app.debugLiveOwners.foregroundGaitWorkout, isFalse);
      expect(engine.radioFallbackClears, 1);
      await sessionLanded('w4-own');
      await app.stopWorkout();
      expect(app.debugLiveOwners.activeWorkout, isFalse);
      expect(engine.reconciles, greaterThan(0),
          reason: 'stop nudges the engine so it can drop the streams');
      await finish(app);
    });
  });

  group('stopWorkout', () {
    test('with nothing live it is a no-op: no notify, no write, no release',
        () async {
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      final ticks = TickCounter(app);
      await app.stopWorkout();
      expect(ticks.ticks, 0);
      expect(app.logLines, isEmpty);
      expect(spies.liveActivity, isEmpty);
      expect(spies.keepAwake, isEmpty);
      ticks.stop();
    });

    test('an unmeasured session banks status done, nullable measures left '
        'null, and clears every live field', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        app.engine.state.generation = 'gen5';
        app.startWorkout(workoutId: 'w4-stop', type: 'strength');
        backdate(app, const Duration(minutes: 2));
        final startMs = app.activeWorkout!.startTime.millisecondsSinceEpoch;
        await sessionLanded('w4-stop');
        final rev = app.insightsRevision.value;
        await app.stopWorkout();
        await settleMs(300);
        expect(app.activeWorkout, isNull);
        expect(app.workoutStepsMeasured, isNull);
        expect(app.liveZone, isNull);
        expect(probe.active(kTick), isEmpty, reason: 'the tick is cancelled');
        expect(app.insightsRevision.value, rev + 1,
            reason: 'the Workout tab hears the session landed');
        final row = (await sessionRow('w4-stop'))!;
        expect(row['status'], 'done');
        expect(row['type'], 'strength');
        expect(row['source'], 'manual');
        expect(row['device_family'], 'gen5');
        expect(row['created_at'], startMs);
        expect(row['start_ts'], startMs ~/ 1000);
        expect(row['end_ts'] as int, greaterThanOrEqualTo(startMs ~/ 1000));
        expect(row['calories'], isNull);
        expect(row['strain'], isNull);
        expect(row['max_hr'], isNull);
        expect(row['steps'], isNull);
        expect(row['cadence_spm'], isNull);
        expect(row['duration_min'], 2);
        expect(row['zone_min_json'], '[]');
        expect(app.logLines,
            contains('Live session ended. No calorie anchors in the profile.'));
        await finish(app);
      });
    });

    test('notifies once for the held-derive release, once more for the '
        'scheduler\'s own re-read, and once for the stop itself', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-notify', type: 'strength');
      await sessionLanded('w4-notify');
      final ticks = TickCounter(app);
      await app.stopWorkout();
      await settleMs(300);
      expect(ticks.ticks, 3);
      ticks.stop();
      await finish(app);
    });

    test('releases the display, ends the Live Activity and ends the '
        'workout\'s hold on the display wake', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-rel', type: 'strength');
      await sessionLanded('w4-rel');
      await app.stopWorkout();
      await until(() =>
          spies.keepAwake.length >= 2 && spies.liveActivity.length >= 2);
      expect(spies.keepAwake, [true, false]);
      expect(spies.liveActivityMethods, ['start', 'end']);
      expect(ScreenWake.owners, isNot(contains('workout')));
      await finish(app);
    });

    test('stop keeps the strap stamp when the link has dropped (the row is '
        'INSERT OR REPLACE)', () async {
      final app = AppState.forTesting();
      app.engine.state.generation = 'gen5';
      app.startWorkout(workoutId: 'w4-stamp', type: 'strength');
      await sessionLanded('w4-stamp');
      app.engine.state.generation = null;
      backdate(app, const Duration(minutes: 2));
      await app.stopWorkout();
      expect((await sessionRow('w4-stamp'))!['device_family'], 'gen5');
      await finish(app);
    });

    test('a measured session banks its peak, zone minutes and kcal; the '
        'duration is wall clock (2 min here)', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        app.user = {..._user};
        app.engine.state.generation = 'gen4';
        app.startWorkout(workoutId: 'w4-meas', type: 'strength');
        await sessionLanded('w4-meas');
        backdate(app, const Duration(minutes: 2));
        // Strain is priced on the user's own quiet-waking level: three days
        // on file, and the anchor refresh awaited so the live session has it.
        for (var d = 1; d <= 3; d++) {
          final n = DateTime.now();
          await LocalDb.putMetricSeriesValue(
              DateTime(n.year, n.month, n.day - d).toIso8601String().substring(0, 10),
              'quiet_hrr', 0.20);
        }
        await app.debugRefreshNightlyRhr();
        setLiveHr(app, 150);
        final tick = probe.active(kTick).single;
        for (var i = 0; i < 90; i++) {
          tick.fire();
        }
        final w = app.activeWorkout!;
        expect(w.currentHr, 150);
        expect(w.zoneSeconds.reduce((a, b) => a + b), 90);
        await app.stopWorkout();
        final row = (await sessionRow('w4-meas'))!;
        expect((row['max_hr'] as num) > 0, isTrue);
        expect(row['zone_min_json'], isNot('[]'));
        expect(row['calories'], isNotNull);
        expect(row['strain'], isNotNull);
        expect(row['duration_min'], 2);
        await finish(app);
      });
    });

    test('a second stop right after the first is a no-op', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-twice', type: 'strength');
      await sessionLanded('w4-twice');
      await app.stopWorkout();
      final rev = app.insightsRevision.value;
      final ticks = TickCounter(app);
      await app.stopWorkout();
      expect(ticks.ticks, 0);
      expect(app.insightsRevision.value, rev);
      ticks.stop();
      await finish(app);
    });

    test('two stops that overlap share one stop: one write, one insights '
        'bump, one Live Activity end, and neither caller throws', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-overlap', type: 'strength');
      await sessionLanded('w4-overlap');
      final rev = app.insightsRevision.value;
      final hold = await DbHold.acquire();
      // The first stop parks on the write; the second arrives while it is
      // still parked, as a resume-from-Live-Activity stop and a tap on Finish
      // can.
      backdate(app, const Duration(minutes: 2));
      final first = app.stopWorkout();
      await settleMs(100);
      final second = app.stopWorkout();
      await settleMs(100);
      expect(app.activeWorkout, isNotNull, reason: 'both wait on the write');
      await hold.release();
      await first;
      await second;
      expect(app.activeWorkout, isNull);
      expect((await sessionRow('w4-overlap'))!['status'], 'done');
      expect(app.insightsRevision.value, rev + 1);
      await until(() => spies.liveActivityMethods.contains('end'));
      await settleMs(200);
      expect(spies.liveActivityMethods.where((m) => m == 'end'), hasLength(1));
      await finish(app);
    });

    test('a workout can be started again after a stop, with a fresh state',
        () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        app.startWorkout(workoutId: 'w4-one', type: 'strength');
        await sessionLanded('w4-one');
        final first = probe.active(kTick).single;
        final one = app.activeWorkout;
        await app.stopWorkout();
        app.startWorkout(workoutId: 'w4-two', type: 'running');
        await sessionLanded('w4-two');
        expect(identical(app.activeWorkout, one), isFalse);
        expect(app.activeWorkout!.workoutId, 'w4-two');
        expect(app.activeWorkout!.zoneSeconds.every((s) => s == 0), isTrue);
        expect(first.cancelled, isTrue);
        expect(probe.active(kTick), hasLength(1));
        await finish(app);
      });
    });

    test('a stop retires the auto-detected suggestion it covers, and with '
        'health sync off exports nothing', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-sug', type: 'strength');
      await sessionLanded('w4-sug');
      backdate(app, const Duration(minutes: 20));
      final start = app.activeWorkout!.startTime.millisecondsSinceEpoch ~/ 1000;
      await openActivityWindow();
      await LocalDb.putWorkoutSuggestion({
        'id': 'sug-w4',
        'date': '2026-01-01',
        'start_ts': start + 60,
        'end_ts': start + 300,
        'dismissed': 0,
        'created_at': DateTime.now().millisecondsSinceEpoch,
      });
      expect(
          (await LocalDb.activeWorkoutSuggestions())
              .where((s) => s['id'] == 'sug-w4'),
          hasLength(1),
          reason: 'the suggestion is pending before the stop');
      await app.stopWorkout();
      expect(
          (await LocalDb.activeWorkoutSuggestions())
              .where((s) => s['id'] == 'sug-w4'),
          isEmpty);
      expect(spies.health, isEmpty);
      await finish(app);
    });
  });

  group('the pack weight on a stopped ruck', () {
    // The weight lives on the live draft; a stop that does not read it from
    // there loses it whenever the session is ended by anything but the live
    // screen's Finish button.
    test('stopWorkout alone banks load_kg and body_kg on the row', () async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-ruck', type: 'rucking');
      LiveDraft.begin(activityByName('rucking')!, weightKg: 72.5)
          .put('load_kg', 15.0);
      await sessionLanded('w4-ruck');
      backdate(app, const Duration(minutes: 1));
      await app.stopWorkout();
      await settleMs(300);
      final row = (await sessionRow('w4-ruck'))!;
      expect(row['status'], 'done');
      expect(row['load_kg'], 15.0);
      expect(row['body_kg'], 72.5);
      await finish(app);
    });

    test('a strength session keeps the body weight for a dip, not a bench',
        () async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final a = allActivities.firstWhere((a) => a.track == Track.sets);
      for (final (key, kept) in [('dip', 72.5), ('bench_press', null)]) {
        final app = AppState.forTesting();
        final id = 'w4-lift-$key';
        app.startWorkout(workoutId: id, type: a.typeKey);
        LiveDraft.begin(a, weightKg: 72.5).put('sets', [
          {'k': key, 'reps': 5, 'kg': 20.0}
        ]);
        await sessionLanded(id);
        backdate(app, const Duration(minutes: 1));
        await app.stopWorkout();
        await settleMs(300);
        final row = (await sessionRow(id))!;
        expect(row['load_kg'], isNull);
        expect(row['body_kg'], kept);
        await finish(app);
        LiveDraft.clear();
      }
    });

    test('a retried stop keeps what the row already holds', () async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-ruck-retry', type: 'rucking');
      await sessionLanded('w4-ruck-retry');
      await LocalDb.setSessionLoad('w4-ruck-retry', 9.0, bodyKg: 80.0);
      backdate(app, const Duration(minutes: 1));
      await app.stopWorkout();
      await settleMs(300);
      final row = (await sessionRow('w4-ruck-retry'))!;
      expect(row['load_kg'], 9.0);
      expect(row['body_kg'], 80.0);
      await finish(app);
    });

    // The row of a ruck still running is in the history list, and its summary
    // has the stepper. A weight put right there is newer than the draft.
    test('a weight corrected on the row while the ruck is live is the one '
        'banked, and the draft still gives the body weight', () async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-ruck-fixed', type: 'rucking');
      LiveDraft.begin(activityByName('rucking')!, weightKg: 72.5)
          .put('load_kg', 10.0);
      await sessionLanded('w4-ruck-fixed');
      await LocalDb.setSessionLoad('w4-ruck-fixed', 12.5);
      backdate(app, const Duration(minutes: 1));
      await app.stopWorkout();
      await settleMs(300);
      final row = (await sessionRow('w4-ruck-fixed'))!;
      expect(row['status'], 'done');
      expect(row['load_kg'], 12.5);
      expect(row['body_kg'], 72.5);
      await finish(app);
    });

    // The read and the replace share one transaction in putSession, so a row
  // that does not name the distance cannot blank one saved a moment earlier.
  test('putSession keeps a stored entered distance when the row omits it, '
      'and takes the one it names', () async {
    await LocalDb.putSession({
      'id': 'w4-keep',
      'start_ts': 1000,
      'type': 'treadmill_ruck',
      'status': 'live',
      'source': 'manual',
      'created_at': 1000000,
      'entered_distance_m': 2500.0,
    });
    await LocalDb.putSession({
      'id': 'w4-keep',
      'start_ts': 1000,
      'end_ts': 2000,
      'type': 'treadmill_ruck',
      'status': 'done',
      'source': 'manual',
      'created_at': 1000000,
    });
    expect((await sessionRow('w4-keep'))!['entered_distance_m'], 2500.0);
    await LocalDb.putSession({
      'id': 'w4-keep',
      'start_ts': 1000,
      'end_ts': 2000,
      'type': 'treadmill_ruck',
      'status': 'done',
      'source': 'manual',
      'created_at': 1000000,
      'entered_distance_m': null,
    });
    expect((await sessionRow('w4-keep'))!['entered_distance_m'], isNull);
  });

  // The summary that opens at Finish is built from the draft. After a
    // correction on the row it has to carry the row's weight, or its stepper
    // starts from the old one and writes over the correction.
    test('the result handed to the summary at Finish carries the weight the '
        'row holds, not the draft\'s', () async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final app = AppState.forTesting();
      final ruck = activityByName('rucking')!;
      app.startWorkout(workoutId: 'w4-ruck-shown', type: 'rucking');
      LiveDraft.begin(ruck, weightKg: 72.5).put('load_kg', 10.0);
      await sessionLanded('w4-ruck-shown');
      await LocalDb.setSessionLoad('w4-ruck-shown', 15.0);
      backdate(app, const Duration(minutes: 1));
      final saved = await activityHost(app).onFinish!(ActivityResult(ruck,
          start: DateTime.now(),
          duration: const Duration(minutes: 1),
          loadKg: 10.0,
          bodyKg: 72.5));
      await settleMs(300);
      expect(saved.sessionId, 'w4-ruck-shown');
      expect(saved.loadKg, 15.0);
      expect(saved.bodyKg, 72.5);
      expect((await sessionRow('w4-ruck-shown'))!['load_kg'], 15.0);
      await finish(app);
    });

    test('a session of another activity never gets a load_kg, whatever the '
        'draft holds', () async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-walk', type: 'walking');
      LiveDraft.begin(activityByName('rucking')!, weightKg: 72.5)
          .put('load_kg', 15.0);
      await sessionLanded('w4-walk');
      backdate(app, const Duration(minutes: 1));
      await app.stopWorkout();
      await settleMs(300);
      final row = (await sessionRow('w4-walk'))!;
      expect(row['load_kg'], isNull);
      expect(row['body_kg'], isNull);
      await finish(app);
    });
  });

  // The stop replaces the whole row, and the row of a session still running
  // is in the history list with the distance field on its summary.
  test('a distance typed on the row while a treadmill ruck is live survives '
      'the stop', () async {
    final app = AppState.forTesting();
    app.startWorkout(workoutId: 'w4-belt', type: 'treadmill_ruck');
    await sessionLanded('w4-belt');
    await LocalDb.setSessionEnteredDistance('w4-belt', 3200.0);
    backdate(app, const Duration(minutes: 2));
    await app.stopWorkout();
    await settleMs(300);
    final row = (await sessionRow('w4-belt'))!;
    expect(row['status'], 'done');
    expect(row['entered_distance_m'], 3200.0);
    await finish(app);
  });

  // The summary that opens at Finish is built from the draft, which never held
  // the distance: without the row's it opens on an empty field.
  test('the result handed to the summary at Finish carries a distance typed '
      'on the row while the treadmill ruck was live', () async {
    final app = AppState.forTesting();
    final belt = activityByName('treadmill_ruck')!;
    app.startWorkout(workoutId: 'w4-belt-shown', type: 'treadmill_ruck');
    await sessionLanded('w4-belt-shown');
    await LocalDb.setSessionEnteredDistance('w4-belt-shown', 3200.0);
    backdate(app, const Duration(minutes: 2));
    final saved = await activityHost(app).onFinish!(ActivityResult(belt,
        start: DateTime.now(), duration: const Duration(minutes: 1)));
    await settleMs(300);
    expect(saved.sessionId, 'w4-belt-shown');
    expect(saved.enteredKm, 3.2);
    await finish(app);
  });

  test('a set write held up past the finish leaves the finished log alone',
      () async {
    await Prefs.ensureLoaded();
    addTearDown(LiveDraft.clear);
    addTearDown(() => LiveDraft.stored = Future<void>.value());
    LoggedSet set(int reps) =>
        LoggedSet('bench_press', reps, loadKg: 40, at: DateTime.now());
    final app = AppState.forTesting();
    app.startWorkout(workoutId: 'w4-sets', type: 'weight_training');
    await sessionLanded('w4-sets');
    backdate(app, const Duration(minutes: 2));
    final host = activityHost(app);
    final slow = Completer<void>();
    LiveDraft.stored = slow.future;
    host.onSets!([set(8)]);
    await host.onFinish!(ActivityResult(activityByName('weight_training')!,
        start: DateTime.now(),
        duration: const Duration(minutes: 2),
        strength: StrengthLog([set(8), set(6)])));
    slow.complete();
    await settleMs(300);
    expect([for (final r in await LocalDb.strengthSets('w4-sets')) r['reps']],
        [8, 6]);
    await finish(app);
  });

  test('a lock-screen Finish read hours later ends the draft clock and the '
      'interval rounds at the tap', () async {
    await Prefs.ensureLoaded();
    addTearDown(LiveDraft.clear);
    final app = AppState.forTesting();
    final hiit = activityByName('HIIT')!;
    app.startWorkout(workoutId: 'w4-late', type: hiit.typeKey);
    await sessionLanded('w4-late');
    backdate(app, const Duration(hours: 3));
    final start = app.activeWorkout!.startTime;
    final draft = LiveDraft.begin(hiit, startedAt: start);
    final host = activityHost(app);
    spies.widgetFlags['end_session_at_ms'] =
        start.add(const Duration(minutes: 20, seconds: 5)).millisecondsSinceEpoch;
    spies.widgetFlags['end_session'] = true;
    await app.maybeFinishFromLiveActivity();
    expect(app.activeWorkout, isNull);
    expect(draft.elapsedSec, closeTo(1205, 1));

    final saved = await LiveDraft.readAs(
        draft,
        () => host.onFinish!(ActivityResult(hiit,
            start: start,
            duration: const Duration(hours: 3),
            rounds: List.filled(24, const IntervalRound(45, 30)))));
    await settleMs(300);
    expect(saved.duration.inMinutes, 20);
    expect(saved.rounds, hasLength(16));
    await finish(app);
  });

  test('finishing during the last rest keeps that round on the saved result',
      () async {
    await Prefs.ensureLoaded();
    addTearDown(LiveDraft.clear);
    final app = AppState.forTesting();
    final hiit = activityByName('HIIT')!;
    app.startWorkout(workoutId: 'w4-rest', type: hiit.typeKey);
    await sessionLanded('w4-rest');
    // 10 s into the 8th rest of 50/20.
    backdate(app, const Duration(seconds: 7 * 70 + 50 + 10));
    final start = app.activeWorkout!.startTime;
    LiveDraft.begin(hiit,
        workSec: 50, restSec: 20, rounds: 8, startedAt: start);
    final saved = await activityHost(app).onFinish!(ActivityResult(hiit,
        start: start,
        duration: const Duration(seconds: 550),
        rounds: [
          ...List.filled(7, const IntervalRound(50, 20)),
          const IntervalRound(50, 10),
        ]));
    await settleMs(300);
    expect(saved.rounds, hasLength(8));
    expect(saved.rounds.last.restSec, 10);
    await finish(app);
  });

  group('roundsRunBy, 45/30', () {
    List<int> rests(int ran, List<int> rest) => [
          for (final r in roundsRunBy(
              ran, [for (final x in rest) IntervalRound(45, x)], 45, 30))
            r.restSec
        ];
    final full = List.filled(24, 30);

    test('a round finished in its rest is kept with the rest taken', () {
      expect(rests(580, [...full.take(7), 10]), [...full.take(7), 10]);
      expect(rests(55, [10]), [10]);
    });
    test('rounds counted on after the stop go, and the last rest is cut', () {
      expect(rests(580, full), [...full.take(7), 10]);
      expect(rests(560, full), full.take(7)); // mid-work of round 8
      expect(rests(600, full), full.take(8));
      expect(rests(20, full), isEmpty);
    });
    test('a stop clock one second behind the screen loses nothing', () {
      expect(rests(44, [0]), [0]); // the flip to rest
      expect(rests(54, [10]), [10]);
      expect(rests(599, full.take(8).toList()), full.take(8));
    });
  });

  // B7: a session finished under a minute with nothing typed is not stored,
  // so the finish has no row to write against and the summary none to rate.
  test('a session finished under a minute hands back no session id and '
      'leaves no row', () async {
    final app = AppState.forTesting();
    app.startWorkout(workoutId: 'w4-short', type: 'volleyball');
    await sessionLanded('w4-short');
    final saved = await activityHost(app).onFinish!(
      ActivityResult(
        activityByName('volleyball')!,
        start: DateTime.now(),
        duration: const Duration(seconds: 30),
      ),
    );
    await settleMs(300);
    expect(saved.sessionId, isNull);
    expect(app.activeWorkout, isNull);
    expect(await sessionRow('w4-short'), isNull);
    await finish(app);
  });

  // Each clock truncates its own pauses, so at the minute the live screen's
  // and the stop's can fall either side of it. The stop decides what is kept,
  // so the notice follows the stop, not the screen.
  testWidgets('Finish shows the notice when the stop drops the session, with '
      'the screen past a minute', (t) async {
    final app = AppState.forTesting();
    final volleyball = activityByName('volleyball')!;
    await t.runAsync(() async {
      app.startWorkout(workoutId: 'w4-edge', type: 'volleyball');
      await sessionLanded('w4-edge');
    });
    backdate(app, const Duration(seconds: 30));
    // The screen reads its clock off a draft that began 61 s ago.
    addTearDown(LiveDraft.clear);
    await t.runAsync(Prefs.ensureLoaded);
    Prefs.setString(
      'live.session_draft',
      jsonEncode({
        'a': volleyball.typeKey,
        'v': 2,
        'start': nowMs() - 61000,
        'paused_sec': 0,
        'data': <String, Object?>{},
      }),
    );
    LiveDraft.debugForget();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) => TextButton(
              onPressed: () => Navigator.of(c).push(
                MaterialPageRoute<void>(
                  builder: (_) => liveFor(volleyball, host: activityHost(app)),
                ),
              ),
              child: const Text('Start'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Start'));
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 1));
    expect(
      LiveDraft.current?.elapsedSec,
      greaterThanOrEqualTo(61),
      reason: 'the screen is past a minute',
    );
    await t.tap(find.bySemanticsLabel('Finish session'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.text('Finish'));
    for (var i = 0; i < 12; i++) {
      await t.runAsync(() => settleMs(100));
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(ActivitySummary), findsNothing);
    expect(find.text('Too short to save'), findsOneWidget);
    expect(await t.runAsync(() => sessionRow('w4-edge')), isNull);
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    await t.runAsync(() => finish(app));
  });

  group('a stop whose write fails', () {
    test('goes on counting reps; a stop that saves ends the count', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting()..countRepsEnabled = true;
        app.startWorkout(workoutId: 'w4-reps', type: 'weight_training');
        await sessionLanded('w4-reps');
        backdate(app, const Duration(minutes: 5));
        app.countReps('barbell_curl', (_) {});
        expect(app.debugCountingReps, isTrue);
        final restore = await breakSessionWrites();
        final stop = app.stopWorkout();
        await expectLater(stop, throwsA(anything));
        expect(app.debugCountingReps, isTrue, reason: 'same workout, resumed');

        await restore();
        await app.stopWorkout();
        expect(app.activeWorkout, isNull);
        expect(app.debugCountingReps, isFalse);
        app.startWorkout(workoutId: 'w4-reps2', type: 'weight_training');
        expect(app.debugCountingReps, isFalse, reason: 'not the next workout');
        await finish(app);
      });
    });

    test('stays live and rethrows, with the teardown undone: tick, display and '
        'route recorder resumed, the Live Activity left running, nothing '
        'exported or bumped',
        () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        app.healthSyncEnabled = true;
        app.engine.state.generation = 'gen5';
        app.startWorkout(workoutId: 'w4-fail', type: 'running');
        await sessionLanded('w4-fail');
        await until(() => app.routeTracker != null && spies.geoListening);
        backdate(app, const Duration(minutes: 5));
        final restore = await breakSessionWrites();
        final rev = app.insightsRevision.value;
        final ticks = TickCounter(app);
        await expectLater(app.stopWorkout(), throwsA(anything));
        await settleMs(300);

        expect(app.activeWorkout, isNotNull, reason: 'kept as the only copy');
        expect(probe.active(kTick), hasLength(1), reason: 'tick resumed');
        await until(() => app.routeTracker != null);
        expect(spies.geoCancels, 1, reason: 'the first recorder was dropped');
        expect(spies.keepAwake, [true, false, true]);
        expect(app.logLines,
            contains('[derive-scheduler] workout ended — derive may run'));
        expect(spies.liveActivityMethods, ['start'],
            reason: 'the Live Activity ends only after the row is durable');
        expect(
            app.logLines.any((l) => l.startsWith(
                '[workout] could not save session w4-fail:') &&
                l.endsWith('— keeping it live')),
            isTrue);
        expect(app.insightsRevision.value, rev);
        expect(spies.health, isEmpty);
        expect(ticks.ticks, greaterThanOrEqualTo(2),
            reason: 'the hold release and the write failure both notify');

        await restore();
        await app.stopWorkout();
        expect(app.activeWorkout, isNull);
        expect((await sessionRow('w4-fail'))!['status'], 'done');
        expect(app.insightsRevision.value, rev + 1);
        await until(() => spies.liveActivityMethods.contains('end'));
        expect(spies.liveActivityMethods, ['start', 'end']);
        await until(() => spies.health.isNotEmpty);
        expect(spies.keepAwake, [true, false, true, false]);
        ticks.stop();
        await finish(app);
      });
    });

    test('with the row still readable: the write alone keeps it live, and '
        'the retry finishes it', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        app.engine.state.generation = 'gen5';
        app.startWorkout(workoutId: 'w4-wfail', type: 'running');
        await sessionLanded('w4-wfail');
        backdate(app, const Duration(minutes: 5));
        final restore = await breakSessionInserts();
        final rev = app.insightsRevision.value;
        expect((await sessionRow('w4-wfail'))!['status'], 'live',
            reason: 'the read the stop makes first still works');
        await expectLater(app.stopWorkout(), throwsA(anything));
        await settleMs(300);

        expect(app.activeWorkout, isNotNull, reason: 'kept as the only copy');
        expect(
            app.logLines.any((l) =>
                l.startsWith('[workout] could not save session w4-wfail:') &&
                l.contains('sessions refuses the write') &&
                l.endsWith('— keeping it live')),
            isTrue);
        expect(app.insightsRevision.value, rev);
        expect((await sessionRow('w4-wfail'))!['status'], 'live');

        await restore();
        await app.stopWorkout();
        expect(app.activeWorkout, isNull);
        expect((await sessionRow('w4-wfail'))!['status'], 'done');
        expect(app.insightsRevision.value, rev + 1);
        await finish(app);
      });
    });
  });

  group('the order stop and delete run in', () {
    test('a tally save still in flight when stop is called cannot outlive '
        'the stop\'s delete of that row', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        app.user = {..._user};
        app.engine.state.generation = 'gen4';
        app.startWorkout(workoutId: 'w4-ord', type: 'strength');
        await sessionLanded('w4-ord');
        setLiveHr(app, 150);
        final hold = await DbHold.acquire();
        probe.active(kTick).single.fire(); // dispatches the save, now blocked
        backdate(app, const Duration(minutes: 2));
        final stopping = app.stopWorkout();
        await settleMs(100);
        expect(app.activeWorkout, isNotNull, reason: 'stop waits on the write');
        await hold.release();
        await stopping;
        await settleMs(200);
        expect((await sessionRow('w4-ord'))!['status'], 'done');
        expect(await LocalDb.liveWorkoutTally('w4-ord'), isNull,
            reason: 'the save landed first and the delete after it');
        await finish(app);
      });
    });

    test('the same for a delete of the live workout', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        app.repo = _WorkoutRepo((_) {});
        app.user = {..._user};
        app.engine.state.generation = 'gen4';
        app.startWorkout(workoutId: 'w4-ord2', type: 'strength');
        await sessionLanded('w4-ord2');
        setLiveHr(app, 150);
        final hold = await DbHold.acquire();
        probe.active(kTick).single.fire();
        final deleting = app.deleteWorkout('w4-ord2');
        await settleMs(100);
        await hold.release();
        await deleting;
        await settleMs(200);
        expect(await LocalDb.liveWorkoutTally('w4-ord2'), isNull);
        await finish(app);
      });
    });
  });

  group('deleteWorkout', () {
    test('deleting a stored workout that is not live only asks the repo',
        () async {
      final app = AppState.forTesting();
      final repo = _WorkoutRepo((_) {});
      app.repo = repo;
      app.startWorkout(workoutId: 'w4-live', type: 'strength');
      await sessionLanded('w4-live');
      final ticks = TickCounter(app);
      await app.deleteWorkout('some-other');
      expect(repo.calls, ['delete:some-other']);
      expect(app.activeWorkout!.workoutId, 'w4-live');
      expect(ticks.ticks, 0);
      ticks.stop();
      await finish(app);
    });

    test('deleting the live one tears the session down WITHOUT saving it: '
        'tick cancelled, display released, Live Activity ended, three '
        'notifies, no sessions bump', () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        final repo = _WorkoutRepo((_) {});
        app.repo = repo;
        app.startWorkout(workoutId: 'w4-del', type: 'strength');
        await sessionLanded('w4-del');
        final rev = app.insightsRevision.value;
        final ticks = TickCounter(app);
        await app.deleteWorkout('w4-del');
        await settleMs(300);
        expect(repo.calls, ['delete:w4-del']);
        expect(app.activeWorkout, isNull);
        expect(probe.active(kTick), isEmpty);
        expect(ticks.ticks, 3);
        expect(app.insightsRevision.value, rev,
            reason: 'nothing was saved, so no sessions bump');
        await until(() =>
            spies.keepAwake.length >= 2 && spies.liveActivity.length >= 2);
        expect(spies.keepAwake, [true, false]);
        expect(spies.liveActivityMethods, ['start', 'end']);
        expect(app.debugLiveOwners.activeWorkout, isFalse);
        expect(app.logLines,
            contains('[derive-scheduler] workout ended — derive may run'));
        expect((await sessionRow('w4-del'))!['status'], 'live',
            reason: 'the fake repo deleted nothing, and the teardown writes '
                'no row of its own');
        ticks.stop();
        await finish(app);
      });
    });

    test('teardown runs BEFORE the row is deleted: by the time the repo is '
        'asked, the workout is gone, the tick cancelled, the display and '
        'derive hold released and the route tail flushed under its id',
        () async {
      final probe = TimerProbe();
      await probe.run(() async {
        final app = AppState.forTesting();
        late final Map<String, Object?> atDelete;
        final repo = _WorkoutRepo((id) {
          atDelete = {
            'workout': app.activeWorkout,
            'tick': probe.active(kTick).length,
            'owners': ScreenWake.owners.contains('workout'),
            'tracker': app.routeTracker,
            'geoCancels': spies.geoCancels,
            'release': app.logLines.contains(
                '[derive-scheduler] workout ended — derive may run'),
          };
        });
        app.repo = repo;
        app.startWorkout(workoutId: 'w4-order', type: 'running');
        await sessionLanded('w4-order');
        await until(() => app.routeTracker != null && spies.geoListening);
        spies.emitFix(51.0, 0.0);
        spies.emitFix(51.001, 0.0);
        await until(() => app.routeTracker!.pointCount >= 2);
        expect(await LocalDb.routePoints('w4-order'), isEmpty,
            reason: 'still sitting in the tracker\'s batch buffer');
        await app.deleteWorkout('w4-order');
        expect(atDelete['workout'], isNull);
        expect(atDelete['tick'], 0);
        expect(atDelete['owners'], isFalse);
        expect(atDelete['tracker'], isNull);
        expect(atDelete['geoCancels'], 1);
        expect(atDelete['release'], isTrue);
        expect(await LocalDb.routePoints('w4-order'), hasLength(2),
            reason: 'flushed by the teardown, before the repo delete ran');
        await finish(app);
      });
    });

    test('a repo that throws still leaves the session torn down, notifies '
        'from the finally, and rethrows', () async {
      final app = AppState.forTesting();
      final repo = _WorkoutRepo((_) {})..deleteThrows = StateError('nope');
      app.repo = repo;
      app.startWorkout(workoutId: 'w4-delthrow', type: 'strength');
      await sessionLanded('w4-delthrow');
      final ticks = TickCounter(app);
      await expectLater(app.deleteWorkout('w4-delthrow'), throwsStateError);
      expect(app.activeWorkout, isNull);
      expect(app.debugLiveOwners.activeWorkout, isFalse);
      await settleMs(200);
      expect(ticks.ticks, 3);
      expect((await sessionRow('w4-delthrow'))!['status'], 'live',
          reason: 'the row stays live for the next launch\'s reconcile');
      await until(() => spies.liveActivityMethods.contains('end'));
      ticks.stop();
      await finish(app);
    });

    test('the notify waits for the repo: with the delete still pending the '
        'session is already gone but the only notify so far is the '
        'scheduler\'s', () async {
      final app = AppState.forTesting();
      final repo = _WorkoutRepo((_) {})..deleteGate = Completer<void>();
      app.repo = repo;
      app.startWorkout(workoutId: 'w4-pend', type: 'strength');
      await sessionLanded('w4-pend');
      final ticks = TickCounter(app);
      final deleting = app.deleteWorkout('w4-pend');
      await until(() => repo.calls.isNotEmpty);
      expect(app.activeWorkout, isNull);
      final before = ticks.ticks;
      repo.deleteGate!.complete();
      await deleting;
      expect(ticks.ticks, before + 1, reason: 'the finally block\'s notify');
      ticks.stop();
      await finish(app);
    });

    test('with no repo the live session is still torn down', () async {
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-norepo', type: 'strength');
      await sessionLanded('w4-norepo');
      await app.deleteWorkout('w4-norepo');
      expect(app.activeWorkout, isNull);
      await finish(app);
    });
  });

  group('ended away from the live screen', () {
    Future<Object?> privateAfterStop(String type, {bool? draft}) async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-priv', type: type);
      await sessionLanded('w4-priv');
      backdate(app, const Duration(minutes: 2));
      if (draft != null) {
        // The draft has to belong to the backdated start: move it back.
        app.activeWorkout = backdated(app.activeWorkout!, Duration.zero);
        LiveDraft.begin(activityByName(type)!, private: draft).put('sets', [1]);
      }
      await app.stopWorkout();
      await settleMs(300);
      final v = (await sessionRow('w4-priv'))!['private'];
      await finish(app);
      return v;
    }

    test('a private-by-default session with no draft is stored private',
        () async => expect(await privateAfterStop('intimacy'), 1));
    test('setup\'s private toggle is stored with the row',
        () async => expect(await privateAfterStop('walking', draft: true), 1));
    test('private switched off on setup stays off',
        () async => expect(await privateAfterStop('intimacy', draft: false), 0));

    test('Finish on a screen whose session already ended saves its sets',
        () async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final app = AppState.forTesting();
      final a = activityByName('weight_training')!;
      app.startWorkout(workoutId: 'w4-ext', type: a.typeKey);
      await sessionLanded('w4-ext');
      backdate(app, const Duration(minutes: 2));
      final draft = LiveDraft.begin(a);
      app.activeWorkout!.maxHrSeen = 150;
      final host = activityHost(app);
      await app.stopWorkout();
      // A session started since must not be stopped by it.
      app.startWorkout(workoutId: 'w4-next', type: 'walking');
      await sessionLanded('w4-next');
      final next = LiveDraft.begin(activityByName('walking')!);
      expect(LiveDraft.readAs(draft, () => host.feed!()).maxHr, 150,
          reason: 'the old screen keeps its own tallies');
      final result = ActivityResult(a,
          start: DateTime.now(),
          duration: const Duration(minutes: 9),
          strength: StrengthLog(
              [LoggedSet('bench_press', 5, loadKg: 60, at: DateTime.now())]));
      final saved =
          await LiveDraft.readAs(draft, () => host.onFinish!(result));
      expect(next.data['session_id'], isNull,
          reason: 'the old id stays off the newer draft');
      expect(LiveDraft.current, same(next));
      expect(saved.sessionId, 'w4-ext');
      expect(saved.duration.inMinutes, 2, reason: 'the stop\'s clock');
      expect(await LocalDb.strengthSets('w4-ext'), hasLength(1));
      expect(app.activeWorkout?.workoutId, 'w4-next');
      await finish(app);
    });

    test('a retried finish ends the session at the first tap', () async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final app = AppState.forTesting();
      app.startWorkout(workoutId: 'w4-retry-end', type: 'walking');
      await sessionLanded('w4-retry-end');
      backdate(app, const Duration(minutes: 5));
      final host = activityHost(app);
      final result = ActivityResult(activityByName('walking')!,
          start: DateTime.now(), duration: const Duration(minutes: 5));
      final restore = await breakSessionInserts();
      await expectLater(host.onFinish!(result), throwsA(anything));
      final failedBy = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await restore();
      await settleMs(2100);
      await host.onFinish!(result);
      expect((await sessionRow('w4-retry-end'))!['end_ts'],
          lessThanOrEqualTo(failedBy));
      await finish(app);
    });

    test('one host used for two sessions finishes the second as itself',
        () async {
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);
      final app = AppState.forTesting();
      final a = activityByName('walking')!;
      final host = activityHost(app);
      Future<(String, String?)> run() async {
        expect(await host.onStart!(a), isTrue);
        final id = app.activeWorkout!.workoutId!;
        await sessionLanded(id);
        backdate(app, const Duration(minutes: 2));
        final draft = LiveDraft.begin(a);
        final saved = await LiveDraft.readAs(
            draft,
            () => host.onFinish!(ActivityResult(a,
                start: DateTime.now(), duration: const Duration(minutes: 2))));
        LiveDraft.clear();
        return (id, saved.sessionId);
      }

      final (first, firstSaved) = await run();
      expect(firstSaved, first);
      final (second, secondSaved) = await run();
      expect(second, isNot(first));
      expect(secondSaved, second);
      expect(app.activeWorkout, isNull);
      await finish(app);
    });
  });
}


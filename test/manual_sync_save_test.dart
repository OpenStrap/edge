import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/state/sync_controller.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';

import 'support/app_state_derive_harness.dart' show putTodayReadiness;
import 'support/app_state_sync_harness.dart';

const _db = 'manual_sync_save.db';
const _heavySettle = Duration(seconds: 2);

// Observe successful completion separately from retirement by error. A retired
// host must release callers, but must never report the request as successful.
class _Receipt {
  _Receipt(Future<void> request) {
    settled = request.then<void>(
      (_) {
        ended = true;
        succeeded = true;
      },
      onError: (Object error, StackTrace stack) {
        ended = true;
        this.error = error;
      },
    );
  }
  Object? error;
  late final Future<void> settled;
  bool ended = false;
  bool succeeded = false;
}

Future<void> _startHeavy(SyncRig rig, SyncTimers timers) async {
  await rig.settleDerive();
  timers.activeOneShot(_heavySettle).single.fire();
}

Future<String> _seedRescanDay() async {
  final db = await LocalDb.instance;
  final sec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  await db.insert('decoded_onehz', {
    'device_id': LocalDb.kPrimaryDeviceId,
    'rec_ts': sec,
    'ts_ms': sec * 1000,
    'counter': 37,
    'hr': 63,
  });
  return dayLabelOf(DateTime.fromMillisecondsSinceEpoch(sec * 1000));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => deriveDbSetUp(_db));
  tearDown(() => deriveDbTearDown(_db));

  // why: a second pull while Calculate is unfinished reuses this request.
  // # catches: clear the single-flight slot at radio completion.
  // # reaches: first heavy engine call is held after the radio returned.
  test(
    'second trigger joins during calculation without another radio pull',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      final calculate = Completer<void>();
      var entered = false;
      rig.app.debugDeriveRun =
          (profile, {bool heavy = false, onDayDone}) async {
            entered = true;
            await calculate.future;
            return 0;
          };
      rig.app.debugRescanRecent = (_) async => 0;
      final first = _Receipt(rig.app.syncNow());
      try {
        await rig.jobQueued('derive_heavy');
        await _startHeavy(rig, timers);
        await rig.waitFor(() => entered);
        final second = _Receipt(rig.app.syncNow());
        await settleMs(50);
        final pullsDuringCalculate = rig.engine.count('requestForegroundSync');
        final firstEnded = first.ended;
        final secondEnded = second.ended;
        calculate.complete();
        await rig.waitFor(() => !rig.app.deriving);
        await Future.wait([first.settled, second.settled]);
        expect(first.succeeded && second.succeeded, isTrue);
        expect(
          pullsDuringCalculate,
          1,
          reason: 'the unfinished request already owns the radio result',
        );
        expect([firstEnded, secondEnded], [false, false]);
      } finally {
        if (!calculate.isCompleted) calculate.complete();
        await rig.waitFor(() => !rig.app.deriving);
      }
    }),
  );

  // why: a running pass predates new data; only the subsequent queued heavy
  // job covers it. Oracle: two distinct persisted job IDs and two held passes.
  // # catches: await whichever heavy pass is currently running.
  // # reaches: one running and one queued heavy job coexist in real SQLite.
  test(
    'old running completion cannot finish the newly queued request',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      final oldPass = Completer<void>();
      final newPass = Completer<void>();
      final substrateSeen = <List<int>>[];
      final db = await LocalDb.instance;
      // The radio substitute commits decoded rows just as an offload would;
      // the real scheduled pass reads SQLite after taking its job.
      await db.insert('decoded_onehz', {
        'device_id': LocalDb.kPrimaryDeviceId,
        'ts_ms': 1750000011000,
        'rec_ts': 1750000011,
        'counter': 11,
        'hr': 61,
      });
      rig.engine.onRunSync = () => db.transaction((tx) async {
        await tx.insert('decoded_onehz', {
          'device_id': LocalDb.kPrimaryDeviceId,
          'ts_ms': 1750000029000,
          'rec_ts': 1750000029,
          'counter': 29,
          'hr': 93,
        });
        await LocalDb.setCursor('rec_ts_hw', '1750000029', txn: tx);
      });
      rig
          .app
          .debugDeriveRun = (profile, {bool heavy = false, onDayDone}) async {
        final records = await db.query(
          'decoded_onehz',
          columns: ['counter'],
          orderBy: 'rec_ts ASC',
        );
        substrateSeen.add([for (final row in records) row['counter'] as int]);
        await (substrateSeen.length == 1 ? oldPass.future : newPass.future);
        return 0;
      };
      rig.app.debugRescanRecent = (_) async => 0;
      try {
        rig.app.debugDeriveScheduler.requestHeavy();
        await _startHeavy(rig, timers);
        await rig.waitFor(() => substrateSeen.length == 1);
        final oldId = (await LocalDb.computeJobs(
          state: 'running',
        )).single['id'];
        final request = _Receipt(rig.app.syncNow());
        await rig.jobQueued('derive_heavy');
        final newId = (await LocalDb.computeJobs(state: 'queued')).single['id'];
        expect(newId, isNot(oldId));
        expect(rig.engine.count('runSync'), 1);
        oldPass.complete();
        await rig.waitFor(() => !rig.app.deriving);
        await _startHeavy(rig, timers);
        await rig.waitFor(() => substrateSeen.length == 2);
        final runningId = (await LocalDb.computeJobs(
          state: 'running',
        )).single['id'];
        final endedOnOldCompletion = request.ended;
        newPass.complete();
        await rig.waitFor(() => !rig.app.deriving);
        await request.settled;
        expect(substrateSeen, [
          [11],
          [11, 29],
        ]);
        expect(await LocalDb.getCursorInt('rec_ts_hw'), 1750000029);
        expect(runningId, newId);
        expect(request.succeeded, isTrue);
        expect(
          endedOnOldCompletion,
          isFalse,
          reason: 'the old substrate cannot satisfy the new request',
        );
      } finally {
        if (!oldPass.isCompleted) oldPass.complete();
        if (!newPass.isCompleted) newPass.complete();
        await rig.waitFor(() => !rig.app.deriving);
      }
    }),
  );

  // why: retirement must release awaiters without declaring unsaved work Done.
  // No exception type is prescribed: only terminal/non-success is contractual.
  // # catches: treat disposal or a changed reset generation as successful Done.
  // # reaches: request has a durable queued job but has not started calculation.
  for (final retirement in ['dispose', 'reset', 'link']) {
    test(
      '$retirement retires queued request without successful completion',
      syncCase((rig, timers) async {
        rig.engine.link = true;
        final scheduler = rig.app.debugDeriveScheduler;
        var passes = 0;
        rig.app.debugDeriveRun =
            (profile, {bool heavy = false, onDayDone}) async {
              passes++;
              await putTodayReadiness(readiness: 41);
              return 0;
            };
        rig.app.debugRescanRecent = (_) async => 0;
        scheduler.setOffloadActive(true);
        final control = _Receipt(rig.app.syncNow());
        await rig.jobQueued('derive_heavy');
        final controlEndedWhileHeld = control.ended;
        scheduler.setOffloadActive(false);
        await _startHeavy(rig, timers);
        await rig.waitFor(() => passes == 1 && !rig.app.deriving);
        await control.settled;
        final db = await LocalDb.instance;
        expect(control.succeeded, isTrue);
        expect((await db.query('day_result')).single['readiness'], 41);
        expect(await LocalDb.computeJobs(), isEmpty);

        scheduler.setOffloadActive(true);
        final request = _Receipt(rig.app.syncNow());
        await rig.jobQueued('derive_heavy');
        final queued = await LocalDb.computeJobs(state: 'queued');
        expect(queued, hasLength(1));
        final endedBeforeRetirement = request.ended;
        if (retirement == 'dispose') {
          rig.app.dispose();
        } else if (retirement == 'link') {
          await rig.app.endSession();
        } else {
          ResetGate.enter();
          ResetGate.leave();
        }
        await settleMs(50);
        expect(passes, 1, reason: 'only the successful control ran a pass');
        expect(
          (await LocalDb.computeJobs(state: 'queued')).single['id'],
          queued.single['id'],
          reason: 'retiring this host preserves the unsaved durable intent',
        );
        expect(
          request.ended,
          isTrue,
          reason: 'retired awaiters must be released',
        );
        expect(
          request.succeeded,
          isFalse,
          reason: 'no calculation ran and no result was saved',
        );
        // Only a dropped link leaves a save that can still finish.
        expect(request.error,
            retirement == 'link' ? isA<DeriveSaveTimeout>() : isA<StateError>());
        expect(controlEndedWhileHeld, isFalse);
        expect(endedBeforeRetirement, isFalse);
      }, dispose: retirement != 'dispose'),
    );
  }
  // A single revision must expose the saved value before sync reports success.
  // Reading during the sweep would publish the provisional value instead.
  test(
    'one revision publishes saved repository value before receipt success',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      final repo = LocalRepositoryImpl(getProfileMap: () => {});
      final rescanStarted = Completer<void>();
      final rescan = Completer<void>();
      final reads = <Future<Map<String, dynamic>>>[];
      final pendingAtSignal = <bool>[];
      late _Receipt request;
      void readRevision() {
        pendingAtSignal.add(!request.ended);
        reads.add(repo.getDayOverview(todayLabel()));
      }

      rig.app.debugDeriveRun =
          (profile, {bool heavy = false, onDayDone}) async {
            await putTodayReadiness(
              readiness: 31,
              payloadJson: '{"scalars":{"readiness":31}}',
            );
            return 0;
          };
      rig.app.debugRescanRecent = (_) async {
        rescanStarted.complete();
        await rescan.future;
        await putTodayReadiness(
          readiness: 79,
          payloadJson: '{"scalars":{"readiness":79}}',
        );
        return 1;
      };
      rig.app.insightsRevision.addListener(readRevision);
      request = _Receipt(rig.app.syncNow());
      try {
        await rig.jobQueued('derive_heavy');
        await _startHeavy(rig, timers);
        await rescanStarted.future;
        expect((await repo.getDayOverview(todayLabel()))['readiness']['value'], 31);
        expect(reads, isEmpty);
        expect(request.ended, isFalse);
        rescan.complete();
        await request.settled;
        expect(request.succeeded, isTrue);
        expect((await reads.single)['readiness']['value'], 79);
        expect(pendingAtSignal, [true]);
      } finally {
        if (!rescan.isCompleted) rescan.complete();
        rig.app.insightsRevision.removeListener(readRevision);
        await rig.waitFor(() => !rig.app.deriving);
      }
    }),
  );

  // why: each DB boundary can refuse independently. Required rescan exhaustion
  // must not report Done; enqueue/retirement refusals must also release callers.
  for (final fault in ['enqueue', 'rescan', 'retirement', 'ignored delete']) {
    test(
      '$fault failure is non-success and fresh intent can succeed',
      syncCase((rig, timers) async {
        rig.engine.link = true;
        final db = await LocalDb.instance;
        var attempts = 0;
        rig.app.debugDeriveRun =
            (profile, {bool heavy = false, onDayDone}) async {
              attempts++;
              return 0;
            };
        rig.app.debugRescanRecent = (_) async {
          await putTodayReadiness(readiness: 57);
          return 1;
        };
        final table = fault == 'rescan' ? 'day_result' : 'compute_jobs';
        final deleting = fault == 'retirement' || fault == 'ignored delete';
        final operation = deleting ? 'DELETE' : 'INSERT';
        final when = deleting ? "WHEN OLD.state = 'running'" : '';
        final refusal = fault == 'ignored delete'
            ? 'IGNORE'
            : "ABORT, 'injected $fault refusal'";
        await db.execute(
          "CREATE TRIGGER refuse_core BEFORE $operation ON $table $when "
          "BEGIN SELECT RAISE($refusal); END",
        );
        final before = rig.app.insightsRevision.value;
        final request = _Receipt(rig.app.syncNow());
        String? target;
        if (fault != 'enqueue') {
          await rig.jobQueued('derive_heavy');
          target =
              (await LocalDb.computeJobs(state: 'queued')).single['id']
                  as String;
          for (var i = 1; i <= (fault == 'rescan' ? 3 : 1); i++) {
            await _startHeavy(rig, timers);
            await rig.waitFor(
              () => (attempts == i && !rig.app.deriving) || request.ended,
            );
            await settleMs(20);
            if (request.ended) break;
          }
        }
        await request.settled;
        expect(request.ended, isTrue);
        expect(request.succeeded, isFalse);
        final failed = await LocalDb.computeJobs(state: 'failed');
        expect(
          failed.map((r) => r['id']).toList(),
          fault == 'enqueue' ? isEmpty : [target],
        );
        expect(
          attempts,
          fault == 'enqueue'
              ? 0
              : fault == 'rescan'
              ? 3
              : 1,
        );
        if (fault == 'rescan') {
          // Each sweep publishes even when the rescan throws.
          expect(rig.app.insightsRevision.value, before + attempts);
        }
        await db.execute('DROP TRIGGER refuse_core');
        final next = _Receipt(rig.app.syncNow());
        await rig.jobQueued('derive_heavy');
        final nextId = (await LocalDb.computeJobs(
          state: 'queued',
        )).single['id'];
        expect(nextId, isNot(target));
        await _startHeavy(rig, timers);
        await next.settled;
        expect(next.succeeded, isTrue);
        expect((await db.query('day_result')).single['readiness'], 57);
      }),
    );
  }

  test(
    'manual request joins an existing connection and then its backlog',
    syncCase((rig, timers) async {
      final connect = rig.holdConnect();
      final opening = rig.app.openSession();
      await rig.waitFor(() => rig.engine.count('connect') == 1);
      final radio = rig.engine.syncGate = Completer<void>();
      final request = _Receipt(rig.app.syncNow());
      connect.complete();
      await opening;
      await rig.waitFor(() => rig.engine.count('runSync') == 1);
      expect(request.ended, isFalse);
      rig.app.debugRescanRecent = (_) async => 0;
      radio.complete();
      await rig.jobQueued('derive_heavy');
      await _startHeavy(rig, timers);
      await request.settled;
      expect(request.succeeded, isTrue);
      expect(rig.engine.count('connect'), 1);
      expect(rig.passes, [true]);
    }),
  );

  test(
    'manual cold connect and its own stale-link recovery reach saved success',
    syncCase((rig, timers) async {
      rig.app.debugRescanRecent = (_) async {
        await putTodayReadiness(readiness: 63);
        return 1;
      };
      final cold = _Receipt(rig.app.syncNow());
      await rig.jobQueued('derive_heavy');
      await _startHeavy(rig, timers);
      await cold.settled;
      expect(cold.succeeded, isTrue);
      rig.engine.quiet = const Duration(minutes: 5);
      rig.engine.probeAnswer = false;
      final recover = _Receipt(rig.app.syncNow());
      await rig.jobQueued('derive_heavy');
      await _startHeavy(rig, timers);
      await recover.settled;
      expect(recover.succeeded, isTrue);
      expect(rig.engine.count('connect'), 2);
      final db = await LocalDb.instance;
      expect((await db.query('day_result')).single['readiness'], 63);
    }),
  );

  // Why: the real rescan contains errors internally;
  // a coordinator catch alone cannot observe a required-save refusal.
  test(
    'real rescan outcome distinguishes a no-op from a contained DB failure',
    syncCase((rig, timers) async {
      final engine = DerivationEngine();
      final outcomes = <bool>[];
      final db = await LocalDb.instance;
      await engine.rescanRecent(
        const Profile(),
        onOutcome: (failed, error) {
          outcomes.add(failed == 0 && error == null);
        },
      );
      expect(outcomes, [true]);
      await db.execute(
        'ALTER TABLE metric_series RENAME TO held_metric_series',
      );
      try {
        await engine.rescanRecent(
          const Profile(),
          onOutcome: (failed, error) {
            outcomes.add(failed == 0 && error == null);
          },
        );
        expect(outcomes, [true, false]);
      } finally {
        await db.execute(
          'ALTER TABLE held_metric_series RENAME TO metric_series',
        );
      }
    }),
  );

  test(
    'twenty completed sessions with a remaining backlog are incomplete',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      rig.engine.newestTs = 1800000000;
      var frontier = rig.engine.newestTs! - 1000;
      rig.engine.onRunSync = () async {
        await LocalDb.setCursor('rec_ts_hw', '${++frontier}');
      };
      rig.engine.syncScript.addAll(List.filled(20, SyncReport(3, 1, true)));
      final result = expectLater(
        rig.app.syncNow(),
        throwsA(isA<ManualSyncIncomplete>()
            .having((e) => e.report.records, 'records', 60)
            .having((e) => e.report.batches, 'batches', 20)),
      );
      await rig.jobQueued('derive_heavy');
      await _startHeavy(rig, timers);
      await result;
      expect(rig.engine.count('runSync'), 20);
      expect(rig.passes, [true]);
    }),
  );

  test('a failed second half cannot report a saved sweep over an older row',
      () async {
    final day = await _seedRescanDay();
    final engine = DerivationEngine();
    await engine.run(const Profile(), heavy: true, force: true);
    expect(await LocalDb.dayResult(day), isNotNull);
    DerivationEngine.debugFailSecondHalfDays = {day};
    try {
      final failures = <int>[];
      await engine.run(
        const Profile(),
        heavy: true,
        force: true,
        onOutcome: (failed, error) => failures.add(failed),
      );
      expect(failures, [1]);
    } finally {
      DerivationEngine.debugFailSecondHalfDays = {};
    }
  });

  for (final fault in ['transport', 'partial', 'refused']) {
    test(
      '$fault download preserves non-success after required calculation',
      syncCase((rig, timers) async {
        rig.engine.link = true;
        rig.app.debugRescanRecent = (_) async => 0;
        if (fault == 'transport') {
          rig.engine.syncScript.add(StateError('radio broke'));
        }
        if (fault == 'partial') {
          rig.engine.syncScript.add(SyncReport(17, 0, false, ended: true));
        }
        if (fault == 'refused') rig.engine.foregroundSyncAllowed = false;
        Object? error;
        final request = _Receipt(
          rig.app.syncNow().catchError((Object e) {
            error = e;
            throw e;
          }),
        );
        await rig.jobQueued('derive_heavy');
        expect(request.ended, isFalse);
        await _startHeavy(rig, timers);
        await request.settled;
        expect(request.succeeded, isFalse);
        expect(rig.passes, [true]);
        if (fault == 'partial') {
          expect(error, isA<ManualSyncIncomplete>());
          final partial = error as ManualSyncIncomplete;
          expect(
            [
              partial.report.records,
              partial.report.batches,
              partial.report.complete,
            ],
            [17, 0, false],
          );
        }
        rig.engine.foregroundSyncAllowed = true;
        final control = _Receipt(rig.app.syncNow());
        await rig.jobQueued('derive_heavy');
        await _startHeavy(rig, timers);
        await control.settled;
        expect(control.succeeded, isTrue);
      }),
    );
  }

  test(
    'a legacy retry count cannot retire an unsaved manual rescan',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      DerivationEngine.debugFailRescanDays = {await _seedRescanDay()};
      try {
        await LocalDb.setCursor('baseline_sig', 'required-stale');
        await LocalDb.setCursor('baseline_sig_retries', '3');
        rig.app.debugRescanRecent = null; // exercise the real required rescan
        final request = _Receipt(rig.app.syncNow());
        await rig.jobQueued('derive_heavy');
        final id = (await LocalDb.computeJobs(state: 'queued')).single['id'];
        await _startHeavy(rig, timers);
        await rig.waitFor(() => !rig.app.deriving);
        final failedJob = (await LocalDb.computeJobs(state: 'queued')).single;
        expect(failedJob['id'], id);
        expect(failedJob['attempts'], 1);
        expect(await LocalDb.getCursor('baseline_sig'), 'required-stale');
        expect(request.ended, isFalse);
        expect(await LocalDb.dayResult(todayLabel()), isNull);

        DerivationEngine.debugFailRescanDays = {};
        final observations = <Future<(String?, Map<String, dynamic>?)>>[];
        final pending = <bool>[];
        void readRevision() {
          pending.add(!request.ended);
          observations.add(
            (() async => (
              await LocalDb.getCursor('baseline_sig'),
              await LocalDb.dayResult(todayLabel()),
            ))(),
          );
        }

        rig.app.insightsRevision.addListener(readRevision);
        try {
          await _startHeavy(rig, timers);
          await request.settled;
          expect(request.succeeded, isTrue);
          expect(await LocalDb.computeJobs(), isEmpty);
          final saved = await observations.single;
          expect(saved.$1, isNot('required-stale'));
          expect(saved.$2, isNotNull);
          expect(
            saved.$2!['readiness'],
            isNull,
            reason: 'one second cannot support readiness',
          );
          expect(pending, [true]);
        } finally {
          rig.app.insightsRevision.removeListener(readRevision);
        }
      } finally {
        DerivationEngine.debugFailRescanDays = {};
        await rig.waitFor(() => !rig.app.deriving);
      }
    }),
  );

  // A day can exhaust retries on one baseline and still need recalculation
  // when an earlier night's resting heart rate changes.
  // # catches: treat every exhausted count as current after the baseline moves.
  test(
    'a persistently failing day cannot spend another full retry budget',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      final day = await _seedRescanDay();
      Future<int> pull({required bool succeeds}) async {
        final before = rig.passes.length;
        final request = _Receipt(rig.app.syncNow());
        await rig.jobQueued('derive_heavy');
        for (var attempt = 1; attempt <= 3 && !request.ended; attempt++) {
          await _startHeavy(rig, timers);
          await rig.waitFor(
            () => rig.passes.length == before + attempt && !rig.app.deriving,
          );
        }
        await request.settled;
        expect(request.succeeded, succeeds);
        return rig.passes.length - before;
      }

      Future<void> moveBaseline(double rhr) async {
        final now = DateTime.now();
        final prior = dayLabelOf(DateTime(now.year, now.month, now.day - 1));
        await LocalDb.putMetricSeriesValue(prior, 'rhr', rhr);
        // The sweep is stubbed, so invalidate its cached signature.
        await LocalDb.putBaseline('rolling_artifact', '{}');
      }

      DerivationEngine.debugFailRescanDays = {day};
      try {
        final costs = [await pull(succeeds: false), await pull(succeeds: false)];
        expect(costs, [3, 1]);
        expect(await LocalDb.dayResult(day), isNull);
        expect(await LocalDb.getCursor('baseline_sig'), isNull);

        await moveBaseline(53);
        expect(await pull(succeeds: false), 3);
        expect(await LocalDb.dayResult(day), isNull);

        await moveBaseline(61);
        DerivationEngine.debugFailRescanDays = {};
        expect(await pull(succeeds: true), 1);
        expect(await LocalDb.dayResult(day), isNotNull);
        expect(await LocalDb.getCursor('baseline_sig'), isNotNull);
        expect(await LocalDb.getCursorInt('baseline_sig_retries'), 0);
      } finally {
        DerivationEngine.debugFailRescanDays = {};
      }
    }),
  );

  // A background refresh can follow an exhausted manual sync.
  // # catches: charge the new baseline for failures on the old one.
  test(
    'background exhaustion cannot certify a later manual save',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      final day = await _seedRescanDay();
      await LocalDb.setCursor('baseline_sig', 'last-saved');
      await LocalDb.setCursor('baseline_sig_failed', 'old-failure');
      await LocalDb.setCursor('baseline_sig_retries', '3');
      DerivationEngine.debugFailRescanDays = {day};
      try {
        for (var attempt = 1; attempt <= 3; attempt++) {
          await DerivationEngine(background: true).rescanRecent(const Profile());
          expect(await LocalDb.getCursorInt('baseline_sig_retries'), attempt);
        }
        await DerivationEngine(background: true).rescanRecent(const Profile());
        final request = _Receipt(rig.app.syncNow());
        await rig.jobQueued('derive_heavy');
        await _startHeavy(rig, timers);
        await request.settled;
        expect(request.succeeded, isFalse);
        expect(await LocalDb.getCursor('baseline_sig'), 'last-saved');
        expect(await LocalDb.getCursorInt('baseline_sig_retries'), 3);
        expect(await LocalDb.dayResult(day), isNull);
        expect(await LocalDb.computeJobs(state: 'failed'), hasLength(1));
      } finally {
        DerivationEngine.debugFailRescanDays = {};
      }
    }),
  );

  test('a refused cross-day write keeps the rescan checkpoint pending',
      () async {
    await _seedRescanDay();
    await LocalDb.setCursor('baseline_sig', 'last-saved');
    final db = await LocalDb.instance;
    await db.execute('''
      CREATE TRIGGER reject_rollup BEFORE INSERT ON baselines
      WHEN NEW.key = 'crossday_input'
      BEGIN SELECT RAISE(ABORT, 'refused rollup'); END
    ''');
    final engine = DerivationEngine();
    final failures = <int>[];
    await engine.rescanRecent(
      const Profile(),
      onOutcome: (count, error) => failures.add(count),
    );
    expect(failures, [1]);
    expect(await LocalDb.getCursor('baseline_sig'), 'last-saved');
    expect(await LocalDb.getCursor('baseline_sig_failed'), isNotNull);
    expect(await LocalDb.getCursorInt('baseline_sig_retries'), 1);

    await db.execute('DROP TRIGGER reject_rollup');
    await engine.rescanRecent(const Profile());
    expect(await LocalDb.baseline('crossday_input'), isNotNull);
    expect(await LocalDb.getCursor('baseline_sig'), isNot('last-saved'));
    expect(await LocalDb.getCursor('baseline_sig_failed'), isNull);
    expect(await LocalDb.getCursorInt('baseline_sig_retries'), 0);
  });

  test('a newer review defers the rollup without spending a rescan retry',
      () async {
    await _seedRescanDay();
    final now = DateTime.now();
    for (var i = 1; i <= 3; i++) {
      await LocalDb.putDayResult(
        dayId: dayLabelOf(DateTime(now.year, now.month, now.day - i)),
        algoVersion: kAlgoVersion,
        payloadJson: '{"scalars":{"rhr":60}}',
        windowJson: '{}',
        rhr: 60,
      );
    }
    // Advance the review between building the inputs and saving the bundle.
    final db = await LocalDb.instance;
    await db.execute('''
      CREATE TRIGGER newer_review AFTER INSERT ON baselines
      WHEN NEW.key = 'crossday_input'
      BEGIN UPDATE activity_review_meta SET revision = revision + 1; END
    ''');
    final logs = <String>[];
    final failures = <int>[];
    await DerivationEngine(log: logs.add).rescanRecent(
      const Profile(),
      onOutcome: (count, error) => failures.add(count),
    );
    expect(logs, contains(contains('newer activity review')));
    expect(failures, [0]);
    expect(await LocalDb.getCursor('baseline_sig_failed'), isNull);
    expect(await LocalDb.getCursorInt('baseline_sig_retries'), 0);
  });

  test('a matching stamp with an outstanding failure still needs a save',
      () async {
    final day = await _seedRescanDay();
    DerivationEngine.debugFailRescanDays = {day};
    try {
      await DerivationEngine().rescanRecent(const Profile());
    } finally {
      DerivationEngine.debugFailRescanDays = {};
    }
    // Older builds stamped the failed signature and reset its count.
    final sig = (await LocalDb.getCursor('baseline_sig_failed'))!;
    await LocalDb.setCursor('baseline_sig', sig);
    await LocalDb.setCursor('baseline_sig_retries', '0');
    final engine = DerivationEngine();
    expect(await engine.rescanRecent(const Profile()), 1);
    expect(await LocalDb.dayResult(day), isNotNull);
    expect(await LocalDb.getCursor('baseline_sig_failed'), isNull);
    expect(await engine.rescanRecent(const Profile()), 0);
  });

  test(
    'a held rescan publishes the sweep without completing Sync',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      final day = await _seedRescanDay();
      final offset = DateTime.now().timeZoneOffset.inMinutes + 240;
      await LocalDb.putBaseline('tz_travel_guard', '{"offset_min":$offset}');
      rig.app.debugDeriveRun = (profile, {heavy = false, onDayDone}) async {
        await putTodayReadiness(readiness: 64);
        return 1;
      };
      final reads = <Future<Map<String, dynamic>?>>[];
      rig.app.insightsRevision.addListener(() {
        reads.add(LocalDb.dayResult(day));
      });
      final request = _Receipt(rig.app.syncNow());
      await rig.jobQueued('derive_heavy');
      await _startHeavy(rig, timers);
      await rig.waitFor(() => request.ended);
      expect(request.succeeded, isFalse);
      expect(reads, hasLength(1));
      expect((await reads.single)!['readiness'], 64);
      expect(await LocalDb.getCursor('baseline_sig'), isNull);
      expect(await LocalDb.getCursor('baseline_sig_retries'), isNull);
      expect(await LocalDb.computeJobs(state: 'failed'), hasLength(1));
    }),
  );

  test(
    'dispose releases manual sync while the radio is still blocked',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      final radio = rig.engine.syncGate = Completer<void>();
      final request = _Receipt(rig.app.syncNow());
      await rig.waitFor(() => rig.engine.count('runSync') == 1);
      rig.app.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(request.ended, isTrue);
      expect(request.succeeded, isFalse);
      expect(radio.isCompleted, isFalse);
    }, dispose: false),
  );

  test(
    'each saved day renews the idle wait without extending the hard deadline',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      final finish = Completer<void>();
      void Function(String, int, int)? progress;
      rig.app.debugDeriveRun = (profile, {heavy = false, onDayDone}) async {
        progress = onDayDone;
        await finish.future;
        return 2;
      };
      rig.app.debugRescanRecent = (_) async => 0;
      DeriveSaveTimeout? expired;
      final request = rig.app.syncNow().onError<DeriveSaveTimeout>((error, _) {
        expired = error;
      });
      try {
        await rig.jobQueued('derive_heavy');
        await _startHeavy(rig, timers);
        await rig.waitFor(() => progress != null);
        final deadline = timers.activeOneShot(SyncController.manualSyncTimeout).single;
        for (var i = 1; i <= 2; i++) {
          final idle = timers.activeOneShot(SyncController.manualSaveTimeout).single;
          progress!(todayLabel(), i, 14);
          expect(idle.isActive, isFalse);
          expect(deadline.isActive, isTrue);
          expect(expired, isNull);
        }
        deadline.fire();
        await request;
        expect(expired?.duration, SyncController.manualSyncTimeout);
      } finally {
        finish.complete();
        await rig.waitFor(() => !rig.app.deriving);
      }
      expect(await expired!.saved, isTrue);
    }),
  );

  test(
    'link loss during the battery poll after manual recovery reconnects',
    syncCase((rig, timers) async {
      rig.engine.up();
      rig.engine.stuck = true;
      rig.engine.batteryHook = () async {
        rig.engine.batteryHook = null;
        rig.engine.drop();
      };
      final request = _Receipt(rig.app.syncNow());
      await request.settled;
      expect(request.succeeded, isFalse);
      expect(rig.engine.count('disconnect'), 1);
      await rig.waitFor(() => rig.engine.count('connect') == 2);
      expect(rig.engine.isConnected, isTrue);
    }),
  );

  // Older schedulers only arm the heavy timer for derive_heavy. They merge
  // fresh downloads into queued work with scope 'derive'.
  // # catches: an unknown job type or a rescan swallowing a new download.
  test(
    'rescan rows retain the heavy type and exclude new downloads',
    syncCase((rig, timers) async {
      final id = await LocalDb.enqueueDeriveJob(
        type: 'derive_heavy',
        reason: 'manual_sync',
      );
      expect((await LocalDb.takeNextComputeJob())!['id'], id);
      await LocalDb.requeueComputeJob(id, rescanOnly: true);

      final queued = (await LocalDb.computeJobs(state: 'queued')).single;
      expect(queued['type'], 'derive_heavy');
      expect(queued['scope'], isNot('derive'));
      final next = await LocalDb.enqueueDeriveJob(
        type: 'derive_heavy',
        reason: 'capture_settled',
      );
      expect(next, isNot(id));
      expect(await LocalDb.computeJobs(state: 'queued'), hasLength(2));
    }),
  );

  test(
    'a standalone rescan dispatches and publishes its saved changes',
    syncCase((rig, timers) async {
      final id = await LocalDb.enqueueDeriveJob(
        type: 'derive_heavy',
        reason: 'capture_settled',
      );
      await LocalDb.takeNextComputeJob();
      await LocalDb.requeueComputeJob(id, rescanOnly: true);
      final before = rig.app.insightsRevision.value;
      var rescans = 0;
      rig.app.debugRescanRecent = (_) async {
        rescans++;
        await putTodayReadiness(readiness: 57);
        return 1;
      };
      await rig.app.debugDeriveScheduler.init();
      await _startHeavy(rig, timers);
      await rig.waitFor(() => rescans == 1 && !rig.app.deriving);
      expect(rig.passes, isEmpty);
      expect(await LocalDb.computeJobs(), isEmpty);
      expect((await LocalDb.dayResult(todayLabel()))!['readiness'], 57);
      expect(rig.app.insightsRevision.value, before + 1);
    }),
  );

  test(
    'a busy rescan resumes without repeating the saved heavy pass',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      var passes = 0;
      final before = rig.app.insightsRevision.value;
      rig.app.debugDeriveRun = (profile, {heavy = false, onDayDone}) async {
        if (++passes == 1) DerivationEngine.debugRunning = true;
        return 0;
      };
      final request = _Receipt(rig.app.syncNow());
      try {
        await rig.jobQueued('derive_heavy');
        await _startHeavy(rig, timers);
        await rig.waitFor(() => passes == 1 && !rig.app.deriving);
        expect(request.ended, isFalse);
        expect(rig.app.insightsRevision.value, before + 1);
      } finally {
        DerivationEngine.debugRunning = false;
      }
      await _startHeavy(rig, timers);
      await request.settled;
      expect(request.succeeded, isTrue);
      expect(passes, 1);
    }),
  );

  // # catches: a parked job keeping every later tap attached to a timed-out wait.
  test(
    'timeout detaches the caller and the next sync can save the held job',
    syncCase((rig, timers) async {
      rig.engine.link = true;
      final scheduler = rig.app.debugDeriveScheduler;
      scheduler.setWorkoutActive(true);
      rig.app.debugRescanRecent = (_) async => 0;
      late Future<bool> saved;
      final request = rig.app.syncNow().onError<DeriveSaveTimeout>((error, _) {
        saved = error.saved;
      });
      await rig.jobQueued('derive_heavy');
      final job = (await LocalDb.computeJobs()).single['id'];
      timers.activeOneShot(SyncController.manualSaveTimeout).single.fire();
      await request;
      await rig.waitFor(() => scheduler.snapshot()['awaiting_jobs'] == 0);
      expect((await LocalDb.computeJobs(state: 'queued')).single['id'], job);
      final next = rig.app.syncNow();
      await rig.waitFor(() => scheduler.snapshot()['awaiting_jobs'] == 1);
      scheduler.setWorkoutActive(false);
      await _startHeavy(rig, timers);
      await next;
      expect(await saved, isTrue);
      expect(rig.engine.count('runSync'), 2);
      expect(await LocalDb.computeJobs(), isEmpty);
    }),
  );
}

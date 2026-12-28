import 'dart:async';
import 'dart:io';

import '../data/db.dart';

enum DeriveJobKind { light, heavy, rescan }

/// What a job's pass actually did. Only [done] retires the job: [busy] means
/// another holder had the engine latch and nothing ran, [failed] means the
/// pass hit an error. [exhausted] parks a failure whose retry budget was
/// already spent across jobs. [travelHeld] must wait for a timezone decision.
enum DeriveRunOutcome { done, busy, rescanBusy, failed, exhausted, travelHeld }

/// Serializes derive work behind the capture pipeline using durable queued jobs.
///
/// While an offload is active we persist intent in `compute_jobs` and defer the
/// actual derive until capture has settled for a small window. On restart, any
/// interrupted running job is re-queued and resumed.
class DeriveScheduler {
  DeriveScheduler({
    required this.run,
    required this.log,
    required this.onChanged,
    this.readQueuedJobs = _readQueuedJobs,
    this.lightSettle = const Duration(seconds: 8),
    this.heavySettle = const Duration(seconds: 2),
    this.workoutHoldCap = const Duration(hours: 6),
  });

  /// What the pass did: only [DeriveRunOutcome.done] retires the job; a pass
  /// skipped because the derive latch was held elsewhere goes back to the
  /// queue instead of being marked complete with nothing derived.
  final Future<DeriveRunOutcome> Function({required DeriveJobKind kind}) run;
  final void Function(String) log;
  final void Function() onChanged;
  final Future<List<Map<String, dynamic>>> Function() readQueuedJobs;

  static Future<List<Map<String, dynamic>>> _readQueuedJobs() =>
      LocalDb.computeJobs(state: 'queued', limit: 50);

  final Duration lightSettle;
  final Duration heavySettle;

  /// Ceiling on the live-workout hold. The hold's whole justification is "a
  /// workout is minutes long and its own results are derived at the end
  /// anyway, so deferring costs nothing" — which inverts the moment the user
  /// forgets to finish the session: capture keeps landing records, every
  /// queued job stays parked, today's `day_result` is never built, and Home
  /// spends the day on "Nothing recorded for today — Sync the band" while the
  /// strap is connected and syncing fine. Past the cap the session is treated
  /// as forgotten and held work drains even though it is still live. Six
  /// hours matches `AppState._kMaxLiveWorkoutAgeMs`, the ceiling past which a
  /// live session row from a previous run is already judged "almost certainly
  /// not something the user is still in".
  final Duration workoutHoldCap;

  /// Attempts a failing job gets before it is parked as `failed`. A latch
  /// that was busy is not an attempt.
  static const int maxFailedAttempts = 3;

  bool _offloadActive = false;

  /// True while a live workout is running. Held exactly like [_offloadActive].
  ///
  /// Heavy derivation spawns an isolate (roughly doubling peak heap) and hits
  /// the DB hard. Nothing used to stop that landing in the middle of a run or
  /// ride — and the existing foreground/background gate is INVERTED for this
  /// case: with the phone mounted on the bars and the screen awake the app IS
  /// foregrounded, so derives ran at their most expensive possible moment,
  /// competing with the GPS stream, the live map and the BLE drain. A workout
  /// is minutes long and its own results are derived at the end anyway, so
  /// deferring costs nothing — as long as the session actually ends; a
  /// forgotten one is bounded by [workoutHoldCap].
  bool _workoutActive = false;

  /// True once [workoutHoldCap] has elapsed on the CURRENT session's hold.
  /// Cleared on release, so the next session holds again from scratch.
  bool _workoutHoldExpired = false;
  Timer? _workoutCapTimer;

  /// The gate the drain actually checks: live workout, cap not yet blown.
  bool get _workoutHeld => _workoutActive && !_workoutHoldExpired;

  // While the app is backgrounded we must NOT run derivation: a derive pass
  // decodes the retained substrate + runs the metric compute, and doing
  // that on a short background BLE wake trips iOS's CPU watchdog
  // (cpu_resource_fatal) or memory jetsam → the app gets terminated. Capture
  // (persist + ACK) is lightweight and keeps running; the derive intent is
  // durable in compute_jobs, so it simply waits and drains on foreground
  // return. (No OS periodic scheduler backs this up — the old WorkManager
  // registration was deliberately removed, see main.dart — so on Android,
  // where the foreground service gives derivation a real budget, backgrounded
  // derives DO run; their cadence is capped by DeriveDebouncer's background
  // tier, not blocked here.) Held exactly like _offloadActive.
  bool _background = false;
  bool _running = false;
  String? _runningId;
  bool _pendingLight = false;
  bool _pendingHeavy = false;
  bool _snapshotUnavailable = false;
  Timer? _timer;

  // The in-flight snapshot refresh, and whether another was asked for while
  // it ran. A request that lands mid-refresh can't just return: the caller
  // (an enqueue, say) arms its settle timer off the snapshot it awaited, and
  // the in-flight query may predate its insert — or the in-flight refresh is
  // one that never arms. Either way the job sat queued with no timer until
  // some unrelated event re-armed the scheduler.
  Future<void>? _refreshing;
  bool _refreshAgain = false;

  Future<void> init() async {
    await LocalDb.recoverComputeJobs();
    await _refreshSnapshot();
    _arm();
  }

  bool get offloadActive => _offloadActive;
  bool get running => _running;

  // A tap during a pass queues another job. Only the claimed job's save
  // receipt changes when its revision should be published.
  bool get savingManualSync => _saveOutcomes.containsKey(_runningId);

  bool get pendingLight => _pendingLight;
  bool get pendingHeavy => _pendingHeavy;

  Map<String, dynamic> snapshot() => {
        'offload_active': _offloadActive,
        'workout_active': _workoutActive,
        'workout_hold_expired': _workoutHoldExpired,
        'background': _background,
        'running': _running,
        'pending_light': _pendingLight,
        'pending_heavy': _pendingHeavy,
        'awaiting_jobs': _waiters.length,
      };

  void markStoredData() {
    unawaited(_enqueue(type: 'derive_light', reason: 'stored_data')
        .catchError((Object e) => log('[derive-scheduler] enqueue failed: $e')));
  }

  void requestHeavy() {
    unawaited(_enqueue(type: 'derive_heavy', reason: 'capture_settled')
        .catchError((Object e) => log('[derive-scheduler] enqueue failed: $e')));
  }

  /// Completes only after the queued heavy job's required writes/publication
  /// and durable retirement. Cancellation detaches this observer, not the job.
  Future<void> requestHeavyAndWait({
    required Future<void> retired,
    required Duration idleTimeout,
    void Function(Future<bool> saved)? onQueued,
  }) async {
    // A running drain can settle the job before the snapshot read returns.
    final waiter = Completer<void>();
    waiter.future.ignore();
    String? id;
    var detached = false;
    final idle = Completer<void>();
    Timer? timer;
    void progress() {
      timer?.cancel();
      timer = Timer(idleTimeout, () {
        if (!idle.isCompleted) {
          idle.completeError(
            TimeoutException('No calculation progress', idleTimeout),
          );
        }
      });
    }

    Future<void> attach() async {
      await _serializeJob(() async {
        if (_disposed || detached) throw StateError('derive request retired');
        id = await LocalDb.enqueueDeriveJob(
          type: 'derive_heavy',
          reason: 'manual_sync',
        );
        if (_disposed) throw StateError('derive scheduler disposed');
        if (!detached) {
          (_waiters[id!] ??= {}).add(waiter);
          onQueued?.call((_saveOutcomes[id!] ??= Completer<bool>()).future);
        }
      });
      await _refreshSnapshot();
      _arm();
      await waiter.future;
    }

    try {
      // Listen before the first DB await. Even a blocked insert must not
      // keep the caller waiting after reset or timeout.
      // Backfills can take many minutes. Count days completed by this pass
      // or one ahead of it, never a timer tick on a parked or busy queue.
      _progressListeners.add(progress);
      progress();
      await Future.any<void>([
        attach(),
        idle.future,
        retired.then<void>((_) => throw StateError('derive request retired')),
      ]);
    } finally {
      timer?.cancel();
      _progressListeners.remove(progress);
      detached = true;
      final observers = _waiters[id];
      observers?.remove(waiter);
      if (observers?.isEmpty ?? false) _waiters.remove(id);
    }
  }

  final _progressListeners = <void Function()>{};

  void dayDone() {
    if (!_running) return;
    for (final progress in _progressListeners) {
      progress();
    }
  }

  // One outcome per job survives caller timeouts and repeated taps.
  final _saveOutcomes = <String, Completer<bool>>{};
  final _waiters = <String, Set<Completer<void>>>{};
  Future<void> _jobMutation = Future<void>.value();

  // Attach observers before the scheduler can claim a newly queued job.
  // A tap during computation needs its own queued job, so release before run.
  Future<T> _serializeJob<T>(Future<T> Function() action) {
    final result = _jobMutation.then((_) => action());
    _jobMutation = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }

  void _settleJob(String id, [Object? error]) {
    _saveOutcomes.remove(id)?.complete(error == null);
    for (final waiter in _waiters.remove(id) ?? <Completer<void>>{}) {
      if (error == null) {
        waiter.complete();
      } else {
        waiter.completeError(error);
      }
    }
  }

  /// Hold derivation for the duration of a live workout (see [_workoutActive]).
  /// Queued jobs stay durable and drain the moment the session ends.
  void setWorkoutActive(bool active) {
    if (_workoutActive == active) return;
    _workoutActive = active;
    if (active) {
      _timer?.cancel();
      _timer = null;
      _workoutCapTimer?.cancel();
      _workoutCapTimer = Timer(workoutHoldCap, () {
        _workoutHoldExpired = true;
        log('[derive-scheduler] workout still live past the hold cap — '
            'treating it as forgotten; derive may run');
        onChanged();
        _arm();
      });
      log('[derive-scheduler] workout live — holding derive work');
      onChanged();
      return;
    }
    _workoutCapTimer?.cancel();
    _workoutCapTimer = null;
    _workoutHoldExpired = false;
    log('[derive-scheduler] workout ended — derive may run');
    onChanged();
    _arm();
  }

  void setOffloadActive(bool active) {
    if (_offloadActive == active) return;
    _offloadActive = active;
    if (active) {
      _timer?.cancel();
      _timer = null;
      log('[derive-scheduler] capture active — holding derive work');
      onChanged();
      return;
    }
    log('[derive-scheduler] capture settled — derive may run');
    onChanged();
    _arm();
  }

  /// Foreground/background gate. While backgrounded, derivation is held (heavy
  /// compute on a background BLE wake gets the app killed by the OS). Queued jobs
  /// stay durable and drain when we come back to the foreground.
  void setBackground(bool background) {
    // Only defer derivation on iOS. Android has a foreground service, so we have OS budget.
    final effectiveBackground = Platform.isIOS ? background : false;
    if (_background == effectiveBackground) return;
    _background = effectiveBackground;
    if (_background) {
      _timer?.cancel();
      _timer = null;
      log('[derive-scheduler] backgrounded — deferring derive to foreground');
      onChanged();
      return;
    }
    log('[derive-scheduler] foregrounded — draining deferred derive work');
    onChanged();
    _arm();
  }

  // An enqueue still in its DB await when the owner is disposed would
  // otherwise arm a fresh timer and notify a dead listener.
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    for (final id in {..._waiters.keys, ..._saveOutcomes.keys}) {
      _settleJob(id, StateError('derive scheduler disposed'));
    }
    _timer?.cancel();
    _timer = null;
    _workoutCapTimer?.cancel();
    _workoutCapTimer = null;
  }

  Future<void> _enqueue({
    required String type,
    required String reason,
  }) async {
    await _serializeJob(
      () => LocalDb.enqueueDeriveJob(type: type, reason: reason),
    );
    await _refreshSnapshot();
    _arm();
  }

  void _arm() {
    if (_disposed || _running || _offloadActive || _background || _workoutHeld) {
      return;
    }
    if (!_snapshotUnavailable && !_pendingLight && !_pendingHeavy) {
      unawaited(_refreshSnapshot().catchError(
        (Object e) => log('[derive-scheduler] snapshot failed: $e'),
      ));
      return;
    }
    _timer?.cancel();
    _timer = Timer(_pendingHeavy || _snapshotUnavailable ? heavySettle : lightSettle, () {
      unawaited(_drain());
    });
    onChanged();
  }

  Future<void> _drain() async {
    if (_disposed || _running || _offloadActive || _background || _workoutHeld) {
      return;
    }
    _timer?.cancel();
    _timer = null;
    // Claim the in-memory latch before acquisition yields to a second drain.
    _running = true;
    String? id;
    try {
      final job = await _serializeJob(LocalDb.takeNextComputeJob);
      if (job == null) return;
      id = job['id'] as String;
      await _refreshSnapshot();
      // Gates can close during the DB round-trip. Preserve the claimed intent
      // without spending an attempt when no pass was allowed to run.
      if (_disposed || _offloadActive || _background || _workoutHeld) {
        await LocalDb.requeueComputeJob(id);
        return;
      }
      final kind = _parseKind(job);
      log('[derive-scheduler] running ${kind.name} pass');
      _runningId = id;
      final outcome = await run(kind: kind);
      if (_disposed) {
        await LocalDb.requeueComputeJob(id);
        return;
      }
      final attempts = ((job['attempts'] as num?)?.toInt() ?? 0) + 1;
      switch (outcome) {
        case DeriveRunOutcome.done:
          await LocalDb.completeComputeJob(id);
          _settleJob(id);
        case DeriveRunOutcome.busy:
          log('[derive-scheduler] engine busy — job requeued');
          await LocalDb.requeueComputeJob(id);
        case DeriveRunOutcome.rescanBusy:
          // Preserve the receipt, but a later download needs a fresh sweep.
          await LocalDb.requeueComputeJob(id, rescanOnly: true);
        case DeriveRunOutcome.travelHeld:
        case DeriveRunOutcome.exhausted:
          final reason = outcome == DeriveRunOutcome.travelHeld
              ? 'baseline rescan held for timezone change'
              : 'baseline rescan exhausted';
          await LocalDb.failComputeJob(id, reason);
          _settleJob(id, StateError(reason));
        case DeriveRunOutcome.failed:
          if (attempts < maxFailedAttempts) {
            log('[derive-scheduler] pass failed — retrying '
                '($attempts/$maxFailedAttempts)');
            await LocalDb.requeueComputeJob(id, countAttempt: true);
          } else {
            await LocalDb.failComputeJob(id, 'derive pass failed');
            _settleJob(id, StateError('derive pass failed after $attempts attempts'));
          }
      }
    } catch (e) {
      if (id != null) {
        try {
          await LocalDb.failComputeJob(id, '$e');
        } catch (retirementError) {
          log('[derive-scheduler] failed to park $id: $retirementError');
        }
        _settleJob(id, e);
      } else {
        for (final waitingId in _waiters.keys.toList()) {
          _settleJob(waitingId, e);
        }
      }
      log('[derive-scheduler] job failed: $e');
    } finally {
      _runningId = null;
      _running = false;
      try {
        await _refreshSnapshot();
        // After a claim the queue may contain another job. An empty claim
        // ends the fallback even if the display snapshot stays unreadable.
        if (_snapshotUnavailable ? id != null : _pendingHeavy || _pendingLight) {
          _arm();
        }
      } catch (e) {
        log('[derive-scheduler] snapshot failed: $e');
      }
      if (!_disposed) onChanged();
    }
  }

  DeriveJobKind _parseKind(Map<String, dynamic> job) {
    if (job['type'] != 'derive_heavy') return DeriveJobKind.light;
    return job['scope'] == LocalDb.rescanScope
        ? DeriveJobKind.rescan
        : DeriveJobKind.heavy;
  }

  Future<void> _refreshSnapshot() {
    final inFlight = _refreshing;
    if (inFlight != null) {
      _refreshAgain = true;
      return inFlight;
    }
    return _refreshing = _refreshLoop();
  }

  Future<void> _refreshLoop() async {
    try {
      do {
        _refreshAgain = false;
        // A snapshot drives the pending indicators. Only the transactional
        // claim decides whether there is work and which job owns it.
        final List<Map<String, dynamic>> jobs;
        try {
          jobs = await readQueuedJobs();
          _snapshotUnavailable = false;
        } catch (e) {
          _snapshotUnavailable = true;
          log('[derive-scheduler] snapshot failed: $e');
          continue;
        }
        _pendingLight = jobs.any(
          (job) =>
              job['type']?.toString() == 'derive_light',
        );
        _pendingHeavy = jobs.any(
          (job) => job['type'] == 'derive_heavy',
        );
      } while (_refreshAgain && !_disposed);
    } finally {
      _refreshing = null;
      if (!_disposed) onChanged();
    }
  }
}

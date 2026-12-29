import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../compute/derivation_engine.dart';
import '../compute/derive_scheduler.dart';
import '../compute/nap_overlap_cleanup.dart' show queueAutoLoggedNapDaysOnce;
import '../compute/profile.dart';
import '../data/activity_store.dart' show ActivityStore;
import '../data/local_repository.dart';
import '../telemetry/health_uploader.dart';
import '../telemetry/telemetry_service.dart';
import '../integrations/intervals_icu.dart';
import '../widget/widget_service.dart';

/// One derive pass's engine call (`DerivationEngine.run`'s shape).
typedef DeriveRunHook = Future<int> Function(
  Profile profile, {
  bool heavy,
  void Function(String day, int index, int total)? onDayDone,
});

class DeriveCoordinator {
  DeriveCoordinator({
    required DerivationEngine Function() derive,
    required Profile Function() profile,
    required LocalRepository? Function() repo,
    required bool Function() background,
    required bool Function() disposed,
    required void Function(String line) log,
    required void Function() notify,
    required Future<void> Function() refreshPhoneStepsToday,
    required Future<void> Function() maybeNotifyRecoveryReady,
    required Future<int> Function() runHealthExport,
    required bool Function() healthSyncEnabled,
    required bool Function() telemetryConsent,
    required bool Function() healthShareConsent,
    required Future<void> Function() maybeReclaimDiskSpace,
  })  : _derive = derive,
        _profile = profile,
        _repo = repo,
        _background = background,
        _hostDisposed = disposed,
        _log = log,
        _notify = notify,
        _refreshPhoneStepsToday = refreshPhoneStepsToday,
        _maybeNotifyRecoveryReady = maybeNotifyRecoveryReady,
        _runHealthExport = runHealthExport,
        _healthSyncEnabled = healthSyncEnabled,
        _telemetryConsent = telemetryConsent,
        _healthShareConsent = healthShareConsent,
        _maybeReclaimDiskSpace = maybeReclaimDiskSpace {
    ActivityStore.addNapDaysQueuedListener(_onNapDaysQueued);
  }

  final DerivationEngine Function() _derive;
  final Profile Function() _profile;
  final LocalRepository? Function() _repo;
  final bool Function() _background;
  final bool Function() _hostDisposed;
  final void Function(String line) _log;
  final void Function() _notify;
  final Future<void> Function() _refreshPhoneStepsToday;
  final Future<void> Function() _maybeNotifyRecoveryReady;
  final Future<int> Function() _runHealthExport;
  final bool Function() _healthSyncEnabled;
  final bool Function() _telemetryConsent;
  final bool Function() _healthShareConsent;
  final Future<void> Function() _maybeReclaimDiskSpace;

  bool _closed = false;
  bool get _disposed => _closed || _hostDisposed();

  late final DeriveScheduler scheduler = DeriveScheduler(
    run: ({required DeriveJobKind kind}) => kind == DeriveJobKind.rescan
        ? _rescan(standalone: true)
        : afterDrain(heavy: kind == DeriveJobKind.heavy),
    log: _log,
    onChanged: _notify,
  );

  /// Days the running scheduled pass has worked through, and how many it
  /// planned — the "Crunching" card's progress. Null between passes and until
  /// the pass has scoped its days, so the card shows a bar only while there is
  /// a real count behind it.
  ///
  /// Its own listenable rather than [_notify]: the host's notify cadence
  /// during a pass (first day, every third, last, end) is deliberate — a full
  /// repaint per day of a long backfill is what it avoids — so the card
  /// listens here and follows every day, and the clearing, on its own.
  ValueListenable<({int done, int total})?> get dayProgress => _dayProgress;
  final _dayProgress = ValueNotifier<({int done, int total})?>(null);
  void _setDayProgress(({int done, int total})? v) {
    if (_closed) return;
    _dayProgress.value = v;
  }

  /// Which pass last wrote [_dayProgress]. Passes can overlap around the
  /// engine latch (one finishing its post-pass work while the next is already
  /// computing), so a pass clears the count only if it is still the writer.
  int _dayProgressPass = 0;
  int _passSerial = 0;

  /// Bumped whenever stored insights change so listeners can re-query without a
  /// full ChangeNotifier repaint.
  final ValueNotifier<int> insightsRevision = ValueNotifier<int>(0);

  /// Stand-ins for the derive engine's per-pass work, so a test can hold or
  /// fail a pass without a substrate. Null (the default) runs the real engine.
  /// Tests only.
  DeriveRunHook? debugDeriveRun;
  Future<int> Function(Profile profile)? debugRescanRecent;
  Future<bool?> Function(Profile profile)? debugRefreshActivityReviews;

  /// Compute trigger: kick the DerivationEngine after data is persisted.
  /// [heavy]=false is the bounded light pass (TODAY when raw has reached today,
  /// else the latest pending day); [heavy]=true is the foreground finalize
  /// sweep. Best-effort + non-blocking — never throws into the BLE path.
  /// Refreshes the UI when results land so screens re-read the fresh derived rows.
  ///
  /// Returns what the derive pass did, so the scheduler only retires its job
  /// when the pass really ran: a pass dropped on a held engine latch (a user
  /// re-derive, an import, a vacuum) or one that failed stays queued.
  Future<DeriveRunOutcome> afterDrain({bool heavy = false}) async {
    final mode = heavy ? 'heavy' : 'light';
    var outcome = DeriveRunOutcome.failed;
    DeriveRunOutcome? completed;
    // A heavy pass ends with a rescan that needs the engine to itself, so no
    // review may start, by listener, retry timer or resume, until it is over.
    // Counted per pass, not a flag: a light drain overlapping a heavy one must
    // not clear the heavy pass's hold.
    var holdingDeferral = heavy;
    if (heavy) _heavyPassesOpen++;
    // Only the pass that last wrote the count clears it: neither a pass
    // dropped on the engine latch nor an earlier pass finishing its post-pass
    // work after the next one started may wipe the running pass's count.
    final pass = ++_passSerial;
    void releaseDeferral() {
      if (!holdingDeferral) return;
      holdingDeferral = false;
      _heavyPassesOpen--;
    }

    try {
      // Context for whatever crash/ANR report comes next — the derivation
      // engine's heavy per-day compute is isolate-offloaded, but the
      // assembly/UI-refresh wiring around it still runs on the main isolate,
      // so this is real signal if a freeze/ANR correlates with a derive pass.
      TelemetryService.instance.setContext('derive_mode', mode);
      TelemetryService.instance.setContext('derive_active', true);
      TelemetryService.instance.breadcrumb('derive: $mode start');
      // Refresh the UI after EACH day so Today/trends fill in as the sweep runs,
      // not only at the end (a multi-day backfill can be many days of work).
      void onDaysPlanned(int total) {
        if (total <= 0) return;
        _dayProgressPass = pass;
        _setDayProgress((done: 0, total: total));
      }

      void onDayDone(String day, int index, int total) {
        scheduler.dayDone();
        _dayProgressPass = pass;
        _setDayProgress((done: index, total: total));
        if (index == total || index == 1 || index % 3 == 0) {
          _notify();
        }
      }

      await TelemetryService.instance.traced('derive_$mode', () async {
        // Checked right before the call with no await in between, so it sees
        // exactly what run()'s own latch check will see.
        if (DerivationEngine.latched) {
          outcome = DeriveRunOutcome.busy;
          return 0;
        }
        final hook = debugDeriveRun;
        if (hook != null) {
          final n = await hook(_profile(), heavy: heavy, onDayDone: onDayDone);
          outcome = DeriveRunOutcome.done;
          return n;
        }
        // The engine reports an outcome only from a pass that took its latch;
        // a call that found it held returns 0 without one.
        outcome = DeriveRunOutcome.busy;
        return _derive().run(
          _profile(),
          heavy: heavy,
          onDaysPlanned: onDaysPlanned,
          onDayDone: onDayDone,
          // a pass with unresolved days isn't done, the job retries it.
          onOutcome: (failedDays, error) => outcome =
              error == null && failedDays == 0
                  ? DeriveRunOutcome.done
                  : DeriveRunOutcome.failed,
        );
      });
      // Nothing ran: skip the post-pass work, the requeued job redoes it.
      if (outcome == DeriveRunOutcome.busy) {
        TelemetryService.instance.breadcrumb('derive: $mode skipped, busy');
        _log('[derive] $mode pass dropped — engine busy');
        return outcome;
      }
      TelemetryService.instance.breadcrumb('derive: $mode done');
      // A drain can bank band coverage and a day can have rolled over since the
      // last read — both change which source owns today's steps.
      unawaited(_refreshPhoneStepsToday());
      // The drain that triggered this pass may have landed the 1 Hz window of a
      // workout the app slept through, whose strain/calories were scored from
      // whatever few minutes the foreground tally saw (issue #206). Re-score
      // recent sessions against the substrate now that it is here, so the
      // workout LIST is corrected too and not just a detail screen someone
      // happens to open. Monotone and idempotent — see reconcileSessionScore.
      try {
        final fixed = await _repo()?.rescoreRecentSessions() ?? 0;
        if (fixed > 0) {
          _log('[derive] rescored $fixed session(s) from substrate');
        }
      } catch (e) {
        _log('[derive] session rescore failed: $e');
      }
      // Naps the opt-in auto-log confirmed during this pass: their review job
      // is durable but only runs on a resume or an edit, so the day's nap
      // credit would otherwise wait for one of those.
      if (DerivationEngine.takeAutoLoggedNaps() > 0) {
        unawaited(refreshActivityReviews(retry: true));
      }
      // A review queued while this pass held the engine couldn't run; the engine
      // is free now. A heavy pass resumes after its rescan instead: a review
      // started here would take the engine and the rescan would no-op.
      if (!heavy) resumeWantedNapReviews();
      // Publish a manual sweep once, after the rescan has had its chance to
      // revise the values. A failed rescan cannot undo the saved sweep.
      final publishAfterRescan = heavy && scheduler.savingManualSync;
      if (!publishAfterRescan) bumpInsights();
      _notify(); // screens re-fetch from the derived store
      // Same signal, for the surfaces that can't listen: home/lock-screen
      // widget, Watch mirror, Siri intents (WidgetService.refresh).
      unawaited(WidgetService.refresh(_repo()));
      unawaited(IntervalsIcu.instance.pushAfterDerive());
      // "Recovery ready" push, on light passes too: it waits for the settled
      // night (#448), and once a heavy has run before the edge passed the
      // wake, only light drains are left to see it settle.
      unawaited(_maybeNotifyRecoveryReady());
      if (heavy) {
        final rescan = await _rescan();
        if (publishAfterRescan) bumpInsights();
        // Only a successful sweep can resume at the rescan alone.
        if (outcome == DeriveRunOutcome.done) outcome = rescan;
      }
      // Required writes and publication have returned. Later housekeeping
      // cannot undo them or turn a held or failed pass into a success.
      completed = outcome;
      // Raw-free, once: recompose the days that hold an auto-logged nap. After the
      // rescan, so the review it starts can't take the engine from it.
      if (heavy && !_background()) {
        try {
          final n = await queueAutoLoggedNapDaysOnce();
          if (n > 0) _log('[derive] nap review queue: $n day(s)');
        } catch (e) {
          _log('[derive] nap review queue failed (will retry): $e');
        }
      }
      // The rescan held the engine for a while; a review that waited for it
      // can start now.
      releaseDeferral();
      resumeWantedNapReviews();
      // Continuous health export: push freshly-derived days (incl. TODAY) to Apple
      // Health / Health Connect AS SOON as they're computed — runs on BOTH the
      // light (every drain) and heavy passes, not only on finalize. Idempotent
      // (delete-then-write), best-effort, never throws into the BLE/derive path.
      if (_healthSyncEnabled()) {
        unawaited(() async {
          try {
            final n = await _runHealthExport();
            if (n > 0) _log('[health] exported $n day(s)');
          } catch (e) {
            _log('[health] export failed: $e');
          }
        }());
      }
      // Companion (opt-in): flush any queued telemetry now that we're doing network
      // work anyway, and — on a heavy (finalize) pass — consider the once/day full
      // .db upload (itself gated on Wi-Fi + charging + >24h). Both best-effort.
      if (_telemetryConsent()) unawaited(TelemetryService.instance.flush());
      if (heavy && _healthShareConsent()) {
        unawaited(HealthUploader.instance.maybeUpload(consented: _healthShareConsent));
      }
      // Awaited, so the scheduler's next job starts only once it is done:
      // the vacuum holds the derive latch, and a job whose run() found it
      // held would come back 0 and be marked complete without deriving.
      if (heavy) await _maybeReclaimDiskSpace();
      return outcome;
    } catch (e, st) {
      _log('[derive] post-drain failed: $e');
      // Was silently swallowed before — this is a real pipeline failure
      // (derive/health-export/etc.) that Firebase never saw. Non-fatal, not
      // fatal: the app keeps running, but this is worth knowing about.
      TelemetryService.instance.recordNonFatal(e, st, reason: 'post_drain_failed');
      return completed ?? DeriveRunOutcome.failed;
    } finally {
      // Through the listenable, so the card drops the finished count on a
      // throw too, not only when the next host notify happens along.
      if (_dayProgressPass == pass) _setDayProgress(null);
      TelemetryService.instance.setContext('derive_active', false);
      if (holdingDeferral) {
        // An early exit: nothing is holding the engine for a rescan any more.
        releaseDeferral();
        resumeWantedNapReviews();
      }
    }
  }

  // The rolling baseline can change the scalars of recent finalized days.
  // A held engine latch skips the callback, leaving only this work pending.
  Future<DeriveRunOutcome> _rescan({bool standalone = false}) async {
    // An inline rescan already shares its heavy pass's nap-review hold.
    if (standalone) _heavyPassesOpen++;
    try {
      final hook = debugRescanRecent;
      var outcome = hook == null
          ? DeriveRunOutcome.rescanBusy
          : DeriveRunOutcome.done;
      final n = await (hook?.call(_profile()) ??
          _derive().rescanRecent(
            _profile(),
            onDayDone: (day, index, total) => scheduler.dayDone(),
            onOutcome: (failedDays, error) {
              if (error is RescanExhausted) {
                outcome = DeriveRunOutcome.exhausted;
              } else if (error is RescanTravelHeld) {
                outcome = DeriveRunOutcome.travelHeld;
              } else {
                outcome = failedDays == 0 && error == null
                    ? DeriveRunOutcome.done
                    : DeriveRunOutcome.failed;
              }
            },
          ));
      // A standalone retry runs after listeners have read the earlier sweep.
      if (standalone && n > 0 && outcome == DeriveRunOutcome.done) {
        bumpInsights();
      }
      if (n > 0) _notify();
      return outcome;
    } catch (e) {
      _log('[derive] rescan failed: $e');
      return DeriveRunOutcome.failed;
    } finally {
      if (standalone) {
        _heavyPassesOpen--;
        resumeWantedNapReviews();
      }
    }
  }

  /// Say that the DURABLE data changed, so every screen reading it re-reads.
  ///
  /// Public because the writers are not all in here: the log-workout sheet
  /// writes a session, and an import writes days, sessions and journal rows.
  /// `notifyListeners` is NOT that signal — it also ticks at ~1 Hz with live
  /// HR, so screens listen to this instead and re-read only when something
  /// actually landed.
  void bumpInsights() {
    insightsRevision.value = insightsRevision.value + 1;
  }

  Timer? _activityReviewRetry;
  int _activityReviewAttempts = 0;
  Future<void> refreshActivityReviews({bool retry = false}) async {
    await _refresh(retry: retry);
  }

  /// The body of [refreshActivityReviews]. False only when a caller that had to
  /// wait for a review (a nap edit deferred past a heavy pass) was told it
  /// didn't run in time; every other path is true.
  Future<bool> _refresh({required bool retry}) async {
    // Backgrounded retries would run the cross-day rollup the derive
    // scheduler defers; the resume hook picks the durable jobs back up.
    if (_disposed || (retry && _background())) return true;
    // Deferred, not dropped: every start, an explicit one after a nap edit
    // included, waits for the rescan and is remembered, so the heavy pass resumes
    // the review itself once the rescan is done. The edit's job is durable.
    if (_deferNapReviews) {
      _napReviewWanted = true;
      if (retry) return true;
      bumpInsights();
      // The caller reloads when this returns, so it waits for the review the
      // heavy pass resumes rather than seeing the unchanged bundle.
      // A bounded wait: if no review has run in [_deferredEditPatience] (the app
      // backgrounded, a connection holding the review trigger), the edit is told
      // it didn't, exactly as when the retries run out, and stays saved.
      final waiter = Completer<bool>();
      final giveUp = Timer(_deferredEditPatience, () {
        // This wait only: another edit that started later keeps its own.
        if (waiter.isCompleted) return;
        _deferredReviewWaiters.remove(waiter);
        waiter.complete(false);
      });
      _deferredReviewWaiters.add(waiter);
      return waiter.future.whenComplete(giveUp.cancel);
    }
    _activityReviewRetry?.cancel();
    if (!retry) {
      _activityReviewAttempts = 0;
      bumpInsights();
    }
    try {
      final landed = await (debugRefreshActivityReviews?.call(_profile()) ??
          _derive().refreshActivityReviews(_profile()));
      // null = nothing was pending; no completion bump, so a retry stays
      // silent (the first call already bumped on entry).
      if (landed != false) {
        _napReviewWanted = false;
        _activityReviewAttempts = 0;
        if (landed == true) bumpInsights();
        // Only a review that ran lets a deferred nap edit go back to its screen.
        _releaseDeferredReviewWaiters();
        return true;
      }
    } catch (e) {
      _log('[activity-review] refresh deferred: $e');
      // The engine may have finished jobs before throwing; the retry then sees
      // nothing pending and stays silent, so invalidate once, not per retry.
      if (_activityReviewAttempts == 0) bumpInsights();
    }
    // A long derive holds the engine; back off 2s → 30s instead of polling,
    // and stop after a few minutes so a rollup that keeps failing is left to
    // the next resume or review change rather than looping all day.
    if (!_disposed && !_background() && _activityReviewAttempts < 10) {
      final delay = Duration(
          seconds: math.min(30, 2 << math.min(_activityReviewAttempts, 4)));
      _activityReviewAttempts++;
      _activityReviewRetry = Timer(delay, () => unawaited(refreshActivityReviews(retry: true)));
    } else if (!_disposed && !_background()) {
      // Out of retries: the job stays durable, but nobody waits on it forever.
      // A nap edit waiting on it is told, through [reanalyzeForNapEdit].
      _releaseDeferredReviewWaiters(ran: false);
    }
    return true;
  }

  /// Re-derive after a nap edit. Same machinery as a sleep-override change —
  /// nap minutes feed sleep need and sleep debt, so an edit is a recompute
  /// rather than a redraw, and the engine force-includes nap-edit days even
  /// when they are finalized.
  ///
  /// The nap screen reloads when this returns, and shows its failure card if it
  /// throws, so a review that did not run is reported, not swallowed. Each edit
  /// is told about its own wait only.
  Future<void> reanalyzeForNapEdit() async {
    final ran = await _refresh(retry: false);
    if (!ran) {
      throw StateError(
          'The review did not run. Your edit is saved and will apply next time.');
    }
  }

  void resetActivityReviewAttempts() {
    _activityReviewAttempts = 0;
  }

  /// A night was stored or deleted and a neighbouring day's nap credit has to be
  /// recomposed. A fresh retry budget: an earlier review may have used up its
  /// own, and this one has to survive a derive that is holding the engine.
  void _onNapDaysQueued() {
    if (_disposed) return;
    _napReviewWanted = true;
    _activityReviewAttempts = 0;
    unawaited(refreshActivityReviews(retry: true));
  }

  /// Set when days are queued, cleared once a review has run. Bounded retries
  /// can run out while a long derive holds the engine, so whoever releases it
  /// (a drain pass here, a forced re-analysis in the app state) calls
  /// [resumeWantedNapReviews] to start the review that had to wait.
  bool _napReviewWanted = false;
  static const Duration _deferredEditPatience = Duration(seconds: 90);
  int _heavyPassesOpen = 0;
  bool get _deferNapReviews => _heavyPassesOpen > 0;
  final List<Completer<bool>> _deferredReviewWaiters = [];

  /// [ran] is what each released edit is told: true when a review ran for it.
  void _releaseDeferredReviewWaiters({bool ran = true}) {
    final waiting = [..._deferredReviewWaiters];
    _deferredReviewWaiters.clear();
    for (final w in waiting) {
      if (!w.isCompleted) w.complete(ran);
    }
  }

  void resumeWantedNapReviews() {
    if (!_napReviewWanted || _disposed) {
      _releaseDeferredReviewWaiters(ran: !_disposed);
      return;
    }
    _activityReviewAttempts = 0;
    // The waiters are released by the review itself, not here: backgrounded,
    // this returns without running one.
    unawaited(refreshActivityReviews(retry: true));
  }

  /// Stop hearing queued nap days. The host's teardown calls this (and
  /// [dispose] does too), since the listener otherwise outlives the coordinator.
  void stopNapReviewListener() {
    ActivityStore.removeNapDaysQueuedListener(_onNapDaysQueued);
  }

  void cancelActivityReviewRetry() {
    _activityReviewRetry?.cancel();
  }

  void disposeScheduler() {
    scheduler.dispose();
  }

  void disposeInsightsRevision() {
    insightsRevision.dispose();
  }

  void dispose() {
    _closed = true;
    _releaseDeferredReviewWaiters(ran: false);
    stopNapReviewListener();
    cancelActivityReviewRetry();
    disposeScheduler();
    disposeInsightsRevision();
    _dayProgress.dispose();
  }
}

// SyncController built straight from its constructor, with a hand-written
// engine and every host callback recording into one trace. The AppState-level
// suites (app_state_sync_*_test) pin the same behaviour through the facade;
// this file pins the controller's own contract: what it does before and after
// the busy early return, the order it takes and gives back the band lease
// relative to connect and disconnect, how a burst's reports add up and when its
// single-flight slot frees, which reconnect loop owns the shared flags, the
// retry when the link drops during post-connect setup, and the quiet window.
//
// The iOS and Android branches (Platform.isIOS / Platform.isAndroid) cannot be
// taken on the Linux test host; the engine's own calls are the observable
// surface here.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/compute/derive_scheduler.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_edge/state/sync_controller.dart';
import 'package:openstrap_edge/sync/band_ownership.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:openstrap_edge/sync/shortcut_sync_task.dart';

import 'support/app_state_derive_harness.dart'
    show deriveDbSetUp, deriveDbTearDown, until;
import 'support/app_state_sync_harness.dart'
    show SyncTimers, kBackfillEvery, kRemoteId, kSerial, kSuperviseEvery;

const _db = 'sync_controller.db';

/// The engine as the controller sees it: every call lands in [trace], in call
/// order, and the answers are scripted. Only the members the controller reads
/// exist; anything else throws.
class _Engine implements BleEngine {
  _Engine(this.trace);
  final List<String> trace;

  @override
  final DeviceState state = DeviceState();

  bool link = false;
  void Function()? onBackoff;
  Duration delay = Duration.zero;
  final connectScript = <Object>[];

  /// Holds the NEXT connect until completed (taken at call time, then cleared).
  Completer<void>? nextConnectGate;
  final runSyncScript = <Object>[];
  Completer<void>? syncGate;
  Future<void> Function()? onRunSync;
  Future<void> Function()? batteryHook;
  bool foregroundSyncAllowed = true;

  /// The engine floored the request because its last task just completed.
  @override
  bool foregroundSyncJustCompleted = false;
  bool probeAnswer = true;
  Duration quiet = Duration.zero;
  bool liveArmed = false;
  bool historyStuck = false;
  bool flashActive = false;
  Completer<bool>? probeGate;
  Completer<void>? disconnectGate;
  int? newestTs;

  /// A history task the band has not ended yet.
  @override
  bool offloadActive = false;

  int count(String name) =>
      trace.where((e) => e == name || e.startsWith('$name:')).length;

  @override
  bool get isConnected => link;
  @override
  Duration get sinceLastRx => quiet;
  @override
  bool get liveEnabled => liveArmed;
  @override
  bool get historyStuckThisSession => historyStuck;
  @override
  bool get firmwareFlashActive => flashActive;
  @override
  int get historyGateDrops => 0;
  @override
  int? get strapHistoryNewestTs => newestTs;
  @override
  DateTime? get lastRxAt => null;

  @override
  void setBackground(bool value) => trace.add('setBackground:$value');

  @override
  Future<bool> connectToRemoteId(String remoteId,
      {String? generationHint}) async {
    trace.add('connect');
    final gate = nextConnectGate;
    nextConnectGate = null;
    final r = connectScript.isEmpty ? true : connectScript.removeAt(0);
    if (gate != null) await gate.future;
    if (r is bool) {
      link = r;
      if (r) historyStuck = false; // the real engine starts a new session
      return r;
    }
    throw r;
  }

  @override
  Future<void> disconnect() async {
    trace.add('disconnect');
    link = false;
    final gate = disconnectGate;
    disconnectGate = null; // only the first disconnect waits
    if (gate != null) await gate.future;
  }

  @override
  Future<void> getBattery() async {
    trace.add('getBattery');
    await batteryHook?.call();
  }

  @override
  Future<void> getStrapName() async => trace.add('getStrapName');

  @override
  Future<void> reconcileLiveStreams() async => trace.add('reconcile');

  @override
  Future<void> requestHistorySync() async => trace.add('requestHistorySync');

  @override
  Future<bool> requestForegroundSync() async {
    trace.add('requestForegroundSync');
    return foregroundSyncAllowed;
  }

  @override
  Future<SyncReport> runSync({
    Duration timeout = const Duration(seconds: 600),
  }) async {
    trace.add('runSync:${timeout.inSeconds}');
    if (syncGate != null) await syncGate!.future;
    await onRunSync?.call();
    final r =
        runSyncScript.isEmpty ? SyncReport(3, 1, true) : runSyncScript.removeAt(0);
    if (r is SyncReport) return r;
    throw r;
  }

  @override
  Future<bool> probeLink({Duration timeout = const Duration(seconds: 5)}) async {
    trace.add('probe');
    final gate = probeGate;
    if (gate != null) return gate.future;
    return probeAnswer;
  }

  @override
  Duration reconnectDelay(int attempt) {
    trace.add('backoff:$attempt');
    onBackoff?.call();
    return delay;
  }

  @override
  void markReconnecting() => trace.add('markReconnecting');

  @override
  void clearReconnecting() => trace.add('clearReconnecting');

  bool pauseExpired = false;

  @override
  bool refreshAutoReconnectPause() {
    trace.add('refreshPause');
    if (pauseExpired) state.autoReconnectPaused = false;
    return state.autoReconnectPaused;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Records what the controller asks of the scheduler; none of the real
/// scheduler's timers or queue run.
class _Scheduler extends DeriveScheduler {
  _Scheduler(this.trace)
      : super(
          run: ({required kind}) async => DeriveRunOutcome.done,
          log: (_) {},
          onChanged: () {},
        );
  final List<String> trace;

  @override
  void setBackground(bool background) => trace.add('sched.background:$background');
  @override
  void markStoredData() => trace.add('sched.stored');
  @override
  void requestHeavy() => trace.add('sched.heavy');

  @override
  Future<void> requestHeavyAndWait({
    required Future<void> retired,
    required Duration idleTimeout,
    void Function(Future<bool> saved)? onQueued,
  }) async => requestHeavy();
}

/// A controller plus the host it is wired to. Engine calls, host callbacks and
/// the band lease all append to the one [trace], in call order.
class _Rig {
  _Rig({bool paired = true}) {
    BandOwnership.resetForTest();
    ResetGate.resetForTest();
    engine = _Engine(trace);
    scheduler = _Scheduler(trace);
    pairedDevice =
        paired ? PairedDevice(kRemoteId, kSerial, generation: 'gen4') : null;
    c = SyncController(
      engine: () => engine,
      paired: () => pairedDevice,
      log: (l) {
        logs.add(l);
        if (l.contains('acquired foreground lease')) trace.add('lease+');
        if (l.contains('releasing foreground lease')) trace.add('lease-');
      },
      notify: () { notifies++; onNotify?.call(); },
      isDisposed: () => hostDisposed,
      initialized: () => initialized,
      initError: () => initError,
      deriveScheduler: () => scheduler,
      phoneStepsEnabled: () => phoneSteps,
      syncPhoneSteps: () async {
        trace.add('steps');
        await phoneStepsGate?.future;
        if (phoneStepsError != null) throw phoneStepsError!;
      },
      ecgOnAppPaused: () async => trace.add('ecg.pause'),
      nudgeLive: () => trace.add('nudge'),
      recoverOrphanedLiveSession: () async => trace.add('recover'),
      resetLivePedometer: () => trace.add('resetPedometer'),
      refreshHighFreqWakeWindow: () async => trace.add('wake'),
      armNextAlarmOccurrence: () async => trace.add('alarm'),
      resetActivityReviewAttempts: () => trace.add('reviews.reset'),
      refreshActivityReviews: () async => trace.add('reviews.refresh'),
      needsKeepAlive: () => true,
    );
  }

  final trace = <String>[];
  final logs = <String>[];
  late final _Engine engine;
  late final _Scheduler scheduler;
  late final SyncController c;
  PairedDevice? pairedDevice;
  int notifies = 0;
  void Function()? onNotify;
  bool hostDisposed = false;
  bool initialized = true;
  String? initError;
  bool phoneSteps = false;
  Completer<void>? phoneStepsGate;
  Object? phoneStepsError;

  bool logged(String text) => logs.any((l) => l.contains(text));

  /// A connected foreground session whose backlog burst has landed.
  Future<void> openAndSettle() async {
    await c.openSession();
    await until(() => trace.contains('sched.heavy'));
    trace.clear();
    logs.clear();
    notifies = 0;
  }

  /// Wait (polling) until [text] has been logged.
  Future<void> loggedWithin(String text) =>
      until(() => logged(text), what: 'log "$text"');
}

/// A test body in a [SyncTimers] zone (the 10 min backfill, the 1 min
/// supervisor and the 6 s quiet timer are fired by hand) with a fresh rig.
void Function() _rigCase(
  Future<void> Function(_Rig r, SyncTimers timers) body, {
  bool paired = true,
}) =>
    () async {
      final timers = SyncTimers();
      await timers.run(() async {
        final r = _Rig(paired: paired);
        try {
          await body(r, timers);
        } finally {
          r.c.dispose();
          BandOwnership.resetForTest();
          ResetGate.resetForTest();
        }
      });
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => deriveDbSetUp(_db));
  tearDown(() => deriveDbTearDown(_db));

  group('first pairing verification', () {
    final candidate = PairedDevice(kRemoteId, kSerial, generation: 'gen5');

    test('a failed bootstrap never confirms or starts reconnecting',
        _rigCase((r, timers) async {
      r.engine.connectScript.add(false);
      var confirmations = 0;
      expect(await r.c.connectForPairing(candidate, confirm: () async {
        confirmations++;
      }), isFalse);
      expect(confirmations, 0);
      expect(r.c.busy, isFalse);
      expect(BandOwnership.owner, isNull);
      expect(BandOwnership.foregroundIntent, isFalse);
      expect(timers.live, isEmpty);
    }, paired: false));

    test('a failed save disconnects the unconfirmed link and clears busy',
        _rigCase((r, timers) async {
      final error = StateError('save failed');
      await expectLater(r.c.connectForPairing(candidate, confirm: () async {
        throw error;
      }), throwsA(same(error)));
      expect(r.engine.isConnected, isFalse);
      expect(r.c.busy, isFalse);
      expect(BandOwnership.owner, isNull);
      expect(BandOwnership.foregroundIntent, isFalse);
      expect(timers.live, isEmpty);
    }, paired: false));

    test('a busy session is not mistaken for a successful pairing',
        _rigCase((r, timers) async {
      r.c.busy = true;
      var confirmations = 0;
      expect(await r.c.connectForPairing(candidate, confirm: () async {
        confirmations++;
      }), isFalse);
      expect(confirmations, 0);
      expect(r.trace, isEmpty);
      expect(r.c.busy, isTrue, reason: 'the existing operation owns the flag');
    }, paired: false));
  });

  group('openSession and the busy early return', () {
    test('with no band paired, coming back still lifts the background hold on '
        'derivation', _rigCase((r, timers) async {
      r.c.background = true;
      await r.c.openSession();
      expect(r.c.background, isFalse);
      expect(r.trace, ['setBackground:false', 'sched.background:false']);
      expect(r.c.busy, isFalse);
      expect(BandOwnership.owner, isNull);
    }, paired: false));

    test('the foreground flip lands before the busy return, with the nudge',
        _rigCase((r, timers) async {
      r.c.background = true;
      r.c.busy = true;
      await r.c.openSession();
      expect(r.c.background, isFalse);
      expect(r.c.busy, isTrue, reason: 'the in-flight session keeps its flag');
      expect(r.trace, [
        'setBackground:false',
        'sched.background:false',
        'nudge',
        'wake',
      ]);
      expect(BandOwnership.foregroundIntent, isFalse,
          reason: 'returned before claiming intent');
    }));

    test('already foreground and busy: flips nothing new and nudges nothing',
        _rigCase((r, timers) async {
      r.c.busy = true;
      await r.c.openSession();
      expect(r.trace, ['setBackground:false', 'sched.background:false']);
    }));

    test('a background open while busy touches nothing', _rigCase((r, timers) async {
      r.c.background = true;
      r.c.busy = true;
      await r.c.openSession(foreground: false);
      expect(r.c.background, isTrue);
      expect(r.trace, isEmpty);
    }));

    test('the activity-review reset follows the busy return and precedes the lease',
        _rigCase((r, timers) async {
      r.phoneSteps = true;
      r.engine.connectScript.add(false);
      await r.c.openSession();
      expect(r.trace, [
        'setBackground:false',
        'sched.background:false',
        'steps',
        'reviews.reset',
        'reviews.refresh',
        'lease+',
        'connect',
        'lease-',
      ]);
    }));

    test('a resume that reuses the link keeps the live step count',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      await r.c.openSession(); // notification shade: no pause came first
      await until(() => r.trace.contains('sched.heavy'));
      expect(r.engine.count('reconcile'), 1);
      expect(r.trace, isNot(contains('recover')));
      expect(r.trace, isNot(contains('resetPedometer')));

      r.engine.link = false;
      r.trace.clear();
      await r.c.openSession();
      expect(r.engine.count('resetPedometer'), 1, reason: 'a new link starts at 0');
      await until(() => r.trace.contains('sched.heavy'));
    }));

    test('a resume on a live link re-arms the alarm, and finishes past days once',
        _rigCase((r, timers) async {
      await r.c.pauseForBackground();
      await r.c.startBackgroundSession();
      r.trace.clear();
      await r.c.openSession();
      await until(() => r.trace.contains('sched.heavy'));
      expect(r.engine.count('connect'), 0);
      expect(r.trace, contains('alarm'));
      expect(r.trace.indexOf('sched.heavy'),
          greaterThan(r.trace.indexOf('sched.stored')));

      await r.c.pauseForBackground();
      r.trace.clear();
      await r.c.openSession();
      await until(() => r.trace.contains('sched.stored'));
      await pumpEventQueue();
      expect(r.trace, isNot(contains('sched.heavy')), reason: 'once per day');
    }));
  });

  group('the band lease against connect and disconnect', () {
    test('a failed connect releases the lease and intent, and frees busy',
        _rigCase((r, timers) async {
      r.engine.connectScript.add(false);
      await r.c.openSession();
      expect(r.trace.where((e) => e.startsWith('lease') || e == 'connect'),
          ['lease+', 'connect', 'lease-']);
      expect(r.c.busy, isFalse);
      expect(r.notifies, 2, reason: 'busy on, busy off');
      expect(BandOwnership.foregroundIntent, isFalse);
      expect(r.logged('Session start: could not reach the band.'), isTrue);
    }));

    test('a connect that throws is swallowed and cleaned up the same way',
        _rigCase((r, timers) async {
      r.engine.connectScript.add(StateError('radio'));
      await r.c.openSession();
      expect(r.logged('Session start failed: Bad state: radio'), isTrue);
      expect(r.trace.last, 'lease-');
      expect(r.c.busy, isFalse);
    }));

    test('a good session takes the lease before connect and keeps it',
        _rigCase((r, timers) async {
      await r.c.openSession();
      await until(() => r.trace.contains('sched.heavy'));
      expect(r.trace, [
        'setBackground:false',
        'sched.background:false',
        'reviews.reset',
        'reviews.refresh',
        'lease+',
        'connect',
        'getBattery',
        'getStrapName',
        'wake',
        'alarm',
        'recover',
        'resetPedometer',
        'reconcile',
        'runSync:180',
        'wake',
        'alarm',
        'sched.heavy',
      ]);
      expect(r.c.busy, isFalse);
      expect(timers.activePeriodic(kBackfillEvery), hasLength(1));
      expect(timers.activePeriodic(kSuperviseEvery), hasLength(1));
      expect(BandOwnership.foregroundIntent, isTrue);
    }));

    test('endSession disconnects, then gives the lease back',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      await r.c.endSession();
      expect(r.trace, ['clearReconnecting', 'disconnect', 'lease-']);
      expect(timers.activePeriodic(kBackfillEvery), isEmpty);
      expect(timers.activePeriodic(kSuperviseEvery), isEmpty);
      expect(BandOwnership.foregroundIntent, isFalse);
    }));

    test('unpairSession tears the link down in order, lease last',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      await r.c.unpairSession();
      expect(r.trace, ['clearReconnecting', 'disconnect', 'lease-']);
      expect(BandOwnership.foregroundIntent, isFalse);
      expect(timers.activePeriodic(kBackfillEvery), isEmpty);
      expect(timers.activePeriodic(kSuperviseEvery), isEmpty);
    }));

    test('dispose cancels the timers and leaves the lease and the link to the host',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      r.c.markSyncActivity();
      // AppState cancels the quiet timer first, then disposes the rest.
      r.c.cancelQuietTimer();
      expect(timers.live, isNotEmpty, reason: 'backfill still armed');
      r.c.dispose();
      expect(timers.live, isEmpty);
      expect(r.trace, ['clearReconnecting']);
      expect(r.engine.link, isTrue);
    }));

    test('a link drop with no session wanted only hands the lease back',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      r.engine.state.autoReconnectPaused = true;
      r.engine.link = false;
      r.c.onLinkDropped();
      expect(r.trace, ['lease-']);
    }));

    test('the background cold-launch connect: success, refusal and a throw',
        _rigCase((r, timers) async {
      r.engine.connectScript.add(true);
      r.engine.connectScript.add(false);
      r.engine.connectScript.add(StateError('radio'));
      await r.c.startBackgroundSession();
      expect(r.trace, [
        'lease+',
        'connect',
        'recover',
        'resetPedometer',
        'reconcile',
        'wake',
        'alarm',
      ]);
      expect(timers.activePeriodic(kBackfillEvery), hasLength(1));
      expect(timers.activePeriodic(kSuperviseEvery), hasLength(1));
      r.trace.clear();
      await r.c.startBackgroundSession();
      expect(r.trace, ['connect', 'lease-']);
      expect(BandOwnership.foregroundIntent, isFalse);
      expect(BandOwnership.tryAcquireHeadless(), isNotNull,
          reason: 'a failed bg connect hands the band to the headless path');
      BandOwnership.resetForTest();
      await r.c.startBackgroundSession();
      expect(r.logged('[init] bg connect failed: Bad state: radio'), isTrue);
      expect(BandOwnership.foregroundIntent, isFalse);
    }));

    test('going to the background: flag first, ECG cleanup before the stream step-down',
        _rigCase((r, timers) async {
      final f = r.c.pauseForBackground();
      expect(r.c.background, isTrue, reason: 'set before the first await');
      await f;
      expect(r.trace, [
        'ecg.pause',
        'setBackground:true',
        'sched.background:true',
        'nudge',
      ]);
    }));
  });

  group('sync bursts', () {
    test('a burst reports the sum of its sessions with the last one\'s completion',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.newestTs = 1000000;
      var session = 0;
      r.engine.runSyncScript
        ..add(SyncReport(2, 1, false))
        ..add(SyncReport(3, 2, true));
      r.engine.onRunSync = () async {
        session++;
        await LocalDb.setCursor(
            'rec_ts_hw', session == 1 ? '1000' : '999900');
      };
      final task = ShortcutSyncTask('t', const Duration(minutes: 1));
      final report = await r.c.syncForShortcut(task);
      expect(report.records, 5);
      expect(report.batches, 3);
      expect(report.complete, isTrue);
      expect(r.trace.where((e) => e.startsWith('runSync') ||
          e == 'requestHistorySync'), [
        'requestHistorySync',
        'runSync:180',
        'requestHistorySync',
        'runSync:180',
      ]);
      expect(r.c.lastRecTs, 999900, reason: 'advanced from every session');
      expect(task.phase, 'syncing');
      expect(r.trace.last, 'sched.stored');
    }));

    test('a failing ledger write does not abort the burst',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.runSyncScript
        ..add(SyncReport(2, 1, false))
        ..add(SyncReport(3, 2, true));
      r.engine.newestTs = 1000000;
      var session = 0;
      r.engine.onRunSync = () async {
        session++;
        await LocalDb.setCursor(
            'rec_ts_hw', session == 1 ? '1000' : '999900');
        final db = await LocalDb.instance;
        await db.execute('DROP TABLE IF EXISTS sync_ledger');
      };
      final report = await r.c.syncForShortcut(
          ShortcutSyncTask('t', const Duration(minutes: 1)));
      expect(r.engine.count('runSync'), 2);
      expect(report.records, 5);
      expect(report.complete, isTrue);
      expect(r.logged('Sync ledger write failed'), isTrue);
    }));

    test('a wait that gives up on a still-running task waits on it again',
        _rigCase((r, timers) async {
      r.engine.link = true;
      var session = 0;
      r.engine.runSyncScript
        ..add(SyncReport(0, 0, false))
        ..add(SyncReport(1, 1, true));
      r.engine.onRunSync = () async {
        session++;
        r.engine.offloadActive = session == 1;
      };
      final report = await r.c.syncForShortcut(
          ShortcutSyncTask('t', const Duration(minutes: 1)));
      expect(r.engine.count('runSync'), 2,
          reason: 'no batch ACKs yet must not end a task the band is running');
      expect(report.complete, isTrue);
      expect(r.logged('the history task is still running'), isTrue);
    }));

    test('only a burst that got everything counts as a completed sync',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.runSyncScript.add(SyncReport(0, 0, false));
      await r.c.foregroundCatchUp();
      expect(r.c.completedSyncs, 0);
      r.engine.runSyncScript.add(SyncReport(0, 1, true));
      await r.c.foregroundCatchUp();
      expect(r.c.completedSyncs, 1);
      expect(r.notifies, 1, reason: 'Home has to hear it with no new records');
    }));

    test('the single-flight slot frees whenComplete, success or failure',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.runSyncScript.add(StateError('stuck'));
      await r.c.foregroundCatchUp();
      expect(r.logged('Foreground catch-up sync failed: Bad state: stuck'),
          isTrue);
      expect(r.engine.count('runSync'), 1);
      // A fresh burst starts, so the failed one released the slot.
      await r.c.forceResync();
      expect(r.engine.count('runSync'), 2);
      expect(r.logged('Resync failed'), isFalse);
      await r.c.forceResync();
      expect(r.engine.count('runSync'), 3);
    }));

    test('a second trigger joins the burst in flight instead of starting one',
        _rigCase((r, timers) async {
      r.engine.link = true;
      final gate = r.engine.syncGate = Completer<void>();
      final first = r.c.foregroundCatchUp();
      await until(() => r.engine.count('runSync') == 1);
      await r.c.foregroundCatchUp();
      expect(r.engine.count('runSync'), 1, reason: 'the second one joined');
      var resyncDone = false;
      final resync = r.c.forceResync().then((_) => resyncDone = true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(resyncDone, isFalse, reason: 'forceResync waits the burst out');
      r.engine.syncGate = null;
      gate.complete();
      await first;
      await resync;
      expect(r.engine.count('runSync'), 2);
      expect(r.engine.count('requestHistorySync'), 1,
          reason: 'forceResync re-kicks the offload itself');
    }));

    test('syncNow asks for a floored pull, then requests the heavy finalize',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.foregroundSyncAllowed = false;
      await expectLater(r.c.syncNow(), throwsA(isA<ManualSyncRefused>()));
      expect(r.trace, ['requestForegroundSync', 'sched.heavy']);
      r.trace.clear();
      r.engine.foregroundSyncAllowed = true;
      await r.c.syncNow();
      expect(r.trace, [
        'requestForegroundSync',
        'runSync:180',
        'sched.stored',
        'alarm',
        'sched.heavy',
      ]);
    }));

    test('a sync tapped right after a complete one succeeds without another pull',
        _rigCase((r, timers) async {
      r.engine.link = true;
      await r.c.syncNow();
      r.trace.clear();
      r.engine.foregroundSyncAllowed = false;
      r.engine.foregroundSyncJustCompleted = true;
      await r.c.syncNow();
      expect(r.trace, ['requestForegroundSync', 'alarm', 'sched.heavy']);
    }));

    test('a sync tapped right after an incomplete one still fails',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.runSyncScript.add(SyncReport(0, 0, false, ended: true));
      await expectLater(r.c.syncNow(), throwsA(isA<ManualSyncIncomplete>()));
      r.engine.foregroundSyncAllowed = false;
      r.engine.foregroundSyncJustCompleted = true;
      await expectLater(r.c.syncNow(), throwsA(isA<ManualSyncRefused>()));
    }));

    test('leaving the app while a sync waits for the connect keeps it backgrounded',
        _rigCase((r, timers) async {
      final gate = r.engine.nextConnectGate = Completer<void>();
      final open = r.c.openSession();
      await until(() => r.engine.count('connect') == 1);
      final sync = r.c.syncNow();
      await pumpEventQueue();
      await r.c.pauseForBackground();
      r.trace.clear();
      gate.complete();
      await Future.wait([open, sync]);
      expect(r.c.background, isTrue);
      expect(r.trace, isNot(contains('setBackground:false')));
      expect(r.engine.count('connect'), 0, reason: 'the live link is reused');
    }));

    test('an observation listener re-enters the accepted manual request',
        _rigCase((r, timers) async {
      r.engine.link = true;
      final gate = r.engine.syncGate = Completer<void>();
      var observed = false;
      Future<void>? joined;
      r.onNotify = () {
        if (observed) return;
        observed = true;
        joined = r.c.syncNow();
      };
      final first = r.c.syncNow();
      await until(() => r.engine.count('runSync') == 1);
      gate.complete();
      await first;
      expect(identical(first, joined), isTrue);
      expect(r.engine.count('runSync'), 1);
    }));

    test('manual sync starts phone steps and BLE together, joins repeated taps, '
        'and finalizes after the phone read', _rigCase((r, timers) async {
      r.engine.link = true;
      r.phoneSteps = true;
      final ble = r.engine.syncGate = Completer<void>();
      final steps = r.phoneStepsGate = Completer<void>();
      final first = r.c.syncNow();
      final second = r.c.syncNow();
      // The BLE sync is held, so the phone read can only have started if the
      // two really run side by side.
      await until(() =>
          r.engine.count('runSync') == 1 && r.engine.count('steps') == 1);
      expect(r.trace, isNot(contains('sched.heavy')));
      ble.complete();
      steps.complete();
      await Future.wait([first, second]);
      expect(r.engine.count('runSync'), 1,
          reason: 'the second tap joined the first');
      expect(r.engine.count('steps'), 1,
          reason: 'one phone read for both taps');
      expect(r.trace.last, 'sched.heavy');
      r.engine.syncGate = null;
      r.trace.clear();
      await r.c.syncNow();
      expect(r.engine.count('steps'), 1,
          reason: 'the single-flight slot clears for the next tap');
    }));

    test('phone read failure does not prevent band sync or the next tap',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.phoneSteps = true;
      r.phoneStepsError = StateError('sensor unavailable');
      await r.c.syncNow();
      expect(r.engine.count('runSync'), 1);
      expect(r.logged('Phone step refresh failed:'), isTrue);
      expect(r.trace.last, 'sched.heavy');
      r.phoneStepsError = null;
      await r.c.syncNow();
      expect(r.engine.count('steps'), 2);
      expect(r.engine.count('runSync'), 2);
    }));

    test('a hung phone step read is given up on and does not wedge the next tap',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.phoneSteps = true;
      r.phoneStepsGate = Completer<void>(); // never completes
      final first = r.c.syncNow();
      await until(() => r.engine.count('runSync') == 1);
      expect(r.trace, isNot(contains('sched.heavy')));
      timers
          .activeOneShot(SyncController.manualPhoneStepsTimeout)
          .single
          .fire();
      await first;
      expect(r.logged('Phone step refresh timed out'), isTrue);
      expect(r.trace.last, 'sched.heavy');
      r.phoneStepsGate = null;
      await r.c.syncNow();
      expect(r.engine.count('steps'), 2,
          reason: 'the single-flight slot cleared after the timeout');
      r.phoneStepsGate = Completer<void>();
      final retired = expectLater(r.c.syncNow(), throwsStateError);
      await until(() => r.engine.count('steps') == 3);
      expect(timers.activeOneShot(SyncController.manualPhoneStepsTimeout), hasLength(1));
      ResetGate.enter();
      ResetGate.leave();
      await retired;
      await Future<void>.delayed(Duration.zero);
      expect(timers.activeOneShot(SyncController.manualPhoneStepsTimeout), isEmpty);
    }));

    test('manual sync reconnects a silent link with a live stream armed',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.liveArmed = true;
      r.engine.quiet = const Duration(seconds: 31);
      await r.c.syncNow();
      await until(() => r.engine.count('runSync') == 1);
      expect(r.trace.indexOf('disconnect'), lessThan(r.trace.indexOf('connect')));
      expect(r.engine.count('requestForegroundSync'), 0);
      expect(r.logged('Sync now: no BLE data'), isTrue);
    }));

    test('manual sync reconnects terminal history even when live data is fresh',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.historyStuck = true;
      await r.c.syncNow();
      await until(() => r.engine.count('connect') == 1);
      expect(r.engine.count('disconnect'), 1);
      expect(r.engine.count('requestForegroundSync'), 0);
      expect(r.logged('Sync now: history is stuck on this connection'), isTrue);
    }));

    test('manual sync leaves the link alone during an image install',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.flashActive = true;
      r.engine.quiet = const Duration(minutes: 5);
      r.engine.historyStuck = true;
      await expectLater(r.c.syncNow(), throwsA(isA<ManualSyncRefused>()));
      expect(r.engine.count('probe'), 0);
      expect(r.engine.count('disconnect'), 0);
      expect(r.engine.count('connect'), 0);
      expect(r.engine.count('requestForegroundSync'), 0);
      expect(r.logged('image install is using the link'), isTrue);
    }));

    test('an image install that starts during the link probe is not torn down',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.quiet = const Duration(minutes: 5);
      final probe = r.engine.probeGate = Completer<bool>();
      final sync = r.c.syncNow();
      await until(() => r.engine.count('probe') == 1);
      r.engine.flashActive = true; // claimed while the probe is in flight
      probe.complete(false); // the probe says reconnect
      await expectLater(sync, throwsA(isA<ManualSyncRefused>()));
      expect(r.engine.count('disconnect'), 0);
      expect(r.engine.count('connect'), 0);
      expect(r.engine.count('requestForegroundSync'), 0);
      expect(r.logged('image install is using the link'), isTrue);
    }));

    test('a session ended during the link probe is not reopened or dropped again',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.quiet = const Duration(minutes: 5);
      final probe = r.engine.probeGate = Completer<bool>();
      final sync = expectLater(r.c.syncNow(), throwsStateError);
      await until(() => r.engine.count('probe') == 1);
      await r.c.endSession();
      final disconnects = r.engine.count('disconnect');
      probe.complete(false); // the probe says reconnect
      await sync;
      expect(r.engine.count('disconnect'), disconnects,
          reason: 'the stale sync did not drop the link again');
      expect(r.engine.count('connect'), 0, reason: 'and did not reopen it');
      expect(r.logged('sync request retired'), isTrue);
    }));

    test('a session ended while the recovery disconnect is awaited is not '
        'reopened', _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.quiet = const Duration(minutes: 5);
      r.engine.probeAnswer = false;
      final gate = r.engine.disconnectGate = Completer<void>();
      final sync = expectLater(r.c.syncNow(), throwsStateError);
      await until(() => r.engine.count('disconnect') == 1);
      await r.c.endSession(); // the user ends the session mid-recovery
      gate.complete();
      await sync;
      expect(r.engine.count('connect'), 0,
          reason: 'the stale recovery did not reopen the session');
    }));

    test('manual sync probes a quiet link and reuses it if the band replies',
        _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.quiet = const Duration(minutes: 5);
      await r.c.syncNow();
      expect(r.engine.count('probe'), 1);
      expect(r.engine.count('disconnect'), 0);
      expect(r.engine.count('requestForegroundSync'), 1);
    }));

    test('an unanswered manual-sync probe reconnects instead of awaiting '
        'history on the dead link', _rigCase((r, timers) async {
      r.engine.link = true;
      r.engine.quiet = const Duration(minutes: 5);
      r.engine.probeAnswer = false;
      await r.c.syncNow();
      await until(() => r.engine.count('runSync') == 1);
      expect(r.engine.count('probe'), 1);
      expect(r.engine.count('disconnect'), 1);
      expect(r.engine.count('connect'), 1);
      expect(r.engine.count('requestForegroundSync'), 0);
    }));

    test('syncNow while backgrounded or unlinked opens a session instead',
        _rigCase((r, timers) async {
      r.c.background = true;
      r.c.busy = true;
      r.engine.link = true;
      await r.c.syncNow();
      expect(r.c.background, isFalse);
      expect(r.engine.count('requestForegroundSync'), 1);
      expect(r.trace, contains('setBackground:false'));
    }));

    test('the periodic tick: foreground pulls, background only re-plans the wake window',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      final tick = timers.activePeriodic(kBackfillEvery).single;
      r.trace.clear();
      r.c.background = true;
      tick.fire();
      await until(() => r.logged('Periodic history refresh skipped — backgrounded'));
      expect(r.trace, ['wake', 'alarm']);
      r.trace.clear();
      tick.fire();
      await until(() => r.logs.where((l) =>
          l.contains('Periodic history refresh skipped — backgrounded')).length == 2);
      expect(r.trace, ['alarm'], reason: 'the re-plan is throttled to 25 minutes');
      r.trace.clear();

      r.c.background = false;
      tick.fire();
      await until(() => r.trace.contains('alarm'));
      expect(r.trace, [
        'requestHistorySync',
        'runSync:180',
        'sched.stored',
        'alarm',
      ], reason: 'the foreground tick shares the 25-minute re-plan throttle');
      expect(r.logged('Periodic backlog check: 3 records (complete).'), isTrue);
    }));
  });

  group('reconnect', () {
    test('a link that drops during post-connect setup is retried',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      var dropped = false;
      r.engine.batteryHook = () async {
        if (dropped) return;
        dropped = true;
        r.engine.link = false;
      };
      r.engine.link = false;
      r.c.onLinkDropped();
      await r.loggedWithin('Reconnected — live on; draining backlog in background.');
      expect(r.logged('Link dropped during reconnect setup — retrying.'), isTrue);
      expect(r.engine.count('connect'), 2, reason: 'one attempt per pass');
      expect(r.engine.count('backoff'), 2);
      expect(r.engine.link, isTrue);
      await until(() => r.trace.contains('sched.heavy'));
    }));

    test('steps a killed session left behind are recovered before the reset',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      r.engine.link = false;
      r.trace.clear();
      r.c.onLinkDropped();
      await until(() => r.trace.contains('reconcile'));
      expect(r.trace.indexOf('recover'), isNonNegative);
      expect(r.trace.indexOf('recover'),
          lessThan(r.trace.indexOf('resetPedometer')));
      await until(() => r.trace.contains('sched.heavy'));
    }));

    test('a loop parked in backoff leaves a session that connected meanwhile alone',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      r.engine.link = false;
      r.engine.onBackoff = () => r.engine.link = true; // openSession got there first
      r.trace.clear();
      r.c.onLinkDropped();
      await until(() => r.trace.contains('clearReconnecting'));
      expect(r.engine.count('connect'), 0);
      expect(r.engine.count('reconcile'), 0);
    }));

    test('an iOS restore wake ends the backoff and waits for that attempt, '
        'and a repeat wake waits a short floor', _rigCase((r, timers) async {
      const backoff = Duration(seconds: 30);
      expect(await r.c.onRestoreWake(), isFalse, reason: 'no loop to use it');
      await r.openAndSettle();
      r.engine
        ..delay = backoff
        ..connectScript.addAll([false, true])
        ..link = false;
      r.c.onLinkDropped();
      await until(() => r.engine.count('backoff') == 1);
      expect(r.engine.count('connect'), 0);

      expect(await r.c.onRestoreWake(), isTrue);
      expect(r.engine.count('connect'), 1);

      await until(() => timers.activeOneShot(backoff).isNotEmpty);
      final second = r.c.onRestoreWake();
      await pumpEventQueue();
      expect(r.engine.count('connect'), 1, reason: 'not with no delay');
      timers.activeOneShot(const Duration(seconds: 5)).single.fire();
      expect(await second, isTrue);
      expect(r.engine.count('connect'), 2);
      expect(r.engine.link, isTrue);
      expect(timers.activeOneShot(backoff), isEmpty);
      await until(() => r.trace.contains('sched.heavy'));
    }));

    test('a background wake after the bond-refusal pause ran out reconnects, '
        'one inside the pause does not', _rigCase((r, timers) async {
      await r.openAndSettle();
      r.c.background = true;
      r.engine.state.autoReconnectPaused = true;
      r.engine.link = false;
      r.c.onLinkDropped();

      await r.c.onWakeDone();
      await pumpEventQueue();
      expect(r.engine.count('connect'), 0, reason: 'still paused');

      r.engine.pauseExpired = true;
      await r.c.onWakeDone();
      await until(() => r.engine.count('connect') == 1);
      await until(() => r.engine.link);
    }));

    test('a restore wake during a failing connect does not hold back the next one',
        _rigCase((r, timers) async {
      const backoff = Duration(seconds: 30);
      await r.openAndSettle();
      final gate = Completer<void>();
      r.engine
        ..delay = backoff
        ..connectScript.addAll([false, true])
        ..nextConnectGate = gate
        ..link = false;
      r.c.onLinkDropped();
      await until(() => timers.activeOneShot(backoff).isNotEmpty);
      timers.activeOneShot(backoff).single.fire();
      await until(() => r.engine.count('connect') == 1);
      final first = r.c.onRestoreWake();
      gate.complete();
      expect(await first, isTrue);

      await until(() => timers.activeOneShot(backoff).isNotEmpty);
      final second = r.c.onRestoreWake();
      await pumpEventQueue();
      expect(r.engine.count('connect'), 2, reason: 'the wake ends the backoff');
      expect(await second, isTrue);
      expect(r.engine.link, isTrue);
      await until(() => r.trace.contains('sched.heavy'));
    }));

    test('a superseded loop leaves the replacement\'s flags alone',
        _rigCase((r, timers) async {
      r.engine.connectScript
        ..add(true) // the first session
        ..add(false) // loop A, parked until released
        ..add(false) // the second session's own connect
        ..add(true); // loop B, parked until released
      await r.openAndSettle();

      final gateA = r.engine.nextConnectGate = Completer<void>();
      r.engine.link = false;
      r.c.onLinkDropped();
      await until(() => r.engine.count('connect') == 1);

      // Ending the session retires loop A; a fresh session then drops again and
      // starts loop B.
      await r.c.endSession();
      await r.c.openSession();
      expect(r.engine.count('connect'), 2);
      final gateB = r.engine.nextConnectGate = Completer<void>();
      r.engine.link = false;
      r.c.onLinkDropped();
      await until(() => r.engine.count('connect') == 3);
      expect(BandOwnership.foregroundIntent, isTrue);

      final mark = r.trace.length;
      gateA.complete();
      await r.loggedWithin('[RECONNECT] loop #1 was superseded');
      expect(r.trace.sublist(mark), isNot(contains('clearReconnecting')),
          reason: 'the stale loop must not clear the live loop\'s state');
      expect(BandOwnership.foregroundIntent, isTrue);

      gateB.complete();
      await until(() => r.trace.sublist(mark).contains('clearReconnecting'));
      expect(r.engine.link, isTrue, reason: 'loop B owned the reconnect');
      expect(r.logs.where((l) => l.contains('superseded')), hasLength(1));
    }));

    test('the supervisor starts a loop when none runs, and does nothing once disposed',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      final tick = timers.activePeriodic(kSuperviseEvery).single;
      r.engine.link = false;
      tick.fire();
      await r.loggedWithin('[RECONNECT] supervisor: disconnected with no loop running');
      await until(() => r.engine.count('connect') == 1);

      r.trace.clear();
      r.hostDisposed = true;
      tick.fire();
      expect(r.trace, isEmpty, reason: 'not even refreshAutoReconnectPause');
    }));

    test('a drop while a session is wanted cancels the backfill timer and reconnects',
        _rigCase((r, timers) async {
      await r.openAndSettle();
      final backfill = timers.activePeriodic(kBackfillEvery).single;
      r.engine.link = false;
      r.c.onLinkDropped();
      expect(backfill.cancelled, isTrue, reason: 'cancelled at the edge');
      await r.loggedWithin('Reconnected');
      expect(r.logged('Connection dropped — reconnecting…'), isTrue);
    }));
  });

  group('the quiet window', () {
    test('marking activity lights the indicator and arms one timer that notifies once',
        _rigCase((r, timers) async {
      expect(r.c.syncingNow, isFalse);
      r.c.markSyncActivity();
      expect(r.c.syncingNow, isTrue);
      expect(r.notifies, 0, reason: 'marking itself does not notify');
      final first = timers.activeOneShot(const Duration(milliseconds: 6000));
      expect(first, hasLength(1));

      r.c.markSyncActivity();
      expect(first.single.cancelled, isTrue, reason: 'a new batch restarts it');
      final second = timers.activeOneShot(const Duration(milliseconds: 6000));
      expect(second, hasLength(1));

      second.single.fire();
      expect(r.notifies, 1);
      expect(timers.activeOneShot(const Duration(milliseconds: 6000)), isEmpty);
    }));

    test('last-record time follows the stored seconds', _rigCase((r, timers) async {
      expect(r.c.lastRecordAt, isNull);
      r.c.lastRecTs = 1700000000;
      expect(r.c.lastRecordAt,
          DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000));
    }));
  });

  group('syncForShortcut', () {
    test('waits for init, then for a busy session, reporting each phase',
        _rigCase((r, timers) async {
      r.initialized = false;
      r.c.busy = true;
      r.engine.link = true;
      final phases = <String>[];
      final task = ShortcutSyncTask('t', const Duration(minutes: 1),
          onProgress: (m) => phases.add(m['phase']! as String));
      final done = r.c.syncForShortcut(task);
      await until(() => phases.contains('starting'));
      r.initialized = true;
      await until(() => phases.contains('waiting'));
      r.c.busy = false;
      final report = await done;
      expect(phases, ['starting', 'waiting', 'syncing']);
      expect(report.records, 3);
    }));

    test('an init failure or a disposed host is "not ready"',
        _rigCase((r, timers) async {
      r.initialized = false;
      r.initError = 'boom';
      await expectLater(
          r.c.syncForShortcut(ShortcutSyncTask('t', const Duration(minutes: 1))),
          throwsA(isA<StateError>()));
      r.initError = null;
      r.initialized = true;
      r.hostDisposed = true;
      await expectLater(
          r.c.syncForShortcut(ShortcutSyncTask('t', const Duration(minutes: 1))),
          throwsA(isA<StateError>()));
    }));

    test('a reset in progress refuses before anything else', _rigCase((r, timers) async {
      ResetGate.enter();
      await expectLater(
          r.c.syncForShortcut(ShortcutSyncTask('t', const Duration(minutes: 1))),
          throwsA(isA<StateError>()));
      expect(r.trace, isEmpty);
    }));

    test('a stopped task stops waiting without touching the band',
        _rigCase((r, timers) async {
      r.c.busy = true;
      final task = ShortcutSyncTask('t', const Duration(minutes: 1));
      final done = r.c.syncForShortcut(task);
      await until(() => task.phase == 'waiting');
      task.stop();
      final report = await done;
      expect([report.records, report.batches, report.complete], [0, 0, false]);
      expect(r.trace, isEmpty);
    }));

    test('a stopped task ceases waiting on a running burst; the burst carries on',
        _rigCase((r, timers) async {
      r.engine.link = true;
      final gate = r.engine.syncGate = Completer<void>();
      final task = ShortcutSyncTask('t', const Duration(minutes: 1));
      final done = r.c.syncForShortcut(task);
      await until(() => r.engine.count('runSync') == 1);
      task.stop();
      final report = await done;
      expect([report.records, report.batches, report.complete], [0, 0, false]);
      expect(r.trace, isNot(contains('sched.stored')));
      r.engine.syncGate = null;
      gate.complete();
      await until(() => r.trace.contains('sched.stored'),
          what: 'the burst finishing on its own');
    }));

    test('after the host is disposed the report comes back with no derive and no notify',
        _rigCase((r, timers) async {
      r.engine.link = true;
      var gate = r.engine.syncGate = Completer<void>();
      var task = ShortcutSyncTask('t', const Duration(minutes: 1));
      var done = r.c.syncForShortcut(task);
      await until(() => r.engine.count('runSync') == 1);
      gate.complete();
      var report = await done;
      expect(report.records, 3);
      expect(r.trace.last, 'sched.stored', reason: 'control: alive host derives');
      final notified = r.notifies;
      expect(notified, greaterThan(0));

      r.trace.clear();
      gate = r.engine.syncGate = Completer<void>();
      task = ShortcutSyncTask('t', const Duration(minutes: 1));
      done = r.c.syncForShortcut(task);
      await until(() => r.engine.count('runSync') == 1);
      r.hostDisposed = true;
      gate.complete();
      report = await done;
      expect(report.records, 3);
      expect(r.trace, isNot(contains('sched.stored')));
      expect(r.notifies, notified, reason: 'no notify after disposal');
    }));

    test('a background Shortcut connects without the foreground flip',
        _rigCase((r, timers) async {
      r.c.background = true;
      final task = ShortcutSyncTask('t', const Duration(minutes: 1));
      final report = await r.c.syncForShortcut(task);
      expect(r.c.background, isTrue);
      expect(r.trace, isNot(contains('setBackground:false')));
      expect(r.trace, contains('connect'));
      expect(report.records, 3);
      expect(task.phase, 'syncing');
    }));
  });
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ble/ble_engine.dart';
import '../ble/ble_state.dart';
import '../compute/derivation_engine.dart';
import '../data/db.dart';
import '../data/local_repository_impl.dart';
import '../state/prefs.dart';
import '../widget/widget_service.dart';
import 'background_sync.dart';
import 'band_ownership.dart';
import 'headless_gate.dart';
import 'paired_device.dart';
import 'reset_gate.dart';
import 'shortcut_sync_task.dart';

class IosShortcutSync {
  static const channel = MethodChannel('openstrap/shortcut_sync');
  static ShortcutSyncTask? _active;
  static void Function()? _onForegroundCommitFailure;

  static void Function(int records)? _onForegroundCommitted;

  static void foregroundCommitFailed() => _onForegroundCommitFailure?.call();
  static void foregroundCommitted(int records) =>
      _onForegroundCommitted?.call(records);

  static Future<SyncReport> Function(ShortcutSyncTask)? foregroundSync;
  static BleEngine? Function()? foregroundEngine;
  static bool _listening = false;

  /// Native holds Shortcut runs until 'ready'. Sending it only once AppState has
  /// registered its hooks keeps a cold launch off the headless path, which would
  /// hold the band lease while the app's own session waits on it.
  static void attachForeground(
    Future<SyncReport> Function(ShortcutSyncTask) sync,
    BleEngine? Function() engine,
  ) {
    foregroundSync = sync;
    foregroundEngine = engine;
    if (!_listening) return;
    unawaited(
      channel
          .invokeMethod<void>('ready')
          .catchError(
            (Object error) => debugPrint('[shortcut-sync] ready: $error'),
          ),
    );
  }

  static Future<void> init() async {
    if (!Platform.isIOS) return;
    channel.setMethodCallHandler((call) async {
      final args = (call.arguments as Map?) ?? const {};
      switch (call.method) {
        case 'run':
          final id = args['id'] as String;
          final milliseconds = (args['budgetMs'] as int).clamp(1, 600000);
          return (await run(id, Duration(milliseconds: milliseconds))).toMap();
        case 'cancel':
          if (_active?.id == args['id']) _active?.stop('cancelled');
          return null;
        case 'buzz':
          return buzz();
        default:
          throw MissingPluginException();
      }
    });
    _listening = true;
  }

  /// Buzzes the strap over the link the app already holds. A buzz is only
  /// worth anything right now (a rest timer ending), so this never starts a
  /// connect or a headless session to deliver one late.
  static Future<String> buzz() async {
    final engine = foregroundEngine?.call();
    if (engine == null || !engine.isConnected) return 'notConnected';
    try {
      // A failed write doesn't throw; it comes back false. Reporting that as
      // "buzzed" would tell the user the band buzzed when it never got the
      // command (a marginal or half-dead link before the liveness fuse trips).
      final delivered = await engine.buzzDelivered();
      return delivered ? 'buzzed' : 'failed';
    } catch (e) {
      debugPrint('[shortcut-sync] buzz: $e');
      return 'failed';
    }
  }

  static Future<ShortcutSyncResult> run(String id, Duration budget) async {
    if (_active != null) return const ShortcutSyncResult('alreadyRunning');
    final task = ShortcutSyncTask(
      id,
      budget,
      onProgress: (progress) {
        unawaited(
          channel
              .invokeMethod<void>('progress', progress)
              .catchError(
                (Object error) =>
                    debugPrint('[shortcut-sync] progress: $error'),
              ),
        );
      },
    );
    _active = task;
    final work = () async {
      try {
        return await HeadlessSyncGate.tryRun('shortcut', () => _sync(task)) ??
            const ShortcutSyncResult('alreadyRunning');
      } catch (e, st) {
        debugPrint('[shortcut-sync] failed: $e\n$st');
        return ShortcutSyncResult('failed', records: task.records);
      } finally {
        task.onStop = null;
        if (identical(_active, task)) _active = null;
      }
    }();
    return task.waitFor(work);
  }

  static ShortcutSyncResult? _blockerResult(BleBlocker? blocker) {
    if (blocker == null) return null;
    return ShortcutSyncResult(
      blocker == BleBlocker.permissionDenied
          ? 'permissionDenied'
          : 'bluetoothUnavailable',
    );
  }

  static Future<ShortcutSyncResult> _sync(ShortcutSyncTask task) async {
    // Every check below is against the generation this run started under: a
    // reset that starts and finishes while the drain is running still ends
    // the run before its derive writes into the emptied store.
    final resetGen = ResetGate.generation;
    if (ResetGate.active) throw StateError('data reset in progress');
    final paired = await PairedDevice.load();
    if (paired == null) return const ShortcutSyncResult('notPaired');
    final prefs = await SharedPreferences.getInstance();
    // AccessorySetupKit provisioning requires that no Bluetooth central is created yet.
    if (prefs.getBool(Prefs.kAskAddPendingKey) ?? false) {
      return const ShortcutSyncResult('setupRequired');
    }
    if (task.stopped) return task.expired;

    // Caught here: a TimeoutException escaping the body reads as the gate's
    // own run ceiling, which reports 'alreadyRunning' for a sync that never ran.
    final BluetoothAdapterState adapter;
    try {
      adapter = await FlutterBluePlus.adapterState
          .firstWhere(
            (s) =>
                s != BluetoothAdapterState.unknown &&
                s != BluetoothAdapterState.turningOn,
          )
          .timeout(const Duration(seconds: 3));
    } on TimeoutException {
      return const ShortcutSyncResult('bluetoothUnavailable');
    }
    final blocked = _blockerResult(
      classifyBleBlocker(adapterState: adapter.name),
    );
    if (blocked != null) return blocked;
    if (task.stopped) return task.expired;
    if (ResetGate.changedSince(resetGen)) {
      throw StateError('data reset in progress');
    }

    final liveSync = foregroundSync;
    final liveEngine = foregroundEngine?.call();
    if (liveSync != null && liveEngine != null) {
      _onForegroundCommitFailure = () => task.stop('failed');
      // Counted as each batch commits, so a Shortcut stopped mid-burst still
      // reports what was saved.
      _onForegroundCommitted = (count) =>
          task.update(task.phase, records: task.records + count);
      task.update(liveEngine.isConnected ? 'syncing' : 'connecting');
      var radioConnected = liveEngine.isConnected;
      final radio = BluetoothDevice.fromId(paired.remoteId).connectionState
          .listen((state) {
            if (state == BluetoothConnectionState.connected) {
              radioConnected = true;
              if (task.phase == 'connecting') task.update('initializing');
            }
          });
      var lastBatches = liveEngine.offloadSnapshot['batches_acked'] as int;
      final progress = Timer.periodic(const Duration(seconds: 1), (_) {
        final batches = liveEngine.offloadSnapshot['batches_acked'] as int;
        if (liveEngine.isConnected &&
            (task.phase == 'connecting' || task.phase == 'initializing')) {
          task.update('syncing');
        }
        if (batches != lastBatches) {
          final delta = batches >= lastBatches
              ? batches - lastBatches
              : batches;
          lastBatches = batches;
          task.update(task.phase, batches: task.batches + delta);
        }
      });
      task.onStop = progress.cancel;
      try {
        // A cancelled Shortcut must not tear down the app's own live session.
        // The app's burst can outlive the deadline; stop waiting (and release
        // the gate) when the task stops instead of when the burst ends.
        final report = await Future.any([
          liveSync(task),
          task.whenStopped.then((_) => SyncReport(0, 0, false)),
        ]);
        if (task.stopped) return task.expired;
        final blocker = _blockerResult(liveEngine.bluetoothBlocker);
        if (blocker != null) return blocker;
        if (!liveEngine.isConnected && task.records == 0) {
          return ShortcutSyncResult(
            radioConnected ? 'failed' : 'bandUnreachable',
          );
        }
        if (!report.complete || await _backlogRemains(liveEngine)) {
          return ShortcutSyncResult('partial', records: task.records);
        }
        // A resumed app's DeriveScheduler derives and refreshes the UI; a second
        // pass here would take DerivationEngine's lock and turn its job into a no-op.
        if (WidgetsBinding.instance.lifecycleState ==
            AppLifecycleState.resumed) {
          return ShortcutSyncResult('complete', records: task.records);
        }
        return await _derive(task, resetGen);
      } finally {
        _onForegroundCommitFailure = null;
        _onForegroundCommitted = null;
        task.onStop = null;
        progress.cancel();
        await radio.cancel();
      }
    }

    final lease = BandOwnership.tryAcquireHeadless();
    if (lease == null) return const ShortcutSyncResult('alreadyRunning');
    try {
      return await _headless(task, paired, resetGen);
    } finally {
      BandOwnership.release(lease);
    }
  }

  static Future<ShortcutSyncResult> _headless(
    ShortcutSyncTask task,
    PairedDevice paired,
    int resetGen,
  ) async {
    final engine = createHeadlessSyncEngine(
      paired: paired,
      onCommitted: (count) => task.update(
        'syncing',
        records: task.records + count,
        batches: task.batches + 1,
      ),
      onCommitError: (_) => task.stop('failed'),
    );
    task.onStop = () {
      // Keep the gate and lease until the engine's serialized teardown completes.
      unawaited(
        engine.disconnect().catchError(
          (Object error) => debugPrint('[shortcut-sync] teardown: $error'),
        ),
      );
    };
    var radioConnected = false;
    final radio = BluetoothDevice.fromId(paired.remoteId).connectionState
        .listen((state) {
          if (state == BluetoothConnectionState.connected) {
            radioConnected = true;
            if (task.phase == 'connecting') task.update('initializing');
          }
        });
    try {
      task.update('connecting');
      final connected = await engine.connectToRemoteId(
        paired.remoteId,
        generationHint: paired.generation,
      );
      if (task.stopped) return task.expired;
      final blocker = _blockerResult(engine.bluetoothBlocker);
      if (blocker != null) return blocker;
      if (!connected) {
        return ShortcutSyncResult(
          radioConnected ? 'failed' : 'bandUnreachable',
        );
      }
      // connect already started the offload.
      task.update('syncing');
      await prepareHeadlessLink(engine, paired);
      // The band holds one armed epoch; this may be the only connect it gets.
      await rearmHeadlessAlarm(engine, paired);
      if (task.stopped) return task.expired;
      for (var session = 0; session < 20 && !task.stopped; session++) {
        final report = await engine.runSync(timeout: task.remaining);
        if (task.stopped) return task.expired;
        final backlogRemains = await _backlogRemains(engine);
        if (report.complete && !backlogRemains) {
          await disconnectHeadless(engine, bound: _shutdownBankBound(task));
          task.onStop = null;
          return await _derive(task, resetGen);
        }
        if (!report.complete ||
            report.batches == 0 ||
            engine.historyStuckThisSession ||
            !engine.isConnected) {
          break;
        }
        // HISTORY_COMPLETE can end one session while the advertised backlog still remains.
        if (!task.stopped) await engine.requestHistorySync();
      }
      return ShortcutSyncResult('partial', records: task.records);
    } finally {
      task.onStop = null;
      try {
        await disconnectHeadless(engine, bound: _shutdownBankBound(task));
      } finally {
        await radio.cancel();
      }
    }
  }

  /// The wait for the closed link's final foreign bank: never past the
  /// Shortcut's own deadline.
  static Duration _shutdownBankBound(ShortcutSyncTask task) {
    const cap = Duration(seconds: 12);
    final left = task.remaining;
    return left < cap ? left : cap;
  }

  static Future<ShortcutSyncResult> _derive(
      ShortcutSyncTask task, int resetGen) async {
    if (task.stopped) return task.expired;
    task.update('processing');
    final profile = await loadHeadlessProfile();
    if (task.stopped) return task.expired;
    if (ResetGate.changedSince(resetGen)) {
      throw StateError('data reset in progress');
    }
    // onOutcome fires only from a pass that took the engine's latch; a busy
    // skip returns 0 without it.
    var clean = false;
    await DerivationEngine(
      log: (line) => debugPrint('[shortcut-derive] $line'),
      background: true,
    ).run(
      profile,
      heavy: false,
      onOutcome: (failedDays, error) => clean = error == null && failedDays == 0,
    );
    if (task.stopped) return task.expired;
    if (ResetGate.changedSince(resetGen)) {
      throw StateError('data reset in progress');
    }
    // busy or failed: nothing new was derived, don't refresh from stale rows.
    if (!clean) return ShortcutSyncResult('partial', records: task.records);
    await WidgetService.refresh(
      LocalRepositoryImpl(getProfileMap: () => profile.toMap()),
    );
    return ShortcutSyncResult('complete', records: task.records);
  }

  static Future<bool> _backlogRemains(BleEngine engine) async {
    final frontier = await LocalDb.getCursorInt('rec_ts_hw');
    final newest = engine.strapHistoryNewestTs;
    return frontier != null && newest != null && newest - frontier > 300;
  }
}

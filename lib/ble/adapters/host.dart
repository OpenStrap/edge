// THE HOST for every adapter-driven session (M1 spec §10).
//
// ONE `BandEvent` switch lives here. Before this file there were two,
// hand-written and drifting apart: `hrs_link._onEvent` and
// `oura_link._onEvent`. After the M1 rewire (see hrs_link.dart, oura_link.dart)
// there is exactly one, and `test/scan_lock_entry_points_test.dart`'s
// structural family enforces it.
//
// WHAT THIS OWNS: the `ephemeral` refusal (never persist a live batch), the
// per-second write buffer + flush cadence, commit-then-confirm ordering,
// `BandNote` routing, and the device_id / device_family / source stamping.
//
// NOT WIRED IN M1: a per-device `RecordGate` seed. The spec proposed one;
// wiring it rejected `test/hrs_link_test.dart`'s own fixture rows (their
// fixed timestamps drift into "the future" relative to whatever day the
// suite runs, and the gate's `wallNow + 1 day` ceiling refuses them), and
// neither adapter needs it today (HRS is live-only; Oura already bounds its
// own seconds — see `_admitSample`). See host.dart's own doc on
// `_admitSample` for the finding.
//
// WHAT THIS DOES NOT OWN, named so nobody moves it here: the radio
// (`GattBandLink` stays in `gatt_link.dart`; connect/bond/MTU/discovery stay
// with whoever owns the peripheral); pairing and keys (stay in `oura_link.dart`
// — one band's credential lifecycle, nothing shared to extract); the Oura time
// anchor (`OuraAdapter._anchorUnixFor` stays the one implementation of "which
// second is this decisecond" — this host gains no origin); gen4's drain
// policy (`DrainController` and friends stay gen4's; M2 moves them into the
// adapter, never into the host).

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier, visibleForTesting;

import '../../data/db.dart';
import '../../data/models.dart';
import '../../notify/device_alerts.dart';
import '../../sync/reset_gate.dart';
import '../night_stream.dart' show kNightStreamNote;
import '../sensor_firmware.dart';
import '_registry.dart' show DeviceCategory, TimeAnchor;
import 'adapter.dart';

/// What an adapter's session is saying RIGHT NOW. Display only — [BandHost]'s
/// own commit path stays the single writer into `decoded_*`; this notifier
/// persists nothing and is read by nothing that derives. A second write path
/// built on the live number is exactly how a displayed value and a stored
/// value start disagreeing with no way to tell which one a metric used.
class HrsReading {
  /// The last bpm the sensor reported, or null while the link is up and
  /// nothing has arrived yet. A strap takes seconds to find a signal, and
  /// that is a real state; it is never rendered as a zero.
  final int? bpm;

  /// Arrival (or measured) second of [bpm]. Null with [bpm].
  final int? atSec;

  const HrsReading({this.bpm, this.atSec});
}

/// One arrival second's worth of samples, buffered before the flush.
class _Second {
  int? hr;
  double? skinTempC;
  double? deviceRmssdMs;
  double? deviceRespBrpm;
  (double, double, double)? accelG;
  final List<int> rr = [];

  /// Parallel to [rr] when the beats were timed ([beatEndTimesMs]).
  final List<int> beatTs = [];

  /// Parallel to [beatTs] on a chained second: unbanked time before each beat
  /// ([NeutralSample.gapMs]).
  final List<int> gaps = [];

  /// Where the beat chain stood before this second's first timed beat.
  int? chainFrom;
}

/// How far before its notification's arrival second a strap's last beat may
/// end and still be the same chain (straps notify about once a second, a
/// beat or two after it ends).
const int kBeatChainSlackMs = 2500;

/// When each beat of [rrMs] ended (epoch ms), for a notification that arrived
/// in second [atSec], continuing the chain whose last beat ended at
/// [lastEndMs]. Consecutive beats are contiguous, so each ends one interval
/// after the one before; the chain is re-anchored on the arrival second when
/// there is none yet or it no longer fits (a dropped notification, a gap).
///
/// [gapsMs], parallel to [rrMs] when given, is time that passed before each
/// beat with no interval banked for it (a record the sensor flagged or
/// dropped): the chain advances over it, so the beat after a hole is not
/// stamped one interval early and the hole stays visible to the HRV gap
/// check. A chain running late is not re-anchored before [lastEndMs]: beats
/// from two notifications must not interleave.
List<int> beatEndTimesMs(List<int> rrMs, int atSec, int? lastEndMs,
    {List<int>? gapsMs}) {
  int pos(int v) => v > 0 ? v : 0;
  int gap(int i) => gapsMs == null ? 0 : pos(gapsMs[i]);
  var total = 0;
  for (var i = 0; i < rrMs.length; i++) {
    total += gap(i) + pos(rrMs[i]);
  }
  final arrivalEnd = atSec * 1000 + 999;
  var t = lastEndMs;
  if (t == null ||
      t + total > arrivalEnd ||
      t + total < atSec * 1000 - kBeatChainSlackMs) {
    // ponytail: mid-second anchor, +-500 ms; a sub-second arrival stamp from
    // the link would tighten it.
    final anchored = atSec * 1000 + 500 - total;
    // A late chain keeps its end, so it runs ahead of arrival by the
    // strap/phone clock drift; past the slack it is re-anchored anyway
    // (ponytail: may interleave there; a sub-second arrival stamp fixes it).
    t = t != null && t > anchored && t + total <= arrivalEnd + kBeatChainSlackMs
        ? t
        : anchored;
  }
  return [
    for (var i = 0; i < rrMs.length; i++) t = t! + gap(i) + pos(rrMs[i]),
  ];
}

/// Drives one [BandAdapter] over one [BandLink] and banks what comes back.
///
/// ONE instance per live session, never a singleton: `HrsLink` and `OuraLink`
/// were both `static final instance` singletons and that is exactly the shape
/// a second device breaks. Nothing here is static.
class BandHost {
  BandHost({
    required this.adapter,
    required this.deviceId,
    this.flushEvery = const Duration(seconds: 15),
    this.onNote,
    this.notesAfterVendorWrites = false,
    this.onLog = _noLog,
    bool Function(int tsEpoch)? admitSample,
    ArchiveRecord? Function(List<int> raw, int capturedAtMs)? buildArchive,
    Map<String, String> Function()? extraCursors,
    int Function()? nowSeconds,
    int? resetGeneration,
    Future<void> Function(Future<void> Function() commit)? faultCommitForTest,
  })  : _resetGeneration = resetGeneration ?? ResetGate.generation,
        _admitSample = admitSample,
        _buildArchive = buildArchive,
        _extraCursors = extraCursors,
        _faultCommitForTest = faultCommitForTest,
        _nowSeconds =
            nowSeconds ?? (() => DateTime.now().millisecondsSinceEpoch ~/ 1000);

  final BandAdapter adapter;
  /// Test-only fault seam around the durable batch commit: when set, the
  /// commit runs THROUGH this hook, so a test can inject a failure at the
  /// REAL commit site (inside `_commitLocked`'s try, after the snapshot was
  /// taken) without a mock database. Never set in production.
  final Future<void> Function(Future<void> Function() commit)?
      _faultCommitForTest;

  /// Which physical device's rows this host writes. Asserted non-primary for
  /// a neutral-sample adapter by [LocalDb.commitSyncBatch] itself;
  /// [LocalDb.kPrimaryDeviceId] only for the framed primary band (see
  /// [commitNativeBatch]).
  final String deviceId;

  final Duration flushEvery;
  final void Function(String key, Object? value)? onNote;

  /// For an adapter whose notes bookmark what it has delivered (a Garmin
  /// watch's read-file list): each note reaches [onNote] only once every
  /// vendor write before it has landed, and never after one failed, so a
  /// file whose own numbers did not bank is read again next session. The
  /// same holds for checkpoints: a confirm waits for those writes and is
  /// never sent after one failed, so a device that deletes what it sees
  /// confirmed (a Pebble's data-logging ACK) keeps it.
  final bool notesAfterVendorWrites;
  final void Function(String) onLog;

  /// An extra plausibility predicate a caller supplies (e.g. Oura's own "no
  /// record from the future" bound, which stays there — see M1 spec §12.2).
  ///
  /// NOT a per-device `RecordGate` (`ble_state.dart`). The spec's §10.4
  /// proposed wiring one here too, seeded from this device's namespaced
  /// cursor; wiring it turned out to reject `test/hrs_link_test.dart` and
  /// this file's own fixtures, whose timestamps are (deliberately, so the
  /// numbers read cleanly in the test) fixed points that drift into "the
  /// future" relative to whatever day the suite actually runs on — the
  /// gate's `wallNow + 1 day` ceiling then refuses them. Neither `ble_hrs`
  /// nor `oura` needs a plausibility gate today (HRS is live-only; Oura
  /// already bounds its own seconds), so M1 defers it rather than editing an
  /// existing test to fit a check nothing here needs yet.
  final bool Function(int tsEpoch)? _admitSample;

  /// Builds the `raw_archive` row for one undecoded frame, or null to skip
  /// archiving it. Supplied by the caller (see `oura_link.dart`'s per-tag
  /// `reason` mapping) because the reason a frame is archived is a host-side
  /// storage fact, not an adapter fact.
  final ArchiveRecord? Function(List<int> raw, int capturedAtMs)? _buildArchive;

  /// Extra `sync_cursor` writes to fold into the SAME commit transaction as
  /// this flush — e.g. Oura's `(ring decisecond, Unix second)` time anchor,
  /// which must survive a commit its own rows did not and no later than one
  /// its rows did. Called once per flush, so the caller can hand back
  /// whatever it holds right now rather than a value frozen at construction.
  final Map<String, String> Function()? _extraCursors;

  final int Function() _nowSeconds;

  static void _noLog(String _) {}

  /// Every database write below refuses while "delete everything" runs. A
  /// secondary session (an armed chest strap, an Oura offload) is not stopped
  /// by the primary band's unpair, so a batch landing after the wipe would
  /// put a deleted device's rows back into the fresh store. Thrown, not
  /// skipped, so each site takes its own failure path: the buffer is kept,
  /// the checkpoint is never confirmed, and the device still holds the data.
  ///
  /// Also refused once a reset has run at any point since [_resetGeneration]:
  /// a session that started before it and was still connecting when the gate
  /// lowered again would otherwise write the deleted device's rows into the
  /// fresh store.
  void _refuseDuringReset() {
    if (ResetGate.changedSince(_resetGeneration)) {
      throw StateError('data reset in progress');
    }
  }

  /// [ResetGate.generation] when this session began. Defaults to the moment
  /// the host is built; a link that waits (on the secondary-link slot, on a
  /// connect) before building it passes the value it read at the start.
  final int _resetGeneration;

  /// Pokes the app's derive scheduler after a wearable's session banked
  /// something. Unset (a headless wake), the session queues the derive in
  /// `compute_jobs` itself, which the scheduler drains when the app opens.
  /// HEAVY, not light: one sync can bank several days (a first sync, a watch
  /// away from the phone), and a light pass derives only one of them.
  static void Function()? onWearableStored;

  /// Whether this session banked anything a derive reads.
  bool _stored = false;

  ValueListenable<HrsReading?> get reading => _reading;
  final ValueNotifier<HrsReading?> _reading = ValueNotifier(null);

  final Map<int, _Second> _pending = {};

  /// When the last timed beat ended (epoch ms): the chain [beatEndTimesMs]
  /// continues.
  int? _lastBeatEndMs;
  final List<ArchiveRecord> _pendingArchive = [];

  /// [SampleBatch.beatSpans] not yet applied. They go with the first commit
  /// after they arrive, which is never later than the rows they came with.
  final List<(int, int)> _pendingBeatSpans = [];

  Timer? _flushTimer;
  StreamSubscription<BandEvent>? _runSub;

  /// The completer [run] is parked on, held HERE rather than inside `run` so
  /// [stop] can finish it. `StreamSubscription.cancel()` does not fire
  /// `onDone`, so a `stop()` that cancelled `_runSub` left an awaited `run()`
  /// pending forever — and `OuraLink._sync` awaits `run` while holding a
  /// secondary-link slot, so that hang leaked the slot for the life of the
  /// process.
  Completer<void>? _runDone;

  /// Start driving [adapter] over [link]. Completes when the adapter's stream
  /// ends or [stop] is called.
  Future<void> run(BandLink link) async {
    final done = _runDone = Completer<void>();
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    _runSub = adapter.run(link).listen(
      _onEvent,
      onDone: finish,
      onError: (Object e) {
        onLog('[${adapter.id}] session ended on error: $e');
        _runFailed = true;
        finish();
      },
      cancelOnError: true,
    );
    _flushTimer = Timer.periodic(flushEvery, (_) => unawaited(_commit()));
    try {
      await done.future;
    } finally {
      if (identical(_runDone, done)) _runDone = null;
      // EVERY exit, not just [stop]. `run` completes on its own when the
      // adapter's stream ends, and a caller that awaited it to completion
      // never calls stop — leaving a periodic timer firing `_commit` on a
      // dead session for the life of the process.
      _flushTimer?.cancel();
      _flushTimer = null;
    }
  }

  /// Bank every finished second now and keep the session running: a workout's
  /// stop reads its HR back while a strap goes on recording the recovery
  /// tail. The current second stays held, as on every periodic flush.
  Future<bool> flush() => _commit();

  /// Flush the tail, drop the subscription. Safe when not running. AWAIT it
  /// before any screen reads the session back — an unawaited stop is how the
  /// last buffered batch goes missing.
  Future<void> stop() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    // Release `run` FIRST. Cancelling does not call `onDone`, and
    // `cancel()` itself waits for an `async*` adapter to unwind — which, for a
    // generator parked on a link that has not been closed yet, can be a long
    // wait or none at all. A caller awaiting `run()` must not be held behind
    // either that or the final flush below.
    final done = _runDone;
    _runDone = null;
    if (done != null && !done.isCompleted) done.complete();
    await _runSub?.cancel();
    _runSub = null;
    // A note held behind the vendor writes still joins the final commit.
    await _vendorWrites;
    if (!await _commit(all: true)) _finalCommitFailed = true;
    if (_checkpointsInFlight.isNotEmpty) {
      try {
        await Future.wait(List.of(_checkpointsInFlight))
            .timeout(_checkpointSettle);
      } on TimeoutException {
        _checkpointFailed = true;
        onLog('[${adapter.id}] a checkpoint was still unconfirmed at stop.');
      }
    }
    await _vendorWrites;
    _reading.value = null;
    final battery = _batteryPct, readAt = _batteryAtSec;
    _batteryPct = null;
    if (battery != null &&
        // A sync cut short ends on whatever the history held at that point: a
        // low level from before a charge is not news.
        (readAt == null ||
            (_nowSeconds() - readAt).abs() <= kBatteryAlertMaxAgeSec) &&
        deviceId != LocalDb.kPrimaryDeviceId &&
        adapter.entry.category == DeviceCategory.wearable &&
        !ResetGate.changedSince(_resetGeneration)) {
      try {
        await onWearableBattery(deviceId, battery);
      } catch (e) {
        onLog('[${adapter.id}] battery alert skipped: $e');
      }
    }
    await _pokeDerive();
  }

  /// The battery level a wearable's session ended on.
  int? _batteryPct;

  /// When that level was read, as [BandNote.atSec] has it.
  int? _batteryAtSec;

  /// The oldest reading worth an alert. An Oura ring logs its level at least
  /// about once an hour.
  static const int kBatteryAlertMaxAgeSec = 2 * 3600;

  /// Says so when that level is low.
  @visibleForTesting
  static Future<void> Function(String deviceId, int pct) onWearableBattery =
      DeviceAlerts.wearableSynced;

  /// Commit what the session has banked and have it derived, with the session
  /// still running: a night's stream follows the history it fetched. False
  /// when it could not be stored (it stays buffered for the next commit).
  Future<bool> deriveSoFar() async {
    await _vendorWrites;
    final stored = await _commit(all: true);
    await _pokeDerive();
    return stored;
  }

  Future<void> _pokeDerive() async {
    // A wearable's day derives off what its sync banked, and nothing on the
    // band's path notices a secondary link's rows.
    if (_stored && adapter.entry.category == DeviceCategory.wearable) {
      _stored = false;
      final poke = onWearableStored;
      if (ResetGate.changedSince(_resetGeneration)) {
        // Nothing to derive from: the rows it would read were just wiped.
      } else if (poke != null) {
        poke();
      } else {
        try {
          await LocalDb.enqueueDeriveJob(
              type: 'derive_heavy', reason: 'wearable_sync');
        } catch (e) {
          onLog('[${adapter.id}] derive not queued: $e');
        }
      }
    }
  }

  void _onEvent(BandEvent e) {
    switch (e) {
      case SampleBatch(
          :final samples,
          :final raw,
          :final ephemeral,
          :final beatSpans
        ):
        // EPHEMERAL IS NEVER PERSISTED, and this check is the HOST's, not the
        // adapter's promise — the one place that decides what reaches the
        // database is the one place that reads the flag.
        if (ephemeral) {
          _publishLive(samples);
          return;
        }
        _bufferArchive(raw);
        // A stretch whose own beats would be refused deletes nothing.
        final admit = _admitSample;
        _pendingBeatSpans.addAll(beatSpans.where(
            (s) => admit == null || (admit(s.$1) && admit(s.$2))));
        for (final s in samples) {
          _bufferSample(s);
        }
        _publishLive(samples);
      case OffloadCheckpoint():
        // Tracked so [stop] can wait for it: a confirm still in flight when
        // the result is read is not one that happened.
        late final Future<void> tracked;
        tracked = _commitThenConfirm(e).then((_) {}, onError: (Object err) {
          _checkpointFailed = true;
          onLog('[${adapter.id}] checkpoint failed: $err');
        }).whenComplete(() => _checkpointsInFlight.remove(tracked));
        _checkpointsInFlight.add(tracked);
      case BandNote(:final key, :final value, :final atSec):
        if (key == 'battery' && value is int) {
          unawaited(LocalDb.setDeviceBattery(deviceId, value).catchError((_) {}));
          _batteryPct = value;
          _batteryAtSec = atSec;
        }
        if (key == 'firmware' &&
            value is String &&
            !ResetGate.changedSince(_resetGeneration)) {
          SensorFirmware.record(deviceId, value, adapterId: adapter.id);
        }
        if (notesAfterVendorWrites) {
          _vendorWrites = _vendorWrites.then((_) {
            // Says the session goes on, not that something was saved: its link
            // reads the failure off [sessionFailed].
            if (_vendorFailed && key != kNightStreamNote) {
              onLog('[${adapter.id}] $key held back: a vendor write failed.');
            } else {
              onNote?.call(key, value);
            }
          });
        } else {
          onNote?.call(key, value);
        }
        onLog('[${adapter.id}] $key = $value');
      case VendorScalars():
        // Chained, not awaited: best-effort and outside the ACK path, but
        // [stop] waits for it so a read after stop sees the rows.
        _vendorWrites = _vendorWrites.then((_) async {
          // A cursor says "everything up to here is banked": the samples it
          // covers are committed first, or a crash between the two loses them
          // for good. A failed commit lands the rows and holds the cursor.
          final covered = e.cursors.isEmpty || await _commit(all: true);
          if (!covered && notesAfterVendorWrites) {
            // Running totals must not land without the cursor that tells the
            // next session where they stand: hold the batch, keep the
            // checkpoint from confirming, and let the device re-send.
            _vendorFailed = true;
            onLog('[${adapter.id}] vendor scalars held back: precommit failed.');
            return;
          }
          await _bankVendorScalars(e, withCursors: covered);
        });
      case VendorHypnogram(:final source, :final epochs, :final wholeNights):
        // Same chain and same best-effort contract as vendor scalars.
        _vendorWrites = _vendorWrites.then((_) async {
          // See [_bankVendorScalars]: nothing more lands once one failed.
          if (notesAfterVendorWrites && _vendorFailed) return;
          final extra = _admitSample;
          final kept = [
            for (final ep in epochs)
              if (extra == null || extra(ep.startSec)) ep,
          ];
          if (kept.isEmpty) return;
          try {
            _refuseDuringReset();
            await LocalDb.putVendorSleepEpochs(kept,
                deviceId: deviceId,
                source: source,
                wholeNights: wholeNights,
                resetGeneration: _resetGeneration);
            _stored = true;
          } catch (err) {
            _vendorFailed = true;
            onLog('[${adapter.id}] vendor hypnogram not banked: $err');
          }
        });
    }
  }

  Future<void> _vendorWrites = Future<void>.value();

  /// Sticky for the session: a later bookmark note still covers the file
  /// whose write failed ([notesAfterVendorWrites]).
  bool _vendorFailed = false;

  /// A vendor scalar or hypnogram write failed this session. With
  /// [notesAfterVendorWrites] every later note is held back, including any
  /// failure note the adapter sends, so a link that reports its outcome off
  /// notes has to read this too. Settled once [stop] returns.
  bool get vendorWriteFailed => _vendorFailed;

  /// The adapter's stream ended on an error rather than finishing.
  bool _runFailed = false;

  /// A checkpoint's commit failed, or the device refused its confirmation.
  bool _checkpointFailed = false;

  /// The flush [stop] makes of whatever was still buffered failed.
  bool _finalCommitFailed = false;

  /// Checkpoints whose commit or confirm has not finished yet.
  final Set<Future<void>> _checkpointsInFlight = {};

  /// How long [stop] waits for those before counting them as failed. A
  /// confirm writes to a link that teardown has usually closed, so this
  /// normally settles at once; the bound keeps a stuck one from holding a
  /// teardown (or a reset) open.
  static const Duration _checkpointSettle = Duration(seconds: 5);

  /// This session did not end with everything it received saved and
  /// confirmed: the adapter's stream ended on an error, a checkpoint's
  /// commit or confirmation failed, a vendor write failed, or the final
  /// flush did. A link that reports a sync result reads this along with its
  /// own notes. Settled once [stop] returns.
  bool get sessionFailed =>
      _runFailed || _checkpointFailed || _finalCommitFailed || _vendorFailed;

  /// Bank one device's vendor scalars. Returns rows written.
  ///
  /// NOT part of the commit-then-confirm chain. A vendor scalar is not
  /// substrate: it gates no trim, it is not what an ACK promises has landed,
  /// and a failure here must never hold up the flash release that
  /// `commitSyncBatch` earns. So it is written OUTSIDE the ACK txn, best-effort
  /// — the opposite ordering from a `SampleBatch`, deliberately.
  ///
  /// `attribution` is the VENDOR'S name and is what the user sees beside the
  /// number. An observation without it is not renderable, so the adapter
  /// supplies it; the host never invents one.
  Future<int> _bankVendorScalars(VendorScalars e,
      {bool withCursors = true}) async {
    // Once a write failed nothing is ACKed, so the device re-sends this
    // session. Later rows may be running totals built over the failed one
    // (Pebble steps): landing them now would count the re-send twice.
    if (notesAfterVendorWrites && _vendorFailed) return 0;
    // Same plausibility gate as samples: a stale origin stamps these too.
    final extra = _admitSample;
    final rows = extra == null
        ? e.rows
        : [
            for (final o in e.rows)
              if (extra(o.at.millisecondsSinceEpoch ~/ 1000)) o,
          ];
    final cursors = _vendorFailed || !withCursors
        ? const <String, String>{}
        : {for (final c in e.cursors.entries) '${c.key}:$deviceId': c.value};
    if (rows.isEmpty && cursors.isEmpty) return 0;
    try {
      _refuseDuringReset();
      final n = await LocalDb.putObservations(rows,
          deviceId: deviceId,
          cursors: cursors,
          resetGeneration: _resetGeneration);
      _stored = true;
      return n;
    } catch (err) {
      _vendorFailed = true;
      onLog('[${adapter.id}] vendor scalars not banked: $err');
      return 0;
    }
  }

  void _publishLive(List<NeutralSample> samples) {
    for (final s in samples) {
      if (s.hr != null) {
        _reading.value = HrsReading(bpm: s.hr, atSec: s.tsEpoch);
      }
    }
  }

  void _bufferArchive(List<Uint8List>? raw) {
    final builder = _buildArchive;
    if (raw == null || builder == null) return;
    final capturedAt = _nowSeconds() * 1000;
    for (final bytes in raw) {
      final rec = builder(bytes, capturedAt);
      if (rec != null) _pendingArchive.add(rec);
    }
  }

  void _bufferSample(NeutralSample s) {
    final extra = _admitSample;
    if (extra != null && !extra(s.tsEpoch)) return;
    final slot = _pending.putIfAbsent(s.tsEpoch, _Second.new);
    if (s.hr != null) slot.hr = s.hr;
    if (s.skinTempC != null) slot.skinTempC = s.skinTempC;
    if (s.deviceRmssdMs != null) slot.deviceRmssdMs = s.deviceRmssdMs;
    if (s.deviceRespBrpm != null) slot.deviceRespBrpm = s.deviceRespBrpm;
    if (s.accelG != null) slot.accelG = s.accelG;
    // An arrival-stamped strap's beats keep their own times, off the chain.
    // A second's beats are timed together, however many samples carry them
    // (a sensor sending one beat per record): timed one at a time, each
    // would re-anchor on the same mid-second and collide.
    // An adapter that timed its beats off the device's own clock keeps them.
    final timed = s.beatTsMs;
    if (timed != null &&
        timed.length == s.rrMs.length &&
        slot.beatTs.length == slot.rr.length) {
      slot.beatTs.addAll(timed);
    } else if (s.anchor == TimeAnchor.arrival &&
        s.rrMs.isNotEmpty &&
        slot.beatTs.length == slot.rr.length) {
      if (slot.beatTs.isEmpty) slot.chainFrom = _lastBeatEndMs;
      while (slot.gaps.length < slot.rr.length) {
        slot.gaps.add(0);
      }
      slot.gaps.addAll([s.gapMs, for (var i = 1; i < s.rrMs.length; i++) 0]);
      final ends = beatEndTimesMs(
          [...slot.rr, ...s.rrMs], s.tsEpoch, slot.chainFrom,
          gapsMs: slot.gaps);
      slot.beatTs
        ..clear()
        ..addAll(ends);
      _lastBeatEndMs = ends.last;
    }
    slot.rr.addAll(s.rrMs);
  }

  Future<void> _commitThenConfirm(OffloadCheckpoint cp) async {
    // Verbatim in spirit from `oura_link.dart`'s version, the canonical
    // statement of the invariant: the host commits durably FIRST and calls
    // confirm() second. A commit that fails must leave the adapter's cursor
    // where it was — confirming it would authorise deleting data never
    // banked.
    if (notesAfterVendorWrites) {
      await _vendorWrites;
      if (_vendorFailed) {
        onLog('[${adapter.id}] a vendor write failed; not confirming.');
        return;
      }
    }
    if (!await _commit(all: true)) {
      _checkpointFailed = true;
      // The host observed the failed durable commit itself — the most
      // specific persistence signal there is. The adapter can only learn
      // this from the host, so it travels as a note; the adapter's own
      // later `oura_batch_unconfirmed` (missing confirm) must not paint
      // this outcome with the vaguer brush.
      onNote?.call('host_commit_failed', null);
      onLog('[${adapter.id}] batch not committed; leaving the cursor where '
          'it is.');
      return;
    }
    if (!await cp.confirm()) _checkpointFailed = true;
  }

  Future<bool> _commitChain = Future.value(true);

  /// The extra cursors the last successful commit carried.
  Map<String, String> _committedExtra = const {};

  /// SERIALIZED entry point. Two commits must never hold overlapping snapshots
  /// of the same buffer: `_commitLocked` empties `_pending`/`_pendingArchive`
  /// BEFORE its await and only restores them in the `catch` AFTER it. Without
  /// this chain, `stop`'s own `_commit(all: true)` could see a buffer a
  /// timer-triggered commit had already drained, report true, and return —
  /// and the in-flight commit could then FAIL and re-buffer that tail after
  /// stop had completed, with nothing left to flush it. Same hazard for
  /// `_commitThenConfirm`, where the false "durable" would confirm the
  /// adapter's cursor over rows that were rolled back.
  Future<bool> _commit({bool all = false}) {
    final next = _commitChain.then((_) => _commitLocked(all: all));
    // `_commitLocked` catches its own failures, so this is belt-and-braces:
    // a chain link must never stay broken for the callers behind it.
    _commitChain = next.catchError((Object _) => false);
    return next;
  }

  /// Puts a committed (or failed) snapshot back in front of any fresh slot
  /// for the same second; [all] re-buffers seconds with no fresh slot too.
  void _foldBack(List<(int, _Second)> rows, {required bool all}) {
    // A second still filling while the commit awaited has a fresh slot by
    // now: fold it in after the snapshot, never overwrite it.
    for (final (sec, slot) in rows) {
      final fresh = _pending[sec];
      if (fresh != null) {
        if (fresh.hr != null) slot.hr = fresh.hr;
        if (fresh.skinTempC != null) slot.skinTempC = fresh.skinTempC;
        slot.deviceRmssdMs = fresh.deviceRmssdMs ?? slot.deviceRmssdMs;
        slot.deviceRespBrpm = fresh.deviceRespBrpm ?? slot.deviceRespBrpm;
        slot.accelG = fresh.accelG ?? slot.accelG;
        if (slot.beatTs.length == slot.rr.length &&
            fresh.beatTs.length == fresh.rr.length) {
          slot.beatTs.addAll(fresh.beatTs);
        } else {
          slot.beatTs.clear();
        }
        while (slot.gaps.length < slot.rr.length) {
          slot.gaps.add(0);
        }
        slot.gaps.addAll(fresh.gaps);
        if (slot.rr.isEmpty) slot.chainFrom = fresh.chainFrom;
        slot.rr.addAll(fresh.rr);
      }
      if (fresh != null || all) _pending[sec] = slot;
    }
  }

  /// Write out every second that can no longer receive more notifications.
  /// Returns whether the flush committed (true when there was nothing to
  /// commit). The CURRENT second is held back unless [all].
  ///
  /// NEVER call directly — go through [_commit], which serializes.
  Future<bool> _commitLocked({bool all = false}) async {
    final archive = List<ArchiveRecord>.from(_pendingArchive);
    final extra = _extraCursors?.call();
    if (_pending.isEmpty && archive.isEmpty) {
      // Nothing buffered means every row reported so far is durable. With
      // [notesAfterVendorWrites] a note trails the rows it covers, so a
      // cursor that moved since the last commit lands alone here; skipping
      // it left the cursor behind whenever its rows had ridden an earlier
      // commit. (Without it a note can lead its rows, so it waits for them.)
      if (!notesAfterVendorWrites ||
          extra == null ||
          extra.isEmpty ||
          (extra.length == _committedExtra.length &&
              extra.entries.every((e) => _committedExtra[e.key] == e.value))) {
        return true;
      }
      try {
        _refuseDuringReset();
        await LocalDb.commitSyncBatch(const [], const [],
            resetGeneration: _resetGeneration,
            deviceId: deviceId,
            deviceFamily: adapter.id,
            neutrals: const [],
            extraCursors: extra,
            onCheckpoint: onLog);
        _committedExtra = extra;
        return true;
      } catch (e) {
        onLog('[${adapter.id}] cursor commit failed: $e');
        return false;
      }
    }
    final now = _nowSeconds();
    final ready =
        _pending.keys.where((s) => all || s < now).toList()..sort();
    if (ready.isEmpty && archive.isEmpty) return true;
    final batchRows = [for (final s in ready) (s, _pending.remove(s)!)];
    _pendingArchive.clear();
    final beatSpans = List<(int, int)>.from(_pendingBeatSpans);
    _pendingBeatSpans.clear();
    final neutrals = [
      for (final (sec, slot) in batchRows)
        NeutralSample(
          anchor: adapter.entry.timeAnchor,
          tsEpoch: sec,
          hr: slot.hr,
          rrMs: slot.rr,
          skinTempC: slot.skinTempC,
          deviceRmssdMs: slot.deviceRmssdMs,
          deviceRespBrpm: slot.deviceRespBrpm,
          accelG: slot.accelG,
          beatTsMs: slot.beatTs.length == slot.rr.length && slot.rr.isNotEmpty
              ? slot.beatTs
              : null,
        ),
    ];
    try {
      _refuseDuringReset();
      Future<void> commit() async => await LocalDb.commitSyncBatch(
            const [],
            const [],
            resetGeneration: _resetGeneration,
            deviceId: deviceId,
            deviceFamily: adapter.id,
            neutrals: neutrals,
            beatSpans: beatSpans,
            archives: archive.isEmpty ? null : archive,
            extraCursors: extra == null || extra.isEmpty ? null : extra,
            onCheckpoint: onLog,
          );
      // The fault seam wraps the REAL commit, at its REAL site: a test's
      // hook replaces the await, not the surrounding logic, so the
      // restore-on-failure path below runs for an injected fault exactly
      // as it does for a genuine database failure.
      final fault = _faultCommitForTest;
      if (fault != null) {
        await fault(commit);
      } else {
        await commit();
      }
      if (extra != null) _committedExtra = extra;
      // Every device row shows when it last synced; best-effort.
      unawaited(LocalDb.markDeviceSynced(deviceId).catchError((_) {}));
      // A late sample for a second just committed would replace its row
      // (and delete its beats) on the next flush: fold the snapshot back in.
      _foldBack(batchRows, all: false);
      // Archive-only frames no decoder reads need no derive. Ultrahuman
      // records are the exception: `ultrahumanDayBlock` reads them from the
      // archive even when no neutral sample came out of the batch.
      if (neutrals.isNotEmpty ||
          archive.any((a) => a.reason == 'ultrahuman_record')) {
        _stored = true;
      }
      return true;
    } catch (e) {
      // Put the snapshot back so the next flush can retry it, same shape as
      // `DrainController.commit`'s own restore-on-failure.
      _foldBack(batchRows, all: true);
      _pendingArchive.insertAll(0, archive);
      _pendingBeatSpans.insertAll(0, beatSpans);
      onLog('[${adapter.id}] commit failed, ${batchRows.length} second(s) '
          'and ${archive.length} archived frame(s) re-buffered: $e');
      return false;
    }
  }

  /// THE NATIVE PATH. A framed band's already-decoded rows, committed with
  /// the trim cursor in one transaction. Called by the gen4/gen5 facade,
  /// never by a [BandAdapter] — which is why it takes protocol types the
  /// adapter seam deliberately does not expose (see M1 spec §9.1).
  ///
  /// THROWS on a failed commit, and that is the contract, not an oversight.
  /// `DrainController.commit` reads durability from a THROW: it catches,
  /// re-buffers the chunk, rolls back the trim bookkeeping and returns false,
  /// which is what makes `TrimAckPolicy` refuse the HISTORY_END ACK. Swallowing
  /// the exception here and returning a bool nobody reads reported a
  /// rolled-back transaction as durable and let the band trim flash for
  /// records that were never stored.
  Future<void> commitNativeBatch(
    List<RawRecord> raws,
    List<Sample?> samples,
    String? trimTokenHex, {
    List<ArchiveRecord>? archives,
    List<EcgRawPacket>? ecgRawPackets,
    String? deviceFamily,
  }) async {
    try {
      _refuseDuringReset();
      await LocalDb.commitSyncBatch(
        raws,
        samples,
        trimToken: trimTokenHex,
        archives: archives,
        ecgRawPackets: ecgRawPackets,
        deviceFamily: deviceFamily,
        deviceId: deviceId,
        onCheckpoint: onLog,
        resetGeneration: _resetGeneration,
      );
    } catch (e) {
      onLog('[${adapter.id}] native commit failed: $e');
      rethrow;
    }
  }
}

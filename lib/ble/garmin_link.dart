// The HOST for a paired Garmin watch: connect, drive [GarminAdapter] over
// the link for one bounded session, bank what comes back, disconnect.
//
// NOTHING HERE HAS MET HARDWARE (ASSUMPTIONS R6). `GarminAdapter.signals`
// declares `hrSparse` (monitoring HR, about once a minute). `garmin` is
// absent from `kDerivableSources`, so none of these rows reaches the band's
// substrate; they feed a derived number only through the active-wearable
// path (`compute/inputs/canonical.dart`), while the watch's flag is on.
//
// THE SESSION: the adapter reads the watch's file directory, downloads every
// health FIT file (monitoring, sleep, HRV status) it has not read yet, and
// decodes them into sparse HR samples, the watch's hypnogram, daily steps
// and attributed vendor observations. What it has read is kept per file
// (index, timestamp, size) in `sync_cursor` under [_cursorItem], so a file
// that grew is read again and one that failed is retried. The session ends
// when the queue drains, or at the adapter's bounded window. The numbered
// real-time streams stay untouched.
//
// PAIRING IS THE WATCH'S OWN MENU, NOT A KEY THIS FILE INSTALLS. Unlike the
// Oura ring, GFDI has no pairing-time credential exchange this pass
// implements — the watch has to be put into its own Settings -> Sensors &
// Accessories -> Phone -> Pair Phone screen before the OS-level bond this
// app's ordinary connect triggers will be accepted at all. That precondition
// is stated in the picker's blurb (`devices.dart`), the same way Oura's
// factory-reset precondition is — surfaced before the user commits, not
// discovered after a silent timeout.

import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../compute/inputs/canonical.dart' show pairedRowOf;
import '../data/db.dart';
import '../data/models.dart' show ArchiveRecord;
import 'adapters/_registry.dart';
import 'adapters/adapter.dart' show ReplayBandLink;
import 'adapters/garmin.dart';
import 'adapters/gatt_link.dart';
import 'adapters/host.dart';
import '../sync/reset_gate.dart';
import 'ble_state.dart' show withSecondaryLinkSlot;
import 'night_stream.dart';
import 'sensor_firmware.dart';

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// `sync_cursor` name for the health FIT files already read.
String _cursorItem(String deviceId) => 'garmin_fit_files:$deviceId';

/// One-time, per watch: rows stored before the FIT range checks (a 200 byte
/// in spo2_avg, a 0 resting_hr) are deleted and the read-file list cleared,
/// so the files are read again and rebuilt through the checks.
Future<String> _readFilesAfterReconcile(String deviceId) async {
  final done = 'garmin_range_reconciled:$deviceId';
  if (await LocalDb.getCursor(done) == null) {
    await LocalDb.deleteOutOfRangeGarminObservations(deviceId);
    await LocalDb.deleteCursor(_cursorItem(deviceId));
    await LocalDb.setCursor(done, '1');
  }
  return await LocalDb.getCursor(_cursorItem(deviceId)) ?? '';
}

/// Every characteristic under the multi-link service, as lowercase 128-bit
/// UUIDs — what `garminMlPair` chooses from. Empty when the service is
/// absent.
List<String> garminMlCharsOf(List<BluetoothService> services) => [
      for (final s in services)
        if (s.uuid == Guid(kGarminService))
          for (final c in s.characteristics) c.uuid.str128,
    ];

/// The live link to a paired Garmin watch. One instance; a second concurrent
/// one is not a thing anyone asked for.
class GarminLink {
  GarminLink._();
  static final GarminLink instance = GarminLink._();

  /// The `device` row for the paired watch, or null.
  static Future<Map<String, Object?>?> pairedRow() =>
      pairedRowOf(kGarmin.id);

  /// Forget a paired watch: drop its `device` row. No key to drop — this
  /// family's session has no pairing-time credential this app installs.
  static Future<bool> forget(String id) async {
    if (id == LocalDb.kPrimaryDeviceId) {
      debugPrint('[garmin] refusing to forget the primary band from here.');
      return false;
    }
    // Before the first await: a sync still reading the row has no
    // `_deviceId` yet for the check below to match.
    instance._forgets++;
    if (instance._deviceId == id) await instance.stop();
    await LocalDb.deleteDevice(id);
    SensorFirmware.forget(id);
    return true;
  }

  /// The most recent battery reading the watch reported, or null. Not
  /// written to `band_battery` — same reasoning as `OuraLink`'s own doc:
  /// that table has no `device_id` and is read unfiltered, so a second
  /// device's cell voltage would land in the primary band's own series.
  int? get batteryPct => _batteryPct;
  int? _batteryPct;

  String? get model => _model;
  String? get firmware => SensorFirmware.latestForAdapter(kGarmin.id);
  String? _model;

  BluetoothDevice? _device;

  /// Kept only so teardown can [GattBandLink.close] it — that is what stops a
  /// write the adapter queued before teardown from landing on a LATER
  /// connection to the same watch.
  GattBandLink? _link;

  /// The session driving [GarminAdapter] over [_link] — see `adapters/host.dart`.
  BandHost? _host;

  /// `device.id` of the paired watch. Never [LocalDb.kPrimaryDeviceId].
  String? _deviceId;

  /// Bumped by every forget. A sync that saw it move since it started
  /// does not connect, whatever its `_deviceId` says.
  int _forgets = 0;


  /// Connect to the paired watch, hold the session for its bounded window,
  /// disconnect.
  ///
  /// Returns false when nothing is paired, the connect failed, or the watch
  /// never opened its data channel ([lastSyncRefused]). SERIALISED:
  /// a second call while one is in flight is a no-op rather than a second
  /// radio session over the same peripheral.
  ///
  /// With detailed recording on, a night's sync stays connected and banks what
  /// the watch only sends live ([NightStream]); this still answers once the
  /// files are in.
  Future<bool> sync() => _night.sync();

  /// [NightStream.fetching].
  bool get fetching => _night.fetching;

  /// Has tonight's recording start by itself ([NightStream.arm]).
  Future<void> armNight() => _night.arm();

  late final NightStream _night = NightStream(_sync, stop: stop,
      wanted: () async {
    final id = (await pairedRow())?['id'] as String?;
    return id != null && await detailedRecording(kGarmin.id, id);
  });

  Future<bool> _sync() async {
    // Read before the first await: a "delete everything" that lands while
    // this sync is parked on the link slot or still connecting must find it
    // here. The host refuses every write once a reset has run since.
    final resetGen = ResetGate.generation;
    final forgets = _forgets;
    lastSyncRefused = false;
    lastSyncUnfinished = false;
    final row = await pairedRow();
    if (row == null) return false;
    final deviceId = row['id'] as String?;
    final remoteId = row['remote_id'] as String?;
    if (deviceId == null || remoteId == null || remoteId.isEmpty) return false;
    if (deviceId == LocalDb.kPrimaryDeviceId) {
      debugPrint('[garmin] refusing to sync: the row claims the primary '
          'device id — re-pair it with a minted id.');
      return false;
    }
    _deviceId = deviceId;

    try {
      // A cap on concurrent SECONDARY links (never the band's own connect —
      // see ble_state.dart's kMaxConcurrentSecondaryLinks doc). This sync's
      // connect, session and disconnect all complete inside this one call, so
      // the simple scoped form is correct here.
      //
      // THE TEARDOWN IS INSIDE THE CLOSURE, deliberately — held in an outer
      // `finally` it would run AFTER `withSecondaryLinkSlot` had already
      // released the slot, letting the next queued link connect while this
      // one was still disconnecting.
      return await withSecondaryLinkSlot(() async {
        // A forget that landed while this sync was parked on the slot has
        // already stopped it (nulling `_deviceId`) and deleted the row. The
        // ids captured above would otherwise still connect to the forgotten
        // device and bank its history under a row that no longer exists.
        if (_deviceId != deviceId || ResetGate.changedSince(resetGen)) {
          return false;
        }
        // A forget during the row lookup above found no `_deviceId` to stop.
        if (_forgets != forgets) return false;
        BandHost? host;
        try {
          final device = BluetoothDevice.fromId(remoteId);
          _device = device;
          await device.connect(timeout: const Duration(seconds: 20));
          final services = await device.discoverServices();
          final link = GattBandLink(
            entry: kGarmin,
            services: services,
            onLog: (m) => debugPrint('[garmin] $m'),
          );
          _link = link;
          final ml = garminMlCharsOf(services);
          if (garminMlPair(ml) == null) {
            debugPrint('[garmin] ${kGarmin.label}: no multi-link data '
                'characteristic under ${kGarminService.substring(0, 8)}.');
            return false;
          }
          final h = host = _makeHost(
              deviceId,
              resetGeneration: resetGen,
              GarminAdapter(
                readFiles: await _readFilesAfterReconcile(deviceId),
                priorSteps: await _priorSteps(deviceId),
                mlChars: ml,
                maxWrite: device.mtuNow - 3,
                streamUntilSec: await nightStreamUntil(kGarmin.id, deviceId),
              ));
          _host = h;
          await h.run(link);
        } finally {
          // Drop the link and DISCONNECT before the slot is released.
          await stop();
        }
        // Read only after [stop]: notes ride the host's vendor-write chain,
        // which stop drains. A connect alone is not a sync. A failed vendor
        // write holds every later note back, so it is read off the host.
        _noteUnfinished(host);
        return !lastSyncRefused && !host.sessionFailed;
      });
    } catch (e) {
      debugPrint('[garmin] sync failed: $e');
      return false;
    }
  }

  /// Drop the link, flush what the session banked, disconnect. Safe to call
  /// when nothing is connected.
  Future<void> stop() async {
    // Before the host's run subscription is cancelled: an adapter's `finally`
    // can still write on the way out, and that write must not reach the radio.
    _link?.close();
    _link = null;
    await _host?.stop();
    _host = null;
    _readFiles = null;
    _deviceId = null;
    final d = _device;
    _device = null;
    if (d != null) {
      try {
        await d.disconnect();
      } catch (_) {/* already gone */}
    }
  }

  /// The step totals stored for this watch, one row per local day.
  Future<Map<DateTime, int>> _priorSteps(String deviceId) async => {
        for (final MapEntry(:key, :value)
            in (await LocalDb.deviceObservationValues(deviceId, 'steps'))
                .entries)
          DateTime.fromMillisecondsSinceEpoch(key): value.toInt(),
      };

  BandHost _makeHost(String deviceId, GarminAdapter adapter,
          {int? resetGeneration}) =>
      BandHost(
        resetGeneration: resetGeneration,
        adapter: adapter,
        deviceId: deviceId,
        onLog: (m) => debugPrint('[garmin] $m'),
        onNote: _handleNote,
        // The read-file list must not outrun the file's own numbers: a
        // failed vendor write leaves the file unread, so it is read again.
        notesAfterVendorWrites: true,
        buildArchive: _buildArchiveRow,
        // The read-file list is folded into the SAME commit transaction as
        // the samples decoded from those files, so a file can never be
        // recorded as read by a commit its own rows did not survive.
        extraCursors: () => _readFiles == null
            ? const {}
            : {_cursorItem(deviceId): _readFiles!},
      );

  /// The adapter's latest read-file list; written only by a host commit.
  String? _readFiles;

  /// The last session's watch never opened its data channel
  /// ([kGarminRefusedNote]). Cleared at the start of every session.
  bool lastSyncRefused = false;

  /// The watch answered, but the last session ended before every file was read
  /// and stored. Cleared with [lastSyncRefused].
  bool lastSyncUnfinished = false;

  void _noteUnfinished(BandHost host) =>
      lastSyncUnfinished = !lastSyncRefused && host.sessionFailed;

  /// The files are in and the session goes on: derive them, then answer the
  /// sync that asked.
  Future<void> _streaming(bool whole) async {
    final host = _host;
    final stored = await host?.deriveSoFar() ?? false;
    final ok =
        whole && stored && !lastSyncRefused && !(host?.sessionFailed ?? true);
    lastSyncUnfinished = !ok && !lastSyncRefused;
    await _night.started(ok);
  }

  void _handleNote(String key, Object? value) {
    switch (key) {
      case kNightStreamNote:
        unawaited(_streaming(value == true));
      case kGarminRefusedNote:
        lastSyncRefused = true;
        debugPrint('[garmin] $key = $value');
      case 'garmin_fit_files':
        // Read back by `_makeHost`'s `extraCursors` at the next commit,
        // never written on its own.
        if (value is String) _readFiles = value;
      case 'battery':
        if (value is int) _batteryPct = value;
      case 'model':
        if (value is String) _model = value;
      default:
        debugPrint('[garmin] $key = $value');
    }
  }

  /// Replay a scripted watch through the REAL [GarminAdapter], host and
  /// sqlite. [reply] answers each write on the write characteristic with
  /// notifications on the notify characteristic.
  @visibleForTesting
  Future<ReplayBandLink> ingestForTest(
    String deviceId,
    List<List<int>> Function(List<int> written) reply, {
    required int Function() nowSeconds,
    int? streamUntilSec,
  }) async {
    _deviceId = deviceId;
    lastSyncRefused = false;
    lastSyncUnfinished = false;
    final link = ReplayBandLink();
    final host = _makeHost(
        deviceId,
        GarminAdapter(
          nowSeconds: nowSeconds,
          handshakeTimeout: const Duration(milliseconds: 200),
          configWait: const Duration(milliseconds: 50),
          sessionWindow: const Duration(seconds: 10),
          registerTimeout: const Duration(milliseconds: 200),
          notReadyDelay: const Duration(milliseconds: 10),
          readFiles: await _readFilesAfterReconcile(deviceId),
          priorSteps: await _priorSteps(deviceId),
          streamUntilSec: streamUntilSec,
          streamQuiet: const Duration(milliseconds: 100),
        ));
    _host = host;
    var finished = false;
    final done = host.run(link).whenComplete(() => finished = true);
    var served = 0;
    for (var spin = 0; spin < 4000 && !finished; spin++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      while (served < link.writes.length) {
        for (final n in reply(link.writes[served++].$2)) {
          link.feed(kGarminNotifyChar, n, atSec: nowSeconds());
        }
      }
    }
    await link.close();
    await done.timeout(const Duration(seconds: 5), onTimeout: () {});
    await host.stop();
    _noteUnfinished(host);
    _host = null;
    _readFiles = null;
    _deviceId = null;
    return link;
  }

  /// Bank one frame verbatim, decoded or not — every GFDI frame and every
  /// control frame this session sees, so what the adapter does not decode
  /// is archived rather than guessed at.
  ArchiveRecord? _buildArchiveRow(List<int> bytes, int capturedAtMs) {
    if (bytes.isEmpty) return null;
    return ArchiveRecord(
      hex: _hex(bytes),
      // NULL: this band has no flash-record counter this project reads, and
      // `counter` is what `thinRawArchiveBefore` samples on — a constant 0
      // would make every one of this family's frames permanently exempt
      // from thinning, which is accidental policy.
      counter: null,
      packetType: bytes[0],
      recTs: null,
      capturedAt: capturedAtMs,
      reason: 'garmin_frame',
    );
  }
}

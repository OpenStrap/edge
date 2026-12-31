// The HOST for a Polar Loop: hold the paired `device` row, connect, drive
// [PolarLoopAdapter] over the link until its sync finishes, bank what it read,
// disconnect.
//
// NOTHING HERE HAS MET HARDWARE. Nobody on this project owns a Loop (owner
// ruling R6). The registry entry stays EXPERIMENTAL and its wearable flag stays
// off by default; with the flag on, what the adapter decodes (24/7 heart rate,
// steps, the device's own sleep) is banked and derived like any wearable's.
//
// THE SHAPE is `PebbleLink`'s, with one difference: the adapter's stream ends
// by itself when the sync is done, so the window below is only a ceiling for a
// device that goes quiet mid-session, not what ends a healthy one.
//
// WHAT CARRIES BETWEEN SESSIONS is one `sync_cursor` row, written with the rows
// it describes, which tells the next session how far back to read.
//
// WHAT THIS HOST OWNS THAT THE ADAPTER CANNOT KNOW: the user's profile (first-
// time use needs a birth date and sex, and the app only stores an age) and the
// phone's time zone.

import 'dart:async';

import 'package:flutter/foundation.dart'
    show debugPrint, visibleForTesting;
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' show PftpSex;

import '../compute/inputs/canonical.dart'
    show pairedRowOf, wearableEnabledCursor;
import '../data/db.dart';
import '../data/models.dart' show ArchiveRecord;
import '../sync/file_log.dart';
import '../sync/reset_gate.dart';
import 'adapters/_registry.dart';
import 'adapters/adapter.dart' show ReplayBandLink;
import 'adapters/gatt_link.dart';
import 'adapters/host.dart' show BandHost;
import 'adapters/polar_loop.dart';
import 'ble_state.dart' show withSecondaryLinkSlot;
import 'night_stream.dart' show detailedRecording;

/// `sync_cursor` name as the host namespaces the adapter's cursor.
String _cursorItem(String deviceId) => '$kPolarLoopCursor:$deviceId';

/// A line to the console and to the sync log the issue report ships.
void _log(String m) {
  debugPrint('[polar_loop] $m');
  unawaited(FileLog.write('[polar_loop] $m'));
}

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// The live link to a paired Loop. One instance: a second concurrent Loop is
/// not a thing, and the device itself talks to one phone.
class PolarLoopLink {
  PolarLoopLink._();
  static final PolarLoopLink instance = PolarLoopLink._();

  /// The app's profile map (`age`, `sex`, `height_cm`, `weight_kg`), set at
  /// start-up. Null in tests and headless runs, which then cannot do
  /// first-time use.
  static Map<String, dynamic>? Function()? profile;

  /// The `device` row for the paired Loop, or null.
  static Future<Map<String, Object?>?> pairedLoopRow() =>
      pairedRowOf(kPolarLoop.id);

  /// Forget a paired Loop: tear down a live session if this is it, drop the
  /// `device` row. The device itself keeps its pairing; handing it back to its
  /// own app needs a factory reset on the device.
  static Future<bool> forgetLoop(String id) async {
    if (id == LocalDb.kPrimaryDeviceId) {
      _log('refusing to forget the primary band from here.');
      return false;
    }
    // Before the first await: a sync still reading the row has no `_deviceId`
    // yet for the check below to match.
    instance._forgets++;
    if (instance._deviceId == id) {
      await instance.stop();
    }
    await LocalDb.deleteDevice(id);
    return true;
  }

  BluetoothDevice? _device;
  GattBandLink? _link;
  BandHost? _host;
  String? _deviceId;
  int _forgets = 0;
  Future<bool>? _inflight;

  /// A ceiling on one session, for a device that goes quiet mid-way.
  static const Duration _defaultWindow = Duration(minutes: 5);

  /// The same with our own recordings to collect: megabytes, not kilobytes.
  static const Duration _recordingWindow = Duration(minutes: 30);

  /// The device answered during the last session.
  bool lastSyncHeard = false;

  /// First-time use was needed and the app had no usable profile to do it
  /// with; the screen can say what to fill in.
  bool lastSyncNeedsProfile = false;

  /// The session ended early (a stalled or garbled stream).
  bool lastSyncFailed = false;

  /// When the last session began and how it ended, for the issue report.
  DateTime? lastSyncAt;
  String lastSyncOutcome = 'never ran';

  /// What the issue report shows about the Loop: nothing that is health data.
  Future<Map<String, Object?>?> diagnostics() async {
    final row = await pairedLoopRow();
    if (row == null) return null;
    final id = row['id'] as String;
    return {
      'flagOn': await LocalDb.getCursor(wearableEnabledCursor(kPolarLoop.id)) == '1',
      'lastSyncAt': lastSyncAt?.toUtc().toIso8601String(),
      'lastSyncOutcome': lastSyncOutcome,
      'heard': lastSyncHeard,
      'needsProfile': lastSyncNeedsProfile,
      'failed': lastSyncFailed,
      'cursor': await LocalDb.getCursor(_cursorItem(id)),
      'autosCursor': await LocalDb.getCursor('$kPolarLoopAutosCursor:$id'),
      'recordingSince': await LocalDb.getCursor('$kPolarLoopRecCursor:$id'),
      'sessionActive': _inflight != null,
    };
  }

  /// Connect to the paired Loop, run one sync, disconnect. True only when the
  /// device answered, the sync ran to its end, and every row landed.
  /// SERIALISED: a second call while one is in flight is a no-op rather than a
  /// second radio session over the same peripheral.
  Future<bool> sync({Duration? window}) {
    // A second caller (a manual tap during a background sync) shares the
    // running sync's answer instead of reporting a connection it never tried.
    final running = _inflight;
    if (running != null) return running;
    late final Future<bool> f;
    f = _sync(window).then((ok) {
      lastSyncOutcome = ok
          ? 'ok'
          : lastSyncNeedsProfile
              ? 'needs age and sex in the profile'
              : lastSyncFailed
                  ? 'session failed'
                  : !lastSyncHeard
                      ? 'not attempted or no answer'
                      : 'incomplete (timed out, interrupted or a write failed)';
      _log('sync: $lastSyncOutcome');
      return ok;
    }).whenComplete(() {
      if (identical(_inflight, f)) _inflight = null;
    });
    return _inflight = f;
  }

  Future<bool> _sync(Duration? window) async {
    // Read before the first await: a "delete everything" that lands while this
    // sync is parked on the link slot or still connecting must find it here.
    final resetGen = ResetGate.generation;
    final forgets = _forgets;
    lastSyncAt = DateTime.now();
    lastSyncHeard = false;
    lastSyncNeedsProfile = false;
    lastSyncFailed = false;
    final String deviceId;
    final String remoteId;
    try {
      final row = await pairedLoopRow();
      if (row == null) return false;
      final id = row['id'] as String?;
      final remote = row['remote_id'] as String?;
      if (id == null || remote == null || remote.isEmpty) return false;
      if (id == LocalDb.kPrimaryDeviceId) {
        _log('refusing to sync: the row claims the primary '
            'device id; re-pair it with a minted id.');
        return false;
      }
      deviceId = id;
      remoteId = remote;
    } catch (e) {
      _log('could not read the paired device: $e');
      return false;
    }

    _deviceId = deviceId;
    try {
      return await withSecondaryLinkSlot(() async {
        if (_deviceId != deviceId ||
            _forgets != forgets ||
            ResetGate.changedSince(resetGen)) {
          return false;
        }
        BandHost? host;
        var timedOut = false;
        try {
          final device = BluetoothDevice.fromId(remoteId);
          _device = device;
          final sw = Stopwatch()..start();
          _log('sync: connecting to "${device.platformName}"');
          await device.connect(timeout: const Duration(seconds: 20));
          _log('sync: connected in ${sw.elapsedMilliseconds} ms, mtu '
              '${device.mtuNow}');
          if (_stale(deviceId, forgets, resetGen)) return false;
          final services = await device.discoverServices();
          _log('sync: ${services.length} services: '
              '${[for (final s in services) '${s.uuid.str128}(${s.characteristics.length})'].join(' ')}');
          if (_stale(deviceId, forgets, resetGen)) return false;
          final link = GattBandLink(
            entry: kPolarLoop,
            services: services,
            onLog: _log,
          );
          _link = link;
          final missing =
              link.missingCharacteristics(kPolarLoop.requiredCharacteristics);
          if (missing.isNotEmpty) {
            _log('${kPolarLoop.label}: missing required '
                'characteristic(s) '
                '${missing.map((u) => u.substring(0, 8)).join(", ")}.');
            return false;
          }
          final h = host = await _makeHost(deviceId,
              () => DateTime.now().millisecondsSinceEpoch ~/ 1000,
              resetGeneration: resetGen);
          if (_stale(deviceId, forgets, resetGen)) return false;
          _host = h;
          final ceiling = window ??
              ((h.adapter as PolarLoopAdapter).recordingSince != null
                  ? _recordingWindow
                  : _defaultWindow);
          await h.run(link).timeout(ceiling, onTimeout: () {
            timedOut = true;
            _log('session ceiling reached; ending it.');
          });
          // stop() from forget or reset ends run() without a failure flag.
          if (_stale(deviceId, forgets, resetGen)) return false;
        } finally {
          // Drop the link and DISCONNECT before the slot is released.
          await stop();
        }
        // Read only after [stop]: the notes ride the host's chain, which stop
        // drains.
        return lastSyncHeard &&
            !timedOut &&
            !lastSyncFailed &&
            !lastSyncNeedsProfile &&
            !host.sessionFailed;
      });
    } catch (e) {
      _log('sync failed: $e');
      return false;
    }
  }

  /// The row was forgotten, or all data was deleted, since this sync began.
  bool _stale(String deviceId, int forgets, int resetGen) =>
      _deviceId != deviceId ||
      _forgets != forgets ||
      ResetGate.changedSince(resetGen);

  /// Drop the link, flush what the session banked, disconnect. Safe to call
  /// when nothing is connected.
  Future<void> stop() async {
    // Capture what THIS teardown owns: after the awaits below, a newer sync may
    // have put its own host and device in the fields.
    final host = _host;
    final d = _device;
    _link?.close();
    _link = null;
    await host?.stop();
    if (identical(_host, host)) _host = null;
    if (identical(_device, d)) {
      _device = null;
      _deviceId = null;
    }
    if (d != null) {
      try {
        await d.disconnect();
      } catch (_) {/* already gone */}
    }
  }

  /// First-time use needs a birth date and a sex. The app stores an age, so
  /// the birth date is today less that many years: close enough for a number
  /// the device only uses for heart-rate guidance. No sex, no age, or an
  /// implausible one: no profile, and the adapter will say so rather than
  /// guess a person.
  @visibleForTesting
  static PolarLoopProfile? profileFrom(Map<String, dynamic>? p, DateTime now) {
    if (p == null) return null;
    final age = (p['age'] as num?)?.toInt();
    final sex = (p['sex'] as String?)?.toLowerCase();
    if (age == null || age < 5 || age > 110) return null;
    final s = switch (sex) {
      'male' || 'm' => PftpSex.male,
      'female' || 'f' => PftpSex.female,
      _ => null,
    };
    if (s == null) return null;
    final w = (p['weight_kg'] as num?)?.toDouble();
    final h = (p['height_cm'] as num?)?.toDouble();
    return PolarLoopProfile(
      birthDate: DateTime(now.year - age, now.month, now.day),
      sex: s,
      weightKg: w != null && w >= 20 && w <= 300 ? w : null,
      heightCm: h != null && h >= 100 && h <= 250 ? h : null,
    );
  }

  Future<BandHost> _makeHost(String deviceId, int Function() now,
      {int? resetGeneration}) async {
    return BandHost(
      resetGeneration: resetGeneration,
      adapter: PolarLoopAdapter(
        nowSeconds: now,
        tzOffsetMinutes: DateTime.now().timeZoneOffset.inMinutes,
        cursorDay: await LocalDb.getCursor(_cursorItem(deviceId)),
        autosCursor:
            await LocalDb.getCursor('$kPolarLoopAutosCursor:$deviceId'),
        tzOffsetAt: (w) => w.timeZoneOffset.inMinutes,
        record: await detailedRecording(kPolarLoop.id, deviceId),
        recordingSince: int.tryParse(
            await LocalDb.getCursor('$kPolarLoopRecCursor:$deviceId') ?? ''),
        recordingOffsets:
            await LocalDb.getCursor('$kPolarLoopRecOffsetsCursor:$deviceId'),
        profile: profileFrom(profile?.call(), DateTime.now()),
      ),
      deviceId: deviceId,
      onLog: _log,
      onNote: (key, _) {
        if (key == kPolarLoopHeardNote) lastSyncHeard = true;
        if (key == kPolarLoopNeedsProfileNote) lastSyncNeedsProfile = true;
        if (key == kPolarLoopSessionFailedNote) lastSyncFailed = true;
      },
      buildArchive: (bytes, capturedAtMs) => ArchiveRecord(
        hex: _hex(bytes),
        // NULL, not 0: no flash-record counter reaches this layer, and the
        // counter is what `thinRawArchiveBefore` samples on.
        counter: null,
        packetType: 0,
        recTs: null,
        capturedAt: capturedAtMs,
        reason: 'polar_loop_file',
      ),
      nowSeconds: now,
    );
  }

  /// Replay a scripted Loop through the REAL [PolarLoopAdapter], host and
  /// sqlite. [onWrite] answers the phone's writes; it is given the link so it
  /// can feed replies.
  @visibleForTesting
  Future<ReplayBandLink> ingestForTest(
    String deviceId, {
    required void Function(ReplayBandLink link) script,
    int Function()? nowSeconds,
    PolarLoopAdapter? adapter,
  }) async {
    final now = nowSeconds ?? () => 1800000000;
    lastSyncHeard = false;
    lastSyncNeedsProfile = false;
    lastSyncFailed = false;
    final link = ReplayBandLink();
    script(link);
    final host = BandHost(
      adapter: adapter ?? PolarLoopAdapter(nowSeconds: now),
      deviceId: deviceId,
      onLog: _log,
      onNote: (key, _) {
        if (key == kPolarLoopHeardNote) lastSyncHeard = true;
        if (key == kPolarLoopNeedsProfileNote) lastSyncNeedsProfile = true;
        if (key == kPolarLoopSessionFailedNote) lastSyncFailed = true;
      },
      buildArchive: (bytes, capturedAtMs) => ArchiveRecord(
        hex: _hex(bytes),
        counter: null,
        packetType: 0,
        recTs: null,
        capturedAt: capturedAtMs,
        reason: 'polar_loop_file',
      ),
      nowSeconds: now,
    );
    _host = host;
    await host.run(link).timeout(const Duration(seconds: 20), onTimeout: () {});
    await link.close();
    await host.stop();
    _host = null;
    return link;
  }
}

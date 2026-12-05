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

import '../compute/inputs/canonical.dart' show pairedRowOf;
import '../data/db.dart';
import '../data/models.dart' show ArchiveRecord;
import '../sync/reset_gate.dart';
import 'adapters/_registry.dart';
import 'adapters/adapter.dart' show ReplayBandLink;
import 'adapters/gatt_link.dart';
import 'adapters/host.dart' show BandHost;
import 'adapters/polar_loop.dart';
import 'ble_state.dart' show withSecondaryLinkSlot;

/// `sync_cursor` name as the host namespaces the adapter's cursor.
String _cursorItem(String deviceId) => '$kPolarLoopCursor:$deviceId';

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
      debugPrint('[polar_loop] refusing to forget the primary band from here.');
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
  bool _busy = false;

  /// A ceiling on one session, for a device that goes quiet mid-way.
  static const Duration _defaultWindow = Duration(minutes: 5);

  /// The device answered during the last session.
  bool lastSyncHeard = false;

  /// First-time use was needed and the app had no usable profile to do it
  /// with; the screen can say what to fill in.
  bool lastSyncNeedsProfile = false;

  /// The session ended early (a stalled or garbled stream).
  bool lastSyncFailed = false;

  /// Connect to the paired Loop, run one sync, disconnect. True only when the
  /// device answered, the sync ran to its end, and every row landed.
  /// SERIALISED: a second call while one is in flight is a no-op rather than a
  /// second radio session over the same peripheral.
  Future<bool> sync({Duration window = _defaultWindow}) {
    if (_busy) return Future.value(false);
    _busy = true;
    return _sync(window).whenComplete(() => _busy = false);
  }

  Future<bool> _sync(Duration window) async {
    // Read before the first await: a "delete everything" that lands while this
    // sync is parked on the link slot or still connecting must find it here.
    final resetGen = ResetGate.generation;
    final forgets = _forgets;
    lastSyncHeard = false;
    lastSyncNeedsProfile = false;
    lastSyncFailed = false;
    final row = await pairedLoopRow();
    if (row == null) return false;
    final deviceId = row['id'] as String?;
    final remoteId = row['remote_id'] as String?;
    if (deviceId == null || remoteId == null || remoteId.isEmpty) return false;
    if (deviceId == LocalDb.kPrimaryDeviceId) {
      debugPrint('[polar_loop] refusing to sync: the row claims the primary '
          'device id; re-pair it with a minted id.');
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
          await device.connect(timeout: const Duration(seconds: 20));
          if (_stale(deviceId, forgets, resetGen)) return false;
          final services = await device.discoverServices();
          if (_stale(deviceId, forgets, resetGen)) return false;
          final link = GattBandLink(
            entry: kPolarLoop,
            services: services,
            onLog: (m) => debugPrint('[polar_loop] $m'),
          );
          _link = link;
          final missing =
              link.missingCharacteristics(kPolarLoop.requiredCharacteristics);
          if (missing.isNotEmpty) {
            debugPrint('[polar_loop] ${kPolarLoop.label}: missing required '
                'characteristic(s) '
                '${missing.map((u) => u.substring(0, 8)).join(", ")}.');
            return false;
          }
          final h = host = await _makeHost(deviceId,
              () => DateTime.now().millisecondsSinceEpoch ~/ 1000,
              resetGeneration: resetGen);
          if (_stale(deviceId, forgets, resetGen)) return false;
          _host = h;
          await h.run(link).timeout(window, onTimeout: () {
            timedOut = true;
            debugPrint('[polar_loop] session ceiling reached; ending it.');
          });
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
      debugPrint('[polar_loop] sync failed: $e');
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
    _link?.close();
    _link = null;
    await _host?.stop();
    _host = null;
    _deviceId = null;
    final d = _device;
    _device = null;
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
        profile: profileFrom(profile?.call(), DateTime.now()),
      ),
      deviceId: deviceId,
      onLog: (m) => debugPrint('[polar_loop] $m'),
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
      onLog: (m) => debugPrint('[polar_loop] $m'),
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

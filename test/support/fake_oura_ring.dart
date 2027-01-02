// A protocol-level Oura ring emulator.
//
// It is a `reply(writeIndex, write)` responder you hand straight to
// `OuraLink.ingestForTest` / `syncResultForTest`: the same seam a real sync
// drives. It answers the real three-step handshake — nonce challenge, then an
// AES proof it checks with the production `ouraAuthResponse`, plus the
// key-install a factory-reset ring takes — and then serves a scriptable record
// history through GetEvent (0x10) in batches, each closed by the 0x11 summary
// a real ring sends (count in this batch, count still to come).
//
// The record builders below emit the EXACT wire bytes our decoders in
// `protocol/lib/src/oura.dart` read: every builder is the inverse of a
// `decodeX`, so a round-trip (`decodeX(parseOuraEvent(parseOuraFrames(...)))`)
// returns what went in. That is the whole point — it proves the emulator
// speaks our protocol, not an approximation of it.
//
// This is the "level A" emulator: an in-memory transport. A "level B" RF
// peripheral (a real advertisable fake ring over CoreBluetooth / Bumble)
// reuses these same builders and the same handshake; only the transport under
// them changes. Keep the byte layout here, not in a peripheral.
//
// Not a real ring (rule R6): it proves our wiring end to end, it does not
// stand in for hardware we have never captured.

import 'dart:typed_data';

import 'package:openstrap_edge/ble/adapters/oura.dart' show ouraAuthResponse;
import 'package:openstrap_protocol/openstrap_protocol.dart';

/// A scriptable Oura ring for the in-memory sync path.
class FakeOuraRing {
  FakeOuraRing({
    required this.key,
    List<int>? installedKey,
    this.batch = 200,
    this.anchorStampDs = 1000,
  }) : _held = installedKey == null ? null : List.of(installedKey);

  /// The key `OuraLink` will authenticate with. Pass the same list as
  /// [installedKey] for a ring already paired to this phone (the common case);
  /// pass a different [installedKey], or null, to exercise the refusal paths.
  final List<int> key;

  /// The key the ring currently holds. Null means factory reset: the ring has
  /// no key, so the proof cannot match (result 0x02) and a key-install (0x24)
  /// would be accepted.
  List<int>? _held;

  /// Events served per GetEvent, mirroring the real batch cap.
  final int batch;

  /// The ring's clock tick (100 ms units) tied to [_anchorEpoch] by the last
  /// [setClockAt]. Only [stampFor] needs it.
  final int anchorStampDs;
  int? _anchorEpoch;

  /// The history, in ring order: each entry is one encoded event frame
  /// (`[tag, len, u32 stamp, ...body]`). Append with the builders below, or
  /// with [add].
  final List<List<int>> history = [];
  int _next = 0;

  /// When set, every key-install is answered with this status instead of the
  /// real factory-reset check — for driving an adapter's install-refused path.
  int? installStatusOverride;

  /// The 15-byte challenge nonce. Any fixed value works: the proof is computed
  /// over whatever we send, so the match depends only on the key.
  static const List<int> nonce = [
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, //
  ];

  /// Whether a key-install (0x24) was ever requested of this ring. The
  /// existing-key path must never install, so tests assert this is false.
  bool keyInstallSeen = false;

  /// The responder handed to `OuraLink.ingestForTest`. `writeIndex` is unused
  /// (a real ring does not know its place in the write sequence); it is there
  /// to match the seam's signature.
  List<List<int>> reply(int writeIndex, List<int> w) {
    if (w.isEmpty) return const [];

    // Key install: a factory-reset ring takes a key once; a ring in use
    // refuses (0x01). Never reached on the existing-key path.
    if (w[0] == 0x24) {
      keyInstallSeen = true;
      final forced = installStatusOverride;
      if (forced != null) return [_frame(0x25, [forced])];
      final accepted = _held == null;
      if (accepted) _held = w.sublist(2);
      return [_frame(0x25, [accepted ? 0x00 : 0x01])];
    }

    // Handshake step 1: nonce challenge request -> 0x2c + 15-byte nonce.
    if (w.length >= 3 && w[0] == 0x2f && w[2] == 0x2b) {
      return [_frame(0x2f, [0x2c, ...nonce])];
    }

    // Handshake step 2: the 16-byte AES proof -> result (0 ok, 1 wrong key,
    // 2 factory reset / no key to match), checked with production crypto.
    if (w.length == 19 && w[0] == 0x2f && w[2] == 0x2d) {
      final held = _held;
      final int result;
      if (held == null) {
        result = 0x02;
      } else {
        result = _same(ouraAuthResponse(held, nonce), w.sublist(3)) ? 0x00 : 0x01;
      }
      return [_frame(0x2f, [0x2e, result])];
    }

    // GetEvent history drain: one batch per request, then the summary.
    if (w[0] == 0x10) {
      final b = history.skip(_next).take(batch).toList();
      _next += b.length;
      return [
        ...b,
        _frame(0x11, [b.length, 0, ..._u32(history.length - _next)]),
      ];
    }

    return const [];
  }

  /// Rewind the drain cursor, e.g. to reuse one scripted ring across two syncs.
  void rewind() => _next = 0;

  /// Append an already-encoded event frame.
  void add(List<int> eventFrame) => history.add(eventFrame);

  // ---- clock ----------------------------------------------------------------

  /// A ring tick for [unixSec], tied to the anchor the last [setClockAt] set.
  /// Ten ticks a second, matching the ring's 100 ms clock unit.
  int stampFor(int unixSec) {
    final e = _anchorEpoch;
    if (e == null) {
      throw StateError('call setClockAt before stampFor / the *At builders');
    }
    return anchorStampDs + (unixSec - e) * 10;
  }

  /// Emit the time-sync event that anchors ring ticks to wall time, and record
  /// the anchor so the `*At(unixSec, ...)` builders can place later events.
  void setClockAt(int epoch) {
    _anchorEpoch = epoch;
    history.add(timeSync(anchorStampDs, epoch));
  }

  // ---- record builders (inverse of protocol/lib/src/oura.dart decoders) -----
  // Each is `[tag, 4+len, u32 stamp, ...body]`; the 4-byte stamp is the ring
  // clock a cursor reads, the body is what the matching decoder parses.

  /// Inverse of [decodeTimeSync]: body is the u32 Unix epoch the ring adopted.
  static List<int> timeSync(int stampDs, int epoch) =>
      _event(kOuraEvtTimeSync, stampDs, _u32(epoch));

  /// Inverse of [decodeTemperatures] for [kOuraEvtTempPeriod]: one i16 LE
  /// centi-degree reading.
  static List<int> tempPeriod(int stampDs, int centiC) =>
      _event(kOuraEvtTempPeriod, stampDs, _i16(centiC));

  /// Inverse of [decodeTemperatures] for [kOuraEvtTemp]: 2..7 i16 LE
  /// centi-degree probe readings.
  static List<int> temp(int stampDs, List<int> centiC) {
    assert(centiC.length >= 2 && centiC.length <= 7);
    return _event(kOuraEvtTemp, stampDs, [for (final c in centiC) ..._i16(c)]);
  }

  /// Inverse of [decodeHrvPairs]: `(bpm, rmssd ms)` byte pairs, one per
  /// 5-minute window.
  static List<int> hrv(int stampDs, List<(int bpm, int rmssd)> pairs) =>
      _event(kOuraEvtHrv, stampDs,
          [for (final p in pairs) ...[p.$1 & 0xff, p.$2 & 0xff]]);

  /// Inverse of [decodeSpo2]: a one-byte header then one SpO2 % per second.
  /// A real stream ends a page with 0xff; pass [continued] true to keep it.
  static List<int> spo2(int stampDs, List<int> pctPerSecond,
          {bool continued = false, int header = 0}) =>
      _event(kOuraEvtSpo2, stampDs,
          [header, ...pctPerSecond.map((p) => p & 0xff), if (continued) 0xff]);

  /// Inverse of [decodeAohr]: `[flag, offset, count, (bpm, quality)...]`.
  static List<int> aohr(int stampDs,
          {int flag = 1, int offset = 0, required List<(int bpm, int q)> beats}) =>
      _event(kOuraEvtAohr, stampDs, [
        flag,
        offset,
        beats.length,
        for (final b in beats) ...[b.$1 & 0xff, b.$2 & 0xff],
      ]);

  /// Inverse of [decodeIbiAmplitude]: six 11-bit beat intervals (ms) packed
  /// into the fixed 14-byte body (amplitudes left zero).
  static List<int> ibiAmplitude(int stampDs, List<int> sixIbisMs) {
    assert(sixIbisMs.length == 6);
    final b = sixIbisMs;
    return _event(kOuraEvtIbiAmplitude, stampDs, [
      for (final i in b) (i >> 3) & 0xff, // high 8 bits
      for (final i in b) i & 1, // low bit in bit 0 (amplitude bits 7..1 zero)
      (((b[0] >> 1) & 3) << 6) |
          (((b[1] >> 1) & 3) << 4) |
          (((b[2] >> 1) & 3) << 2) |
          ((b[3] >> 1) & 3),
      (((b[4] >> 1) & 3) << 6) | (((b[5] >> 1) & 3) << 4),
    ]);
  }

  /// Inverse of [decodeGreenIbiQuality]: `(interval ms, quality)` beat pairs.
  static List<int> greenIbi(int stampDs, List<(int ibiMs, int quality)> beats) =>
      _event(kOuraEvtGreenIbiQuality, stampDs, [
        for (final b in beats) ...[
          (b.$1 >> 3) & 0xff,
          (b.$1 & 0x07) | ((b.$2 & 0x03) << 3),
        ],
      ]);

  /// One hypnogram page: `[pageIndex, packed]` where [codes] are 2-bit stage
  /// codes (0 deep, 1 light, 2 rem, 3 wake), four to a byte. The matching
  /// [decodeSleepPhases] reads [kOuraEvtSleepPhaseData].
  static List<int> sleepPhasePage(int stampDs, int page, List<int> codes) {
    assert(codes.length % 4 == 0);
    return _event(kOuraEvtSleepPhaseData, stampDs, [
      page,
      for (var i = 0; i < codes.length; i += 4)
        (codes[i] << 6) | (codes[i + 1] << 4) | (codes[i + 2] << 2) | codes[i + 3],
    ]);
  }

  /// The empty summary record that closes one sleep period and opens the next.
  static List<int> sleepSummary1(int stampDs) =>
      _event(kOuraEvtSleepSummary1, stampDs, const []);

  // ---- the same builders, placed at a wall-time via the clock anchor --------

  List<int> tempPeriodAt(int unixSec, int centiC) =>
      _push(tempPeriod(stampFor(unixSec), centiC));
  List<int> hrvAt(int unixSec, List<(int, int)> pairs) =>
      _push(hrv(stampFor(unixSec), pairs));
  List<int> spo2At(int unixSec, List<int> pct, {bool continued = false}) =>
      _push(spo2(stampFor(unixSec), pct, continued: continued));
  List<int> ibiAt(int unixSec, List<int> six) =>
      _push(ibiAmplitude(stampFor(unixSec), six));
  List<int> aohrAt(int unixSec, List<(int, int)> beats) =>
      _push(aohr(stampFor(unixSec), beats: beats));

  List<int> _push(List<int> frame) {
    history.add(frame);
    return frame;
  }

  // ---- bytes ----------------------------------------------------------------

  static List<int> _frame(int tag, List<int> payload) =>
      [tag, payload.length, ...payload];
  static List<int> _event(int tag, int stampDs, List<int> body) =>
      _frame(tag, [..._u32(stampDs), ...body]);
  static List<int> _u32(int v) =>
      [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];
  static List<int> _i16(int v) {
    final b = ByteData(2)..setInt16(0, v, Endian.little);
    return [b.getUint8(0), b.getUint8(1)];
  }

  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

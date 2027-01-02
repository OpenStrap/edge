// The Oura ring emulator (test/support/fake_oura_ring.dart) must speak OUR
// protocol, byte for byte. Two proofs:
//
//  1. Every record builder is the exact inverse of the matching decoder in
//     protocol/lib/src/oura.dart: encode -> parseOuraFrames -> parseOuraEvent
//     -> decodeX returns what went in. A builder that drifts from the wire
//     layout the decoder reads fails here, before it can make a sync test
//     pass against bytes no ring would send.
//  2. The emulator drives a real OuraLink sync end to end — the production
//     handshake (AES proof), GetEvent drain, decode and persist — and the
//     scripted records land in decoded_onehz with the values they carried.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/oura.dart' show ouraAuthResponse;
import 'package:openstrap_edge/ble/oura_link.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart' show kOuraFamily;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/fake_oura_ring.dart';

/// Parse one built event frame back to the [OuraEvent] a decoder reads.
OuraEvent _parse(List<int> frame) {
  final frames = parseOuraFrames(frame);
  expect(frames, hasLength(1), reason: 'one event per built frame');
  final e = parseOuraEvent(frames.single);
  expect(e, isNotNull, reason: 'the built frame is a standard event');
  return e!;
}

const int _stamp = 123456; // arbitrary ring tick; builders don't interpret it
const List<int> _key = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];

void main() {
  group('record builders are the inverse of the decoders', () {
    test('timeSync carries the Unix epoch back', () {
      const epoch = 1800000000;
      expect(decodeTimeSync(_parse(FakeOuraRing.timeSync(_stamp, epoch))), epoch);
    });

    test('tempPeriod and temp carry centi-degrees back as degrees', () {
      expect(decodeTemperatures(_parse(FakeOuraRing.tempPeriod(_stamp, 3630))),
          [36.30]);
      expect(
          decodeTemperatures(_parse(FakeOuraRing.temp(_stamp, [3630, 3012, 2850]))),
          [36.30, 30.12, 28.50]);
    });

    test('hrv carries (bpm, rmssd) pairs back', () {
      expect(decodeHrvPairs(_parse(FakeOuraRing.hrv(_stamp, [(52, 40), (48, 55)]))),
          [(52, 40), (48, 55)]);
    });

    test('spo2 carries per-second percentages back, dropping the continuation', () {
      expect(
          decodeSpo2(_parse(FakeOuraRing.spo2(_stamp, [96, 97, 95], continued: true))),
          [96, 97, 95]);
    });

    test('aohr carries (bpm, quality) readings back', () {
      expect(
          decodeAohr(_parse(FakeOuraRing.aohr(_stamp, beats: [(61, 1), (63, 1)]))),
          [(61, 1), (63, 1)]);
    });

    test('ibiAmplitude carries six 11-bit beat intervals back', () {
      const ibis = [812, 900, 1001, 1100, 450, 2047];
      expect(decodeIbiAmplitude(_parse(FakeOuraRing.ibiAmplitude(_stamp, ibis))),
          ibis);
    });

    test('greenIbi carries (interval, quality) beats back', () {
      const beats = [(812, 1), (1001, 1), (450, 2)];
      expect(decodeGreenIbiQuality(_parse(FakeOuraRing.greenIbi(_stamp, beats))),
          beats);
    });

    test('sleepPhasePage carries the page header and 2-bit stages back', () {
      final ev = _parse(FakeOuraRing.sleepPhasePage(_stamp, 3, [0, 1, 2, 3, 1, 1, 0, 2]));
      final phases = decodeSleepPhases(ev)!;
      expect(phases.header, 3);
      expect(phases.phases, [
        OuraSleepPhase.deep, OuraSleepPhase.light, OuraSleepPhase.rem, //
        OuraSleepPhase.awake, OuraSleepPhase.light, OuraSleepPhase.light,
        OuraSleepPhase.deep, OuraSleepPhase.rem,
      ]);
    });
  });

  group('the handshake gates on the real AES proof', () {
    // Drive reply() directly with the three writes a real session makes.
    List<int> onlyReply(FakeOuraRing r, List<int> write) {
      final frames = r.reply(0, write);
      expect(frames, hasLength(1));
      return frames.single;
    }

    test('a ring holding the key answers result 0 to the matching proof', () {
      final ring = FakeOuraRing(key: _key, installedKey: _key);
      final challenge = onlyReply(ring, [0x2f, 0x01, 0x2b]);
      expect(challenge.sublist(0, 3), [0x2f, 16, 0x2c]);
      final nonce = challenge.sublist(3); // 15 bytes
      final proof = ouraAuthResponse(_key, nonce);
      final result = onlyReply(ring, [0x2f, 0x11, 0x2d, ...proof]);
      expect(result, [0x2f, 0x02, 0x2e, 0x00]);
      expect(ring.keyInstallSeen, isFalse, reason: 'existing-key path never installs');
    });

    test('a wrong key is refused with result 1', () {
      final ring = FakeOuraRing(key: _key, installedKey: _key);
      onlyReply(ring, [0x2f, 0x01, 0x2b]);
      final wrong = ouraAuthResponse(
          List<int>.generate(16, (i) => 0xFF - i), FakeOuraRing.nonce);
      expect(onlyReply(ring, [0x2f, 0x11, 0x2d, ...wrong]), [0x2f, 0x02, 0x2e, 0x01]);
    });

    test('a factory-reset ring has no key to match (result 2) and takes an install', () {
      final ring = FakeOuraRing(key: _key); // installedKey null
      onlyReply(ring, [0x2f, 0x01, 0x2b]);
      expect(onlyReply(ring, [0x2f, 0x11, 0x2d, ...List.filled(16, 0)]),
          [0x2f, 0x02, 0x2e, 0x02]);
      expect(onlyReply(ring, [0x24, 16, ..._key]), [0x25, 0x01, 0x00]);
      expect(ring.keyInstallSeen, isTrue);
    });
  });

  group('a scripted day syncs through the real link into decoded_onehz', () {
    const ringId = 'oura-emu-test';
    // 2026-10-04 01:00 local .. 01:59, so the asserts are timezone-safe within
    // one wall hour of a single day.
    final base = DateTime(2026, 10, 4, 1);
    int sec(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;

    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await LocalDb.close();
      LocalDb.dbName = 'fake_oura_ring_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
      await LocalDb.upsertDevice(
          id: ringId,
          adapterId: kOuraFamily,
          remoteId: 'AA:BB:CC:00:00:04',
          label: 'oura');

      final ring = FakeOuraRing(key: _key, installedKey: _key)
        ..setClockAt(sec(base));
      // A temperature every 5 minutes (known 36.30 °C) and a beat burst each
      // minute, through the hour.
      for (var t = sec(base); t < sec(base.add(const Duration(hours: 1))); t += 300) {
        ring.tempPeriodAt(t, 3630);
      }
      for (var t = sec(base); t < sec(base.add(const Duration(hours: 1))); t += 60) {
        ring.ibiAt(t, const [812, 820, 805, 830, 800, 815]);
      }

      final now = sec(base.add(const Duration(hours: 2)));
      await OuraLink.instance
          .ingestForTest(ringId, _key, ring.reply, nowSeconds: () => now);
    });

    tearDownAll(() async => LocalDb.close());

    test('the temperature samples land with their value', () async {
      final db = await LocalDb.instance;
      final rows = await db.rawQuery(
          "SELECT COUNT(*) AS n FROM decoded_onehz WHERE device_id = '$ringId' "
          'AND skin_temp_c > 0');
      expect((rows.first['n'] as num).toInt(), greaterThanOrEqualTo(12),
          reason: 'one temperature every 5 minutes for an hour');
      final vals = await db.rawQuery(
          "SELECT DISTINCT skin_temp_c AS c FROM decoded_onehz "
          "WHERE device_id = '$ringId' AND skin_temp_c > 0");
      expect(vals.map((r) => (r['c'] as num).toDouble()).toSet(), {36.30},
          reason: 'the exact centi-degree value the ring sent');
    });

    test('the beat bursts land as rr beats', () async {
      final db = await LocalDb.instance;
      final rows = await db.rawQuery(
          "SELECT COUNT(*) AS n FROM decoded_rr WHERE device_id = '$ringId'");
      expect((rows.first['n'] as num).toInt(), greaterThan(300),
          reason: 'six beats a minute-burst for an hour');
    });
  });
}

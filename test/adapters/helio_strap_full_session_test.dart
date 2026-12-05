// Full end-to-end scripted session for [HelioStrapAdapter]: a FAKE STRAP
// that runs its own real B-163 ECDH + AES side of the Huami2021 handshake
// (not a stub — the same math the adapter runs, mirrored), then answers one
// fetch round (activity) with protocol-correct bytes, every other type with
// "no data". Asserts the adapter actually completes authentication and
// emits a SampleBatch with the expected HR/steps samples decoded from it.
//
// Unlike `colmi_test.dart` (single notify channel per write channel), this
// protocol pushes replies across three different channels — the chunk
// transport's notify (auth), and the fetch channel's control/data chars —
// so the driver loop below routes by the WRITTEN BYTES, not just the write
// channel.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/ble/adapters/adapter.dart';
import 'package:openstrap_edge/ble/adapters/helio_strap.dart';
import 'package:openstrap_edge/ble/adapters/signals.dart';
import 'package:openstrap_edge/data/observation.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:pointycastle/export.dart' show AESEngine, ECBBlockCipher, KeyParameter;

Uint8List _aesEcb(Uint8List key, Uint8List data, bool encrypt) {
  final c = ECBBlockCipher(AESEngine())..init(encrypt, KeyParameter(key));
  final out = Uint8List(data.length);
  for (var i = 0; i < data.length; i += 16) {
    c.processBlock(data, i, out, i);
  }
  return out;
}

Uint8List _aesDecrypt(Uint8List k, Uint8List d) => _aesEcb(k, d, false);

final DateTime _now = DateTime(2026, 10, 4, 12, 0);
final int _nowSec = _now.millisecondsSinceEpoch ~/ 1000;

/// One completed run's events and the link it ran over, for assertions.
Future<({List<BandEvent> events, ReplayBandLink link})> _run({
  Uint8List? authKey,
  int? refuseType,
  bool staleEndBeforeActivity = false,
  bool futureRound = false,
  Map<int, List<int>> extra = const {},
}) async {
  final key = authKey ?? Uint8List.fromList(List.generate(16, (i) => i + 1));
  final link = ReplayBandLink();
  final adapter = HelioStrapAdapter(
    nowSeconds: () => _nowSec,
    authKeyReader: () async => key,
    firstReplyTimeout: const Duration(milliseconds: 200),
    quietTimeout: const Duration(milliseconds: 30),
  );

  // ── the fake strap's own handshake state, computed for real ──
  final deviceKeypair = keypairFrom(
      Uint8List.fromList(List.generate(24, (i) => (i * 7 + 3) % 256)));
  final remoteRandom =
      Uint8List.fromList(List.generate(16, (i) => (i * 11 + 5) % 256));
  final strapDecoder = Huami2021Decoder();
  final strapEncoder = Huami2021Encoder();
  Uint8List? deviceSessionKey;

  // Activity round fixture: two 1-minute records starting at a fixed local
  // time, steps + hr both present on the first, steps-only on the second
  // (hr sentinel) — so the test proves both metrics decode independently.
  final activityRoundStart = futureRound
      // inside the round check's 1 day slack, so the per-sample guards run
      ? _now.add(const Duration(hours: 12))
      : DateTime(_now.year, _now.month, _now.day, 6, 0);
  const activitySteps1 = 20, activityHr1 = 65, activitySteps2 = 10;
  List<int> activityRecord(int steps, int hr) =>
      [0, 0, steps & 0xff, hr & 0xff, 0, 0, 0, 0];
  final activityBytes = <int>[
    ...activityRecord(activitySteps1, activityHr1),
    ...activityRecord(activitySteps2, 0xff), // hr sentinel: dropped
  ];

  /// Builds the strap's reply to one `[0x01, type, ...time8]` start request.
  /// Every type other than activity answers "no data".
  List<int> payloadOf(int type) => type == kHuami2021TypeActivity
      ? activityBytes
      : extra[type] ?? const <int>[];

  List<int> fetchStartReply(int type) {
    final hasData = payloadOf(type).isNotEmpty;
    final expected = type == kHuami2021TypeActivity
        ? activityBytes.length ~/ 8
        : payloadOf(type).length;
    final rs = hasData ? activityRoundStart : DateTime(1970);
    return [
      0x10, 0x01, 0x01, // status ok
      expected & 0xff, (expected >> 8) & 0xff, (expected >> 16) & 0xff,
      (expected >> 24) & 0xff,
      rs.year & 0xff, (rs.year >> 8) & 0xff, rs.month, rs.day, rs.hour,
      rs.minute, rs.second,
    ];
  }

  var currentType = 0;
  final events = <BandEvent>[];
  final done = Completer<void>();
  final sub = adapter.run(link).listen(events.add, onDone: done.complete);

  unawaited(() async {
    var served = 0;
    while (!done.isCompleted) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      while (served < link.writes.length) {
        final (char, value) = link.writes[served++];
        if (char == kHuami2021ChunkWriteChar) {
          final frame = strapDecoder.feed(value, sessionKey: null);
          if (frame == null || frame.endpoint != kHuami2021AuthEndpoint) {
            continue;
          }
          final p = frame.payload;
          if (p.isNotEmpty && p[0] == 0x04) {
            // Step 1: phone's public key. Reply step 2.
            final phonePublicKey = p.sublist(4, 4 + 48);
            final shared = sharedSecret(deviceKeypair.privateKey, phonePublicKey);
            deviceSessionKey = Uint8List(16);
            for (var i = 0; i < 16; i++) {
              deviceSessionKey![i] = shared[i + 8] ^ key[i];
            }
            final step2 = Uint8List.fromList(
                [0x10, 0x04, 0x01, ...remoteRandom, ...deviceKeypair.publicKey]);
            for (final chunk
                in strapEncoder.encode(kHuami2021AuthEndpoint, step2)) {
              link.feed(kHuami2021ChunkNotifyChar, chunk, atSec: _nowSec);
            }
          } else if (p.isNotEmpty && p[0] == 0x05) {
            // Step 4: the phone's proof. Verify both blocks decrypt to the
            // SAME remote-random this strap sent — real crypto, not a stub.
            final authProof = _aesDecrypt(key, p.sublist(1, 17));
            final sessionProof =
                _aesDecrypt(deviceSessionKey!, p.sublist(17, 33));
            expect(authProof, remoteRandom,
                reason: 'proof block 1 must decrypt under the shared auth key');
            expect(sessionProof, remoteRandom,
                reason: 'proof block 2 must decrypt under the derived '
                    'session key — proves the ECDH math matches on both '
                    'sides');
            final step5 = Uint8List.fromList([0x10, 0x05, 0x01]);
            for (final chunk
                in strapEncoder.encode(kHuami2021AuthEndpoint, step5)) {
              link.feed(kHuami2021ChunkNotifyChar, chunk, atSec: _nowSec);
            }
          }
          continue;
        }
        if (char == kHuami2021FetchControlChar) {
          if (value.isNotEmpty && value[0] == 0x01) {
            // Start request: [0x01, type, ...time8].
            final type = currentType = value[1];
            if (staleEndBeforeActivity && type == kHuami2021TypeActivity) {
              // A late round-end reply from the previous round.
              link.feed(kHuami2021FetchControlChar, const [0x10, 0x02, 0x01],
                  atSec: _nowSec);
            }
            final reply = fetchStartReply(type);
            if (type == refuseType) reply[2] = 0x02; // status: refused
            link.feed(kHuami2021FetchControlChar, reply, atSec: _nowSec);
          } else if (value.length == 1 && value[0] == 0x02) {
            // Send-data trigger for the round just started. Only the
            // activity round (the last start reply with real data) ever
            // reaches this — reply with its two packets, then the round end.
            var counter = 0;
            final bytes = payloadOf(currentType);
            final step = currentType == kHuami2021TypeActivity ? 8 : 100;
            for (var o = 0; o < bytes.length; o += step) {
              link.feed(kHuami2021FetchDataChar, [
                counter++ & 0xff,
                ...bytes.sublist(o, o + step > bytes.length ? bytes.length : o + step)
              ], atSec: _nowSec);
            }
            link.feed(kHuami2021FetchControlChar, const [0x10, 0x02, 0x01],
                atSec: _nowSec);
          }
          // `[0x03, 0x09]` (ack-keep) needs no reply.
        }
      }
    }
  }());

  await done.future.timeout(const Duration(seconds: 20));
  await sub.cancel();
  await link.close();
  return (events: events, link: link);
}

List<NeutralSample> _samples(List<BandEvent> e) =>
    [for (final b in e.whereType<SampleBatch>()) ...b.samples];
List<Observation> _rows(List<BandEvent> e) =>
    [for (final v in e.whereType<VendorScalars>()) ...v.rows];

void main() {
  test('declares the signals Helio actually supplies', () {
    expect(kHelioStrapAdapter.signals.keys, [
      InputSignal.hrSparse,
      InputSignal.steps,
      InputSignal.skinTempC,
      InputSignal.deviceStress,
      InputSignal.deviceHrv,
      InputSignal.deviceResp,
      InputSignal.deviceSpo2,
      InputSignal.deviceStages,
      InputSignal.vendorScalars,
    ]);
  });

  test('no auth key in secure storage ends the session with kHelioNoKeyNote',
      () async {
    final link = ReplayBandLink();
    final adapter = HelioStrapAdapter(
        nowSeconds: () => _nowSec, authKeyReader: () async => null);
    final events = await adapter.run(link).toList();
    expect(events, [const BandNote(kHelioNoKeyNote)]);
    expect(link.writes, isEmpty, reason: 'no key ⇒ nothing sent at all');
  });

  test('real B-163/AES handshake completes, then one fetch round decodes '
      'into the expected HR/steps samples', () async {
    final r = await _run();

    expect(r.events.whereType<BandNote>(), isEmpty,
        reason: 'a real handshake success emits no failure note');

    final samples = _samples(r.events);
    expect(samples, hasLength(1), reason: 'the hr-sentinel record yields no hr sample');
    expect(samples.single.anchor, TimeAnchor.measured);
    expect(samples.single.tsEpoch,
        activityRoundStartSec, reason: 'first minute of the round');
    expect(samples.single.hr, 65);

    final rows = _rows(r.events);
    final steps = rows.singleWhere((o) => o.key == 'steps');
    expect(steps.value, 30, reason: '20 + 10 across the two one-minute slots');
    expect(steps.unit, 'steps');
    expect(steps.sourceKind, ObservationSource.vendor);
    expect(steps.attribution, kHelioStrapAttribution);

    // Every reply (handshake chunks and fetch frames) is archived verbatim —
    // asserted directly, not just "some raw bytes exist somewhere": at
    // least one archived frame must contain the chunk-transport marker
    // byte (0x03) that only a handshake chunk carries, since the fetch
    // channel's own frames never do.
    // The fetch starts at a local midnight (two days back), never mid-day:
    // a day the window cut into would replace the whole day's stored total.
    final start = r.link.writes.firstWhere((w) =>
        w.$1 == kHuami2021FetchControlChar &&
        w.$2.length > 1 &&
        w.$2[0] == 0x01 &&
        w.$2[1] == kHuami2021TypeActivity);
    final since = DateTime(2026, 10, 2);
    expect(start.$2, huami2021FetchStartRequest(kHuami2021TypeActivity, since,
        since.timeZoneOffset.inMinutes));

    final raw = [for (final b in r.events.whereType<SampleBatch>()) ...?b.raw];
    expect(raw, isNotEmpty);
    expect(raw.any((f) => f.isNotEmpty && f[0] == 0x03), isTrue,
        reason: 'at least one archived frame must be a handshake chunk, '
            'not only fetch-channel frames');
  });

  test('a refused round is an incomplete sync, not a clean empty one',
      () async {
    final r = await _run(refuseType: kHuami2021TypeStress);
    expect(r.events.whereType<BandNote>().map((n) => n.key),
        contains(kHelioIncompleteNote));
    // What the other rounds fetched is still banked.
    expect(_rows(r.events).where((o) => o.key == 'steps'), isNotEmpty);
  });

  test("a stale end reply before the start reply doesn't end the round",
      () async {
    final r = await _run(staleEndBeforeActivity: true);
    expect(r.events.whereType<BandNote>(), isEmpty);
    expect(_rows(r.events).singleWhere((o) => o.key == 'steps').value, 30);
  });

  test('a strap clock ahead emits nothing future-dated from pai, odi, '
      'workout, spo2 or sleep', () async {
    final past = _nowSec - 3600;
    final ahead = _nowSec + 30 * 86400;
    final midnight = DateTime(2026, 10, 4).millisecondsSinceEpoch ~/ 1000;
    final aheadMidnight = (ahead ~/ 86400 + 1) * 86400;

    List<int> u32(int v) => [v, v >> 8, v >> 16, v >> 24].map((b) => b & 0xff).toList();
    List<int> f32(double v) =>
        (ByteData(4)..setFloat32(0, v, Endian.little)).buffer.asUint8List();
    List<int> varint(int v) {
      final o = <int>[];
      while (v > 0x7f) {
        o.add((v & 0x7f) | 0x80);
        v >>= 7;
      }
      return o..add(v);
    }

    List<int> pai(int sec) =>
        [...u32(sec), ...List.filled(50, 0), ...f32(7), ...f32(9), ...List.filled(40, 0)];
    List<int> odi(int sec) =>
        [...u32(sec), ...u32(3600), ...u32(5), 40, ...List.filled(2896 - 13, 0)];
    List<int> workout(int sec) {
      final a = [0x08, ...varint(sec), 0x18, 1];
      const b = [0x08, 120];
      return [0, 0, 0x12, a.length, ...a, 0x9a, 0x01, b.length, ...b];
    }

    List<int> spo2(int sec, int v, int size) =>
        [...u32(sec), v, ...List.filled(size - 5, 0)];
    List<int> night(int midnightSec) {
      final b = List<int>.filled(594, 0);
      b.setRange(0, 4, u32(midnightSec - 3600));
      b.setRange(4, 8, u32(midnightSec));
      b[8] = 1;
      b[9] = 1;
      // light stage 23:00 (prev day) to 07:00, minutes from midnight - 24h
      b.setRange(0x56, 0x5b, [1380 & 0xff, 1380 >> 8, 1860 & 0xff, 1860 >> 8, 4]);
      b[0x24c] = 480;
      b[0x24d] = 480 >> 8;
      return b;
    }

    final r = await _run(extra: {
      kHuami2021TypePai: [5, ...pai(past), ...pai(ahead)],
      kHuami2021TypeOdiSummary: [...odi(midnight), ...odi(aheadMidnight)],
      kHuami2021TypeWorkout: [...workout(past), ...workout(ahead)],
      kHuami2021TypeSpo2Spot: [2, ...spo2(midnight + 7200, 95, 65), ...spo2(ahead, 80, 65)],
      kHuami2021TypeSpo2Sleep: [2, ...spo2(midnight + 7300, 95, 30), ...spo2(ahead, 80, 30)],
      kHuami2021TypeSleep: [...night(midnight), ...night(aheadMidnight)],
    });

    final rows = _rows(r.events);
    for (final k in [
      'pai_daily',
      'odi_valid_time',
      'workout_sport_type',
      'spo2_avg',
      'sleep_light_min',
    ]) {
      expect(rows.where((o) => o.vendorKey == k), hasLength(1),
          reason: '$k: the past record is kept, the future one is not');
    }
    expect(rows.where((o) => o.at.isAfter(_now)), isEmpty);
    expect(rows.singleWhere((o) => o.vendorKey == 'spo2_avg').value, 95);
    final epochs = r.events.whereType<VendorHypnogram>().expand((h) => h.epochs);
    expect(epochs, isNotEmpty);
    expect(epochs.where((e) => e.endSec > _nowSec + 300), isEmpty);
  });

  test('a round that starts in the future emits no hr, skin temp, steps or stress',
      () async {
    final r = await _run(futureRound: true, extra: {
      kHuami2021TypeTemperature: [0, 0, 0x10, 0x0e, 0, 0, 0, 0],
      kHuami2021TypeStress: [50],
    });
    expect(_rows(r.events).where((o) => o.key == 'steps' || o.vendorKey == 'stress_avg'),
        isEmpty);
    final samples = r.events.whereType<SampleBatch>().expand((b) => b.samples);
    expect(samples.where((s) => s.tsEpoch > _nowSec + 300), isEmpty);
  });
}

final int activityRoundStartSec =
    DateTime(_now.year, _now.month, _now.day, 6, 0).millisecondsSinceEpoch ~/
        1000;

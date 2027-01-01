// The Helio Strap HOST: scripted strap in, database rows out. Same shape as
// `colmi_link_test.dart` — this file pins where each decoded thing LANDS,
// `test/adapters/helio_strap_full_session_test.dart` pins what is decoded
// (and already proves the ECDH/AES handshake math agrees on both sides; this
// file reuses that same real-crypto script, through `HelioStrapLink`'s real
// `BandHost` and real sqlite instead of driving the adapter directly).

import 'dart:io' show File, zlib;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/ble/adapters/helio_strap.dart'
    show kHelioFetchWindow, kHelioSecondHrCursor;
import 'package:openstrap_edge/ble/helio_strap_link.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart' show AESEngine, ECBBlockCipher, KeyParameter;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const String _deviceId = 'helio-0a1b2c3d';
final DateTime _now = DateTime(2026, 10, 4, 12, 0);
int _nowSec() => _now.millisecondsSinceEpoch ~/ 1000;
final Uint8List _authKey =
    Uint8List.fromList(List.generate(16, (i) => i + 1));

Uint8List _aesEcb(Uint8List key, Uint8List data, bool encrypt) {
  final c = ECBBlockCipher(AESEngine())..init(encrypt, KeyParameter(key));
  final out = Uint8List(data.length);
  for (var i = 0; i < data.length; i += 16) {
    c.processBlock(data, i, out, i);
  }
  return out;
}

Uint8List _aesDecrypt(Uint8List k, Uint8List d) => _aesEcb(k, d, false);

final DateTime _activityRoundStart =
    DateTime(_now.year, _now.month, _now.day, 6, 0);
const int _steps1 = 20, _hr1 = 65, _steps2 = 10;
int _hr2 = 0xff;

// Scripted records for the types whose out-of-range bytes are dropped: one
// plausible and one impossible each, at distinct seconds.
List<int> _le32(int v) =>
    [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];
final int _t0 = _now.millisecondsSinceEpoch ~/ 1000 - 7200;
final Map<int, List<List<int>>> _rangeRecords = {
  // hrv: sec u32, pad, value u8 (ms). 40 ok, 252 not.
  kHuami2021TypeHrv: [
    [..._le32(_t0), 0, 40],
    [..._le32(_t0 + 60), 0, 252],
    [..._le32(_t0 + 420), 0, 250], // inclusive limit, kept
    [..._le32(0), 0, 55], // implausible own second, dropped
    [..._le32(0xFFFFFFFE), 0, 66],
  ],
  // respiratory: 8 bytes, value u8 @5 (brpm). 15 ok, 3 and 70 not.
  kHuami2021TypeRespiratoryRate: [
    [..._le32(_t0 + 120), 0, 15, 0, 0],
    [..._le32(_t0 + 180), 0, 3, 0, 0],
    [..._le32(_t0 + 240), 0, 70, 0, 0],
    [..._le32(_t0 + 480), 0, 4, 0, 0], // inclusive limits, kept
    [..._le32(_t0 + 540), 0, 60, 0, 0],
    [..._le32(0), 0, 16, 0, 0], // implausible own second, dropped
    [..._le32(0xFFFFFFFE), 0, 17, 0, 0],
  ],
  // sdnn: 9 bytes, u32 @5 in hundredths of ms. 50.00 ok, 0xFFFFFFFE not.
  kHuami2021TypeHrvSdnn: [
    [..._le32(_t0 + 300), 0, ..._le32(5000)],
    [..._le32(_t0 + 360), 0, 0xfe, 0xff, 0xff, 0xff],
    [..._le32(_t0 + 600), 0, ..._le32(30000)], // 300.00 ms, kept
    [..._le32(0), 0, ..._le32(6000)], // implausible own second, dropped
    [..._le32(0xFFFFFFFE), 0, ..._le32(7000)],
  ],
};

List<int> _activityRecord(int steps, int hr) =>
    [0, 0, steps & 0xff, hr & 0xff, 0, 0, 0, 0];

/// Real B-163/AES handshake, one real activity fetch round, every other
/// type "no data" — the exact script `helio_strap_full_session_test.dart`
/// proves agrees on both sides, restructured for `ingestForTest`'s
/// per-write callback shape (one call per write, return the replies it
/// provokes) instead of a standing event loop.
List<(String, List<int>)> Function(int, String, List<int>) _strapScript({DateTime? activityStart, int? dataType, bool hrvOldHeader = false}) {
  final deviceKeypair = keypairFrom(
      Uint8List.fromList(List.generate(24, (i) => (i * 7 + 3) % 256)));
  final remoteRandom =
      Uint8List.fromList(List.generate(16, (i) => (i * 11 + 5) % 256));
  final strapDecoder = Huami2021Decoder();
  final strapEncoder = Huami2021Encoder();
  Uint8List? deviceSessionKey;
  var curType = 0;
  // bad-date rounds script only the one targeted type
  final bad = activityStart != null || dataType != null;

  List<int> fetchStartReply(int type) {
    curType = type;
    if (hrvOldHeader && type == kHuami2021TypeHrv) {
      final rs = DateTime(1970);
      return [
        0x10, 0x01, 0x01, 6, 0, 0, 0,
        rs.year & 0xff, (rs.year >> 8) & 0xff, rs.month, rs.day, rs.hour,
        rs.minute, rs.second,
      ];
    }
    final range = bad ? null : _rangeRecords[type];
    final hasData = type == (dataType ?? kHuami2021TypeActivity) ||
        (!bad && type == kHuami2021TypeStress) ||
        range != null;
    final expected = !bad && type == kHuami2021TypeStress
        ? 3
        : range != null
        ? range.fold<int>(0, (n, r) => n + r.length)
        : hasData
        ? (_activityRecord(_steps1, _hr1).length +
                _activityRecord(_steps2, 0xff).length) ~/
            8
        : 0;
    final rs = hasData ? (activityStart ?? _activityRoundStart) : DateTime(1970);
    return [
      0x10, 0x01, 0x01,
      expected & 0xff, (expected >> 8) & 0xff, (expected >> 16) & 0xff,
      (expected >> 24) & 0xff,
      rs.year & 0xff, (rs.year >> 8) & 0xff, rs.month, rs.day, rs.hour,
      rs.minute, rs.second,
    ];
  }

  return (index, char, value) {
    final out = <(String, List<int>)>[];
    if (char == kHuami2021ChunkWriteChar) {
      final frame = strapDecoder.feed(value, sessionKey: null);
      if (frame == null || frame.endpoint != kHuami2021AuthEndpoint) {
        return out;
      }
      final payload = frame.payload;
      if (payload.isNotEmpty && payload[0] == 0x04) {
        final phonePublicKey = payload.sublist(4, 4 + 48);
        final shared = sharedSecret(deviceKeypair.privateKey, phonePublicKey);
        deviceSessionKey = Uint8List(16);
        for (var i = 0; i < 16; i++) {
          deviceSessionKey![i] = shared[i + 8] ^ _authKey[i];
        }
        final step2 = Uint8List.fromList(
            [0x10, 0x04, 0x01, ...remoteRandom, ...deviceKeypair.publicKey]);
        for (final chunk in strapEncoder.encode(kHuami2021AuthEndpoint, step2)) {
          out.add((kHuami2021ChunkNotifyChar, chunk));
        }
      } else if (payload.isNotEmpty && payload[0] == 0x05) {
        final authProof = _aesDecrypt(_authKey, payload.sublist(1, 17));
        final sessionProof =
            _aesDecrypt(deviceSessionKey!, payload.sublist(17, 33));
        expect(authProof, remoteRandom,
            reason: 'proof block 1 must decrypt under the shared auth key');
        expect(sessionProof, remoteRandom,
            reason: 'proof block 2 must decrypt under the derived session '
                'key — proves the ECDH math matches on both sides');
        final step5 = Uint8List.fromList([0x10, 0x05, 0x01]);
        for (final chunk in strapEncoder.encode(kHuami2021AuthEndpoint, step5)) {
          out.add((kHuami2021ChunkNotifyChar, chunk));
        }
      }
      return out;
    }
    if (char == kHuami2021FetchControlChar) {
      if (value.isNotEmpty && value[0] == 0x01) {
        out.add((kHuami2021FetchControlChar, fetchStartReply(value[1])));
      } else if (value.length == 1 && value[0] == 0x02 &&
          hrvOldHeader && curType == kHuami2021TypeHrv) {
        final sec = _activityRoundStart.millisecondsSinceEpoch ~/ 1000;
        out.add((kHuami2021FetchDataChar, [
          0, sec & 0xff, (sec >> 8) & 0xff, (sec >> 16) & 0xff,
          (sec >> 24) & 0xff, 0, 50
        ]));
        out.add((kHuami2021FetchControlChar, const [0x10, 0x02, 0x01]));
      } else if (value.length == 1 && value[0] == 0x02) {
        var counter = 0;
        for (final r in !bad && curType == kHuami2021TypeStress
            ? [
                [50, 0xfe, 100]
              ]
            : !bad && _rangeRecords.containsKey(curType)
            ? _rangeRecords[curType]!
            : curType != kHuami2021TypeActivity
                ? <List<int>>[]
                : [
                    _activityRecord(_steps1, _hr1),
                    _activityRecord(_steps2, _hr2),
                  ]) {
          out.add((kHuami2021FetchDataChar, [counter++, ...r]));
        }
        out.add((kHuami2021FetchControlChar, const [0x10, 0x02, 0x01]));
      }
    }
    return out;
  };
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'helio_strap_link_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDown(() async => LocalDb.close());

  Future<void> sync() => HelioStrapLink.instance.ingestForTest(
        _deviceId,
        _strapScript(),
        nowSeconds: _nowSec,
        authKeyReader: () async => _authKey,
      );

  for (final (name, type, start) in [
    ('zeroed activity', kHuami2021TypeActivity, DateTime(0)),
    ('future activity', kHuami2021TypeActivity, DateTime(2099)),
    ('activity just past the 1 day slack', kHuami2021TypeActivity,
        _now.add(const Duration(days: 1, minutes: 1))),
    ('activity just before the 1 day slack under the window',
        kHuami2021TypeActivity,
        DateTime(_now.year, _now.month, _now.day - kHelioFetchWindow.inDays - 1)
            .subtract(const Duration(minutes: 1))),
    ('zeroed temperature', kHuami2021TypeTemperature, DateTime(0)),
    ('zeroed stress', kHuami2021TypeStress, DateTime(0)),
  ]) {
    test('a $name round-start date drops the round and acks it', () async {
      final link = await HelioStrapLink.instance.ingestForTest(
        _deviceId,
        _strapScript(activityStart: start, dataType: type),
        nowSeconds: _nowSec,
        authKeyReader: () async => _authKey,
      );
      final db = await LocalDb.instance;
      expect(await db.query('decoded_onehz'), isEmpty);
      expect(
          await db.query('observation', where: 'key = ?', whereArgs: ['steps']),
          isEmpty);
      expect(HelioStrapLink.instance.lastSyncFailed, isFalse);
      // The dropped round's start frame: a data-bearing start reply
      // (expected count > 0) carrying the bad date's year.
      final archived = (await db.query(LocalDb.rawArchiveTable))
          .map((r) => r['frame'] as List<int>?)
          .whereType<List<int>>()
          .where((f) =>
              f.length >= 9 &&
              f[0] == 0x10 &&
              f[1] == 0x01 &&
              f[3] != 0 &&
              f[7] == (start.year & 0xff) &&
              f[8] == (start.year >> 8 & 0xff));
      expect(archived, isNotEmpty,
          reason: 'the dropped round\'s start frame is archived');
      final fetchWrites = [
        for (final (c, v) in link.writes)
          if (c == kHuami2021FetchControlChar) v
      ];
      expect(fetchWrites.where((v) => v.isNotEmpty && v[0] == 0x01),
          isNotEmpty);
      expect(fetchWrites.where((v) => v.length == 1 && v[0] == 0x02), isEmpty,
          reason: 'send-data is never requested for a dropped round');
      expect(
          fetchWrites
              .where((v) => v.length == kHuami2021FetchAckKeep.length &&
                  v.first == kHuami2021FetchAckKeep.first &&
                  v.last == kHuami2021FetchAckKeep.last)
              .length,
          fetchWrites.where((v) => v.isNotEmpty && v[0] == 0x01).length,
          reason: 'every start, the dropped one included, is acked keep');
    });
  }

  test('a payload-dated type (hrv) with an old header date is still decoded',
      () async {
    await HelioStrapLink.instance.ingestForTest(
      _deviceId,
      _strapScript(hrvOldHeader: true),
      nowSeconds: _nowSec,
      authKeyReader: () async => _authKey,
    );
    final db = await LocalDb.instance;
    final rows = await db.query('decoded_onehz');
    expect(rows.any((r) => r['dev_rmssd_ms'] == 50),
        isTrue,
        reason: 'the hrv record decodes despite a 1970 header date');
  });


  test('HR lands in decoded_onehz under source helio_strap, outside derivation',
      () async {
    await sync();
    final db = await LocalDb.instance;
    final rows = await db.query('decoded_onehz',
        where: 'hr IS NOT NULL', orderBy: 'rec_ts');
    final roundStartSec = _activityRoundStart.millisecondsSinceEpoch ~/ 1000;
    expect(rows.map((r) => (r['rec_ts'], r['hr'])), [
      (roundStartSec, _hr1),
    ], reason: 'the second minute\'s hr=0xff sentinel yields no row');
    for (final r in rows) {
      expect(r['device_id'], _deviceId);
    }
  });

  test('implausible hr bytes are not stored', () async {
    addTearDown(() => _hr2 = 0xff);
    for (final bad in [0x01, 0xfe]) {
      _hr2 = bad;
      await LocalDb.close();
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
      await sync();
      final db = await LocalDb.instance;
      final rows =
          await db.query('decoded_onehz', where: 'hr IS NOT NULL');
      expect(rows.map((r) => r['hr']), [_hr1], reason: 'hr byte $bad');
    }
  });

  test('steps lands as a vendor observation attributed to Amazfit', () async {
    await sync();
    final db = await LocalDb.instance;
    final rows = await db.query('observation',
        where: 'key = ?', whereArgs: ['steps']);
    expect(rows, hasLength(1));
    expect(rows.single['value'], _steps1 + _steps2);
    expect(rows.single['attribution'], 'Amazfit');
    expect(rows.single['source_kind'], 'vendor');
  });

  test('out-of-range stress byte is dropped, not averaged in', () async {
    await sync();
    final db = await LocalDb.instance;
    final rows = await db.query('observation',
        where: 'vendor_key = ?', whereArgs: ['stress_avg']);
    expect(rows, hasLength(1));
    expect(rows.single['value'], 75); // 50 and 100 kept, 0xfe dropped
  });

  test('out-of-range hrv, respiration and sdnn bytes are dropped', () async {
    await sync();
    final db = await LocalDb.instance;
    final rows = await db.query('decoded_onehz');
    expect(
        (rows.map((r) => r['dev_rmssd_ms']).whereType<num>().toList()..sort()),
        [40, 250]);
    expect(
        rows.map((r) => r['dev_resp_brpm']).whereType<num>().toList()..sort(),
        [4, 15, 60]);
    final sdnn = await db.query('observation',
        where: 'vendor_key = ?', whereArgs: ['hrv_sdnn_avg']);
    expect(sdnn, hasLength(1));
    expect(sdnn.single['value'], 175); // 50 and 300 kept
  });

  test('a strap that refuses the key is told apart from one that is silent',
      () async {
    final script = _strapScript();
    final refusals = Huami2021Encoder();
    var writes = 0;
    Future<void> run(
            List<(String, List<int>)> Function(int, String, List<int>) reply) =>
        HelioStrapLink.instance.ingestForTest(_deviceId, reply,
            nowSeconds: _nowSec, authKeyReader: () async => _authKey);

    // The public key exchange goes through, then the proof is refused.
    await run((i, char, value) {
      final out = script(i, char, value);
      if (out.isEmpty) return out;
      if (writes++ == 0) return out;
      return [
        for (final chunk in refusals.encode(kHuami2021AuthEndpoint,
            Uint8List.fromList([0x10, 0x05, 0x25])))
          (kHuami2021ChunkNotifyChar, chunk),
      ];
    });
    expect(HelioStrapLink.instance.lastSyncFailed, isTrue);
    expect(HelioStrapLink.instance.lastSyncKeyRejected, isTrue);

    await run(_strapScript());
    expect(HelioStrapLink.instance.lastSyncKeyRejected, isFalse);
  });

  test('a round that fails after the handshake is unfinished, not unreachable',
      () async {
    Future<void> run(
            List<(String, List<int>)> Function(int, String, List<int>) reply) =>
        HelioStrapLink.instance.ingestForTest(_deviceId, reply,
            nowSeconds: _nowSec, authKeyReader: () async => _authKey);

    final script = _strapScript();
    await run((i, char, value) {
      final out = script(i, char, value);
      // The strap refuses the stress round.
      return char == kHuami2021FetchControlChar &&
              value.length > 1 &&
              value[0] == 0x01 &&
              value[1] == kHuami2021TypeStress
          ? [
              (kHuami2021FetchControlChar, const [0x10, 0x01, 0x02])
            ]
          : out;
    });
    expect(HelioStrapLink.instance.lastSyncUnfinished, isTrue);

    await run(_strapScript());
    expect(HelioStrapLink.instance.lastSyncUnfinished, isFalse);

    // Never answered at all: that one is unreachable.
    await run((_, _, _) => const []);
    expect(HelioStrapLink.instance.lastSyncFailed, isTrue);
    expect(HelioStrapLink.instance.lastSyncUnfinished, isFalse);
  });

  test('the sync button says so for a Helio Strap and a Polar Loop', () {
    final src = File('lib/ui2/profile/devices.dart').readAsStringSync();
    String part(String from, String to) {
      final s = src.substring(src.indexOf(from));
      return s.substring(0, s.indexOf(to));
    }

    for (final (fn, flag) in [
      (part("'helio_strap' => ()", "'thermometer'"), 'lastSyncUnfinished'),
      (part('Future<void> _syncPolarLoop', ';\n'), 'lastSyncHeard'),
    ]) {
      expect(fn, contains(flag));
      expect(fn, contains('devicesOuraCheckpointUnconfirmed'));
    }
  });

  test('no auth key: nothing is written and sync reports failure', () async {
    final ok = await HelioStrapLink.instance.ingestForTest(
      _deviceId,
      (i, c, v) => const [],
      nowSeconds: _nowSec,
      authKeyReader: () async => null,
    ).then((link) => link.writes.isEmpty);
    expect(ok, isTrue);
    final db = await LocalDb.instance;
    expect(await db.query('decoded_onehz'), isEmpty);
    expect(HelioStrapLink.instance.lastSyncFailed, isTrue);
    expect(HelioStrapLink.instance.lastSyncKeyRejected, isFalse);
  });

  test('detailed recording: the strap\'s heart rate of every second, then its '
      'acceleration one mean a second, in runs', () async {
    final base = _strapScript();
    final sec = _nowSec() - 600;
    // Newest type refused, so the packed one is asked for.
    final packed = zlib.encode([..._le32(sec), 3, 0, 61, 0, 63]);
    var type = 0, runs = 0, now = _nowSec();
    final link = await HelioStrapLink.instance.ingestForTest(
      _deviceId,
      (index, char, value) {
        if (char == kHuami2021FetchControlChar) {
          if (value[0] == 0x01) type = value[1];
          if (type == kHuami2021TypeSecondHr && value[0] == 0x01) {
            return [(char, const [0x10, 0x01, 0x03])];
          }
          if (type == kHuami2021TypeSecondHrV2) {
            if (value[0] == 0x01) {
              return [
                (char, [0x10, 0x01, 0x01, 9, 0, 0, 0, 0xEA, 0x07, 10, 4, 0, 0, 0]),
              ];
            }
            if (value.length == 1 && value[0] == 0x02) {
              return [
                (kHuami2021FetchDataChar, [0, ...packed]),
                (char, const [0x10, 0x02, 0x01]),
              ];
            }
          }
        }
        if (char == kHuami2021RawControlChar && value.length == 1 && value[0] == 2) {
          runs++;
          now += 60;
          // Two samples lying flat: 1 g on z.
          return [
            (kHuami2021RawDataChar, const [0, 1, 0, 0, 0, 0, 0x04, 0x10]),
            (kHuami2021RawDataChar, const [0, 2, 0, 0, 0, 0, 0x04, 0x10]),
          ];
        }
        return base(index, char, value);
      },
      nowSeconds: () => now,
      authKeyReader: () async => _authKey,
      detailed: true,
      streamUntilSec: _nowSec() + 180,
    );
    expect(link.writes.where((w) => w.$1 == kHuami2021RawControlChar).last.$2,
        kHuami2021RawStop);
    expect(runs, 3);
    final db = await LocalDb.instance;
    expect([
      for (final r in await db.query('decoded_onehz',
          where: 'rec_ts BETWEEN $sec AND ${sec + 2}', orderBy: 'rec_ts'))
        (r['rec_ts'], r['hr']),
    ], [(sec, 61), (sec + 2, 63)]);
    expect(await LocalDb.getCursor('$kHelioSecondHrCursor:$_deviceId'),
        '${sec + 2}');
    final still = await db.query('decoded_onehz', where: 'az IS NOT NULL');
    expect([for (final r in still) r['az']], [1.0, 1.0, 1.0]);
    expect(
        (await db.query(LocalDb.rawArchiveTable))
            .map((r) => r['frame'] as List<int>?)
            .where((f) => f != null && f.length == 8 && f[0] == 0 && f[7] == 0x10),
        isEmpty,
        reason: 'a live packet is never archived');
  });
}

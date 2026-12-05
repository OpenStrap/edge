// The Helio Strap HOST: scripted strap in, database rows out. Same shape as
// `colmi_link_test.dart` — this file pins where each decoded thing LANDS,
// `test/adapters/helio_strap_full_session_test.dart` pins what is decoded
// (and already proves the ECDH/AES handshake math agrees on both sides; this
// file reuses that same real-crypto script, through `HelioStrapLink`'s real
// `BandHost` and real sqlite instead of driving the adapter directly).

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/ble/adapters/helio_strap.dart'
    show kHelioFetchWindow;
import 'package:openstrap_edge/ble/helio_strap_link.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart'
    show AESEngine, ECBBlockCipher, KeyParameter;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const String _deviceId = 'helio-0a1b2c3d';
final DateTime _now = DateTime(2026, 10, 4, 12, 0);
int _nowSec() => _now.millisecondsSinceEpoch ~/ 1000;
final Uint8List _authKey = Uint8List.fromList(List.generate(16, (i) => i + 1));

Uint8List _aesEcb(Uint8List key, Uint8List data, bool encrypt) {
  final c = ECBBlockCipher(AESEngine())..init(encrypt, KeyParameter(key));
  final out = Uint8List(data.length);
  for (var i = 0; i < data.length; i += 16) {
    c.processBlock(data, i, out, i);
  }
  return out;
}

Uint8List _aesDecrypt(Uint8List k, Uint8List d) => _aesEcb(k, d, false);

final DateTime _activityRoundStart = DateTime(
  _now.year,
  _now.month,
  _now.day,
  6,
  0,
);
const int _steps1 = 20, _hr1 = 65, _steps2 = 10;

// hrv (type 0x04 absolute-6): sec u32 LE @0, value u8 @5. One good record a
// minute before `_now`, one at sec 0, one at 0xFFFFFFFE.
final int _goodHrvSec = _nowSec() - 60;
List<int> _hrvRecord(int sec, int v) => [
  sec & 0xff,
  (sec >> 8) & 0xff,
  (sec >> 16) & 0xff,
  (sec >> 24) & 0xff,
  0,
  v,
];
final List<List<int>> _hrvRecords = [
  _hrvRecord(_goodHrvSec, 42),
  _hrvRecord(0, 55),
  _hrvRecord(0xFFFFFFFE, 66),
];

List<int> _u32le(int v) => [
  v & 0xff,
  (v >> 8) & 0xff,
  (v >> 16) & 0xff,
  (v >> 24) & 0xff,
];
// sdnn (0x4E, 9 bytes): sec @0, u32 raw/100 @5. resp (0x38, 8 bytes): sec @0,
// brpm u8 @5. Same trio each: good, sec 0, 0xFFFFFFFE.
List<int> _sdnnRecord(int sec, int raw) => [..._u32le(sec), 0, ..._u32le(raw)];
List<int> _respRecord(int sec, int v) => [..._u32le(sec), 0, v, 0, 0];
final List<List<int>> _sdnnRecords = [
  _sdnnRecord(_goodHrvSec, 5000),
  _sdnnRecord(0, 6000),
  _sdnnRecord(0xFFFFFFFE, 7000),
];
final List<List<int>> _respRecords = [
  _respRecord(_goodHrvSec, 15),
  _respRecord(0, 16),
  _respRecord(0xFFFFFFFE, 17),
];
List<List<int>>? _extraRecords(int type) => type == kHuami2021TypeHrv
    ? _hrvRecords
    : type == kHuami2021TypeHrvSdnn
    ? _sdnnRecords
    : type == kHuami2021TypeRespiratoryRate
    ? _respRecords
    : null;

List<int> _activityRecord(int steps, int hr) => [
  0,
  0,
  steps & 0xff,
  hr & 0xff,
  0,
  0,
  0,
  0,
];

/// Real B-163/AES handshake, one real activity fetch round, every other
/// type "no data" — the exact script `helio_strap_full_session_test.dart`
/// proves agrees on both sides, restructured for `ingestForTest`'s
/// per-write callback shape (one call per write, return the replies it
/// provokes) instead of a standing event loop.
List<(String, List<int>)> Function(int, String, List<int>) _strapScript({
  DateTime? activityStart,
  int? dataType,
  bool hrvOldHeader = false,
}) {
  final deviceKeypair = keypairFrom(
    Uint8List.fromList(List.generate(24, (i) => (i * 7 + 3) % 256)),
  );
  final remoteRandom = Uint8List.fromList(
    List.generate(16, (i) => (i * 11 + 5) % 256),
  );
  final strapDecoder = Huami2021Decoder();
  final strapEncoder = Huami2021Encoder();
  Uint8List? deviceSessionKey;
  int lastType = 0;

  var fetchType = 0;
  // bad-date rounds script only the one targeted type
  List<List<int>>? extraFor(int t) =>
      activityStart != null || dataType != null ? null : _extraRecords(t);
  List<int> fetchStartReply(int type) {
    fetchType = type;
    if (hrvOldHeader && type == kHuami2021TypeHrv) {
      final rs = DateTime(1970);
      return [
        0x10,
        0x01,
        0x01,
        6,
        0,
        0,
        0,
        rs.year & 0xff,
        (rs.year >> 8) & 0xff,
        rs.month,
        rs.day,
        rs.hour,
        rs.minute,
        rs.second,
      ];
    }
    final extra = extraFor(type);
    final hasData =
        type == (dataType ?? kHuami2021TypeActivity) || extra != null;
    final expected = extra != null
        ? extra.fold<int>(0, (a, r) => a + r.length)
        : hasData
        ? (_activityRecord(_steps1, _hr1).length +
                  _activityRecord(_steps2, 0xff).length) ~/
              8
        : 0;
    final rs = hasData
        ? (activityStart ?? _activityRoundStart)
        : DateTime(1970);
    return [
      0x10,
      0x01,
      0x01,
      expected & 0xff,
      (expected >> 8) & 0xff,
      (expected >> 16) & 0xff,
      (expected >> 24) & 0xff,
      rs.year & 0xff,
      (rs.year >> 8) & 0xff,
      rs.month,
      rs.day,
      rs.hour,
      rs.minute,
      rs.second,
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
        final step2 = Uint8List.fromList([
          0x10,
          0x04,
          0x01,
          ...remoteRandom,
          ...deviceKeypair.publicKey,
        ]);
        for (final chunk in strapEncoder.encode(
          kHuami2021AuthEndpoint,
          step2,
        )) {
          out.add((kHuami2021ChunkNotifyChar, chunk));
        }
      } else if (payload.isNotEmpty && payload[0] == 0x05) {
        final authProof = _aesDecrypt(_authKey, payload.sublist(1, 17));
        final sessionProof = _aesDecrypt(
          deviceSessionKey!,
          payload.sublist(17, 33),
        );
        expect(
          authProof,
          remoteRandom,
          reason: 'proof block 1 must decrypt under the shared auth key',
        );
        expect(
          sessionProof,
          remoteRandom,
          reason:
              'proof block 2 must decrypt under the derived session '
              'key — proves the ECDH math matches on both sides',
        );
        final step5 = Uint8List.fromList([0x10, 0x05, 0x01]);
        for (final chunk in strapEncoder.encode(
          kHuami2021AuthEndpoint,
          step5,
        )) {
          out.add((kHuami2021ChunkNotifyChar, chunk));
        }
      }
      return out;
    }
    if (char == kHuami2021FetchControlChar) {
      if (value.isNotEmpty && value[0] == 0x01) {
        lastType = value[1];
        out.add((kHuami2021FetchControlChar, fetchStartReply(value[1])));
      } else if (value.length == 1 &&
          value[0] == 0x02 &&
          hrvOldHeader &&
          lastType == kHuami2021TypeHrv) {
        final sec = _activityRoundStart.millisecondsSinceEpoch ~/ 1000;
        out.add((
          kHuami2021FetchDataChar,
          [
            0,
            sec & 0xff,
            (sec >> 8) & 0xff,
            (sec >> 16) & 0xff,
            (sec >> 24) & 0xff,
            0,
            50,
          ],
        ));
        out.add((kHuami2021FetchControlChar, const [0x10, 0x02, 0x01]));
      } else if (value.length == 1 && value[0] == 0x02) {
        var counter = 0;
        for (final r
            in extraFor(fetchType) ??
                [
                  _activityRecord(_steps1, _hr1),
                  _activityRecord(_steps2, 0xff),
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

  test(
    'HR lands in decoded_onehz under source helio_strap, outside derivation',
    () async {
      await sync();
      final db = await LocalDb.instance;
      final rows = await db.query(
        'decoded_onehz',
        where: 'hr IS NOT NULL',
        orderBy: 'rec_ts',
      );
      final roundStartSec = _activityRoundStart.millisecondsSinceEpoch ~/ 1000;
      expect(
        rows.map((r) => (r['rec_ts'], r['hr'])),
        [(roundStartSec, _hr1)],
        reason: 'the second minute\'s hr=0xff sentinel yields no row',
      );
      for (final r in rows) {
        expect(r['device_id'], _deviceId);
      }
    },
  );

  test('hrv at an implausible own second is not stored', () async {
    await sync();
    final db = await LocalDb.instance;
    final rows = await db.query(
      'decoded_onehz',
      where: 'dev_rmssd_ms IS NOT NULL',
      orderBy: 'rec_ts',
    );
    expect(rows.map((r) => (r['rec_ts'], r['dev_rmssd_ms'])), [
      (_goodHrvSec, 42.0),
    ]);
  });

  test('resp and sdnn at implausible own seconds are not stored', () async {
    await sync();
    final db = await LocalDb.instance;
    final resp = await db.query(
      'decoded_onehz',
      where: 'dev_resp_brpm IS NOT NULL',
      orderBy: 'rec_ts',
    );
    expect(resp.map((r) => (r['rec_ts'], r['dev_resp_brpm'])), [
      (_goodHrvSec, 15.0),
    ]);
    final sdnn = (await db.query(
      'observation',
    )).where((r) => '${r['key']}${r['vendor_key']}'.contains('hrv_sdnn'));
    expect(sdnn, hasLength(1));
    expect(sdnn.single['value'], 50.0);
  });

  test('steps lands as a vendor observation attributed to Amazfit', () async {
    await sync();
    final db = await LocalDb.instance;
    final rows = await db.query(
      'observation',
      where: 'key = ?',
      whereArgs: ['steps'],
    );
    expect(rows, hasLength(1));
    expect(rows.single['value'], _steps1 + _steps2);
    expect(rows.single['attribution'], 'Amazfit');
    expect(rows.single['source_kind'], 'vendor');
  });

  for (final (name, type, start) in [
    ('zeroed activity', kHuami2021TypeActivity, DateTime(0)),
    ('future activity', kHuami2021TypeActivity, DateTime(2099)),
    (
      'activity just past the 1 day slack',
      kHuami2021TypeActivity,
      _now.add(const Duration(days: 1, minutes: 1)),
    ),
    (
      'activity just before the 1 day slack under the window',
      kHuami2021TypeActivity,
      DateTime(
        _now.year,
        _now.month,
        _now.day - kHelioFetchWindow.inDays - 1,
      ).subtract(const Duration(minutes: 1)),
    ),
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
        isEmpty,
      );
      expect(HelioStrapLink.instance.lastSyncFailed, isFalse);
      // The dropped round's start frame: a data-bearing start reply
      // (expected count > 0) carrying the bad date's year.
      final archived = (await db.query(LocalDb.rawArchiveTable))
          .map((r) => r['frame'] as List<int>?)
          .whereType<List<int>>()
          .where(
            (f) =>
                f.length >= 9 &&
                f[0] == 0x10 &&
                f[1] == 0x01 &&
                f[3] != 0 &&
                f[7] == (start.year & 0xff) &&
                f[8] == (start.year >> 8 & 0xff),
          );
      expect(
        archived,
        isNotEmpty,
        reason: 'the dropped round\'s start frame is archived',
      );
      final fetchWrites = [
        for (final (c, v) in link.writes)
          if (c == kHuami2021FetchControlChar) v,
      ];
      expect(
        fetchWrites.where((v) => v.isNotEmpty && v[0] == 0x01),
        isNotEmpty,
      );
      expect(
        fetchWrites.where((v) => v.length == 1 && v[0] == 0x02),
        isEmpty,
        reason: 'send-data is never requested for a dropped round',
      );
      expect(
        fetchWrites
            .where(
              (v) =>
                  v.length == kHuami2021FetchAckKeep.length &&
                  v.first == kHuami2021FetchAckKeep.first &&
                  v.last == kHuami2021FetchAckKeep.last,
            )
            .length,
        fetchWrites.where((v) => v.isNotEmpty && v[0] == 0x01).length,
        reason: 'every start, the dropped one included, is acked keep',
      );
    });
  }

  test(
    'a payload-dated type (hrv) with an old header date is still decoded',
    () async {
      await HelioStrapLink.instance.ingestForTest(
        _deviceId,
        _strapScript(hrvOldHeader: true),
        nowSeconds: _nowSec,
        authKeyReader: () async => _authKey,
      );
      final db = await LocalDb.instance;
      final rows = await db.query('decoded_onehz');
      expect(
        rows.any((r) => r['dev_rmssd_ms'] == 50),
        isTrue,
        reason: 'the hrv record decodes despite a 1970 header date',
      );
    },
  );

  test('no auth key: nothing is written and sync reports failure', () async {
    final ok = await HelioStrapLink.instance
        .ingestForTest(
          _deviceId,
          (i, c, v) => const [],
          nowSeconds: _nowSec,
          authKeyReader: () async => null,
        )
        .then((link) => link.writes.isEmpty);
    expect(ok, isTrue);
    final db = await LocalDb.instance;
    expect(await db.query('decoded_onehz'), isEmpty);
    expect(HelioStrapLink.instance.lastSyncFailed, isTrue);
  });
}

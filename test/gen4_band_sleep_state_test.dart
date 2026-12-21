// WHOOP 4 band sleep flag: v24 inner[80] bits 4-5 (protocol's
// V24ActivityState) reaches Sample.bandSleepState and the band_sleep_state
// column, with the same 2-bit code gen5 stores (0 wake, 1 still, 2 sleep,
// 3 up). A record without the v24 tail stores no value. This is what lets
// analytics' band_offset end-of-night trim run on a 4.0.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/compute/substrate.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// The v24 record from gen4_skin_temp_cand_test.dart.
const _v24 =
    '2f1805f13ced01c261d2698848805454016202d802f5010000000000609f0fff80de233d'
    '3dda19be5c87a9be7b14803f0020dc463dda19be5c87a9be7b14803f16028402bc028602'
    '5e01000b010c020c0000000000370001510c000000000000';

// Same record, first control word's slot index broken: no v24 tail.
final _noTail = _v24.replaceRange(148, 150, '04');

/// [_v24] with inner[80] bits 4-5 set to [code].
String _withState(int code) {
  final b = proto.hexToBytes(_v24);
  b[80] = (b[80] & ~0x30) | ((code & 3) << 4);
  return [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();
}

Sample _map(String hex) {
  final b = proto.hexToBytes(hex);
  return sampleFromGen4Historical(
    proto.FirmwareAwareR24Decoder().decode(b)!,
    b,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_gen4_band_sleep_state_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('each 2-bit code maps to the same code gen5 stores', () {
    for (final code in [0, 1, 2, 3]) {
      final hex = _withState(code);
      expect(
        proto.parseV24Status(proto.hexToBytes(hex))!.activityState.index,
        code,
      );
      expect(_map(hex).bandSleepState, code);
    }
    expect(
      proto.V24ActivityState.values.map((s) => s.name),
      ['wake', 'still', 'sleep', 'up'],
      reason: 'band_offset.dart reads 1 as still and 2 as sleep',
    );
  });

  test('no v24 tail, no band state', () {
    expect(_map(_noTail).bandSleepState, isNull);
  });

  test('the other gen4 fields are unchanged by the mapping', () {
    final s = _map(_v24);
    final r = proto.FirmwareAwareR24Decoder().decode(proto.hexToBytes(_v24))!;
    expect(s.tsEpoch, r.tsEpoch);
    expect(s.hr, r.hr);
    expect(s.skinTempCand, 350);
    expect(s.tsSubsec, r.tsSubsec);
  });

  test('the live drain sample stores band_sleep_state', () async {
    final db = await LocalDb.instance;
    await db.delete('decoded_onehz');
    final hex = _withState(2);
    final s = _map(hex);
    await LocalDb.insertRecord(
      RawRecord(
        counter: 1,
        packetType: 0x2f,
        hex: hex,
        capturedAt: s.tsEpoch * 1000,
        recTs: s.tsEpoch,
      ),
      s,
    );
    final rows = await db.query('decoded_onehz');
    expect(rows.single['band_sleep_state'], 2);
  });

  test('a raw replay with no pre-decoded sample stores it too', () async {
    // insertRecord with no sample decodes the hex itself
    // (LocalDb._decodeOneHzSample), the seam the mid-ladder backfill, the
    // archive redrive and raw-hex imports share.
    final db = await LocalDb.instance;
    await db.delete('decoded_onehz');
    for (final (i, hex) in [_withState(1), _noTail].indexed) {
      final b = proto.hexToBytes(hex);
      final ts = proto.FirmwareAwareR24Decoder().decode(b)!.tsEpoch + i;
      await LocalDb.insertRecord(
        RawRecord(
          counter: i + 1,
          packetType: 0x2f,
          hex: hex,
          capturedAt: ts * 1000,
          recTs: ts,
        ),
        null,
      );
    }
    final rows = await db.query('decoded_onehz', orderBy: 'rec_ts');
    expect(rows.map((r) => r['band_sleep_state']), anyElement(1));
    expect(rows.where((r) => r['band_sleep_state'] == null), isNotEmpty,
        reason: 'a record without the v24 tail stores no value');
  });

  test('the raw-hex substrate carries it, -1 where absent', () {
    final sub = decodeSubstrate([_withState(2)]);
    expect(sub.bandSleepState, [2]);
    expect(decodeSubstrate([_noTail]).bandSleepState, [-1]);
  });
}

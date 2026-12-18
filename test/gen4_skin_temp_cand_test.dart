// WHOOP 4 skin temperature comes from the v24 u16@72 (a relative temperature
// candidate), never from u16@68. A record or stored second without @72 reads
// absent, it never falls back to @68.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/substrate.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// One v24 record: u16@72 = 0x015e = 350, u16@68 is a different, big count.
const _v24 =
    '2f1805f13ced01c261d2698848805454016202d802f5010000000000609f0fff80de233d'
    '3dda19be5c87a9be7b14803f0020dc463dda19be5c87a9be7b14803f16028402bc028602'
    '5e01000b010c020c0000000000370001510c000000000000';

// Same record, first control word's slot index broken (4, not 0): the v24 tail
// does not parse, the rest of the record still decodes.
final _noTail = _v24.replaceRange(148, 150, '04');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_gen4_skin_temp_cand_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('the fixture: @72 is 350, @68 is something else', () {
    final b = proto.hexToBytes(_v24);
    expect(proto.parseV24Status(b)!.temperatureCandidateRaw, 350);
    final r = proto.FirmwareAwareR24Decoder().decode(b)!;
    // ignore: deprecated_member_use
    expect(r.skinTempRaw, isNot(350));
    expect(proto.parseV24Status(proto.hexToBytes(_noTail)), isNull);
    expect(proto.FirmwareAwareR24Decoder().decode(proto.hexToBytes(_noTail)),
        isNotNull);
  });

  test('decodeSubstrate reads @72, and absent when the tail is missing', () {
    expect(decodeSubstrate([_v24]).skinTemp, [350]);
    expect(decodeSubstrate([_noTail]).skinTemp, [0],
        reason: 'no @72 means no reading, never the @68 count');
  });

  test('the db seam stores @72 in skin_temp_cand and leaves @68 alone',
      () async {
    final db = await LocalDb.instance;
    await db.delete('decoded_onehz');
    final good = proto.FirmwareAwareR24Decoder()
        .decode(proto.hexToBytes(_v24))!;
    await LocalDb.insertRecord(RawRecord(
      counter: 1,
      packetType: 0x2f,
      hex: _v24,
      capturedAt: good.tsEpoch * 1000,
      recTs: good.tsEpoch,
    ), null);
    var rows = await db.query('decoded_onehz');
    expect(rows.single['skin_temp_cand'], 350);
    // ignore: deprecated_member_use
    expect(rows.single['skin_temp_raw'], good.skinTempRaw);

    await db.delete('decoded_onehz');
    await LocalDb.insertRecord(RawRecord(
      counter: 2,
      packetType: 0x2f,
      hex: _noTail,
      capturedAt: good.tsEpoch * 1000,
      recTs: good.tsEpoch,
    ), null);
    rows = await db.query('decoded_onehz');
    expect(rows.single['skin_temp_cand'], isNull);
  });

  test('nights stored before the cutover stay out of the gen4 temperature baseline',
      () async {
    final db = await LocalDb.instance;
    await db.delete('day_result');
    await db.delete('metric_series');
    await db.delete('metric_series_version');
    Future<void> night(String d, int v, double t) => LocalDb.putDayResult(
          dayId: d,
          algoVersion: v,
          payloadJson: '{"date":"$d"}',
          windowJson: '{}',
          finalized: true,
          deviceFamily: 'gen4',
          series: {'skin_temp_adc': t},
        );
    await night('2026-11-01', kGen4TempCutover - 1, 700);
    await night('2026-11-02', kGen4TempCutover - 1, 710);
    await night('2026-11-03', kGen4TempCutover, 340);
    await night('2026-11-04', kGen4TempCutover, 342);
    // A restored value with no version stamp cannot be told from an @68 night.
    await db.insert('metric_series',
        {'date': '2026-11-05', 'key': 'skin_temp_adc', 'value': 341.0});
    expect(kAlgoVersion, greaterThanOrEqualTo(kGen4TempCutover));
    expect(await debugBaselineWindow('skin_temp_adc'), [340, 342]);
  });

  test('pre-cutover gen4 nights drop skin_temp_adc and skin_temp_z from cross-day',
      () {
    Map<String, dynamic>? rec(int v, String? family) => debugCrossDayRecord(
          {'day_id': '2026-11-01', 'algo_version': v},
          {
            'device_family': family,
            'scalars': {'skin_temp_adc': 700.0, 'skin_temp_z': 1.5},
          },
        );
    for (final f in ['gen4', null]) {
      final old = rec(kGen4TempCutover - 1, f)!;
      expect(old['skin_temp_adc'], isNull);
      expect(old['skin_temp_z'], isNull);
    }
    expect(rec(kGen4TempCutover, 'gen4')!['skin_temp_adc'], 700.0);
    expect(rec(kGen4TempCutover, 'gen4')!['skin_temp_z'], 1.5);
    expect(rec(kGen4TempCutover - 1, 'gen5')!['skin_temp_adc'], 700.0);
  });

  test('cross-day record carries whether readiness used the temperature driver',
      () {
    bool? used(Object? clinical) => debugCrossDayRecord(
          {'day_id': '2026-11-01', 'algo_version': kAlgoVersion},
          {
            'device_family': 'gen4',
            'scalars': {'skin_temp_adc': 340.0, 'skin_temp_z': 1.5},
            'clinical': ?clinical,
          },
        )!['skin_temp_in_readiness'] as bool?;
    Map<String, dynamic> composite(List<String> inputs, {bool present = true}) => {
          'readiness_composite': {
            'value': present ? {'score': 60.0} : '—',
            'inputs_used': inputs,
          },
        };
    expect(used(composite(['HRV', 'RR', 'temp'])), isTrue);
    expect(used(composite(['HRV', 'RR'])), isFalse);
    // An absent composite can list temp among its inputs but produced no score.
    expect(used(composite(['temp'], present: false)), isFalse);
    expect(used(null), isNull);
    expect(used({'readiness_composite': {'value': '—'}}), isNull);
  });
}

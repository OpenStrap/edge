import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// Spec Data boundaries: the reusable primary slot is not a physical identity.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'battery_evidence_hardening.db';
    final db = await LocalDb.instance;
    await db.delete('band_battery');
  });
  tearDown(LocalDb.close);

  Future<void> put(int ts, {String? band, String? firmware}) =>
      LocalDb.insertBandBatterySample(
        ts: ts, deviceId: LocalDb.kPrimaryDeviceId, batteryPct: 67,
        charging: false, source: 'device', physicalBandId: band,
        firmwareVersion: firmware, firmwareObservedAt: firmware == null ? null : 100,
        timestampDomain: 'phone_utc',
      );

  // why: writer must persist evidence rather than silently accepting and discarding it.
  // catches: dropping optional provenance before the existing battery insert.
  test('writer preserves observation evidence across close and reopen', () async {
    await put(201, band: 'BANDA17', firmware: '50.1.3');
    await LocalDb.close();
    final row = (await LocalDb.recentBandBatterySamples()).single;
    expect(row['battery_pct'], 67);
    expect({for (final k in ['physical_band_id', 'firmware_version',
      'firmware_observed_at', 'timestamp_domain']) k: row[k]}, {
      'physical_band_id': 'BANDA17', 'firmware_version': '50.1.3',
      'firmware_observed_at': 100, 'timestamp_domain': 'phone_utc',
    });
  });

  // why: primary-slot reuse must not join two bands or adopt legacy observations.
  // catches: filtering by device_id alone or attaching current identity on read.
  test('selected band and interval exclude another band and legacy slot data', () async {
    await put(110); // older, untagged primary-slot data
    await put(210, band: 'BANDA17', firmware: '50.1.3');
    await put(310, band: 'BANDB29', firmware: '50.2.4');
    await put(410, band: 'BANDA17', firmware: '50.1.3');
    expect(await LocalDb.recentBandBatterySamples(), hasLength(4));
    final selected = await LocalDb.recentBandBatterySamples(
      physicalBandId: 'BANDA17', fromTs: 200, toTs: 400);
    expect(selected.map((r) => r['ts']).toList(), [210]);
  });

  // why: extra test prevents a busy second band from exhausting the limit before the selected band is filtered.
  test('physical band and interval are SQL filters before limit', () async {
    await put(201,band:'BANDA17');
    for(var ts=220;ts<230;ts++) { await put(ts,band:'BANDB29'); }
    final rows = await LocalDb.recentBandBatterySamples(physicalBandId:'BANDA17',fromTs:200,toTs:250,limit:1);
    expect(rows,hasLength(1)); expect(rows.single['ts'],201);
    expect(await LocalDb.recentBandBatterySamples(limit:1),isNotEmpty);
  });

  // why: old mixed-band samples remain inspectable without being relabelled.
  // catches: hiding legacy evidence or treating every primary row as unattributed.
  test('unattributed history remains separate from identified data', () async {
    await put(110);
    await put(210, band: 'BANDA17', firmware: '50.1.3');
    expect(await LocalDb.recentBandBatterySamples(), hasLength(2));
    final legacy = await LocalDb.recentBandBatterySamples(unattributedOnly: true);
    expect(legacy.map((r) => r['ts']).toList(), [110]);
    expect(legacy.single['physical_band_id'], isNull);
  });

  // why: firmware first seen on reconnect cannot identify earlier buffered events.
  // catches: backdating remembered firmware across the reconnect knowledge boundary.
  test('connection firmware applies at knowledge boundary but never before it', () {
    Map<String, Object?> at(int ts) => batteryEvidenceAt(
      serial: 'BANDA17', connectionSerial: 'BANDA17', firmware: '50.1.3',
      firmwareObservedAt: 200, sampleTs: ts);
    expect(at(200), {'physical_band_id': 'BANDA17', 'firmware_version': '50.1.3'});
    expect(at(199), {'physical_band_id': 'BANDA17', 'firmware_version': null});
  });

  // why: adversarial identity inputs must abstain, with a valid paired positive control.
  // catches: accepting zero, whitespace or another connection's serial as identity.
  test('holdout invalid and mismatched serials never become physical identity', () {
    Map<String, Object?> at(String? serial, String? paired) => batteryEvidenceAt(
      serial: serial, connectionSerial: paired, firmware: '50.1.3',
      firmwareObservedAt: 100, sampleTs: 200);
    expect(at('BANDA17', 'BANDA17')['physical_band_id'], 'BANDA17');
    for (final pair in <(String?, String?)>[
      (null, 'BANDA17'), ('', ''), ('   ', '   '), ('00000000', '00000000'),
      ('BANDA17', 'BANDB29'), ('BANDA17', null),
    ]) {
      expect(at(pair.$1, pair.$2),
        {'physical_band_id': null, 'firmware_version': null}, reason: '$pair');
    }
  });

  // why: gen4 or an install-wide remembered version is not a current observation.
  // catches: using firmware without a connection-time observation witness.
  test('holdout known band can still have unknown observation-time firmware', () {
    Map<String, Object?> at(String? firmware, int? knownAt) => batteryEvidenceAt(
      serial: 'BANDA17', connectionSerial: 'BANDA17', firmware: firmware,
      firmwareObservedAt: knownAt, sampleTs: 200);
    expect(at('50.1.3', 100)['firmware_version'], '50.1.3');
    expect(at('50.1.3', null),
      {'physical_band_id': 'BANDA17', 'firmware_version': null});
    expect(at(null, 100),
      {'physical_band_id': 'BANDA17', 'firmware_version': null});
  });
}

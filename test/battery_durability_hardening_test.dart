import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  final String root;
  _Paths(this.root);
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

const _cols = [
  'resolution_pct',
  'physical_band_id',
  'firmware_version',
  'firmware_observed_at',
  'timestamp_domain',
];
const _legacy = {
  'device_id': 'primary',
  'ts': 1797184800,
  'battery_pct': 61.5,
  'charging': 0,
  'wrist_on': 1,
  'millivolts': 4013,
  'charge_units': 1197,
  'source': 'band_event',
};
const _prov = {
  'resolution_pct': 0.1,
  'physical_band_id': 'W5AB12CD34',
  'firmware_version': '50.40.1',
  'firmware_observed_at': 1797184700,
  'timestamp_domain': 'phone_utc',
};
final _nullCols = {for (final k in _cols) k: null};

Map<String, Object?> _pick(Map<String, Object?> r, Iterable<String> ks) => {
  for (final k in ks) k: r[k],
};

Future<void> _put(int ts, {String? band, String? fw}) =>
    LocalDb.insertBandBatterySample(
      ts: ts,
      deviceId: LocalDb.kPrimaryDeviceId,
      batteryPct: 67,
      charging: false,
      source: 'device',
      physicalBandId: band,
      firmwareVersion: fw,
      firmwareObservedAt: fw == null ? null : 100,
      timestampDomain: 'phone_utc',
    );

Future<void> _seedDb(
  String dbPath,
  Map<String, Object?> row, {
  int version = 1,
  bool prov = false,
}) async {
  final db = await databaseFactory.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(
      version: version,
      onCreate: (db, _) async {
        await db.execute(
          '''CREATE TABLE band_battery (
 device_id TEXT NOT NULL DEFAULT 'primary', ts INTEGER NOT NULL,
 battery_pct REAL, charging INTEGER, wrist_on INTEGER, millivolts INTEGER,
 charge_units INTEGER, source TEXT NOT NULL, PRIMARY KEY(device_id,ts,source))''',
        );
        if (prov) {
          for (final c in _cols) {
            final t = c == 'firmware_observed_at' ? 'INTEGER' : 'TEXT';
            await db.execute('ALTER TABLE band_battery ADD COLUMN $c $t');
          }
        }
        await db.insert('band_battery', row);
      },
    ),
  );
  await db.close();
}

void main() {
  late Directory tmp;
  late String path;
  late PathProviderPlatform previous;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    await LocalDb.close();
    tmp = await Directory.systemTemp.createTemp('battery-durable-');
    previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(tmp.path);
    path = LocalDb.dbName = p.join(tmp.path, 'live.db');
  });
  tearDown(() async {
    await LocalDb.close();
    PathProviderPlatform.instance = previous;
    await tmp.delete(recursive: true);
  });

  // why: writer must persist evidence across reopen, filter selected/unattributed bands in SQL before limit.
  // catches: dropping provenance, filtering by device_id alone, relabelling legacy rows, or post-limit filtering.
  test(
    'writer preserves provenance and SQL band/range/unattributed filters run before limit',
    () async {
      await _put(201, band: 'BANDA17', fw: '50.1.3');
      await LocalDb.close();
      final saved = (await LocalDb.recentBandBatterySamples()).single;
      expect(saved['battery_pct'], 67);
      expect(_pick(saved, _cols), {
        'resolution_pct': null,
        'physical_band_id': 'BANDA17',
        'firmware_version': '50.1.3',
        'firmware_observed_at': 100,
        'timestamp_domain': 'phone_utc',
      });
      await _put(110); // older, untagged primary-slot data
      await _put(310, band: 'BANDB29', fw: '50.2.4');
      await _put(410, band: 'BANDA17', fw: '50.1.3');
      expect(await LocalDb.recentBandBatterySamples(), hasLength(4));
      final sel = await LocalDb.recentBandBatterySamples(
        physicalBandId: 'BANDA17',
        fromTs: 200,
        toTs: 400,
      );
      expect(sel.map((r) => r['ts']), [201]);
      final leg = await LocalDb.recentBandBatterySamples(
        unattributedOnly: true,
      );
      expect(leg.map((r) => (r['ts'], r['physical_band_id'])), [(110, null)]);
      for (var ts = 220; ts < 230; ts++) {
        await _put(ts, band: 'BANDB29');
      }
      final lim = await LocalDb.recentBandBatterySamples(
        physicalBandId: 'BANDA17',
        fromTs: 200,
        toTs: 250,
        limit: 1,
      );
      expect(lim.map((r) => r['ts']), [201]);
      expect(await LocalDb.recentBandBatterySamples(limit: 1), isNotEmpty);
    },
  );

  // why: connection-scoped identity rejects invalid/mismatched serials and firmware never backdates before observation.
  // catches: accepting zero/whitespace/other-connection serials or backdating remembered firmware across reconnect.
  test(
    'holdout batteryEvidenceAt enforces serial validity, pairing match, and knowledge boundary',
    () {
      for (final (s, conn, fw, knownAt, ts, expBand, expFw) in const [
        ('BANDA17', 'BANDA17', '50.1.3', 200, 200, 'BANDA17', '50.1.3'),
        ('BANDA17', 'BANDA17', '50.1.3', 200, 199, 'BANDA17', null),
        ('BANDA17', 'BANDA17', '50.1.3', null, 200, 'BANDA17', null),
        ('BANDA17', 'BANDA17', null, 100, 200, 'BANDA17', null),
        (null, 'BANDA17', '50.1.3', 100, 200, null, null),
        ('', '', '50.1.3', 100, 200, null, null),
        ('   ', '   ', '50.1.3', 100, 200, null, null),
        ('00000000', '00000000', '50.1.3', 100, 200, null, null),
        ('BANDA17', 'BANDB29', '50.1.3', 100, 200, null, null),
        ('BANDA17', null, '50.1.3', 100, 200, null, null),
      ]) {
        expect(
          batteryEvidenceAt(
            serial: s,
            connectionSerial: conn,
            firmware: fw,
            firmwareObservedAt: knownAt,
            sampleTs: ts,
          ),
          {'physical_band_id': expBand, 'firmware_version': expFw},
          reason: '$s/$conn/$fw/$knownAt/$ts',
        );
      }
    },
  );

  // why: extra test protects installed data from irreversible relabelling or missing-column migration failures.
  // catches: fresh-create-only provenance, NOT NULL defaults, or non-idempotent repair.
  test(
    'literal v65 legacy database upgrades and repeated repair preserves unknowns',
    () async {
      await _seedDb(path, _legacy, version: 65);
      for (var reopen = 0; reopen < 3; reopen++) {
        final db = await LocalDb.instance;
        final row = (await db.query('band_battery')).single;
        expect(_pick(row, _legacy.keys), _legacy);
        final info = await db.rawQuery('PRAGMA table_info(band_battery)');
        expect(info.map((r) => r['name']), containsAll(_cols));
        for (final k in _cols) {
          final col = info.singleWhere((r) => r['name'] == k);
          expect((col['notnull'], col['dflt_value'], row[k]), (0, null, null));
        }
        await LocalDb.close();
      }
    },
  );

  // why: equal readings with different stored gauge steps remain distinct evidence.
  // catches: omitting resolution from the immutable observation merge payload.
  test('storage merge retains readings differing only in resolution', () async {
    for (final step in [0.1, 1.0, 0.1, 1.0]) {
      await LocalDb.insertBandBatterySample(ts: 1797184800,
        deviceId: LocalDb.kPrimaryDeviceId, batteryPct: 61.5,
        source: 'accepted_poll', resolutionPct: step);
    }
    final rows = await LocalDb.recentBandBatterySamples();
    expect(rows, hasLength(2));
    expect(rows.map((r) => r['resolution_pct']), containsAll([0.1, 1.0]));
  });

  // why: extra test prevents backup/export silently discarding evidence; literal values anchor both mating parts.
  // catches: copy allowlists dropping columns or day export using a different schema.
  test(
    'real full and day exports and imports preserve explicit evidence and legacy nulls',
    () async {
      final db = await LocalDb.instance;
      // Assert schema first so a missing schema is an assertion red, not SQL setup failure.
      final info = await db.rawQuery('PRAGMA table_info(band_battery)');
      expect(info.map((r) => r['name']), containsAll(_cols));
      await db.insert('band_battery', _legacy);
      final tagged = {..._legacy, 'ts': 1797184900, ..._prov};
      await db.insert('band_battery', tagged);
      for (final kind in ['full', 'day']) {
        final copy = kind == 'full'
            ? await LocalDb.exportCopy(includePrefs: false)
            : await LocalDb.exportDaysDb({'2026-12-13'});
        final exported = await databaseFactory.openDatabase(copy);
        final rows = await exported.query('band_battery', orderBy: 'ts ASC');
        expect(rows, hasLength(2), reason: kind);
        expect(_pick(rows.last, tagged.keys), tagged, reason: kind);
        expect(_pick(rows.first, _cols), _nullCols);
        await exported.close();
        await db.delete('band_battery');
        await LocalDb.importFromDbFile(copy);
        expect(
          await db.query('band_battery', orderBy: 'ts ASC'),
          rows,
          reason: kind,
        );
      }
      final oldPath = p.join(tmp.path, 'old-backup.db');
      await _seedDb(oldPath, {..._legacy, 'ts': 1797185000});
      await LocalDb.importFromDbFile(oldPath);
      final older = (await db.query(
        'band_battery',
        where: 'ts = ?',
        whereArgs: [1797185000],
      )).single;
      expect(older['battery_pct'], 61.5);
      expect(_pick(older, _cols), _nullCols);
    },
  );

  // why: SQL numeric CAST must not turn malformed imported evidence into 0%.
  // catches: unconditional CAST of band_battery payloads on bulk restore.
  test('restore preserves malformed battery evidence without inventing zero', () async {
    final importPath = p.join(tmp.path, 'malformed-battery.db');
    await _seedDb(importPath, {..._legacy, 'battery_pct': 'unparseable'});
    final imported = await databaseFactory.openDatabase(importPath);
    await imported.insert('band_battery', {
      ..._legacy, 'ts': (_legacy['ts'] as int) + 1, 'battery_pct': '0x14',
    });
    await imported.close();
    await LocalDb.importFromDbFile(importPath);
    final db = await LocalDb.instance;
    final rows = await db.query('band_battery', orderBy: 'ts ASC');
    expect(rows, hasLength(2));
    expect(rows.map((row) => row['battery_pct']), ['unparseable', '0x14']);
  });

  // why: R1 guards irreversible loss on actual import when two physical bands reuse the same slot/time/source.
  test(
    'normal writes and actual repeated imports retain colliding bands and legacy evidence',
    () async {
      final db = await LocalDb.instance;
      await db.insert('band_battery', _legacy);
      await LocalDb.insertBandBatterySample(
        ts: _legacy['ts'] as int,
        deviceId: 'primary',
        batteryPct: 67,
        charging: false,
        source: 'band_event',
        physicalBandId: 'BANDA17',
        firmwareVersion: '50.1.3',
        firmwareObservedAt: 1797184700,
        timestampDomain: 'phone_utc',
      );
      expect(await db.query('band_battery'), hasLength(2));
      final importPath = p.join(tmp.path, 'other-band.db');
      await _seedDb(importPath, {
        ..._legacy,
        ..._prov,
        'physical_band_id': 'BANDB29',
        'firmware_version': '50.1.3',
        'battery_pct': 67.0,
        'wrist_on': null,
        'millivolts': null,
        'charge_units': null,
      }, prov: true);
      // why: a precision-only collision must survive, and an imported suffix
      // already held under the plain key must not duplicate on either pass.
      // catches: bulk-copying suffixes or merging only different percentages.
      final imported = await databaseFactory.openDatabase(importPath);
      await imported.execute('ALTER TABLE band_battery ADD COLUMN source_origin TEXT');
      final plain = {..._legacy, ..._prov, 'ts': 1797184801};
      await db.insert('band_battery', plain);
      await imported.insert('band_battery', {...plain, 'resolution_pct': 1.0});
      await imported.insert('band_battery', {
        ...plain, 'source': 'band_event#imported', 'source_origin': 'band_event',
      });
      await imported.close();
      // Destination deliberately remains populated on both imports.
      for (var pass = 0; pass < 2; pass++) {
        await LocalDb.importFromDbFile(importPath);
        expect(await db.query('band_battery'), hasLength(5), reason: 'pass $pass');
      }
      final rows = await LocalDb.recentBandBatterySamples(toTs: _legacy['ts'] as int);
      expect(rows, hasLength(3));
      final byBand = {for (final r in rows) r['physical_band_id']: r};
      expect(byBand.keys.toSet(), {null, 'BANDA17', 'BANDB29'});
      expect(
        (byBand['BANDA17']!['battery_pct'], byBand['BANDB29']!['battery_pct']),
        (67.0, 67.0),
      );
      expect(_pick(byBand[null]!, _legacy.keys), _legacy);
      expect(rows.map((r) => r['source']).toSet(), {'band_event'});
      for (final band in ['BANDA17', 'BANDB29']) {
        expect(
          await LocalDb.recentBandBatterySamples(physicalBandId: band, toTs: _legacy['ts'] as int),
          hasLength(1),
        );
      }
    },
  );

  // why: S11 restore key, insert and merge comparison must apply the same column affinity.
  // catches: CAST(s.ts AS INTEGER) turning '1.7e9' into 1 so INSERT OR REPLACE overwrites 1700000000.
  test(
    'restore with untyped scientific-text ts preserves existing row and is idempotent',
    () async {
      final db = await LocalDb.instance;
      await db.insert('band_battery', {
        'device_id': LocalDb.kPrimaryDeviceId,
        'ts': 1700000000,
        'battery_pct': 72.0,
        'charging': 0,
        'source': 'accepted_event',
      });
      final importPath = p.join(tmp.path, 'untyped-ts-backup.db');
      final src = await databaseFactory.openDatabase(
        importPath,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (srcDb, _) async {
            await srcDb.execute(
              'CREATE TABLE band_battery '
              '(device_id TEXT, ts, source TEXT, battery_pct REAL, charging INTEGER)',
            );
            await srcDb.insert('band_battery', {
              'device_id': LocalDb.kPrimaryDeviceId,
              'ts': '1.7e9',
              'source': 'accepted_event',
              'battery_pct': 15.0,
              'charging': 0,
            });
          },
        ),
      );
      await src.close();

      await LocalDb.importFromDbFile(importPath);
      final afterFirst = await db.query('band_battery', orderBy: 'source ASC');
      final primary = afterFirst.singleWhere(
        (r) => r['source'] == 'accepted_event',
      );
      expect(primary['ts'], 1700000000);
      expect(primary['battery_pct'], 72.0);
      expect(afterFirst, hasLength(2));
      expect(
        afterFirst.map((r) => r['battery_pct']),
        containsAll([72.0, 15.0]),
      );

      await LocalDb.importFromDbFile(importPath);
      expect(await db.query('band_battery'), hasLength(2));
    },
  );
}

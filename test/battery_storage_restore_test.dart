// Property tests and named examples for band_battery storage, migration,
// export/import, and restore merge semantics.
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';
import 'package:openstrap_edge/ui2/profile/battery_usage.dart'
    show readBatteryUsage;
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/battery_test_support.dart';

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
            await db.execute(
              'ALTER TABLE band_battery ADD COLUMN $c ${c == 'firmware_observed_at' ? 'INTEGER' : 'TEXT'}',
            );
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
    tmp = await Directory.systemTemp.createTemp('battery-storage-');
    previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = TempPaths(tmp.path);
    path = LocalDb.dbName = p.join(tmp.path, 'live.db');
  });
  tearDown(() async {
    await LocalDb.close();
    PathProviderPlatform.instance = previous;
    await tmp.delete(recursive: true);
  });

  // why: batteryEvidenceAt enforces serial validity, connection match, and
  // firmware knowledge boundary for any combination of inputs.
  // catches: accepting zero/whitespace/other-connection serials or backdating
  //          remembered firmware across reconnect.
  test(
    'property: batteryEvidenceAt enforces serial validity and knowledge boundary',
    () {
      const seed = 20261216;
      final rng = Random(seed);
      const serials = [
        null,
        '',
        '   ',
        '00000000',
        'W5-BAD',
        'BANDA17',
        'BANDB29',
      ];
      const fws = [null, '50.1.3', '50.2.4'];
      const valid = {'BANDA17', 'BANDB29'};
      for (var i = 0; i < 200; i++) {
        final s = serials[rng.nextInt(serials.length)];
        final conn = rng.nextBool() ? s : serials[rng.nextInt(serials.length)];
        final fw = fws[rng.nextInt(fws.length)];
        final knownAt = rng.nextInt(4) == 0 ? null : 100 + rng.nextInt(200);
        final ts = knownAt == null ? 200 : knownAt + rng.nextInt(5) - 2;
        final expBand = s != null && s == conn && valid.contains(s) ? s : null;
        final expFw = expBand != null && knownAt != null && ts >= knownAt
            ? fw
            : null;
        expect(
          batteryEvidenceAt(
            serial: s,
            connectionSerial: conn,
            firmware: fw,
            firmwareObservedAt: knownAt,
            sampleTs: ts,
          ),
          {'physical_band_id': expBand, 'firmware_version': expFw},
          reason:
              'seed=$seed case=$i s=$s conn=$conn fw=$fw knownAt=$knownAt ts=$ts',
        );
      }
    },
  );

  // why: SQL band, unattributed, and time-range filters must run before LIMIT
  // and preserve all provenance columns across DB reopen.
  // catches: dropping provenance, filtering by device_id alone, relabelling
  //          legacy rows, or post-limit filtering.
  test(
    'property: recentBandBatterySamples SQL filters match reference before limit',
    () async {
      const seed = 9001;
      final rng = Random(seed);
      const bands = [null, 'BANDA17', 'BANDB29'];
      final inserted = <({int ts, String? band, String? fw, double? step})>[];
      for (var i = 0; i < 40; i++) {
        final ts = 1000 + i * 10, band = bands[rng.nextInt(bands.length)];
        final fw = band == null ? null : (rng.nextBool() ? '50.1.3' : '50.2.4');
        final step = rng.nextBool() ? 0.1 : null;
        inserted.add((ts: ts, band: band, fw: fw, step: step));
        await LocalDb.insertBandBatterySample(
          ts: ts,
          deviceId: LocalDb.kPrimaryDeviceId,
          batteryPct: 50.0 + i * 0.5,
          resolutionPct: step,
          charging: false,
          source: 'accepted_poll',
          physicalBandId: band,
          firmwareVersion: fw,
          firmwareObservedAt: fw == null ? null : 900,
          timestampDomain: 'phone_utc',
        );
      }
      await LocalDb.close();
      final all = await LocalDb.recentBandBatterySamples();
      expect(all, hasLength(40));
      final newest = inserted.last;
      expect(_pick(all.first, _cols), {
        'resolution_pct': newest.step,
        'physical_band_id': newest.band,
        'firmware_version': newest.fw,
        'firmware_observed_at': newest.fw == null ? null : 900,
        'timestamp_domain': 'phone_utc',
      });

      for (var q = 0; q < 25; q++) {
        final unattributed = rng.nextInt(4) == 0;
        final band = unattributed
            ? null
            : (rng.nextBool() ? 'BANDA17' : 'BANDB29');
        final from = 1000 + rng.nextInt(20) * 10,
            to = from + rng.nextInt(25) * 10;
        final limit = 1 + rng.nextInt(5);
        final actual = await LocalDb.recentBandBatterySamples(
          physicalBandId: band,
          unattributedOnly: unattributed,
          fromTs: from,
          toTs: to,
          limit: limit,
        );
        final expected =
            inserted
                .where(
                  (r) =>
                      (unattributed ? r.band == null : r.band == band) &&
                      r.ts >= from &&
                      r.ts <= to,
                )
                .toList()
              ..sort((a, b) => b.ts.compareTo(a.ts));
        expect(
          actual.map((r) => r['ts']).toList(),
          expected.take(limit).map((r) => r.ts).toList(),
          reason:
              'seed=$seed query=$q band=$band unattributed=$unattributed from=$from to=$to limit=$limit',
        );
      }

      // Forecast callers pass an explicit row cap to readBatteryUsage.
      final db = await LocalDb.instance;
      final batch = db.batch();
      const capStart = 1700000000, total = batteryUsageMaxSamples + 5;
      for (var i = 0; i < total; i++) {
        batch.insert('band_battery', {
          'device_id': LocalDb.kPrimaryDeviceId,
          'ts': capStart + i,
          'battery_pct': 80.0 - i * 0.01,
          'charging': 0,
          'source': 'accepted_event',
          'physical_band_id': 'W5AB12CD34',
        });
      }
      await batch.commit(noResult: true);
      final capQuery = (
        band: 'W5AB12CD34',
        from: capStart,
        to: capStart + total,
      );
      final capped = await readBatteryUsage(
        capQuery,
        limit: batteryUsageMaxSamples,
      );
      expect(
        (capped.length, capped.first['ts'], capped.last['ts']),
        (batteryUsageMaxSamples, capStart + total - 1, capStart + 5),
      );
      expect(await readBatteryUsage(capQuery), hasLength(total));
    },
  );

  // why: colliding (device_id, ts, source) writes and repeated imports retain
  // every distinct observation (including resolution-only collisions) and stay idempotent.
  // catches: omitting resolution from the immutable observation merge payload,
  //          or bulk-copying suffixes or merging only different percentages.
  test(
    'property: colliding writes and repeated imports are lossless and idempotent',
    () async {
      const seed = 777;
      final rng = Random(seed);
      final db = await LocalDb.instance;
      const randomTsBase = 1797184000;
      final distinct = <String>{};
      for (var i = 0; i < 20; i++) {
        final ts = randomTsBase + rng.nextInt(4);
        final band = [null, 'BANDA17', 'BANDB29'][rng.nextInt(3)];
        final step = [null, 0.1, 1.0][rng.nextInt(3)];
        final pct = 60.0 + rng.nextInt(3);
        distinct.add('$ts|$band|$step|$pct');
        await LocalDb.insertBandBatterySample(
          ts: ts,
          deviceId: LocalDb.kPrimaryDeviceId,
          batteryPct: pct,
          resolutionPct: step,
          charging: false,
          source: 'accepted_poll',
          physicalBandId: band,
        );
      }
      final stored = await LocalDb.recentBandBatterySamples();
      expect(
        stored,
        hasLength(distinct.length),
        reason: 'seed=$seed distinct=$distinct',
      );
      expect(stored.map((r) => r['source']).toSet(), {'accepted_poll'});

      final importPath = p.join(tmp.path, 'collide.db');
      final anchorRow = {..._legacy, ..._prov, 'ts': 1797184801};
      await db.insert('band_battery', _legacy);
      await db.insert('band_battery', anchorRow);
      await _seedDb(importPath, {
        ..._legacy,
        ..._prov,
        'physical_band_id': 'BANDB29',
        'battery_pct': 67.0,
        'wrist_on': null,
        'millivolts': null,
        'charge_units': null,
      }, prov: true);
      final imp = await databaseFactory.openDatabase(importPath);
      await imp.execute(
        'ALTER TABLE band_battery ADD COLUMN source_origin TEXT',
      );
      await imp.insert('band_battery', {...anchorRow, 'resolution_pct': 1.0});
      await imp.insert('band_battery', {
        ...anchorRow,
        'source': 'band_event#imported',
        'source_origin': 'band_event',
      });
      await imp.close();
      final expectedCount = distinct.length + 4;
      for (var pass = 0; pass < 2; pass++) {
        await LocalDb.importFromDbFile(importPath);
        expect(
          await db.query('band_battery'),
          hasLength(expectedCount),
          reason: 'seed=$seed pass=$pass',
        );
      }
      final atLegacy = await LocalDb.recentBandBatterySamples(
        fromTs: _legacy['ts'] as int,
        toTs: _legacy['ts'] as int,
      );
      expect(atLegacy.map((r) => r['physical_band_id']).toSet(), {
        null,
        'BANDB29',
      });
      expect(atLegacy.map((r) => r['source']).toSet(), {'band_event'});
    },
  );

  group('named examples', () {
    // why: pre-provenance v65 databases upgrade with nullable provenance columns,
    // and v44 event backfills never attach remembered firmware or band identity.
    // catches: fresh-create-only provenance, NOT NULL defaults, or non-
    //          idempotent repair.
    test(
      'legacy v65 upgrade and v44 event backfill preserve null provenance',
      () async {
        await _seedDb(path, _legacy, version: 65);
        for (var reopen = 0; reopen < 3; reopen++) {
          final db = await LocalDb.instance;
          final row = (await db.query('band_battery')).single;
          expect(_pick(row, _legacy.keys), _legacy);
          final info = await db.rawQuery('PRAGMA table_info(band_battery)');
          for (final k in _cols) {
            final col = info.singleWhere((r) => r['name'] == k);
            expect(
              (col['notnull'], col['dflt_value'], row[k]),
              (0, null, null),
            );
          }
          await LocalDb.close();
        }
        const gen4Hex =
            '30880300eb4f7f6a600d1400021f020000290f000000002f0602000f01000000';
        await LocalDb.noteBandFirmware('50.99.7');
        await LocalDb.insertEvent(
          3,
          1786728427,
          gen4Hex,
          deviceId: LocalDb.kPrimaryDeviceId,
          profile: BandProfile.gen4,
        );
        final db = await LocalDb.instance;
        await db.delete('band_battery');
        await db.execute('PRAGMA user_version = 44');
        await LocalDb.close();
        final backfilled = (await LocalDb.recentBandBatterySamples()).single;
        expect(
          (
            backfilled['battery_pct'],
            backfilled['physical_band_id'],
            backfilled['firmware_version'],
          ),
          (54.3, null, null),
        );
      },
    );

    // why: full export, day export, and pre-v66 backup imports preserve explicit
    // provenance and legacy nulls without dropping columns.
    // catches: copy allowlists dropping columns or day export using a
    //          different schema.
    test(
      'full and day exports and imports preserve provenance and legacy nulls',
      () async {
        final db = await LocalDb.instance;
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
          expect(_pick(rows.first, _cols), _nullCols, reason: kind);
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

    // why: restore must preserve malformed text payloads without turning them into 0.0.
    // catches: unconditional CAST of band_battery payloads on bulk restore.
    test(
      'restore preserves malformed battery evidence without inventing zero',
      () async {
        final importPath = p.join(tmp.path, 'malformed.db');
        await _seedDb(importPath, {..._legacy, 'battery_pct': 'unparseable'});
        final imp = await databaseFactory.openDatabase(importPath);
        await imp.insert('band_battery', {
          ..._legacy,
          'ts': (_legacy['ts'] as int) + 1,
          'battery_pct': '0x14',
        });
        await imp.close();
        await LocalDb.importFromDbFile(importPath);
        final rows = await (await LocalDb.instance).query(
          'band_battery',
          orderBy: 'ts ASC',
        );
        expect(rows.map((r) => r['battery_pct']).toList(), [
          'unparseable',
          '0x14',
        ]);
      },
    );

    // why: restore key, insert, and merge comparison must apply identical column
    // affinity so untyped scientific-text ts ('1.7e9') cannot overwrite 1700000000.
    // catches: CAST(s.ts AS INTEGER) turning '1.7e9' into 1 so INSERT OR
    //          REPLACE overwrites 1700000000.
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
        final importPath = p.join(tmp.path, 'untyped-ts.db');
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
        final afterFirst = await db.query(
          'band_battery',
          orderBy: 'source ASC',
        );
        final primary = afterFirst.singleWhere(
          (r) => r['source'] == 'accepted_event',
        );
        expect((primary['ts'], primary['battery_pct']), (1700000000, 72.0));
        expect(
          afterFirst.map((r) => r['battery_pct']),
          containsAll([72.0, 15.0]),
        );

        await LocalDb.importFromDbFile(importPath);
        expect(await db.query('band_battery'), hasLength(2));
      },
    );
  });
}

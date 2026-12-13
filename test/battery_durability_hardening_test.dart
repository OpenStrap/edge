import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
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
const _columns = ['physical_band_id', 'firmware_version', 'firmware_observed_at', 'timestamp_domain'];
const _legacy = {'device_id': 'primary', 'ts': 1797184800, 'battery_pct': 61.5,
  'charging': 0, 'wrist_on': 1, 'millivolts': 4013, 'charge_units': 1197, 'source': 'band_event'};
const _provenance = {'physical_band_id': 'W5AB12CD34', 'firmware_version': '50.40.1',
  'firmware_observed_at': 1797184700, 'timestamp_domain': 'phone_utc'};

Future<void> _literalTable(Database db) => db.execute('''CREATE TABLE band_battery (
 device_id TEXT NOT NULL DEFAULT 'primary', ts INTEGER NOT NULL,
 battery_pct REAL, charging INTEGER, wrist_on INTEGER, millivolts INTEGER,
 charge_units INTEGER, source TEXT NOT NULL, PRIMARY KEY(device_id,ts,source))''');

void main() {
  late Directory tmp;
  late String path;
  late PathProviderPlatform previous;
  setUpAll(() { sqfliteFfiInit(); databaseFactory = databaseFactoryFfi; });
  setUp(() async {
    await LocalDb.close();
    tmp = await Directory.systemTemp.createTemp('battery-durable-');
    previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(tmp.path);
    LocalDb.dbName = p.join(tmp.path, 'live.db');
    path = LocalDb.dbName;
  });
  tearDown(() async {
    await LocalDb.close();
    PathProviderPlatform.instance = previous;
    await tmp.delete(recursive: true);
  });

  // why: extra test protects installed data from irreversible relabelling or missing-column migration failures.
  // catches: fresh-create-only provenance, NOT NULL defaults, or non-idempotent repair.
  test('literal v65 legacy database upgrades and repeated repair preserves unknowns', () async {
    final old = await databaseFactory.openDatabase(path,
      options: OpenDatabaseOptions(version: 65, onCreate: (db, _) async {
        await _literalTable(db);
        await db.insert('band_battery', _legacy);
      }));
    await old.close();
    for (var reopen = 0; reopen < 3; reopen++) {
      final db = await LocalDb.instance;
      final row = (await db.query('band_battery')).single;
      expect({for (final k in _legacy.keys) k: row[k]}, _legacy);
      final info = await db.rawQuery('PRAGMA table_info(band_battery)');
      expect(info.map((r) => r['name']), containsAll(_columns));
      for (final k in _columns) {
        final col = info.singleWhere((r) => r['name'] == k);
        expect(col['notnull'], 0);
        expect(col['dflt_value'], isNull);
        expect(row[k], isNull);
      }
      await LocalDb.close();
    }
  });

  // why: extra test prevents backup/export silently discarding evidence; literal values anchor both mating parts.
  // catches: copy allowlists dropping columns or day export using a different schema.
  test('real full and day exports and imports preserve explicit evidence and legacy nulls', () async {
    final db = await LocalDb.instance;
    // Assert schema first so a missing schema is an assertion red, not SQL setup failure.
    final info = await db.rawQuery('PRAGMA table_info(band_battery)');
    expect(info.map((r) => r['name']), containsAll(_columns));
    await db.insert('band_battery', _legacy);
    final tagged = {..._legacy, 'ts': 1797184900, ..._provenance};
    await db.insert('band_battery', tagged);
    for (final kind in ['full', 'day']) {
      final copy = kind == 'full'
          ? await LocalDb.exportCopy(includePrefs: false)
          : await LocalDb.exportDaysDb({'2026-12-13'});
      final exported = await databaseFactory.openDatabase(copy);
      final rows = await exported.query('band_battery', orderBy: 'ts ASC');
      expect(rows, hasLength(2), reason: kind);
      expect({for (final k in tagged.keys) k: rows.last[k]}, tagged, reason: kind);
      expect({for (final k in _columns) k: rows.first[k]}, {for (final k in _columns) k: null});
      await exported.close();
      await db.delete('band_battery');
      await LocalDb.importFromDbFile(copy);
      final restored = await db.query('band_battery', orderBy: 'ts ASC');
      expect(restored, rows, reason: kind);
    }
    final oldPath = p.join(tmp.path, 'old-backup.db');
    final old = await databaseFactory.openDatabase(oldPath);
    await _literalTable(old);
    await old.insert('band_battery', {..._legacy, 'ts': 1797185000});
    await old.close();
    await LocalDb.importFromDbFile(oldPath);
    final older = (await db.query('band_battery', where: 'ts = ?', whereArgs: [1797185000])).single;
    expect(older['battery_pct'], 61.5);
    expect({for (final k in _columns) k: older[k]}, {for (final k in _columns) k: null});
  });
}

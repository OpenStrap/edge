// The composed manual export: scope × format, the settings-only snapshot
// (restorable through the ordinary backup importer), the settings sheet, and
// the one-zip hand-off for a multi-file CSV run.

import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/csv_export.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/export_retention.dart';
import 'package:openstrap_edge/data/manual_export.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('chosen metrics are CSV only; everything else takes every format', () {
    for (final f in ExportFormat.values) {
      expect(exportFormatSupported(ExportScope.full, f), isTrue);
      expect(exportFormatSupported(ExportScope.settings, f), isTrue);
      expect(exportFormatSupported(ExportScope.metrics, f),
          f == ExportFormat.csv);
    }
  });

  test('settings exports share the manual-export retention', () async {
    final dir = await Directory.systemTemp.createTemp('osm_');
    addTearDown(() => dir.delete(recursive: true));
    for (final n in [
      'openstrap_settings_1.db',
      'openstrap_settings_2.db.osbk',
      'openstrap_export_3.db',
      'openstrap_settings_4.db',
    ]) {
      await File(p.join(dir.path, n)).writeAsString('x');
    }
    await pruneSharedExports(dir);
    final left = dir.listSync().map((e) => p.basename(e.path)).toList()..sort();
    expect(left, ['openstrap_export_3.db', 'openstrap_settings_4.db']);
  });

  test('zipExportFiles packs every file under its own name', () async {
    final dir = await Directory.systemTemp.createTemp('osz_');
    addTearDown(() => dir.delete(recursive: true));
    final a = File(p.join(dir.path, 'a.csv'))..writeAsStringSync('x,y\n1,2\n');
    final b = File(p.join(dir.path, 'b.csv'))..writeAsStringSync('z\n3\n');
    final zip = await zipExportFiles([a.path, b.path], 'out.zip');
    expect(p.dirname(zip), dir.path);
    final archive = ZipDecoder().decodeBytes(File(zip).readAsBytesSync());
    expect(archive.files.map((f) => f.name).toList()..sort(),
        ['a.csv', 'b.csv']);
  });

  test('after Save as the staged files go, and the run directory with them '
      'once it is empty', () async {
    final root = await Directory.systemTemp.createTemp('osz_');
    addTearDown(() => root.delete(recursive: true));
    final run = Directory(p.join(root.path, 'openstrap_csv', '20260103'))
      ..createSync(recursive: true);
    final a = File(p.join(run.path, 'a.csv'))..writeAsStringSync('x\n1\n');
    final b = File(p.join(run.path, 'b.csv'))..writeAsStringSync('y\n2\n');
    final zip = await zipExportFiles([a.path, b.path], 'out.zip');
    await discardStagedExport([a.path, b.path, zip], runDir: run);
    expect(run.existsSync(), isFalse);

    // A run directory something else still holds a file in stays.
    final kept = Directory(p.join(root.path, 'openstrap_csv', '20260104'))
      ..createSync(recursive: true);
    final c = File(p.join(kept.path, 'c.csv'))..writeAsStringSync('z\n');
    final other = File(p.join(kept.path, 'other.csv'))..writeAsStringSync('');
    await discardStagedExport([c.path], runDir: kept);
    expect(c.existsSync(), isFalse);
    expect(other.existsSync(), isTrue);
  });

  group('settings export', () {
    late Directory root;
    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      root = await Directory.systemTemp.createTemp('osm_root_');
      PathProviderPlatform.instance = _FakePathProvider(root.path);
      LocalDb.dbName = 'openstrap_manual_export_test.db';
      final dbDir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dbDir, LocalDb.dbName));
    });
    tearDownAll(() async {
      await LocalDb.close();
      await root.delete(recursive: true);
    });

    test('the .db holds preferences, never install identity', () async {
      SharedPreferences.setMockInitialValues({
        'clock_format': '24h',
        'install_device_id': 'this-phone',
      });
      final path = await exportSettingsCopy(into: root);
      expect(p.basename(path), startsWith('openstrap_settings_'));
      final db = await databaseFactory.openDatabase(path,
          options: OpenDatabaseOptions(readOnly: true));
      final rows = await db.query('backup_prefs');
      await db.close();
      final keys = rows.map((r) => r['key']).toSet();
      expect(keys, contains('clock_format'));
      expect(keys, isNot(contains('install_device_id')));
    });

    test('it restores through the ordinary backup import', () async {
      SharedPreferences.setMockInitialValues({'clock_format': '24h'});
      final path = await exportSettingsCopy(into: root);
      // A fresh phone: nothing set, nothing stored.
      SharedPreferences.setMockInitialValues({});
      final summary = await LocalDb.importFromDbFile(path);
      expect(summary.keysWritten, contains('clock_format'));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('clock_format'), '24h');
    });

    test('the CSV is one key,type,value row per setting', () async {
      SharedPreferences.setMockInitialValues({
        'clock_format': '24h',
        'notif_quiet_start': 22,
        'install_device_id': 'this-phone',
      });
      final path = await exportSettingsCsv();
      expect(path, isNotNull);
      final text = File(path!).readAsStringSync();
      expect(text, contains('key,type,value'));
      expect(text, contains('clock_format,string,24h'));
      expect(text, contains('notif_quiet_start,int,22'));
      expect(text, isNot(contains('install_device_id')));
      // The throwaway snapshot it was read from is gone.
      expect(
          Directory(p.dirname(path))
              .listSync()
              .where((e) => p.basename(e.path).startsWith('.settings_')),
          isEmpty);
    });
  });
}

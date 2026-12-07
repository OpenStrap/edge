// Restoring an older backup must not move this install's sync_cursor
// bookkeeping backwards. The prune edge (`decoded_pruned_before`) is only ever
// raised; a restore that lowered it made the derive engine treat a restored
// day whose rows stop at the backup moment as complete, and re-derive it over
// its finalized full-day result.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/backup_extras.dart';
import 'package:openstrap_edge/data/db.dart';

int _midnight(DateTime d) =>
    DateTime(d.year, d.month, d.day).millisecondsSinceEpoch ~/ 1000;

String _label(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

Future<String> _backup(String name, Map<String, String> cursors) async {
  final dir = await databaseFactory.getDatabasesPath();
  final path = p.join(dir, name);
  await databaseFactory.deleteDatabase(path);
  final src = await databaseFactory.openDatabase(path);
  await src.execute('CREATE TABLE sync_cursor (name TEXT PRIMARY KEY, '
      'value TEXT, updated_at INTEGER NOT NULL)');
  for (final e in cursors.entries) {
    await src.insert(
        'sync_cursor', {'name': e.key, 'value': e.value, 'updated_at': 1});
  }
  await src.close();
  return path;
}

const _healthCursors = [
  'health_export_through',
  'health_export_retry_state',
  'health_sleep_export_epoch',
];

// carried on purpose: a same-phone restore must not re-run the steps purge.
const _purgeCursors = [
  'health_steps_prefix_purged',
  'health_steps_purged_through',
  'health_steps_purge_pending',
];

void main() {
  final today = DateTime.now();
  final local = _midnight(today.subtract(const Duration(days: 5)));
  final older = _midnight(today.subtract(const Duration(days: 15)));
  final newer = _midnight(today.subtract(const Duration(days: 2)));

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_restore_sync_cursor_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    for (final f in ['openstrap_restore_sync_cursor_test.db', 'old.db', 'new.db']) {
      try {
        File(p.join(dir, f)).deleteSync();
      } catch (_) {}
    }
  });

  test('an older backup leaves the prune edge and derive bookkeeping alone',
      () async {
    await LocalDb.setCursor(LocalDb.kDecodedPrunedBeforeCursor, '$local');
    await LocalDb.setCursor('baseline_sig', 'local-sig');
    final path = await _backup('old.db', {
      LocalDb.kDecodedPrunedBeforeCursor: '$older',
      'baseline_sig': 'backup-sig',
      for (final k in [..._healthCursors, ..._purgeCursors]) k: 'x',
      'some_band_bookmark': '42',
    });

    await LocalDb.importFromDbFile(path);

    final after =
        await LocalDb.getCursorInt(LocalDb.kDecodedPrunedBeforeCursor);
    expect(after, local);
    expect(await LocalDb.getCursor('baseline_sig'), 'local-sig');
    // A key this install never had still comes across.
    expect(await LocalDb.getCursor('some_band_bookmark'), '42');
    // What one phone wrote into its health store stays behind, or the new
    // phone would skip every day up to the old cursor.
    for (final k in _healthCursors) {
      expect(await LocalDb.getCursor(k), isNull, reason: k);
    }
    for (final k in _purgeCursors) {
      expect(await LocalDb.getCursor(k), 'x', reason: k);
    }
    // The restored day ten days back still reads as truncated, so the
    // engine will not re-derive it from the backup's partial substrate.
    final day10 = _label(today.subtract(const Duration(days: 10)));
    expect(DerivationEngine.windowTruncatedByPrune(day10, after), isTrue);
  });

  test('a backup with a higher prune edge raises it', () async {
    await LocalDb.setCursor(LocalDb.kDecodedPrunedBeforeCursor, '$local');
    final path =
        await _backup('new.db', {LocalDb.kDecodedPrunedBeforeCursor: '$newer'});

    await LocalDb.importFromDbFile(path);

    expect(await LocalDb.getCursorInt(LocalDb.kDecodedPrunedBeforeCursor),
        newer);
  });

  test('a successful restore clears the local export cursor', () async {
    await LocalDb.setCursor('health_export_through', '$local');
    final path = await _backup('old.db', {});
    await LocalDb.importFromDbFile(path);
    expect(await LocalDb.getCursor('health_export_through'), isNull);
  });

  test('a failed restore that committed nothing keeps the export cursor',
      () async {
    await LocalDb.setCursor('health_export_through', '$local');
    final dir = await databaseFactory.getDatabasesPath();
    final bad = p.join(dir, 'garbage.db');
    await File(bad).writeAsString('not a database');
    await expectLater(LocalDb.importFromDbFile(bad), throwsA(anything));
    expect(await LocalDb.getCursor('health_export_through'), '$local');
  });

  test('a restore leaves the old phone weight export state behind', () async {
    SharedPreferences.setMockInitialValues({});
    final path = await _backup('w.db', {});
    final src = await databaseFactory.openDatabase(path);
    await src.execute('CREATE TABLE backup_prefs '
        '(key TEXT PRIMARY KEY, type TEXT NOT NULL, value TEXT NOT NULL)');
    for (final k in const [
      'health_weight_exported:dev',
      'health_weight_trimmed:dev',
      'health_weight_attempts:dev',
      'health_weight_maybe_landed:dev',
    ]) {
      await src.insert('backup_prefs', {'key': k, 'type': 'string', 'value': '{}'});
    }
    await src.insert('backup_prefs',
        {'key': 'band.hr_broadcast.dev', 'type': 'bool', 'value': 'true'});
    await src.close();
    await LocalDb.importFromDbFile(path);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.startsWith('health_weight_')), isEmpty);
    expect(prefs.getBool('band.hr_broadcast.dev'), isTrue);
    // without the flag the same four keys are written
    await restoreBackupPrefs(path, {}, freshInstall: true);
    await prefs.reload();
    expect(prefs.getKeys().where((k) => k.startsWith('health_weight_')).length, 4);
  });

  test('a same-phone salvage keeps the health cursors', () async {
    final path = await _backup('new.db', {for (final k in _healthCursors) k: 'x'});
    // the salvage path merges without dropHealthCursors
    await LocalDb.debugMergeRowByRow(path);
    for (final k in _healthCursors) {
      expect(await LocalDb.getCursor(k), 'x', reason: k);
    }
  });
}

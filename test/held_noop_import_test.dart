// Welcome comes before the profile step, so a raw NOOP history imported there
// used to be scored with no profile and locked: no strain or calories, ever.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/import/held_noop_import.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'held_noop_import_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    tmp = await Directory.systemTemp.createTemp('held_noop_test');
    PathProviderPlatform.instance = _Paths(tmp.path);
    SharedPreferences.setMockInitialValues({});
  });

  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await tmp.delete(recursive: true);
  });

  test('history imported before the profile is scored again once it is saved',
      () async {
    final start = DateTime(2026, 4, 29, 9).millisecondsSinceEpoch ~/ 1000;
    final csv = File(p.join(tmp.path, 'raw-sensor.csv'));
    await csv.writeAsString([
      'unix_s,stream,hr_bpm',
      for (var i = 0; i < 4 * 3600; i++) '${start + i},hr,${100 + i % 7}',
    ].join('\n'));
    final app = AppState.forTesting();
    addTearDown(app.dispose);

    expect(await app.importNoopCsv(csv.path), 1);
    await csv.delete(); // as the picker's copy is
    expect(await LocalDb.metricValueOn('2026-04-29', 'calories'), isNull);
    expect(await heldNoopImports(), hasLength(1));

    // Cycle tracking is written first on that screen: not the profile yet.
    await app.updateProfile({'track_cycle': false});
    await app.updateProfile({
      'sex': 'm',
      'age': 40,
      'height_cm': 175.0,
      'weight_kg': 70.0,
      'resting_hr': 55, // no night in this fixture to read one from
    });
    for (var i = 0; i < 600 && (await heldNoopImports()).isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await heldNoopImports(), isEmpty);
    expect(await LocalDb.metricValueOn('2026-04-29', 'calories'), isNotNull);
    final row = await LocalDb.dayResult('2026-04-29');
    expect(jsonDecode(row!['payload_json'] as String),
        isNot(contains('import_no_profile')));

    // With a profile there is nothing to score again.
    await csv.writeAsString('unix_s,stream,hr_bpm\n${start + 86400},hr,60\n');
    await app.importNoopCsv(csv.path);
    expect(await heldNoopImports(), isEmpty);
  });

  test('a day that failed to score keeps the file, and a resume tries again',
      () async {
    final start = DateTime(2026, 5, 6, 9).millisecondsSinceEpoch ~/ 1000;
    final csv = File(p.join(tmp.path, 'raw-sensor.csv'));
    await csv.writeAsString([
      'unix_s,stream,hr_bpm',
      for (var i = 0; i < 4 * 3600; i++) '${start + i},hr,${100 + i % 7}',
    ].join('\n'));
    SharedPreferences.setMockInitialValues({});
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    addTearDown(() => DerivationEngine.debugFailImportStaging = false);
    await app.importNoopCsv(csv.path);

    Future<File> heldAs(String prefix) async {
      for (var i = 0; i < 600; i++) {
        final held = await heldNoopImports();
        if (held.length == 1 && p.basename(held.single.path).startsWith(prefix)) {
          return held.single;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      fail('no held file named $prefix*');
    }

    DerivationEngine.debugFailImportStaging = true;
    await app.updateProfile({
      'sex': 'm',
      'age': 40,
      'height_cm': 175.0,
      'weight_kg': 70.0,
      'resting_hr': 55,
    });
    final held = await heldAs('r0_');
    expect(await LocalDb.metricValueOn('2026-05-06', 'calories'), isNull);
    // Not again on every resume.
    expect(await nextHeldNoopImport(), isNull);

    // A full disk says nothing about the file: not counted as a retry.
    DerivationEngine.debugFailImportStaging = false;
    final db = await LocalDb.instance;
    await db.execute('CREATE TRIGGER no_room BEFORE INSERT ON day_result '
        "BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END");
    final old = DateTime.now().subtract(const Duration(hours: 2));
    await held.setLastModified(old);
    await app.pauseForBackground();
    await app.openSession();
    for (var i = 0; i < 600; i++) {
      if (await nextHeldNoopImport() == null) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    // The new name follows the new time.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(p.basename((await heldNoopImports()).single.path), startsWith('r0_'));
    expect(await LocalDb.metricValueOn('2026-05-06', 'calories'), isNull);
    await db.execute('DROP TRIGGER no_room');

    await held
        .setLastModified(DateTime.now().subtract(const Duration(hours: 2)));
    // A process started in the background gets to it once the app is opened.
    await app.pauseForBackground();
    await app.openSession();
    for (var i = 0; i < 600 && (await heldNoopImports()).isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await heldNoopImports(), isEmpty);
    expect(await LocalDb.metricValueOn('2026-05-06', 'calories'), isNotNull);
  });

  test('retries end, and a full disk does not use them up', () async {
    final f = File(p.join(tmp.path, 'held_imports', '9_raw-sensor.csv'));
    await f.create(recursive: true);
    Future<File> now() async => (await heldNoopImports()).single;
    for (var i = 0; i < 4; i++) {
      expect(await retryHeldLater(await now()), isTrue);
      expect(await retryHeldLater(await now(), counts: false), isTrue);
    }
    expect(await retryHeldLater(await now()), isFalse);
    await dropHeldNoopImports();

    expect(saysDiskFull({'2026-05-06': 'database or disk is full (code 13)'}),
        isTrue);
    expect(
        saysDiskFull(const FileSystemException('write failed', '/x',
            OSError('No space left on device', 28))),
        isTrue);
    expect(
        saysDiskFull(const FileSystemException('open failed', '/x',
            OSError('Permission denied', 13))),
        isFalse);
  });

  test('two exports with one name and size are both kept, and one named .part '
      'is not taken for half a copy', () async {
    await dropHeldNoopImports();
    final dir = await tmp.createTemp('pick');
    final f = File(p.join(dir.path, 'export.part'));
    final gen = ResetGate.generation;
    for (final row in ['1,hr,60', '1,hr,61', '1,hr,61']) {
      await f.writeAsString(row);
      await holdNoopImport(f.path, resetGeneration: gen);
    }
    expect({for (final h in await heldNoopImports()) await h.readAsString()},
        {'1,hr,60', '1,hr,61'});
    expect(await heldNoopImports(), hasLength(2));
    await dropHeldNoopImports();

    // As long a name as the file system takes.
    final long = await File(p.join(dir.path, '${'a' * 251}.csv'))
        .writeAsString('1,hr,62');
    await holdNoopImport(long.path, resetGeneration: gen);
    expect(await heldNoopImports(), hasLength(1));
    await dropHeldNoopImports();
  });

  test('a file "Delete everything" could not delete is never scored again',
      () async {
    final gen = ResetGate.generation;
    final f = await File(p.join(tmp.path, 'left.csv')).writeAsString('1,hr,70');
    await holdNoopImport(f.path, resetGeneration: gen);
    final left = (await heldNoopImports()).single;
    final gone = '${left.parent.path}_deleted0';
    await Process.run('chmod', ['555', left.parent.path]);
    addTearDown(() => Process.run('chmod', ['755', gone]));
    expect(await dropHeldNoopImports(), isFalse);
    expect(await Directory(gone).list().length, 1);
    expect(await nextHeldNoopImport(), isNull);

    // Picked again afterwards: that one is wanted.
    await holdNoopImport(f.path, resetGeneration: gen);
    expect(await nextHeldNoopImport(), isNotNull);
    // The next reset takes what the last one left.
    await Process.run('chmod', ['755', gone]);
    expect(await dropHeldNoopImports(), isTrue);
    expect(await Directory(gone).exists(), isFalse);
    expect(await nextHeldNoopImport(), isNull);
  });

  test('"Delete everything" stops with nothing deleted when the held files '
      'can be neither moved nor deleted', () async {
    await LocalDb.setCursor('still_here', '1');
    final f = await File(p.join(tmp.path, 'stuck.csv')).writeAsString('1,hr,71');
    await holdNoopImport(f.path, resetGeneration: ResetGate.generation);
    final dir = (await heldNoopImports()).single.parent.path;
    // Neither the folder nor the one it is in can be changed.
    await Process.run('chmod', ['555', dir, tmp.path]);
    addTearDown(() => Process.run('chmod', ['755', dir, tmp.path]));
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final gen = ResetGate.generation;
    await expectLater(app.resetAllData(), throwsA(isA<FileSystemException>()));
    expect(await LocalDb.getCursor('still_here'), '1');
    // The gate never went up: the band and the sensors carry on.
    expect(ResetGate.changedSince(gen), isFalse);
    // And the next pass or reset is not locked out.
    expect(await DerivationEngine.acquireForReset(), isTrue);
    DerivationEngine.releaseForReset();
    await Process.run('chmod', ['755', dir, tmp.path]);
    expect(await dropHeldNoopImports(), isTrue);
  });
}

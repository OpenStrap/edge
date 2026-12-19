// One file in a multi-select import must not decide what happens to the
// others, and a reset that lands mid-selection must stop every importer.
//
//  - a vendor pick that cannot be opened is named on its own; the readable
//    picks beside it are still read (it used to fail the whole batch, and the
//    report put its error against every file);
//  - the rollup after a vendor import has its own error, not "every file
//    unreadable";
//  - the raw-sensor and vendor importers take the reset generation the
//    selection began with, like the journal, lab and own-sheet importers.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/import/import_container.dart';
import 'package:openstrap_edge/import/noop_import.dart';
import 'package:openstrap_edge/import/whoop_import.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _workoutsHeader =
    'Cycle start time,Cycle end time,Cycle timezone,Workout start time,'
    'Workout end time,Duration (min),Activity name,Activity Strain,'
    'Energy burned (cal),Max HR (bpm),Average HR (bpm),HR Zone 1 %,'
    'HR Zone 2 %,HR Zone 3 %,HR Zone 4 %,HR Zone 5 %,GPS enabled';
const _workouts = '$_workoutsHeader\n'
    '2026-03-05 23:00:00,2026-03-06 23:00:00,UTC+01:00,2026-03-06 18:00:00,'
    '2026-03-06 18:45:00,45,Running,10.5,340,160,140,20,20,20,20,20,false\n';

const _noopCsv = 'unix_s,iso_utc,stream,hr_bpm,rr_ms,grav_x,grav_y,grav_z\n'
    '1754000000,2026-08-01T00:00:00Z,hr,61,,,,\n';

class _ThrowingFinalize extends DerivationEngine {
  @override
  Future<void> finalizeImport(Profile profile) async =>
      throw StateError('rollup exploded');
}

/// Records the reset generation each importer is handed, and reports a
/// vendor batch with one unopenable pick and a failed rollup.
class _Spy extends AppState {
  _Spy() : super.forTesting();
  int? noopGen, vendorGen;
  String? unopenable;

  @override
  Future<int> importNoopCsv(String path,
      {void Function(int days)? onProgress, int? resetGeneration}) async {
    noopGen = resetGeneration;
    lastNoopImport = NoopImportResult(1, 10);
    return 1;
  }

  @override
  Future<int> importWhoopCsvs(List<String> paths,
      {void Function(int days)? onProgress, int? resetGeneration}) async {
    vendorGen = resetGeneration;
    lastWhoopImport = WhoopImportResult(
        2, 0, 0, const [],
        {if (unopenable != null) unopenable!: 'not a text file'},
        StateError('rollup exploded'));
    return 2;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('import_batch_isolation_');
    LocalDb.dbName = p.join(tmp.path, 'test.db');
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() async {
    await LocalDb.close();
    await tmp.delete(recursive: true);
  });

  String write(String name, List<int> bytes) =>
      (File(p.join(tmp.path, name))..writeAsBytesSync(bytes)).path;

  test('resolving keeps the readable picks when one cannot be opened',
      () async {
    final good = write('workouts.csv', _workouts.codeUnits);
    final junk = write('photo.bin', [0, 1, 2, 3, 0xff, 0xfe, 0, 0, 9]);
    final failures = <String, Object>{};
    final out = await resolveImportCsvPaths([junk, good],
        flavor: 'WHOOP', failures: failures);
    addTearDown(out.dispose);
    expect(out.paths, [good]);
    expect(failures.keys, [junk]);
    expect(failures[junk], isA<ImportFormatException>());
    // Without the map it is still the whole call's error.
    await expectLater(resolveImportCsvPaths([junk, good], flavor: 'WHOOP'),
        throwsA(isA<ImportFormatException>()));
  });

  test('a vendor batch reads the good file beside an unopenable one',
      () async {
    final good = write('workouts.csv', _workouts.codeUnits);
    final junk = write('photo.bin', [0, 1, 2, 3, 0xff, 0xfe, 0, 0, 9]);
    final r = await WhoopImporter.importFiles([junk, good]);
    expect(r.workouts, 1);
    expect(r.failedFiles.keys, [junk]);
    expect(r.unrecognisedFiles, isEmpty);
  });

  test('a rollup that throws is its own error, not the files\'', () async {
    final good = write('workouts.csv', _workouts.codeUnits);
    final r = await WhoopImporter.importFiles([good],
        engine: _ThrowingFinalize(), profile: const Profile());
    expect(r.workouts, 1, reason: 'the rows are in');
    expect('${r.finalizeError}', contains('rollup exploded'));
    expect(r.failedFiles, isEmpty);
  });

  test('a reset since the selection began stops the vendor and raw importers',
      () async {
    final good = write('workouts.csv', _workouts.codeUnits);
    final raw = write('raw.csv', _noopCsv.codeUnits);
    final stale = ResetGate.generation - 1;
    await expectLater(
        WhoopImporter.importFiles([good], resetGeneration: stale),
        throwsA(isA<StateError>()));
    expect(await LocalDb.session('whoop_${DateTime.utc(2026, 3, 6, 17).millisecondsSinceEpoch ~/ 1000}'),
        isNull);
    await expectLater(
        NoopImporter.importFile(raw, const Profile(), DerivationEngine(),
            resetGeneration: stale),
        throwsA(isA<StateError>()));
  });

  test('the report names the unopenable pick, keeps the rest, and calls the '
      'rollup a rollup', () async {
    final a = write('a.csv', 'foo,bar\n1,2\n'.codeUnits);
    final b = write('b.csv', 'baz,qux\n3,4\n'.codeUnits);
    final raw = write('raw.csv', _noopCsv.codeUnits);
    final app = _Spy()..unopenable = b;
    final gen = ResetGate.generation;
    final out = await runImport(app, [a, b, raw]);

    expect(app.noopGen, gen, reason: 'the raw importer gets the batch gen');
    expect(app.vendorGen, gen, reason: 'the vendor importer gets it too');
    final byName = {for (final f in out.files) f.name: f};
    expect(byName['a.csv']!.problem, isFalse);
    expect(byName['b.csv']!.problem, isTrue);
    expect(byName['b.csv']!.summary, 'not a text file');
    expect(out.rollupError, contains('rollup exploded'));
    expect(out.days, 3);
  });
}

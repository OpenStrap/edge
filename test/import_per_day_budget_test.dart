// An imported day used to get the live path's 90 s per-day budget. A live day
// that times out keeps its raw and is retried next pass; an IMPORTED day has
// no raw on disk (its substrate lives only in the importer's buffer), so a
// timeout lost it for good — on a thermally throttled phone, every second or
// third day of a NOOP backup import. These pin that an import runs on
// [DerivePacing.importPerDayTimeout], and that the flag never leaks into a
// live pass, including when a day fails.

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/derive_pacing.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/substrate.dart';
import 'package:openstrap_edge/data/db.dart';

/// Two hours of daytime 1 Hz data starting at [startSec].
Substrate _day(int startSec) {
  const n = 2 * 3600;
  return Substrate(
    tsSec: [for (var i = 0; i < n; i++) startSec + i],
    hr: [for (var i = 0; i < n; i++) 80 + i % 7],
    rrTsMs: const [],
    rrMs: const [],
    ax: [for (var i = 0; i < n; i++) 0.05 * ((i % 60) / 60.0)],
    ay: [for (var i = 0; i < n; i++) 0.05 * ((i % 30) / 30.0)],
    az: List<double>.filled(n, 0.98),
    spo2Red: List<int>.filled(n, 0),
    spo2Ir: List<int>.filled(n, 0),
    skinTemp: List<int>.filled(n, 3000),
    skinContact: List<int>.filled(n, 0),
    deviceFamily: 'gen4',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_import_budget_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    DerivationEngine.debugSecondHalfHook = null;
    DerivationEngine.debugIsolateTimeouts = null;
    DerivationEngine.debugFailImportStaging = false;
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('the import budget is longer than both live budgets', () {
    expect(DerivePacing.importPerDayTimeout,
        greaterThan(DerivePacing.foregroundPerDayTimeout));
    expect(DerivePacing.importPerDayTimeout,
        greaterThan(DerivePacing.backgroundPerDayTimeout));
  });

  test('every worker of an imported day gets the import budget', () async {
    final engine = DerivationEngine();
    expect(engine.debugPerDayTimeout, DerivePacing.foregroundPerDayTimeout);
    final given = <(String, Duration)>[];
    DerivationEngine.debugIsolateTimeouts = given;
    addTearDown(() => DerivationEngine.debugIsolateTimeouts = null);

    final start = DateTime(2026, 4, 20, 9).millisecondsSinceEpoch ~/ 1000;
    await engine.deriveImportedDays(_day(start), const Profile(), {'2026-04-20'});

    // What the isolate runners were actually handed, not what the getter says.
    final labels = [for (final g in given) g.$1];
    expect(labels, contains('import-stage 2026-04-20'));
    expect(labels, contains('day-bundle 2026-04-20'));
    expect(labels, contains('day-blocks'));
    for (final g in given) {
      expect(g.$2, DerivePacing.importPerDayTimeout, reason: g.$1);
    }
    expect(engine.debugPerDayTimeout, DerivePacing.foregroundPerDayTimeout,
        reason: 'and the flag is gone once the import returns');
  });

  test('a failed staging fails its date instead of ending the import',
      () async {
    final engine = DerivationEngine();
    DerivationEngine.debugFailImportStaging = true;
    addTearDown(() => DerivationEngine.debugFailImportStaging = false);

    final start = DateTime(2026, 4, 22, 9).millisecondsSinceEpoch ~/ 1000;
    final failed = <String>[];
    final days = await engine.deriveImportedDays(
        _day(start), const Profile(), {'2026-04-22'},
        onDayFailed: (d, _) => failed.add(d));

    expect(days, 0);
    expect(failed, ['2026-04-22'],
        reason: 'reported per date, so the importer moves on to the next one');
    expect(engine.debugPerDayTimeout, DerivePacing.foregroundPerDayTimeout);
  });

  test('a failure inside an imported day still clears the import budget',
      () async {
    final engine = DerivationEngine();
    DerivationEngine.debugSecondHalfHook = (_) async {
      throw StateError('day fails');
    };
    addTearDown(() => DerivationEngine.debugSecondHalfHook = null);

    final start = DateTime(2026, 4, 21, 9).millisecondsSinceEpoch ~/ 1000;
    final failed = <String>[];
    await engine.deriveImportedDays(_day(start), const Profile(), {'2026-04-21'},
        onDayFailed: (d, _) => failed.add(d));

    expect(engine.debugPerDayTimeout, DerivePacing.foregroundPerDayTimeout);
  });
}

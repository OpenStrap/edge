// Re-importing a NOOP backup whose dates the app already holds.
//
// A NOOP import derives each day with this app's own engine, so the result is
// stored as measured data and a second import of the same backup keeps every
// day (`isMeasuredDay`). It used to find that out only AFTER reading and
// grouping every row of every day — minutes of work on a phone for a large
// backup — and then report "nothing in it this app could use", because the
// result carried only the count of days derived.
//
// What these pin:
//   * dates the app already holds are not read at all, unless the next date
//     needs them as its previous evening (a sleep that began before midnight);
//   * the result says which dates were kept and which failed, so the screen can
//     say "already imported" instead of "nothing usable";
//   * a new day after a run of duplicates derives exactly as it would in a
//     full import.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/substrate.dart' show Substrate;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/import/noop_backup_import.dart';
import 'package:openstrap_edge/import/noop_import.dart';

/// Local wall-clock time as epoch seconds, so the fixtures land on the same
/// local dates whatever zone the suite runs in.
int _local(int y, int m, int d, [int h = 0, int min = 0]) =>
    DateTime(y, m, d, h, min).millisecondsSinceEpoch ~/ 1000;

String _date(int y, int m, int d) =>
    '$y-${m.toString().padLeft(2, '0')}-${d.toString().padLeft(2, '0')}';

/// A NOOP-schema database holding 1 Hz [segments] of (start, seconds). No step
/// counter unless [steps]: a date with step rows is always read, by design.
Future<String> _writeNoopDb(
  Directory dir,
  String name,
  List<(int, int)> segments, {
  bool steps = false,
}) async {
  final path = p.join(dir.path, name);
  if (File(path).existsSync()) File(path).deleteSync();
  final db = await databaseFactory.openDatabase(path);
  await db.execute('CREATE TABLE hrSample (deviceId TEXT NOT NULL, '
      'ts INTEGER NOT NULL, bpm INTEGER NOT NULL, PRIMARY KEY (deviceId, ts))');
  await db.execute('CREATE TABLE rrInterval (deviceId TEXT NOT NULL, '
      'ts INTEGER NOT NULL, rrMs INTEGER NOT NULL, '
      'PRIMARY KEY (deviceId, ts, rrMs))');
  await db.execute('CREATE TABLE gravitySample (deviceId TEXT NOT NULL, '
      'ts INTEGER NOT NULL, x DOUBLE NOT NULL, y DOUBLE NOT NULL, '
      'z DOUBLE NOT NULL, PRIMARY KEY (deviceId, ts))');
  await db.execute('CREATE TABLE skinTempSample (deviceId TEXT NOT NULL, '
      'ts INTEGER NOT NULL, raw INTEGER NOT NULL, PRIMARY KEY (deviceId, ts))');
  await db.execute('CREATE TABLE stepSample (deviceId TEXT NOT NULL, '
      'ts INTEGER NOT NULL, counter INTEGER NOT NULL, '
      'PRIMARY KEY (deviceId, ts))');
  final batch = db.batch();
  var counter = 1000;
  for (final (t0, secs) in segments) {
    for (var i = 0; i < secs; i++) {
      final ts = t0 + i;
      batch.insert('hrSample',
          {'deviceId': 'my-whoop', 'ts': ts, 'bpm': 52 + (i % 7)});
      batch.insert('gravitySample',
          {'deviceId': 'my-whoop', 'ts': ts, 'x': 0.1, 'y': 0.2, 'z': 0.97});
      batch.insert('skinTempSample',
          {'deviceId': 'my-whoop', 'ts': ts, 'raw': 3240});
      if (i.isEven) {
        batch.insert('rrInterval',
            {'deviceId': 'my-whoop', 'ts': ts, 'rrMs': 1100 + i % 40});
      }
      if (steps) {
        batch.insert('stepSample',
            {'deviceId': 'my-whoop', 'ts': ts, 'counter': counter++});
      }
    }
  }
  await batch.commit(noResult: true);
  await db.close();
  return path;
}

/// Rows the importer offers per second of fixture: hr + gravity + skin temp,
/// and one beat every other second.
int _rowsFor(int secs) => secs * 3 + (secs + 1) ~/ 2;

/// A day this device already holds — the same shape as a band-derived row.
Future<void> _seedMeasured(String day) => LocalDb.putDayResult(
      dayId: day,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({'date': day, 'source': 'onehz', 'real': true}),
      windowJson: '{}',
      rhr: 50.0,
      series: {'rhr': 50.0},
    );

Future<Map<String, Object?>?> _servedDay(String day) async {
  final db = await LocalDb.instance;
  final rows = await db.query('day_result',
      where: 'day_id = ?', whereArgs: [day], orderBy: 'algo_version DESC');
  return rows.isEmpty ? null : rows.first;
}

/// An engine whose every import day fails, to check the failure is reported.
class _FailingEngine extends DerivationEngine {
  @override
  Future<int> deriveImportedDays(
    Substrate sub,
    Profile profile,
    Set<String> dates, {
    void Function(String day)? onDayDone,
    void Function(String day)? onDayKept,
    void Function(String day, Object error)? onDayFailed,
    int? resetGeneration,
      bool incomplete = false,
  }) async {
    for (final d in dates) {
      onDayFailed?.call(d, StateError('derive exploded'));
    }
    return 0;
  }

  @override
  Future<void> finalizeImport(Profile profile) async {}
}

void main() {
  late Directory tmp;
  var dbSeq = 0;

  /// A fresh, empty app database for each test.
  Future<void> freshAppDb() async {
    await LocalDb.close();
    LocalDb.dbName = 'openstrap_noop_preflight_${dbSeq++}.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  }

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = await Directory.systemTemp.createTemp('noop_preflight');
  });

  setUp(freshAppDb);

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    for (var i = 0; i < dbSeq; i++) {
      await databaseFactory
          .deleteDatabase(p.join(dir, 'openstrap_noop_preflight_$i.db'));
    }
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('a backup the app already holds is not read, and says so', () async {
    final days = [for (var d = 10; d <= 14; d++) (2026, 8, d)];
    final path = await _writeNoopDb(tmp, 'dup.sqlite', [
      for (final (y, m, d) in days) (_local(y, m, d, 12), 600),
    ]);
    for (final (y, m, d) in days) {
      await _seedMeasured(_date(y, m, d));
    }

    final res = await NoopImporter.importFile(
        path, const Profile(), DerivationEngine());

    expect(res.days, 0);
    expect(res.rows, 0,
        reason: 'every date is already held, so no sample needs reading');
    expect(res.keptDates, {for (final (y, m, d) in days) _date(y, m, d)});
    expect(res.failedDates, isEmpty);
    for (final (y, m, d) in days) {
      final row = await _servedDay(_date(y, m, d));
      expect(jsonDecode(row!['payload_json'] as String)['real'], true,
          reason: 'a kept day is never replaced');
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('a new night after a run of duplicates derives exactly as in a full '
      'import, with its previous evening', () async {
    // Five held days at noon, then the evening of the fifth running across
    // midnight into a NEW sixth day.
    final segments = [
      for (var d = 10; d <= 14; d++) (_local(2026, 8, d, 12), 600),
      (_local(2026, 8, 14, 21), 3 * 3600), // 21:00 to midnight
      (_local(2026, 8, 15, 0), 6 * 3600 + 1800), // midnight to 06:30
    ];
    final path = await _writeNoopDb(tmp, 'mixed.sqlite', segments);
    final newDay = _date(2026, 8, 15);

    Future<void> holdFiveDays() async {
      for (var d = 10; d <= 14; d++) {
        await _seedMeasured(_date(2026, 8, d));
      }
    }

    // Reference: the same app state, every date read (no preflight).
    await holdFiveDays();
    NoopBackupImporter.debugSkipHeldDatePreflight = true;
    final NoopImportResult full;
    try {
      full = await NoopImporter.importFile(
          path, const Profile(), DerivationEngine());
    } finally {
      NoopBackupImporter.debugSkipHeldDatePreflight = false;
    }
    expect(full.days, 1);
    expect(full.rows, greaterThan(_rowsFor(3 * 3600 + 6 * 3600 + 1800 + 600)),
        reason: 'the reference read the held days too');
    final reference = await _servedDay(newDay);
    expect(reference, isNotNull);

    // With the preflight.
    await freshAppDb();
    await holdFiveDays();
    final res = await NoopImporter.importFile(
        path, const Profile(), DerivationEngine());

    expect(res.days, 1);
    expect(res.keptDates, {for (var d = 10; d <= 14; d++) _date(2026, 8, d)});
    // Only the 14th (the new night's previous evening) and the 15th are read.
    expect(res.rows, _rowsFor(600) + _rowsFor(3 * 3600) + _rowsFor(6 * 3600 + 1800));

    final got = await _servedDay(newDay);
    expect(got, isNotNull);
    expect(got!['payload_json'], reference!['payload_json'],
        reason: 'skipping held days must not change what a new day derives');
    final held = await _servedDay(_date(2026, 8, 14));
    expect(jsonDecode(held!['payload_json'] as String)['real'], true);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('a held date with step-counter rows is still read', () async {
    final path = await _writeNoopDb(
        tmp, 'steps.sqlite', [(_local(2026, 8, 20, 12), 600)],
        steps: true);
    await _seedMeasured(_date(2026, 8, 20));

    final res = await NoopImporter.importFile(
        path, const Profile(), DerivationEngine());

    expect(res.rows, greaterThan(0),
        reason: 'step banking is unchanged: the date is read');
    expect(res.steps, 599);
    expect(res.keptDates, {_date(2026, 8, 20)});
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('a longer backup still finishes a day an earlier import cut short',
      () async {
    // Backup A was exported in the middle of the night: the 22nd ends at
    // 03:00, so its import snapshot is derived from those hours only. Backup B
    // is a later export of the same night that runs on to 08:00.
    final pathA = await _writeNoopDb(
        tmp, 'cut.sqlite', [(_local(2026, 8, 22, 0), 3 * 3600)]);
    final pathB = await _writeNoopDb(
        tmp, 'longer.sqlite', [(_local(2026, 8, 22, 0), 8 * 3600)]);
    final day = _date(2026, 8, 22);

    // Reference: import A, then B with every date read (no preflight).
    await NoopImporter.importFile(pathA, const Profile(), DerivationEngine());
    final cut = await _servedDay(day);
    expect(jsonDecode(cut!['payload_json'] as String)['import_snapshot'], true);
    NoopBackupImporter.debugSkipHeldDatePreflight = true;
    try {
      await NoopImporter.importFile(pathB, const Profile(), DerivationEngine());
    } finally {
      NoopBackupImporter.debugSkipHeldDatePreflight = false;
    }
    final reference = await _servedDay(day);
    expect(reference!['payload_json'], isNot(cut['payload_json']),
        reason: 'a full read extends the morning-only snapshot');

    // With the preflight: B must still be read for that day and extend it.
    await freshAppDb();
    await NoopImporter.importFile(pathA, const Profile(), DerivationEngine());
    final res = await NoopImporter.importFile(
        pathB, const Profile(), DerivationEngine());
    expect(res.days, 1);
    expect(res.keptDates, isEmpty);
    expect((await _servedDay(day))!['payload_json'], reference['payload_json']);

    // The same longer backup again reaches no further: not read, kept.
    final again = await NoopImporter.importFile(
        pathB, const Profile(), DerivationEngine());
    expect(again.rows, 0);
    expect(again.keptDates, {day});
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('a day that fails to derive is reported as failed, not as nothing',
      () async {
    final path = await _writeNoopDb(
        tmp, 'fail.sqlite', [(_local(2026, 8, 25, 12), 600)]);

    final res =
        await NoopImporter.importFile(path, const Profile(), _FailingEngine());

    expect(res.days, 0);
    expect(res.failedDates.keys, [_date(2026, 8, 25)]);
    expect(res.failedDates.values.single, contains('derive exploded'));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('the real engine reports a second half that times out as failed',
      () async {
    final path = await _writeNoopDb(
        tmp, 'timeout.sqlite', [(_local(2026, 8, 26, 12), 600)]);
    DerivationEngine.debugFailSecondHalfDays = {_date(2026, 8, 26)};
    final NoopImportResult res;
    try {
      res = await NoopImporter.importFile(
          path, const Profile(), DerivationEngine());
    } finally {
      DerivationEngine.debugFailSecondHalfDays = {};
    }

    expect(res.days, 0);
    expect(res.failedDates.keys, [_date(2026, 8, 26)]);
  }, timeout: const Timeout(Duration(minutes: 5)));
}

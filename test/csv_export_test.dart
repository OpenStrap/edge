// CSV export — escaping, absence, and that every query actually runs.
//
// The escaping half is ordinary RFC 4180. The half worth caring about is that
// a null becomes an EMPTY field: nobody can recover "not measured" from a 0
// once the file is in a spreadsheet, and a column of zeroes where a metric was
// never computed is a fabrication the user will then average.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart' show kAlgoVersion;
import 'package:openstrap_edge/data/csv_export.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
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
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getLibraryPath() async => root;
  @override
  Future<String?> getDownloadsPath() async => root;
}

void main() {
  group('csvField', () {
    test('leaves a plain value alone', () {
      expect(csvField('run'), 'run');
      expect(csvField(42), '42');
    });

    test('an absent value is an empty field, not a zero and not "null"', () {
      expect(csvField(null), '');
      expect(csvField(null), isNot('0'));
      expect(csvField(null), isNot('null'));
    });

    test('a real zero still prints as zero', () {
      // Absence and zero have to stay distinguishable in the file too.
      expect(csvField(0), '0');
      expect(csvField(0.0), '0');
    });

    test('a whole double drops its decimal', () {
      // "55.0" in a resting-HR column implies a precision the metric does not
      // have.
      expect(csvField(55.0), '55');
      expect(csvField(55.5), '55.5');
    });

    test('quotes a field containing a comma, quote or newline', () {
      expect(csvField('felt rough, slept badly'), '"felt rough, slept badly"');
      expect(csvField('he said "fine"'), '"he said ""fine"""');
      expect(csvField('line one\nline two'), '"line one\nline two"');
      expect(csvField('carriage\rreturn'), '"carriage\rreturn"');
    });
  });

  group('renderCsv', () {
    test('writes a header and one line per row', () {
      final out = renderCsv(
        ['date', 'rhr'],
        [
          {'date': '2026-06-01', 'rhr': 52},
          {'date': '2026-06-02', 'rhr': 54},
        ],
      );
      expect(out.trim().split('\n'), [
        'date,rhr',
        '2026-06-01,52',
        '2026-06-02,54',
      ]);
    });

    test('a column missing from a row is empty, not dropped', () {
      // Every line must have the same field count or the file will not parse.
      final out = renderCsv(
        ['date', 'rhr', 'hrv'],
        [
          {'date': '2026-06-01', 'rhr': 52},
        ],
      );
      expect(out.trim().split('\n').last, '2026-06-01,52,');
      expect(out.trim().split('\n').last.split(',').length, 3);
    });

    test('no rows still produces a usable header', () {
      expect(renderCsv(['date', 'rhr'], const []).trim(), 'date,rhr');
    });
  });

  group('the export sets themselves', () {
    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      LocalDb.dbName = 'openstrap_csv_export_test.db';
      await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
      );
    });

    tearDownAll(() async => LocalDb.close());

    test('every set has a unique name and a non-empty header', () {
      final names = kCsvExportSets.map((s) => s.name).toList();
      expect(names.toSet().length, names.length);
      for (final s in kCsvExportSets) {
        expect(s.columns, isNotEmpty);
        expect(s.columns.toSet().length, s.columns.length,
            reason: '${s.name} has a duplicate column');
      }
    });

    test('every query parses and runs against the real schema', () async {
      // The failure mode this guards: a view gets renamed or loses a column,
      // and the export quietly produces a file of empty fields. SQLite throws
      // on an unknown column or table, so simply running each one is the
      // check — it is the declared-columns test below that catches a header
      // drifting away from what the query returns.
      final db = await LocalDb.instance;
      for (final s in kCsvExportSets) {
        await expectLater(
          db.rawQuery(s.sql),
          completes,
          reason: '${s.name} does not run against the current schema',
        );
      }
    });

    test('nutrition carries iron, calcium and the note', () async {
      final db = await LocalDb.instance;
      await db.insert('food_entry', {
        'date': '2026-06-02',
        'meal': 'lunch',
        'label': 'spinach',
        'iron_mg': 2.7,
        'calcium_mg': 99.0,
        'note': 'post-run',
        'created_at': 1,
        'updated_at': 1,
      });
      final set = kCsvExportSets.firstWhere((s) => s.name == 'nutrition');
      final rows = await db.rawQuery(set.sql);
      expect(rows, hasLength(1));
      for (final c in set.columns) {
        expect(rows.first.containsKey(c), isTrue, reason: 'no $c in the row');
      }
      expect(rows.first['iron_mg'], 2.7);
      expect(rows.first['calcium_mg'], 99.0);
      expect(rows.first['note'], 'post-run');
    });

    test('a daily row comes back under the declared column names', () async {
      final db = await LocalDb.instance;
      await db.insert('metric_series', {
        'date': '2026-06-01',
        'key': 'rhr',
        'value': 52.0,
      });
      await db.insert('metric_series', {
        'date': '2026-06-01',
        'key': 'readiness',
        'value': 71.0,
      });

      final daily = kCsvExportSets.firstWhere((s) => s.name == 'daily');
      final rows = await db.rawQuery(daily.sql);
      expect(rows, hasLength(1));
      for (final c in daily.columns) {
        expect(rows.first.containsKey(c), isTrue,
            reason: '"$c" is declared but the query does not return it');
      }
      expect(rows.first['resting_hr'], 52.0);
      expect(rows.first['readiness'], 71.0);

      // And a metric that was never computed stays absent all the way into the
      // rendered file.
      final csv = renderCsv(daily.columns, rows);
      final line = csv.trim().split('\n').last.split(',');
      expect(line[daily.columns.indexOf('hrv')], '');
      expect(line[daily.columns.indexOf('resting_hr')], '52');
    });

    test('the cycle set carries symptom-only days, not just period starts',
        () async {
      final db = await LocalDb.instance;
      // Two independent writers: _logStart writes cycle_log, _toggleSymptom
      // writes cycle_symptom. A LEFT JOIN off cycle_log dropped every day that
      // only ever had symptoms.
      await db.insert('cycle_log',
          {'date': '2026-04-01', 'kind': 'start', 'note': ''});
      await db.insert('cycle_symptom', {
        'date': '2026-04-05',
        'symptoms_json': '["cramps","headache"]',
        'note': 'rough one',
        'updated_at': 1,
      });

      final cycle = kCsvExportSets.firstWhere((s) => s.name == 'cycle');
      final rows = await db.rawQuery(cycle.sql);
      expect(rows.map((r) => r['date']), ['2026-04-01', '2026-04-05']);
      final symptomOnly = rows.last;
      expect(symptomOnly['kind'], '');
      // The symptom entry's note has its own column; `note` is the marker's.
      expect(symptomOnly['note'], '');
      expect(symptomOnly['symptom_note'], 'rough one');
      expect({...symptomOnly, ...cycle.addColumns!(symptomOnly)}['symptoms'],
          'cramps; headache');
    });

    test('the journal set exports tags as a list, not the JSON document',
        () async {
      final db = await LocalDb.instance;
      await db.insert('journal', {
        'date': '2026-04-09',
        'tags_json': '["stressed","alcohol"]',
        'note': 'late night',
        'updated_at': 1,
      });
      await db.insert('journal', {
        'date': '2026-04-10',
        'tags_json': 'not json',
        'note': '',
        'updated_at': 1,
      });

      final journal = kCsvExportSets.firstWhere((s) => s.name == 'journal');
      final rows = [
        for (final r in await db.rawQuery(journal.sql))
          {...r, ...journal.addColumns!(r)},
      ];
      final tagged = rows.firstWhere((r) => r['date'] == '2026-04-09');
      expect(tagged['tags'], 'stressed; alcohol');
      // A malformed doc costs the reader nothing — it comes through verbatim
      // rather than taking the row (or the whole set) down.
      final broken = rows.firstWhere((r) => r['date'] == '2026-04-10');
      expect(broken['tags'], 'not json');
    });

    test('no export set calls a JSON1 function', () {
      // Some Android SQLite builds ship without JSON1; a json_*() call there
      // throws and the whole set silently drops out of the export.
      for (final s in kCsvExportSets) {
        expect(s.sql, isNot(matches(RegExp(r'json_\w+\s*\('))), reason: s.name);
      }
    });

    test('a private session\'s sets stay out of the strength set', () async {
      final db = await LocalDb.instance;
      // The exportCsvFiles group reopens this same file and reads strength_set.
      addTearDown(() async {
        await db.delete('strength_set', where: "session_id IN ('pub','priv')");
        await db.delete('sessions', where: "id IN ('pub','priv')");
      });
      for (final (id, private) in [('pub', 0), ('priv', 1)]) {
        await db.insert('sessions', {
          'id': id,
          'start_ts': 1,
          'type': 'weights',
          'status': 'done',
          'private': private,
          'created_at': 1,
        });
        await db.insert('strength_set', {
          'session_id': id,
          'seq': 0,
          'exercise_key': 'squat',
          'set_index': 0,
          'reps': 5,
          'at_ts': 1,
        });
      }

      final strength = kCsvExportSets.firstWhere((s) => s.name == 'strength');
      final rows = await db.rawQuery(strength.sql);
      expect(rows.map((r) => r['session_id']), ['pub']);
    });
  });

  group('formula injection', () {
    test('neutralises a text cell a spreadsheet would execute', () {
      // These files go through a share sheet, so whoever opens the spreadsheet
      // runs whatever the cell evaluates to.
      for (final leader in ['=', '+', '-', '@', '\t', '\r']) {
        final out = csvField('${leader}cmd|calc');
        expect(out.startsWith("'") || out.startsWith('"\''), isTrue,
            reason: 'a cell starting "$leader" was left executable');
      }
    });

    test('a negative number stays a number', () {
      // Only strings are prefixed. Quoting every negative delta in the file
      // would make the numeric columns unusable.
      expect(csvField(-5), '-5');
      expect(csvField(-5.5), '-5.5');
      expect(csvField(-5.0), '-5');
    });

    test('ordinary text is untouched', () {
      expect(csvField('felt rough'), 'felt rough');
      expect(csvField('2026-06-01'), '2026-06-01');
    });
  });

  group('exportCsvFiles', () {
    late Directory tmp;

    setUpAll(() async {
      tmp = await Directory.systemTemp.createTemp('openstrap_csv_files_');
      PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    });

    tearDownAll(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('writes a BOM, skips empty sets, and reports failures', () async {
      final db = await LocalDb.instance;
      await db.insert('metric_series', {
        'date': '2026-07-01',
        'key': 'rhr',
        'value': 51.0,
      });

      const broken = CsvExportSet(
        name: 'broken',
        title: 'Broken',
        columns: ['x'],
        sql: 'SELECT x FROM a_table_that_does_not_exist',
      );
      final daily = kCsvExportSets.firstWhere((s) => s.name == 'daily');
      final labs = kCsvExportSets.firstWhere((s) => s.name == 'labs');

      // Explicit stamps throughout this group: run directories are named by
      // timestamp and pruned newest-first, so a `now()` default here would
      // outrank the fixed dates the later tests use.
      final result = await exportCsvFiles(
        [daily, labs, broken],
        now: DateTime(2026, 1, 1),
      );

      expect(result.paths, hasLength(1), reason: 'labs is empty, so no file');
      expect(result.failed, ['broken']);
      expect(result.hasFailures, isTrue);
      expect(result.isEmpty, isFalse);

      final bytes = await File(result.paths.single).readAsBytes();
      expect(bytes.take(3), [0xEF, 0xBB, 0xBF],
          reason: 'without the BOM, Excel on Windows mangles every note');
    });

    test('a date range keeps only rows on those local days', () async {
      final db = await LocalDb.instance;
      for (final d in ['2026-03-01', '2026-03-05', '2026-03-09']) {
        await db.insert('metric_series', {'date': d, 'key': 'rhr', 'value': 50.0});
      }
      final metrics = kCsvExportSets.firstWhere((s) => s.name == 'metrics');
      final res = await exportCsvFiles([metrics],
          now: DateTime(2026, 1, 2), from: '2026-03-02', to: '2026-03-09');
      final text = await File(res.paths.single).readAsString();
      expect(text, contains('2026-03-05'));
      expect(text, contains('2026-03-09'));
      expect(text, isNot(contains('2026-03-01')));
      // Timestamped sets resolve their day locally, from their own units.
      final strength = kCsvExportSets.firstWhere((s) => s.name == 'strength');
      final breathing = kCsvExportSets.firstWhere((s) => s.name == 'breathing');
      final noon = DateTime(2026, 3, 5, 12);
      expect(strength.dayOf({'at_ts': noon.millisecondsSinceEpoch ~/ 1000}),
          '2026-03-05');
      expect(breathing.dayOf({'started_at': noon.millisecondsSinceEpoch}),
          '2026-03-05');
    });

    test('vitals only blanks score columns and drops score metric rows',
        () async {
      SharedPreferences.setMockInitialValues({Prefs.vitalsOnly: true});
      final db = await LocalDb.instance;
      for (final k in ['readiness', 'strain', 'rhr']) {
        await db.insert('metric_series',
            {'date': '2026-07-05', 'key': k, 'value': 7.0},
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      final r = await exportCsvFiles(
        [for (final n in ['daily', 'metrics']) kCsvExportSets.firstWhere((s) => s.name == n)],
        now: DateTime(2026, 2, 1),
      );
      final daily = await File(r.paths.firstWhere((x) => x.contains('daily'))).readAsString();
      final metrics = await File(r.paths.firstWhere((x) => x.contains('metrics'))).readAsString();
      expect(metrics, contains('rhr'));
      expect(metrics, isNot(contains('readiness')));
      expect(metrics, isNot(contains('strain')));
      final lines = daily.split('\n');
      final h = lines[0].replaceFirst('\uFEFF', '').split(',');
      final row = lines.firstWhere((l) => l.startsWith('2026-07-05')).split(',');
      expect(row[h.indexOf('readiness')], '');
      expect(row[h.indexOf('strain')], '');
      SharedPreferences.setMockInitialValues({});
    });

    test('an export does not delete the previous run out from under a share',
        () async {
      // exportCsvFiles returns BEFORE the caller finishes handing the files to
      // a share sheet, and the share target reads them lazily. A run that
      // wiped every earlier run would delete files a still-open share session
      // was about to read.
      final daily = kCsvExportSets.firstWhere((s) => s.name == 'daily');
      final first = await exportCsvFiles([daily], now: DateTime(2026, 7, 1));
      final second = await exportCsvFiles([daily], now: DateTime(2026, 7, 2));

      expect(File(first.paths.single).existsSync(), isTrue,
          reason: 'the previous run must survive the next one starting');
      expect(File(second.paths.single).existsSync(), isTrue);
    });

    test('copies stay bounded rather than accumulating forever', () async {
      // The other half of the trade: these are plaintext health files, so old
      // runs are still cleaned up — just not the one that may still be in use.
      final daily = kCsvExportSets.firstWhere((s) => s.name == 'daily');
      final oldest = await exportCsvFiles([daily], now: DateTime(2026, 8, 1));
      await exportCsvFiles([daily], now: DateTime(2026, 8, 2));
      final newest = await exportCsvFiles([daily], now: DateTime(2026, 8, 3));

      expect(File(oldest.paths.single).existsSync(), isFalse);
      expect(File(newest.paths.single).existsSync(), isTrue);

      final parent = Directory(p.dirname(p.dirname(newest.paths.single)));
      expect(parent.listSync().whereType<Directory>(), hasLength(2));
    });

    test('nothing to export is not the same as everything failing', () async {
      const broken = CsvExportSet(
        name: 'broken',
        title: 'Broken',
        columns: ['x'],
        sql: 'SELECT x FROM nope',
      );
      final labs = kCsvExportSets.firstWhere((s) => s.name == 'labs');

      final empty = await exportCsvFiles([labs], now: DateTime(2026, 9, 1));
      expect(empty.isEmpty, isTrue);
      expect(empty.hasFailures, isFalse);
      // the run directory is still reported, so a later file can join it
      expect(empty.dir, isNotNull);

      final failed = await exportCsvFiles([broken], now: DateTime(2026, 9, 2));
      expect(failed.isEmpty, isTrue);
      expect(failed.hasFailures, isTrue);
    });

    test('a clock set back does not prune the run being written', () async {
      // Earlier runs carry later stamps than this one, so a plain
      // newest-first prune would delete the new directory before any write.
      final db = await LocalDb.instance;
      await db.insert(
          'metric_series', {'date': '2026-07-01', 'key': 'rhr', 'value': 51.0},
          conflictAlgorithm: ConflictAlgorithm.replace);
      final daily = kCsvExportSets.firstWhere((s) => s.name == 'daily');
      // Two runs with later stamps, made here so the test stands alone.
      final a = await exportCsvFiles([daily], now: DateTime(2026, 12, 1));
      final b = await exportCsvFiles([daily], now: DateTime(2026, 12, 2));
      final result = await exportCsvFiles([daily], now: DateTime(2025, 1, 1));

      expect(result.failed, isEmpty);
      expect(File(result.paths.single).existsSync(), isTrue);
      expect(File(b.paths.single).existsSync(), isTrue);
      expect(File(a.paths.single).existsSync(), isFalse);
    });

    test('an empty run does not take a kept slot from a real one', () async {
      final db = await LocalDb.instance;
      await db.insert(
          'metric_series', {'date': '2026-07-01', 'key': 'rhr', 'value': 51.0},
          conflictAlgorithm: ConflictAlgorithm.replace);
      final daily = kCsvExportSets.firstWhere((s) => s.name == 'daily');
      final labs = kCsvExportSets.firstWhere((s) => s.name == 'labs');
      final a = await exportCsvFiles([daily], now: DateTime(2026, 12, 10));
      await exportCsvFiles([labs], now: DateTime(2026, 12, 11));
      await exportCsvFiles([daily], now: DateTime(2026, 12, 12));
      expect(File(a.paths.single).existsSync(), isTrue);
    });

    test('a fresh empty run dir (export in flight) is not pruned', () async {
      final daily = kCsvExportSets.firstWhere((s) => s.name == 'daily');
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final inflight = Directory(p.join(tmp.path, 'openstrap_csv', '$stamp'))
        ..createSync(recursive: true);
      await exportCsvFiles([daily], now: DateTime(2026, 12, 13));
      expect(inflight.existsSync(), isTrue);
    });

    test('a fresh empty run does not push out the previous real run',
        () async {
      final db = await LocalDb.instance;
      await db.insert(
          'metric_series', {'date': '2026-07-01', 'key': 'rhr', 'value': 51.0},
          conflictAlgorithm: ConflictAlgorithm.replace);
      final daily = kCsvExportSets.firstWhere((s) => s.name == 'daily');
      final labs = kCsvExportSets.firstWhere((s) => s.name == 'labs');
      final t = DateTime.now();
      final a = await exportCsvFiles([daily],
          now: t.subtract(const Duration(seconds: 30)));
      final b = await exportCsvFiles([labs],
          now: t.subtract(const Duration(seconds: 20)));
      expect(b.isEmpty, isTrue);
      await exportCsvFiles([daily],
          now: t.subtract(const Duration(seconds: 10)));
      expect(File(a.paths.single).existsSync(), isTrue);
    });

    test('strength rows carry the exercise name, not just its key', () async {
      final db = await LocalDb.instance;
      for (final (seq, key) in [
        (0, 'wger:eb9476ac-2c00-4f49-a40f-f81682161a75'),
        (1, 'retired_lift'),
      ]) {
        await db.insert('strength_set', {
          'session_id': 's1',
          'seq': seq,
          'exercise_key': key,
          'set_index': 0,
          'reps': 8,
          'load_kg': 14.0,
          'at_ts': 1767225600 + seq,
        });
      }
      final strength = kCsvExportSets.firstWhere((s) => s.name == 'strength');
      final result = await exportCsvFiles([strength], now: DateTime(2026, 9, 3));
      final lines =
          (await File(result.paths.single).readAsString()).trim().split('\n');
      expect(lines.first, startsWith('at_ts,session_id,exercise,exercise_name,'));
      expect(lines[1], contains(',Alternating dumbbell hammer curl,'));
      expect(lines[2], contains(',retired_lift,,'),
          reason: 'an unknown key has no name, so the field is empty');
    });

    test('medication dose is blank for skipped or untaken rows', () async {
      final db = await LocalDb.instance;
      await db.insert('med_def', {
        'key': 'mx',
        'label': 'Mx',
        'dose_value': 10.0,
        'dose_unit': 'mg',
        'created_at': 1,
      });
      await db.insert('med_dose', {
        'med_key': 'mx', 'date': '2026-09-01', 'slot_min': 480,
        'taken_ts': null, 'skipped': 1, 'updated_at': 1,
      });
      await db.insert('med_dose', {
        'med_key': 'mx', 'date': '2026-09-02', 'slot_min': 480,
        'taken_ts': 1788300000, 'skipped': 0, 'updated_at': 1,
      });
      final med = kCsvExportSets.firstWhere((s) => s.name == 'medication');
      final result = await exportCsvFiles([med], now: DateTime(2026, 9, 3));
      final lines =
          (await File(result.paths.single).readAsString()).trim().split('\n');
      final skipped = lines.firstWhere((l) => l.startsWith('2026-09-01,Mx'));
      final taken = lines.firstWhere((l) => l.startsWith('2026-09-02,Mx'));
      expect(skipped, contains(',1,,mg,'), reason: 'skipped: dose is empty');
      expect(taken, contains(',0,10,mg,'));
    });

    test('sleep stages export through Dart when JSON1 is off',
        () async {
      // LAST in the group, with the newest stamps: runs are pruned newest-first,
      // so earlier stamps would delete these files before they are read. Far
      // ahead, because some tests above stamp their runs with the real clock.
      await LocalDb.putDayResult(
        dayId: '2026-03-01',
        algoVersion: kAlgoVersion,
        payloadJson: jsonEncode({
          'series': {
            'hypnogram': [
              {'start': 200, 'end': 300, 'stage': 'rem'},
              {'start': 100, 'end': 200, 'stage': 'light'},
            ],
          },
        }),
        windowJson: '{}',
      );
      final real = [
        for (final n in ['sleep'])
          kCsvExportSets.firstWhere((s) => s.name == n),
      ];
      // Same names and columns, SQL that can only fail: if the Dart path is
      // really taken, that SQL is never run.
      final brokenSql = [
        for (final s in real)
          CsvExportSet(
            name: s.name,
            title: s.title,
            columns: s.columns,
            sql: 'SELECT x FROM a_table_that_does_not_exist',
          ),
      ];
      try {
        LocalDb.debugJson1 = true;
        final viaSql = await exportCsvFiles(real, now: DateTime(2100, 1, 1));
        LocalDb.debugJson1 = false;
        final viaDart =
            await exportCsvFiles(brokenSql, now: DateTime(2100, 1, 2));
        expect(viaDart.failed, isEmpty);
        expect(viaDart.paths, hasLength(1));
        for (var i = 0; i < 1; i++) {
          expect(await File(viaDart.paths[i]).readAsBytes(),
              equals(await File(viaSql.paths[i]).readAsBytes()));
        }
        // And with JSON1 on, the broken SQL does run, and fails.
        LocalDb.debugJson1 = true;
        final broken =
            await exportCsvFiles(brokenSql, now: DateTime(2100, 1, 3));
        expect(broken.failed, hasLength(1));
      } finally {
        LocalDb.debugJson1 = null;
      }
    });

    test('a ranged sleep and heart-rate export match the full one', () async {
      // Newest stamps: see the test above. 25 days crosses a slice boundary.
      final days = [
        for (var i = 1; i <= 25; i++) '2026-04-${'$i'.padLeft(2, '0')}',
      ];
      for (var i = 0; i < days.length; i++) {
        await LocalDb.putDayResult(
          dayId: days[i],
          algoVersion: kAlgoVersion,
          payloadJson: jsonEncode({
            'series': {
              'hypnogram': [
                {'start': i, 'end': i + 1, 'stage': 'rem'},
              ],
              'hr_curve': [
                {'t': 1775000000 + i * 86400, 'v': 60},
              ],
            },
          }),
          windowJson: '{}',
        );
      }
      final sleep = kCsvExportSets.firstWhere((s) => s.name == 'sleep');
      final ranged = await exportCsvFiles([sleep],
          now: DateTime(2100, 2, 1), from: days[2], to: days[4]);
      final dates = (await File(ranged.paths.single).readAsString())
          .trim()
          .split('\n')
          .skip(1)
          .map((l) => l.split(',').first);
      expect(dates, days.sublist(2, 5));

      final path = await exportHeartRateCsv(days.first, days.last,
          now: DateTime(2100, 2, 2));
      final bytes = await File(path!).readAsBytes();
      expect(bytes.take(3), [0xEF, 0xBB, 0xBF]);
      final lines = utf8.decode(bytes).trim().split('\n');
      expect(lines, hasLength(26), reason: 'one header, one row per day');
      expect(lines.where((l) => l.startsWith('timestamp,')), hasLength(1),
          reason: 'only the first slice carries the header');
      expect(lines.skip(1).map((l) => int.parse(l.split(',').first)),
          [for (var i = 0; i < 25; i++) 1775000000 + i * 86400]);
    });
  });
}

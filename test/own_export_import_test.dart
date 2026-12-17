// Everything the Export screen writes can be picked on Import, and every
// older export shape still routes where it always did.

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/csv_export.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/nutrition_store.dart';
import 'package:openstrap_edge/import/journal_csv_import.dart' show RejectedRow;
import 'package:openstrap_edge/import/own_export_import.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';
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

/// Records backups and vendor files instead of importing them, and reads the
/// settings database it is handed while it still exists.
class _Spy extends AppState {
  _Spy() : super.forTesting();
  final backup = <String>[];
  final vendor = <String>[];
  final backupPrefs = <String, String>{};

  @override
  Future<int> importEdgeBackup(String path) async {
    backup.add(path);
    final db = await databaseFactory.openDatabase(path,
        options: OpenDatabaseOptions(readOnly: true));
    try {
      for (final r in await db.query('backup_prefs')) {
        backupPrefs[r['key'] as String] = r['value'] as String;
      }
    } catch (_) {
    } finally {
      await db.close();
    }
    return 0;
  }

  @override
  Future<int> importWhoopCsvs(List<String> paths,
      {void Function(int days)? onProgress}) async {
    vendor.addAll(paths);
    return 0;
  }
}

List<int> _zipOf(Map<String, String> members) {
  final a = Archive();
  members.forEach((name, body) {
    final bytes = utf8.encode(body);
    a.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  return ZipEncoder().encode(a);
}

const _bom = '﻿';
const _settings = '${_bom}key,type,value\n'
    'clock_format,string,24h\n'
    'notif_quiet_start,int,22\n'
    // A value the export neutralised as a would-be formula.
    "ai_morning_min,int,'-5\n"
    'local_profile_json,string,"{""sex"":""m"",""age"":30}"\n';
const _daily = '${_bom}date,readiness,resting_hr,hrv,sdnn,resp_rate,stress,'
    'strain,active_calories,total_calories,sleep_min,deep_min,rem_min,'
    'light_min,nap_min,sleep_efficiency,steps,worn_min,source,algo_version\n'
    '2026-11-20,70,52,60,,,,,,,,,,,,,,,band,50\n';
const _journal = '${_bom}date,tags,note\n2026-11-20,,felt good\n';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final root = await Directory.systemTemp.createTemp('own_import_root_');
    PathProviderPlatform.instance = _FakePathProvider(root.path);
    LocalDb.dbName = 'openstrap_own_export_import_test.db';
    final dbDir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dbDir, LocalDb.dbName));
  });
  tearDownAll(LocalDb.close);
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('own_import_');
  });
  tearDown(() => tmp.delete(recursive: true));

  Future<String> write(String name, List<int> bytes) async {
    final f = File(p.join(tmp.path, name));
    await f.writeAsBytes(bytes);
    return f.path;
  }

  test('every sheet the export writes is recognised by its header', () async {
    for (final s in kCsvExportSets) {
      final path = await write('x_${s.name}.csv',
          utf8.encode('$_bom${renderCsv(s.columns, const [])}'));
      expect(await ownCsvKind(path), s.name);
    }
    expect(await ownCsvKind(await write('s.csv', utf8.encode(_settings))),
        'settings');
    expect(
        await ownCsvKind(await write('h.csv',
            utf8.encode(renderCsv(kHeartRateCsvColumns, const [])))),
        'heart_rate');
    expect(
        await ownCsvKind(await write(
            'w.csv', utf8.encode('Cycle start time,Recovery score %\n'))),
        isNull);
  });

  test('an export zip is unpacked: settings restore, journal imports, the '
      'read-only sheet is named', () async {
    final app = _Spy();
    final zip = await write(
        'openstrap_export_2026-12-14.zip',
        _zipOf({
          'openstrap_settings_1.csv': _settings,
          'openstrap_journal_1.csv': _journal,
          'openstrap_daily_1.csv': _daily,
        }));

    final out = await runImport(app, [zip]);

    expect(app.vendor, isEmpty);
    expect(app.backup, hasLength(1));
    expect(app.backupPrefs['clock_format'], '24h');
    expect(app.backupPrefs['ai_morning_min'], '-5',
        reason: "the export's formula guard is undone, not kept");
    expect(app.backupPrefs['local_profile_json'], '{"sex":"m","age":30}');
    expect(out.journalRows, 1);
    expect(out.rejectedRows, isEmpty);
    expect(out.readError, isNull, reason: 'a read-only copy is not a failure');
    final daily = out.files.singleWhere((f) => f.name == 'openstrap_daily_1.csv');
    expect(daily.problem, isTrue);
    expect(daily.summary, contains('.db'));
    expect(out.files.map((f) => f.name), [
      'openstrap_settings_1.csv',
      'openstrap_journal_1.csv',
      'openstrap_daily_1.csv',
    ]);
    // Nothing unpacked or rebuilt outlives the import.
    expect(File(app.backup.single).existsSync(), isFalse);
  });

  test('a lone read-only sheet from an older export is named, not handed to '
      'the vendor importer', () async {
    final app = _Spy();
    final daily = await write('openstrap_daily_1797000000000.csv',
        utf8.encode(_daily));
    final out = await runImport(app, [daily]);
    expect(app.vendor, isEmpty);
    expect(out.files.single.summary, contains('spreadsheet copy'));
    expect(out.nothingLanded, isTrue);
  });

  test('legacy shapes route as before', () async {
    final app = _Spy();
    final journal =
        await write('openstrap_journal_1797000000000.csv', utf8.encode(_journal));
    final whoop = await write(
        'my_whoop_data.zip',
        _zipOf({
          'physiological_cycles.csv': 'Cycle start time,Recovery score %\n',
          'sleeps.csv': 'Cycle start time,Sleep performance %\n',
          'workouts.csv': 'Workout start time,Activity name\n',
        }));
    // A zip holding anything that is not ours is not unpacked.
    final mixed = await write(
        'mixed.zip',
        _zipOf({
          'openstrap_daily_1.csv': _daily,
          'physiological_cycles.csv': 'Cycle start time,Recovery score %\n',
          'sleeps.csv': 'Cycle start time,Sleep performance %\n',
        }));
    final legacyDb = await write('openstrap_export_1797000000000.db',
        utf8.encode('x'));

    final out = await runImport(app, [journal, whoop, mixed, legacyDb]);

    expect(out.journalRows, 1);
    expect(app.vendor, [whoop, mixed]);
    expect(app.backup, [legacyDb]);
    expect(out.rejectedRows, isEmpty);
  });

  test('settings CSV export → import restores the same preferences', () async {
    SharedPreferences.setMockInitialValues({
      'clock_format': '24h',
      'notif_quiet_start': 22,
      'local_profile_json': '{"sex":"f","age":40,"name":"A, \\"B\\""}',
    });
    final csv = await exportSettingsCsv();
    final dbPath = await settingsCsvToBackupDb(csv!, tmp);
    SharedPreferences.setMockInitialValues({});
    await LocalDb.importFromDbFile(dbPath);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('clock_format'), '24h');
    expect(prefs.getInt('notif_quiet_start'), 22);
    expect(prefs.getString('local_profile_json'),
        '{"sex":"f","age":40,"name":"A, \\"B\\""}');
  });

  test('a settings sheet with no setting in it is refused, not "already set"',
      () async {
    final path = await write(
        'openstrap_settings_empty.csv', utf8.encode('${_bom}key,type,value\nbroken\n'));
    await expectLater(settingsCsvToBackupDb(path, tmp),
        throwsA(isA<SettingsCsvFormatException>()));
  });

  test('a line in a settings sheet that is not a setting is named, the rest '
      'still goes through', () async {
    final path = await write('openstrap_settings_odd.csv', utf8.encode(
        '${_bom}key,type,value\nclock_format,string,24h\nbroken\n,,\n'));
    final skipped = <RejectedRow>[];
    final dbPath = await settingsCsvToBackupDb(path, tmp, skipped: skipped);
    expect(skipped.map((x) => x.line), [3],
        reason: 'a blank trailing row is not a line worth naming');
    final db = await databaseFactory.openDatabase(dbPath,
        options: OpenDatabaseOptions(readOnly: true));
    try {
      expect((await db.query('backup_prefs')).single['key'], 'clock_format');
    } finally {
      await db.close();
    }
  });

  test('a settings sheet saved with bare CR line endings is still recognised',
      () async {
    final path = await write('s_cr.csv',
        utf8.encode('${_bom}key,type,value\rclock_format,string,24h\r'));
    expect(await ownCsvKind(path), 'settings');
  });

  test('settings CSV carries which credentials to re-enter, never the '
      'credential', () async {
    SharedPreferences.setMockInitialValues({
      'clock_format': '24h',
      'coach_api_key_present': true,
    });
    final csv = await exportSettingsCsv();
    final text = await File(csv!).readAsString();
    expect(text, contains('coach_api_key,$kSettingsCsvSecretType,'));
    final dbPath = await settingsCsvToBackupDb(csv, tmp);
    final db = await databaseFactory.openDatabase(dbPath,
        options: OpenDatabaseOptions(readOnly: true));
    try {
      expect((await db.query('backup_secrets')).single['key'], 'coach_api_key');
      expect(await db.query('backup_prefs', where: 'key = ?',
          whereArgs: ['coach_api_key']), isEmpty);
    } finally {
      await db.close();
    }
  });

  test('the declared reproductive state never leaves in a settings export',
      () async {
    SharedPreferences.setMockInitialValues({
      'local_profile_json': '{"sex":"f","track_cycle":true,"repro_state":"cycling"}',
    });
    final csv = await exportSettingsCsv();
    final text = await File(csv!).readAsString();
    expect(text, isNot(contains('repro_state')));
    expect(text, contains('track_cycle'));
  });

  test('a damaged zip named as ours is reported against that file', () async {
    final app = _Spy();
    final bytes = _zipOf({'openstrap_journal_1.csv': _journal});
    final broken = await write('openstrap_export_2026-12-14.zip',
        bytes.sublist(0, bytes.length ~/ 2));
    final out = await runImport(app, [broken]);
    expect(app.vendor, isEmpty);
    expect(out.files.single.name, 'openstrap_export_2026-12-14.zip');
    expect(out.files.single.problem, isTrue);
  });

  test('a zip entry whose bytes no longer match its checksum is refused',
      () async {
    final app = _Spy();
    final body = utf8.encode(_journal);
    final a = Archive()
      ..addFile(ArchiveFile.noCompress(
          'openstrap_journal_1.csv', body.length, body));
    final bytes = ZipEncoder().encode(a);
    // Same length, one character different: only the CRC can tell.
    final at = latin1.decode(bytes).indexOf(latin1.decode(body));
    expect(at, isNonNegative);
    bytes[at + body.length - 3] ^= 0x01;
    final broken = await write('openstrap_export_2026-12-15.zip', bytes);
    final out = await runImport(app, [broken]);
    expect(app.vendor, isEmpty);
    expect(out.files.single.problem, isTrue);
    expect(out.journalRows, 0);
  });

  test('a deflated entry that inflates past its declared size is refused',
      () async {
    final app = _Spy();
    final body = utf8.encode(_journal * 200);
    final a = Archive()
      ..addFile(ArchiveFile('openstrap_journal_1.csv', body.length, body));
    final bytes = ZipEncoder().encode(a);
    // Declared size cut to 8 bytes in the central directory and the local
    // header, the way a crafted zip would claim it.
    void put(int third, int fourth, int at) {
      for (var i = 0; i + 4 < bytes.length; i++) {
        if (bytes[i] == 0x50 &&
            bytes[i + 1] == 0x4b &&
            bytes[i + 2] == third &&
            bytes[i + 3] == fourth) {
          bytes.setRange(i + at, i + at + 4, [8, 0, 0, 0]);
          return;
        }
      }
      fail('header not found');
    }

    put(0x03, 0x04, 22); // local header: uncompressed size
    put(0x01, 0x02, 24); // central directory: uncompressed size
    final broken = await write('openstrap_export_2026-12-16.zip', bytes);
    final out = await runImport(app, [broken]);
    expect(app.vendor, isEmpty);
    expect(out.files.single.problem, isTrue);
    expect(out.journalRows, 0);
  });

  test('a csv export is read from one snapshot and still writes every set',
      () async {
    final res = await exportCsvFiles(kCsvExportSets, now: DateTime(2026, 1, 4));
    expect(res.failed, isEmpty);
  });

  group('hand-entered sheets come back, once', () {
    setUp(() async {
      final db = await LocalDb.instance;
      for (final t in ['breathing_session', 'cycle_log', 'cycle_symptom', 'food_entry']) {
        await db.delete(t);
      }
    });

    Future<String> exported(String set) async {
      final res = await exportCsvFiles(
          [kCsvExportSets.firstWhere((s) => s.name == set)],
          now: DateTime(2026, 1, 3));
      return res.paths.single;
    }

    test('breathing: same rows after a round trip; a re-import adds nothing',
        () async {
      await LocalDb.putBreathingSession(
          startedAt: 1795132800000, endedAt: 1795133100000,
          pattern: 'box', seconds: 300, coherence: 0.7);
      final csv = await exported('breathing');
      final db = await LocalDb.instance;
      final before = await db.query('breathing_session');
      await db.delete('breathing_session');

      final first = await importOwnSheet('breathing', csv);
      expect((first.added, first.alreadyHere), (1, 0));
      final after = await db.query('breathing_session');
      expect(after.single['coherence'], before.single['coherence']);
      expect(after.single['pattern'], 'box');

      final again = await importOwnSheet('breathing', csv);
      expect((again.added, again.alreadyHere), (0, 1));
    });

    test('cycle (older sheet): markers and symptoms land; an unknown symptom '
        'is refused by line', () async {
      final path = await write('openstrap_cycle_1.csv', utf8.encode(
          '${_bom}date,kind,note,symptoms\n'
          '2026-11-01,start,first day,"[""cramps""]"\n'
          '2026-11-02,,,"[""cramps"",""headache""]"\n'
          '2026-11-03,,,"[""made up""]"\n'
          '2026-11-04,end,,\n'));
      expect(await ownCsvKind(path), 'cycle',
          reason: 'a sheet from before symptom_note is still ours');
      final r = await importOwnSheet('cycle', path);
      expect(r.added, 3);
      expect(r.rejected.map((x) => x.line), [4]);
      final db = await LocalDb.instance;
      final logs = await db.query('cycle_log', orderBy: 'date');
      expect(logs.map((x) => x['kind']), ['start', 'end'],
          reason: 'an end marker is one the app writes, so it comes back');
      expect(logs.first['note'], 'first day');
      expect(await db.query('cycle_symptom'), hasLength(2));
      final again = await importOwnSheet('cycle', path);
      expect((again.added, again.alreadyHere), (0, 3));
    });

    test('nutrition: exported entries are recognised on the same phone; '
        'a fresh phone gets every column back', () async {
      final db = await LocalDb.instance;
      await NutritionDb.put(db, const FoodEntry(
          id: 'f1', date: '2026-11-20', meal: 'lunch', label: 'Soup, "tomato"',
          atTs: 1795176000, quantity: 300, unit: 'ml', kcal: 180,
          proteinG: 6, sodiumMg: 900, source: FoodSource.barcode,
          confirmed: true));
      final csv = await exported('nutrition');

      // The same phone: already here, nothing added twice.
      final same = await importOwnSheet('nutrition', csv);
      expect((same.added, same.alreadyHere), (0, 1));
      expect(await db.query('food_entry'), hasLength(1));

      await db.delete('food_entry');
      final fresh = await importOwnSheet('nutrition', csv);
      expect(fresh.added, 1);
      final row = (await db.query('food_entry')).single;
      expect(row['label'], 'Soup, "tomato"');
      expect(row['unit'], 'ml');
      expect(row['sodium_mg'], 900);
      expect(row['source'], 'barcode');
      expect(row['at_ts'], 1795176000);
    });

    test('cycle: a marker note and a symptom note on one date both survive',
        () async {
      await LocalDb.putCycleLog('2026-11-01', 'start', note: 'marker');
      final db = await LocalDb.instance;
      await db.insert('cycle_symptom', {
        'date': '2026-11-01',
        'symptoms_json': '["cramps"]',
        'note': 'sore',
        'updated_at': 1,
      });
      final csv = await exported('cycle');
      await db.delete('cycle_log');
      await db.delete('cycle_symptom');

      final r = await importOwnSheet('cycle', csv);
      expect(r.added, 1);
      expect((await db.query('cycle_log')).single['note'], 'marker');
      expect((await db.query('cycle_symptom')).single['note'], 'sore');
    });

    test('cycle: a symptoms cell holding a non-string is refused by line, '
        'not the whole file', () async {
      final path = await write('openstrap_cycle_2.csv', utf8.encode(
          '${_bom}date,kind,note,symptoms,symptom_note\n'
          '2026-11-01,,,[1],\n'
          '2026-11-02,,,"[""cramps""]",\n'));
      final r = await importOwnSheet('cycle', path);
      expect(r.rejected.map((x) => x.line), [2]);
      expect(r.added, 1);
    });

    test('nutrition: two identical entries both come back, once', () async {
      final db = await LocalDb.instance;
      for (final id in ['a', 'b']) {
        await NutritionDb.put(db, FoodEntry(
            id: id, date: '2026-11-20', meal: 'snack', label: 'Apple',
            kcal: 50, confirmed: true));
      }
      final csv = await exported('nutrition');

      final same = await importOwnSheet('nutrition', csv);
      expect((same.added, same.alreadyHere), (0, 2));

      await db.delete('food_entry');
      final fresh = await importOwnSheet('nutrition', csv);
      expect((fresh.added, fresh.alreadyHere), (2, 0));
      final again = await importOwnSheet('nutrition', csv);
      expect((again.added, again.alreadyHere), (0, 2));
      expect(await db.query('food_entry'), hasLength(2));

      // One logged by hand, two in the sheet: one is "here", one lands.
      await db.delete('food_entry');
      await NutritionDb.put(db, const FoodEntry(
          id: 'hand', date: '2026-11-20', meal: 'snack', label: 'Apple',
          kcal: 50, confirmed: true));
      final mixed = await importOwnSheet('nutrition', csv);
      expect((mixed.added, mixed.alreadyHere), (1, 1));
    });

    test('nutrition: the same food in another meal is not "already here"',
        () async {
      final db = await LocalDb.instance;
      await NutritionDb.put(db, const FoodEntry(
          id: 'd', date: '2026-11-21', meal: 'dinner', label: 'Rice',
          kcal: 200, confirmed: true));
      final csv = await exported('nutrition');
      await db.delete('food_entry');
      await NutritionDb.put(db, const FoodEntry(
          id: 'b', date: '2026-11-21', meal: 'breakfast', label: 'Rice',
          kcal: 200, confirmed: true));

      final r = await importOwnSheet('nutrition', csv);
      expect((r.added, r.alreadyHere), (1, 0));
      expect(await db.query('food_entry'), hasLength(2));
    });

    test('nutrition: a re-import never overwrites a later edit, and iron, '
        'calcium and the note round-trip', () async {
      final db = await LocalDb.instance;
      await NutritionDb.put(db, const FoodEntry(
          id: 'x', date: '2026-11-20', meal: 'lunch', label: 'Kale',
          kcal: 40, ironMg: 1.5, calciumMg: 150, note: 'with lemon',
          confirmed: true));
      final csv = await exported('nutrition');
      await db.delete('food_entry');

      expect((await importOwnSheet('nutrition', csv)).added, 1);
      final row = (await db.query('food_entry')).single;
      expect(row['iron_mg'], 1.5);
      expect(row['calcium_mg'], 150);
      expect(row['note'], 'with lemon');

      await db.update('food_entry', {'kcal': 60}, where: 'id = ?',
          whereArgs: [row['id']]);
      final again = await importOwnSheet('nutrition', csv);
      expect((again.added, again.alreadyHere), (0, 1));
      expect((await db.query('food_entry')).single['kcal'], 60);
    });

    test('nutrition: a row the phone already holds by id is kept whichever '
        'order the file lists it in', () async {
      final db = await LocalDb.instance;
      await db.delete('food_entry');
      for (final (id, protein) in [('a', 10.0), ('b', 20.0)]) {
        await NutritionDb.put(db, FoodEntry(
            id: id, date: '2026-11-22', meal: 'snack', label: 'Apple',
            kcal: 50, proteinG: protein, confirmed: true));
      }
      final csv = await exported('nutrition');
      final lines = const LineSplitter().convert(await File(csv).readAsString());
      final swapped = await write('openstrap_nutrition_swapped.csv', utf8.encode(
          [lines.first, ...lines.skip(1).toList().reversed].join('\n')));

      for (final file in [csv, swapped]) {
        await db.delete('food_entry');
        expect((await importOwnSheet('nutrition', csv)).added, 2);
        await db.delete('food_entry', where: 'protein_g = ?', whereArgs: [10]);
        final r = await importOwnSheet('nutrition', file);
        expect((r.added, r.alreadyHere), (1, 1));
        expect((await db.query('food_entry')).map((x) => x['protein_g']),
            unorderedEquals([10, 20]));
      }
    });

    test('cycle: a marker already here and a new symptom day report both',
        () async {
      final db = await LocalDb.instance;
      await db.delete('cycle_log');
      await db.delete('cycle_symptom');
      await LocalDb.putCycleLog('2026-11-02', 'start', note: 'mine');
      final path = await write('openstrap_cycle_3.csv', utf8.encode(
          '${_bom}date,kind,note,symptoms,symptom_note\n'
          '2026-11-02,start,theirs,cramps,sore\n'));
      final r = await importOwnSheet('cycle', path);
      expect((r.added, r.alreadyHere), (1, 1));
      expect((await db.query('cycle_log')).single['note'], 'mine');
      expect((await db.query('cycle_symptom')).single['note'], 'sore');
    });

    test('a refused row is reported at the line it starts on, quoted '
        'newlines and all', () async {
      final path = await write('openstrap_cycle_4.csv', utf8.encode(
          '${_bom}date,kind,note,symptoms,symptom_note\n'
          '2026-11-01,start,"two\nlines",,\n'
          '2026-11-03,bogus,,,\n'));
      final r = await importOwnSheet('cycle', path);
      expect(r.rejected.map((x) => x.line), [4]);
    });

    test('a bad nutrition line is refused, the rest of the file lands', () async {
      final set = kCsvExportSets.firstWhere((s) => s.name == 'nutrition');
      // An older sheet, before iron, calcium and note were written.
      final path = await write('openstrap_nutrition_1.csv', utf8.encode(
          '$_bom${set.olderColumns.single.join(',')}\n'
          '2026-11-20,,lunch,Apple,1,piece,95,,,,,,,,manual\n'
          '2026-11-20,,brunch,Toast,1,slice,80,,,,,,,,manual\n'
          '2026-11-21,,dinner,Rice,200,g,lots,,,,,,,,manual\n'
          '2099-01-01,,dinner,Later,1,g,1,,,,,,,,manual\n'));
      final r = await importOwnSheet('nutrition', path);
      expect(r.added, 1);
      expect(r.rejected.map((x) => x.line), [3, 4, 5]);
    });

    test('through runImport: the report names each file and counts entries',
        () async {
      await LocalDb.putBreathingSession(
          startedAt: 1795132800000, endedAt: 1795133100000,
          pattern: 'box', seconds: 300);
      final csv = await exported('breathing');
      final db = await LocalDb.instance;
      await db.delete('breathing_session');
      final steps = <String>[];
      final out = await runImport(_Spy(), [csv], onProgress: steps.add);
      expect(out.entriesAdded, 1);
      expect(out.nothingLanded, isFalse);
      expect(out.files.single.problem, isFalse);
      expect(steps, isNotEmpty, reason: 'the user is told which file is being read');
    });
  });
}

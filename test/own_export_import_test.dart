// Everything the Export screen writes can be picked on Import, and every
// older export shape still routes where it always did.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/csv_export.dart';
import 'package:openstrap_edge/data/cycle_symptoms.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/nutrition_store.dart';
import 'package:openstrap_edge/data/storage_operation.dart';
import 'package:openstrap_edge/import/own_export_import.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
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
  /// What the pretend restore reports having written and having refused.
  int restore = 0, refuse = 0;
  /// The sign-ins the pretend restore says must be entered again.
  List<String> reentry = const [];

  @override
  Future<int> importEdgeBackup(String path, {int? resetGeneration}) async {
    backup.add(path);
    lastImportPrefsRestored = restore;
    lastImportPrefsRefused = refuse;
    lastImportNeedsReentry = reentry;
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
      {void Function(int days)? onProgress, int? resetGeneration}) async {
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

  test('two archives with a sheet of the same name are told apart', () async {
    final app = _Spy();
    final a = await write(
        'openstrap_export_a.zip', _zipOf({'openstrap_daily_1.csv': _daily}));
    final b = await write(
        'openstrap_export_b.zip', _zipOf({'openstrap_daily_1.csv': _daily}));

    final out = await runImport(app, [a, b]);

    expect(out.files.map((f) => f.name), [
      'openstrap_export_a.zip / openstrap_daily_1.csv',
      'openstrap_export_b.zip / openstrap_daily_1.csv',
    ]);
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

  test('a settings sheet that only names a sign-in is not reported as '
      '"already set"', () async {
    final app = _Spy()..reentry = const ['coach_api_key'];
    final path = await write('openstrap_settings_2026-12-19.csv', utf8.encode(
        '${_bom}key,type,value\ncoach_api_key,$kSettingsCsvSecretType,\n'));
    final out = await runImport(app, [path]);
    expect(out.files.single.summary, contains('Sign-ins'));
    expect(out.files.single.summary, isNot(contains('already set')));
    expect(out.needsReentry, ['coach_api_key']);
  });

  test('the declared reproductive state never leaves in a settings export',
      () async {
    SharedPreferences.setMockInitialValues({
      'local_profile_json': '{"sex":"f","track_cycle":true,"repro_state":"cycling",'
          '"cycle_state":{"paused_on":"2026-11-02"}}',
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

  test('a csv export is read from one snapshot and still writes every set',
      () async {
    final res = await exportCsvFiles(kCsvExportSets, now: DateTime(2026, 1, 4));
    expect(res.failed, isEmpty);
  });


  test('a stored zip entry changed without changing its size is refused',
      () async {
    final a = Archive();
    final body = utf8.encode('${_bom}date,tags,note\n2026-11-20,,aaaaaaaa\n');
    a.addFile(ArchiveFile.noCompress('openstrap_journal_1.csv', body.length, body));
    final bytes = ZipEncoder().encode(a);
    final at = utf8.decode(bytes, allowMalformed: true).indexOf('aaaaaaaa');
    expect(at, greaterThan(0));
    bytes[at] = 0x62; // 'b': same size, other data
    final path = await write('openstrap_export_2026-12-15.zip', bytes);
    await expectLater(unpackOwnExportZip(path, tmp),
        throwsA(isA<OwnExportZipException>()));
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

  test('a deflated entry far larger than one read chunk comes out unchanged',
      () async {
    final random = Random(1);
    final body = [
      for (var i = 0; i < 20000; i++)
        '2026-11-20,,${random.nextInt(1 << 32)} ${random.nextInt(1 << 32)}',
    ].join('\n');
    final zip = _zipOf({'openstrap_journal_1.csv': body});
    expect(zip.length, greaterThan(2 * 65536));
    final path = await write('openstrap_export_2026-12-17.zip', zip);
    final out = await unpackOwnExportZip(path, tmp);
    expect(await File(out!.single).readAsBytes(), utf8.encode(body));
  });

  test('a settings row cut short is refused with its line, not dropped',
      () async {
    final path = await write('openstrap_settings_1.csv',
        utf8.encode('${_bom}key,type,value\nclock_format,string,24h\nunits\n'));
    await expectLater(
        settingsCsvToBackupDb(path, tmp),
        throwsA(isA<SettingsCsvFormatException>()
            .having((e) => e.message, 'message', contains('Line 3'))));
  });

  test('a settings sheet with no setting in it is refused, not "already set"',
      () async {
    final path = await write('openstrap_settings_empty.csv',
        utf8.encode('${_bom}key,type,value\n\n'));
    await expectLater(settingsCsvToBackupDb(path, tmp),
        throwsA(isA<SettingsCsvFormatException>()));
  });

  test('a settings row with a fourth cell is refused, a quoted comma is not',
      () async {
    final extra = await write('openstrap_settings_2.csv', utf8.encode(
        '${_bom}key,type,value\nband.strap_name,string,Band,Blue\n'));
    await expectLater(
        settingsCsvToBackupDb(extra, tmp),
        throwsA(isA<SettingsCsvFormatException>()
            .having((e) => e.message, 'message', contains('Line 2'))));
    final quoted = await write('openstrap_settings_3.csv', utf8.encode(
        '${_bom}key,type,value\nband.strap_name,string,"Band,Blue"\n'));
    expect(await File(await settingsCsvToBackupDb(quoted, tmp)).exists(), isTrue);
  });

  test('a settings file picked after a reset finished is not restored',
      () async {
    final path = await write('openstrap_settings_4.csv', utf8.encode(_settings));
    final spy = _Spy();
    // The reset lands while the sheet is being read, before the restore asks
    // for its own generation.
    final out = await runImport(spy, [path], onProgress: (step) {
      if (step.startsWith('Reading')) {
        ResetGate.enter();
        ResetGate.leave();
      }
    });
    expect(spy.backup, isEmpty);
    expect(out.files.single.problem, isTrue);
    expect(out.readError, contains('reset'));
  });

  test('a setting the restore refused is not reported as already set',
      () async {
    final path = await write('openstrap_settings_5.csv', utf8.encode(_settings));
    final spy = _Spy()..refuse = 1;
    final out = await runImport(spy, [path]);
    final file = out.files.single;
    expect(file.problem, isTrue);
    expect(file.summary, contains('could not be read'));
    expect(file.summary, isNot(contains('already')));
    expect(out.prefsRefused, 1);

    // Some written, some refused: both are said.
    final both = _Spy()..restore = 2..refuse = 1;
    final out2 = await runImport(both, [path]);
    expect(out2.files.single.summary, contains('2 settings restored'));
    expect(out2.files.single.summary, contains('could not be read'));
  });

  test('a sheet is refused if a reset finished after the import began',
      () async {
    final path = await write('openstrap_breathing_1.csv', utf8.encode(
        '${_bom}started_at,ended_at,pattern,seconds,coherence\n'
        '1795132800000,1795133100000,box,300,0.7\n'));
    final gen = ResetGate.generation;
    ResetGate.enter();
    ResetGate.leave();
    await expectLater(
        importOwnSheet('breathing', path, resetGeneration: gen),
        throwsStateError);
    final db = await LocalDb.instance;
    expect(await db.query('breathing_session'), isEmpty);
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
      final db = await LocalDb.instance;
      await LocalDb.addCycleLogIfAbsent(db, '2026-11-01', 'start',
          note: 'marker', end: '2026-11-05', afterGap: true);
      await db.insert('cycle_symptom', {
        'date': '2026-11-01',
        'symptoms_json': '["cramps"]',
        'note': 'sore',
        'bleeding': 'heavy',
        'updated_at': 1,
      });
      final csv = await exported('cycle');
      await db.delete('cycle_log');
      await db.delete('cycle_symptom');

      final r = await importOwnSheet('cycle', csv);
      expect(r.added, 1);
      expect(await db.query('cycle_log'), [
        {
          'date': '2026-11-01',
          'kind': 'start',
          'note': 'marker',
          'end_date': '2026-11-05',
          'after_gap': 1,
        }
      ]);
      expect((await db.query('cycle_symptom')).single['bleeding'], 'heavy');
      expect((await db.query('cycle_symptom')).single['note'], 'sore');
      // the sheet writes `a; b`, the import must read that back
      expect((await db.query('cycle_symptom')).single['symptoms_json'],
          '["cramps"]');
    });

    test('cycle: a note without a marker and bleeding of unknown strength '
        'come back', () async {
      final db = await LocalDb.instance;
      await db.insert('cycle_log',
          {'date': '2026-11-01', 'kind': 'note', 'note': 'mine'});
      await LocalDb.saveCycle(const [], {'2026-11-02': kCycleBled});
      final csv = await exported('cycle');
      await db.delete('cycle_log');
      await db.delete('cycle_symptom');
      final r = await importOwnSheet('cycle', csv);
      expect(r.added, 2);
      final note = (await db.query('cycle_log')).single;
      expect((note['kind'], note['note']), ('note', 'mine'));
      expect((await db.query('cycle_symptom')).single['bleeding'], kCycleBled);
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

      // The phone already holds the sheet's FIRST row, from an earlier
      // import of it; the second is missing and has to come back.
      await db.delete('food_entry');
      await importOwnSheet('nutrition', csv);
      final ids = [for (final r in await db.query('food_entry')) r['id'] as String]
        ..sort();
      await db.delete('food_entry', where: 'id = ?', whereArgs: [ids.last]);
      final half = await importOwnSheet('nutrition', csv);
      expect((half.added, half.alreadyHere), (1, 1));
      expect(await db.query('food_entry'), hasLength(2));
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

    test('nutrition: a stored name with stray spaces is still "already here"',
        () async {
      final db = await LocalDb.instance;
      await NutritionDb.put(db, const FoodEntry(
          id: 'spaced', date: '2026-11-20', meal: 'snack', label: ' Apple ',
          kcal: 50, confirmed: true));
      final csv = await exported('nutrition');
      final r = await importOwnSheet('nutrition', csv);
      expect((r.added, r.alreadyHere), (0, 1));
      expect(await db.query('food_entry'), hasLength(1));
    });

    test('nutrition: whether a portion was confirmed comes back from the '
        'sheet, not from a guess', () async {
      final db = await LocalDb.instance;
      await NutritionDb.put(db, const FoodEntry(
          id: 'p', date: '2026-11-20', meal: 'lunch', label: 'Salad',
          source: FoodSource.photo, confirmed: true));
      await NutritionDb.put(db, const FoodEntry(
          id: 'm', date: '2026-11-20', meal: 'snack', label: 'Pear',
          kcal: 60));
      final csv = await exported('nutrition');
      await db.delete('food_entry');

      expect((await importOwnSheet('nutrition', csv)).added, 2);
      final byLabel = {
        for (final r in await db.query('food_entry'))
          r['label']: r['confirmed'],
      };
      // A guess from kcal would have said the reverse for both.
      expect(byLabel, {'Salad': 1, 'Pear': 0});
    });

    test('nutrition: a sheet without the confirmed column still guesses, and '
        'a confirmed cell that is not 0 or 1 is refused', () async {
      final db = await LocalDb.instance;
      final set = kCsvExportSets.firstWhere((s) => s.name == 'nutrition');
      final old = await write('openstrap_nutrition_old.csv', utf8.encode(
          '$_bom${set.olderColumns[1].join(',')}\n'
          '2026-11-20,,lunch,Salad,,g,,,,,,,,,,,photo,\n'
          '2026-11-20,,lunch,Soup,,g,120,,,,,,,,,,photo,\n'));
      expect((await importOwnSheet('nutrition', old)).added, 2);
      final byLabel = {
        for (final r in await db.query('food_entry'))
          r['label']: r['confirmed'],
      };
      expect(byLabel, {'Salad': 0, 'Soup': 1});

      final bad = await write('openstrap_nutrition_bad.csv', utf8.encode(
          '$_bom${set.columns.join(',')}\n'
          '2026-11-21,,lunch,Rice,,g,200,,,,,,,,,,manual,,,yes\n'));
      final r = await importOwnSheet('nutrition', bad);
      expect(r.added, 0);
      expect(r.rejected.single.reason, contains('confirmed'));
    });

    test('nutrition: an edited imported entry does not hold a place in line',
        () async {
      final db = await LocalDb.instance;
      for (final id in ['a', 'b']) {
        await NutritionDb.put(db, FoodEntry(
            id: id, date: '2026-11-20', meal: 'snack', label: 'Apple',
            kcal: 50, confirmed: true));
      }
      final csv = await exported('nutrition');
      // Either row of the sheet may be the one whose entry got edited.
      for (var edit = 0; edit < 2; edit++) {
        await db.delete('food_entry');
        await importOwnSheet('nutrition', csv);
        final ids = [
          for (final r in await db.query('food_entry', orderBy: 'id'))
            r['id'] as String
        ];
        await db.update('food_entry', {'kcal': 75},
            where: 'id = ?', whereArgs: [ids[edit]]);
        await db.delete('food_entry',
            where: 'id = ?', whereArgs: [ids[1 - edit]]);
        // A separate entry logged by hand, same food, day, time and energy.
        await NutritionDb.put(db, const FoodEntry(
            id: 'hand', date: '2026-11-20', meal: 'snack', label: 'Apple',
            kcal: 50, confirmed: true));
        final r = await importOwnSheet('nutrition', csv);
        expect((r.added, r.alreadyHere), (0, 2), reason: 'edited row $edit');
        expect(await db.query('food_entry'), hasLength(2));
      }
    });

    test('nutrition: a re-import never overwrites a later edit, and iron, '
        'calcium, the note and the food key round-trip', () async {
      final db = await LocalDb.instance;
      await NutritionDb.put(db, const FoodEntry(
          id: 'x', date: '2026-11-20', meal: 'lunch', label: 'Kale',
          kcal: 40, ironMg: 1.5, calciumMg: 150, note: 'with lemon',
          foodKey: '5000112637922', confirmed: true));
      final csv = await exported('nutrition');
      await db.delete('food_entry');

      expect((await importOwnSheet('nutrition', csv)).added, 1);
      final row = (await db.query('food_entry')).single;
      expect(row['iron_mg'], 1.5);
      expect(row['calcium_mg'], 150);
      expect(row['note'], 'with lemon');
      expect(row['food_key'], '5000112637922');

      await db.update('food_entry', {'kcal': 60}, where: 'id = ?',
          whereArgs: [row['id']]);
      final again = await importOwnSheet('nutrition', csv);
      expect((again.added, again.alreadyHere), (0, 1));
      expect((await db.query('food_entry')).single['kcal'], 60);
    });

    test('cycle: a row with only a date is refused, not called already here',
        () async {
      final path = await write('openstrap_cycle_3.csv', utf8.encode(
          '${_bom}date,kind,note,symptoms,symptom_note\n'
          '2026-11-01,,,,\n'
          '2026-11-02,start,,,\n'));
      final r = await importOwnSheet('cycle', path);
      expect(r.rejected.map((x) => x.line), [2]);
      expect((r.added, r.alreadyHere), (1, 0));
    });

    test('a rejected line is the physical line, after a multi-line note',
        () async {
      final path = await write('openstrap_cycle_4.csv', utf8.encode(
          '${_bom}date,kind,note,symptoms,symptom_note\n'
          '2026-11-01,start,"one\ntwo",,\n'
          '2026-11-02,start\n'));
      final r = await importOwnSheet('cycle', path);
      expect(r.rejected.map((x) => x.line), [4]);
    });

    test('nutrition: a stored row that belongs to a later sheet row is not '
        'used up by an earlier one', () async {
      final db = await LocalDb.instance;
      // Same food, day, time and energy; only the notes differ.
      for (final n in ['a', 'b']) {
        await NutritionDb.put(db, FoodEntry(
            id: 'seed_$n', date: '2026-11-20', meal: 'snack', label: 'Apple',
            kcal: 50, note: 'note $n', confirmed: true));
      }
      final csv = await exported('nutrition');
      // Either entry may be the one the phone is missing, whichever row of
      // the sheet it is.
      for (final missing in ['note a', 'note b']) {
        await db.delete('food_entry');
        await importOwnSheet('nutrition', csv);
        await db.delete('food_entry', where: 'note = ?', whereArgs: [missing]);
        final r = await importOwnSheet('nutrition', csv);
        expect((r.added, r.alreadyHere), (1, 1), reason: 'missing $missing');
        expect(await db.query('food_entry'), hasLength(2));
      }
    });

    test('nutrition: a line with a date that is not a date does not stop the '
        'others', () async {
      final set = kCsvExportSets.firstWhere((s) => s.name == 'nutrition');
      final path = await write('openstrap_nutrition_2.csv', utf8.encode(
          // The sheet as written before the food key was exported.
          '$_bom${set.olderColumns[1].join(',')}\n'
          '2026-11-20,,lunch,Apple,1,piece,95,,,,,,,,,,manual,\n'
          'not-a-date,,lunch,Pear,1,piece,60,,,,,,,,,,manual,\n'));
      final r = await importOwnSheet('nutrition', path);
      expect(r.added, 1);
      expect(r.rejected.map((x) => x.line), [3]);
    });

    test('nutrition: an entry that differs only in its note is not "already '
        'here"', () async {
      final db = await LocalDb.instance;
      await NutritionDb.put(db, const FoodEntry(
          id: 'mine', date: '2026-11-20', meal: 'snack', label: 'Apple',
          kcal: 50, note: 'A', confirmed: true));
      final set = kCsvExportSets.firstWhere((s) => s.name == 'nutrition');
      Future<String> sheet(String note, String name) => write(name, utf8.encode(
          '$_bom${set.olderColumns[1].join(',')}\n'
          '2026-11-20,,snack,Apple,,g,50,,,,,,,,,,manual,$note\n'));
      final other = await importOwnSheet('nutrition', await sheet('B', 'n_b.csv'));
      expect((other.added, other.alreadyHere), (1, 0));
      expect(await db.query('food_entry'), hasLength(2));
      // The same entry, note and all, is still recognised.
      final same = await importOwnSheet('nutrition', await sheet('A', 'n_a.csv'));
      expect((same.added, same.alreadyHere), (0, 1));
      expect(await db.query('food_entry'), hasLength(2));
    });

    test('breathing: a start time outside what a date can hold is refused',
        () async {
      final path = await write('openstrap_breathing_2.csv', utf8.encode(
          '${_bom}started_at,ended_at,pattern,seconds,coherence\n'
          '1795132800000,1795133100000,box,300,0.7\n'
          '8640000000000001,8640000000000002,box,300,0.7\n'));
      final r = await importOwnSheet('breathing', path);
      expect(r.added, 1);
      expect(r.rejected.map((x) => x.line), [3]);
    });

    test('a sheet import waits for the storage slot a reset would hold',
        () async {
      final path = await write('openstrap_breathing_3.csv', utf8.encode(
          '${_bom}started_at,ended_at,pattern,seconds,coherence\n'
          '1795132800000,1795133100000,box,300,0.7\n'));
      final release = Completer<void>();
      final held = withStorageOperation(() => release.future);
      var done = false;
      final import = importOwnSheet('breathing', path).whenComplete(() => done = true);
      await pumpEventQueue();
      expect(done, isFalse);
      release.complete();
      await held;
      expect((await import).added, 1);
    });

    test('a bad nutrition line is refused, the rest of the file lands', () async {
      final set = kCsvExportSets.firstWhere((s) => s.name == 'nutrition');
      // An older sheet, before iron, calcium and note were written.
      final path = await write('openstrap_nutrition_1.csv', utf8.encode(
          '$_bom${set.olderColumns.first.join(',')}\n'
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

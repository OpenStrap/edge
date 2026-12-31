// Importing our own breathing and cycle sheets never overwrites the phone's
// copy. A session at the same start, or symptoms on the same date, that
// DIFFER from the file's used to be reported as "already here and left
// alone", which says the file's entry is on the phone when it is not.
// And a breathing session's confidence now makes the round trip.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/csv_export.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/import/own_export_import.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';
import 'package:openstrap_edge/ui2/screens/calm_breathing.dart' show paceAt;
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

const _bom = '﻿';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final root = await Directory.systemTemp.createTemp('own_sheet_differs_');
    PathProviderPlatform.instance = _FakePathProvider(root.path);
    LocalDb.dbName = 'openstrap_own_sheet_differs_test.db';
    final dbDir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dbDir, LocalDb.dbName));
  });
  tearDownAll(LocalDb.close);
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('own_sheet_differs_');
    final db = await LocalDb.instance;
    for (final t in ['breathing_session', 'cycle_log', 'cycle_symptom']) {
      await db.delete(t);
    }
  });
  tearDown(() => tmp.delete(recursive: true));

  Future<String> write(String name, String body) async {
    final f = File(p.join(tmp.path, name));
    await f.writeAsBytes(utf8.encode(body));
    return f.path;
  }

  test('breathing: a different session at the same start differs, and is '
      'kept as the phone has it', () async {
    await LocalDb.putBreathingSession(
        startedAt: 1795132800000, endedAt: 1795133100000,
        pattern: 'box', seconds: 300, coherence: 0.7);
    final path = await write('openstrap_breathing_1.csv',
        '${_bom}started_at,ended_at,pattern,seconds,coherence\n'
        '1795132800000,1795133100000,box,300,0.9\n');
    final r = await importOwnSheet('breathing', path);
    expect((r.added, r.alreadyHere, r.differing), (0, 0, 1));
    final db = await LocalDb.instance;
    expect((await db.query('breathing_session')).single['coherence'], 0.7);
  });

  test('cycle: other symptoms on the same date differ; the same ones, in '
      'another order, are already here', () async {
    final db = await LocalDb.instance;
    await db.insert('cycle_symptom', {
      'date': '2026-11-02',
      'symptoms_json': jsonEncode(['cramps', 'headache']),
      'updated_at': 1,
    });
    await db.insert('cycle_log', {'date': '2026-11-01', 'kind': 'start'});
    final path = await write('openstrap_cycle_1.csv',
        '${_bom}date,kind,note,symptoms,symptom_note\n'
        '2026-11-01,end,,,\n'
        '2026-11-02,,,headache; cramps,\n'
        '2026-11-02,,,,\n');
    final differs = await write('openstrap_cycle_2.csv',
        '${_bom}date,kind,note,symptoms,symptom_note\n'
        '2026-11-02,,,cramps,\n');
    final r = await importOwnSheet('cycle', path);
    // The marker is a different one; the symptoms are the same set.
    expect((r.added, r.alreadyHere, r.differing), (0, 1, 1));
    final r2 = await importOwnSheet('cycle', differs);
    expect((r2.added, r2.alreadyHere, r2.differing), (0, 0, 1));
    expect((await db.query('cycle_log')).single['kind'], 'start');
    expect(
        jsonDecode((await db.query('cycle_symptom')).single['symptoms_json']
            as String),
        ['cramps', 'headache']);
  });

  test('breathing: confidence round-trips, and an older sheet without the '
      'column still imports', () async {
    await LocalDb.putBreathingSession(
        startedAt: 1795132800000, endedAt: 1795133100000,
        pattern: 'box', seconds: 300, coherence: 0.7, confidence: 0.4);
    final csv = (await exportCsvFiles(
            [kCsvExportSets.firstWhere((s) => s.name == 'breathing')],
            now: DateTime(2026, 1, 3)))
        .paths
        .single;
    expect(await ownCsvKind(csv), 'breathing');
    final db = await LocalDb.instance;
    final again = await importOwnSheet('breathing', csv);
    expect((again.added, again.alreadyHere, again.differing), (0, 1, 0));
    await db.delete('breathing_session');
    final r = await importOwnSheet('breathing', csv);
    expect(r.added, 1);
    expect((await db.query('breathing_session')).single['confidence'], 0.4);

    final set = kCsvExportSets.firstWhere((s) => s.name == 'breathing');
    final older = await write('openstrap_breathing_2.csv',
        '$_bom${set.olderColumns.first.join(',')}\n'
        '1795140000000,1795140300000,box,300,0.5,,\n');
    expect(await ownCsvKind(older), 'breathing');
    final o = await importOwnSheet('breathing', older);
    expect(o.added, 1);
    // ... and the session already here is not called different for lacking
    // a column the older sheet never had.
    final o2 = await importOwnSheet('breathing', older);
    expect((o2.added, o2.alreadyHere, o2.differing), (0, 1, 0));
  });

  test('breathing: a session at a personal pace round-trips', () async {
    await LocalDb.putBreathingSession(
        startedAt: 1795132800000, endedAt: 1795133100000,
        pattern: paceAt(4.5).key, seconds: 300, coherence: 0.7);
    final csv = (await exportCsvFiles(
            [kCsvExportSets.firstWhere((s) => s.name == 'breathing')],
            now: DateTime(2026, 1, 3)))
        .paths
        .single;
    final db = await LocalDb.instance;
    await db.delete('breathing_session');
    final r = await importOwnSheet('breathing', csv);
    expect(r.added, 1);
    expect((await db.query('breathing_session')).single['pattern'],
        'resonance_4_5');
    final bad = await write('openstrap_breathing_3.csv',
        (await File(csv).readAsString()).replaceAll('resonance_4_5', 'nope'));
    expect((await importOwnSheet('breathing', bad)).added, 0);
  });

  test('the report says the phone kept a different entry, not "already here"',
      () async {
    await LocalDb.putBreathingSession(
        startedAt: 1795132800000, endedAt: 1795133100000,
        pattern: 'box', seconds: 300, coherence: 0.7);
    final path = await write('openstrap_breathing_1.csv',
        '${_bom}started_at,ended_at,pattern,seconds,coherence,pre_rmssd,'
        'post_rmssd,confidence\n'
        '1795132800000,1795133100000,box,300,0.9,,,\n');
    final out = await runImport(AppState.forTesting(), [path]);
    expect(out.entriesDiffering, 1);
    expect(out.entriesAlreadyHere, 0);
    expect(out.nothingLanded, isFalse);
    expect(out.needsReading, isTrue);
    expect(out.files.single.summary,
        "1 differs from this phone's entry, which was kept");
  });
}

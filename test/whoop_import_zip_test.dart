import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/import/import_container.dart';
import 'package:openstrap_edge/import/whoop_import.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _frenchHeaders = {
  'journal_entries.csv':
      'Heure de début du cycle,Heure de fin du cycle,Fuseau horaire du cycle,'
      'Texte de la question,A répondu oui,Notes',
  'physiological_cycles.csv':
      'Heure de début du cycle,Heure de fin du cycle,Fuseau horaire du cycle,'
      'Score de récupération %,Fréquence cardiaque au repos (bpm),'
      'Variabilité de la fréquence cardiaque (ms),Température cutanée (Celsius),'
      "Niveau d'oxygène %,Effort du jour,Dépense énergétique (cal.),"
      'FC max. (bpm),FC moyenne (bpm),Premiers signes de sommeil,'
      'Premiers signes de réveil,Performance Sommeil %,Fréquence respiratoire (tr/min),'
      'Durée du sommeil (min),Temps passé au lit (min),Durée du sommeil léger (min),'
      'Durée du sommeil profond (min),Durée du sommeil paradoxal (min),'
      "Temps d'éveil (min),Besoins en sommeil (min),Dette de sommeil (min),"
      'Efficacité du sommeil %,Régularité du sommeil %',
  'sommeil.csv':
      'Heure de début du cycle,Heure de fin du cycle,Fuseau horaire du cycle,'
      'Premiers signes de sommeil,Premiers signes de réveil,Performance Sommeil %,'
      'Fréquence respiratoire (tr/min),Durée du sommeil (min),Temps passé au lit (min),'
      'Durée du sommeil léger (min),Durée du sommeil profond (min),'
      "Durée du sommeil paradoxal (min),Temps d'éveil (min),"
      'Besoins en sommeil (min),Dette de sommeil (min),Efficacité du sommeil %,'
      'Régularité du sommeil %,Sieste',
  'entrai\u0302nements.csv':
      'Heure de début du cycle,Heure de fin du cycle,Fuseau horaire du cycle,'
      "Heure de début de l'entraînement,Heure de fin de l'entraînement,"
      "Durée (min),Nom de l'activité,Effort activité,Dépense énergétique (cal.),"
      'FC max. (bpm),FC moyenne (bpm),Zone FC 1\u00a0%,Zone FC 2\u00a0%,'
      'Zone FC 3\u00a0%,Zone FC 4\u00a0%,Zone FC 5\u00a0%,GPS activé',
};

const _englishHeaders = {
  'journal_entries.csv':
      'Cycle start time,Cycle end time,Cycle timezone,Question text,Answered yes,Notes',
  'physiological_cycles.csv':
      'Cycle start time,Cycle end time,Cycle timezone,Recovery score %,'
      'Resting heart rate (bpm),Heart rate variability (ms),Skin temp (Celsius),'
      'Blood oxygen %,Day Strain,Energy burned (cal),Max HR (bpm),Average HR (bpm),'
      'Sleep onset,Wake onset,Sleep performance %,Respiratory rate (rpm),'
      'Asleep duration (min),In bed duration (min),Light sleep duration (min),'
      'Deep (SWS) duration (min),REM duration (min),Awake duration (min),'
      'Sleep need (min),Sleep debt (min),Sleep efficiency %,Sleep consistency %',
  'sleeps.csv':
      'Cycle start time,Cycle end time,Cycle timezone,Sleep onset,Wake onset,'
      'Sleep performance %,Respiratory rate (rpm),Asleep duration (min),'
      'In bed duration (min),Light sleep duration (min),Deep (SWS) duration (min),'
      'REM duration (min),Awake duration (min),Sleep need (min),Sleep debt (min),'
      'Sleep efficiency %,Sleep consistency %,Nap',
  'workouts.csv':
      'Cycle start time,Cycle end time,Cycle timezone,Workout start time,'
      'Workout end time,Duration (min),Activity name,Activity Strain,'
      'Energy burned (cal),Max HR (bpm),Average HR (bpm),HR Zone 1 %,'
      'HR Zone 2 %,HR Zone 3 %,HR Zone 4 %,HR Zone 5 %,GPS enabled',
};

File _exportZip(
  Directory dir,
  Map<String, String> headers, {
  required List<String> napValues,
}) {
  const onset = '2026-03-05 23:00:00';
  const wake = '2026-03-06 07:00:00';
  const cycleEnd = '2026-03-06 23:00:00';
  const zone = 'UTC+01:00';
  const cycle = '$onset,$cycleEnd,$zone';
  final sleeps = [
    '$cycle,$onset,$wake,82,14.2,410,460,230,95,85,50,500,40,89.1,84,false',
    for (final nap in napValues)
      '$cycle,2026-03-06 13:00:00,2026-03-06 13:30:00,'
          '10,13,30,30,25,0,5,0,500,40,100,84,$nap',
  ];
  final rows = [
    '2026-03-03 23:00:00,2026-03-04 23:00:00,UTC+01:00,Example?,true,'
        '"Synthetic note, with a comma\nand a newline"',
    '$cycle,66,52,78.4,33,97,12.3,2100,170,68,,$wake'
        '${List.filled(12, ',').join()}\n'
        // The midpoint falls on March 8. Without cycle end, start + 12h
        // would file this row under March 7.
        '2026-03-07 10:00:00,2026-03-08 16:00:00,$zone,70'
        '${List.filled(22, ',').join()}',
    sleeps.join('\n'),
    '$cycle,2026-03-06 18:00:00,2026-03-06 18:45:00,45,Running,10.5,340,'
        '160,140,20,20,20,20,20,false',
  ];
  final archive = Archive();
  for (final (i, entry) in headers.entries.indexed) {
    final bom = entry.key == 'physiological_cycles.csv' ? '\uFEFF' : '';
    final bytes = utf8.encode('$bom${entry.value}\n${rows[i]}\n');
    archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
  }
  return File(p.join(dir.path, 'whoop.zip'))
    ..writeAsBytesSync(ZipEncoder().encode(archive));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  for (final (language, headers, napValues) in [
    ('French', _frenchHeaders, ['true', 'Vrai', 'Oui', 'YES']),
    (
      'French with no-break spaces and curly apostrophes',
      {
        for (final e in _frenchHeaders.entries)
          e.key: e.value
              .replaceAll(' %', ' %')
              .replaceFirst(' %', ' %')
              .replaceAll("'", '’'),
      },
      ['Vrai'],
    ),
    ('English', _englishHeaders, ['true']),
  ]) {
    test('imports a WHOOP ZIP in $language with a journal', () async {
      final tmp = await Directory.systemTemp.createTemp('whoop_import_zip');
      LocalDb.dbName = p.join(tmp.path, 'test.db');
      SharedPreferences.setMockInitialValues({});
      addTearDown(() async {
        await LocalDb.close();
        await tmp.delete(recursive: true);
      });

      final zip = _exportZip(tmp, headers, napValues: napValues);
      expect(await isNoopExport(zip.path), isFalse);
      final result = await WhoopImporter.importFiles([zip.path]);
      expect(result.days, 2);
      expect(result.workouts, 1);
      expect(await LocalDb.dayResult('2026-03-04'), isNull);
      expect(await LocalDb.dayResult('2026-03-07'), isNull);
      final cycleOnly = await LocalDb.dayResult('2026-03-08');
      expect(cycleOnly, containsPair('readiness', 70));

      final day = (await LocalDb.dayResult('2026-03-06'))!;
      final payload = jsonDecode(day['payload_json'] as String) as Map;
      expect(payload['scalars'], containsPair('readiness', 66));
      expect(payload['scalars'], containsPair('strain', 12.3));
      expect(payload['scalars'], containsPair('calories_total', 2100));
      expect(payload['scalars'], containsPair('spo2', 97));
      expect(payload['scalars'], containsPair('tst_min', 410));
      expect(payload['scalars'], containsPair('rem_min', 85));
      expect(payload['scalars'], containsPair('rhr', 52));
      expect(payload['scalars'], containsPair('rmssd', 78.4));
      expect(payload['scalars'], containsPair('resp_rate', 14.2));
      expect(payload['scalars'], containsPair('deep_min', 95));
      expect(payload['scalars'], containsPair('light_min', 230));
      expect(payload['scalars'], containsPair('efficiency', 89.1));
      final accounting = payload['sleep']['accounting']['value'];
      expect(accounting, containsPair('in_bed_sec', 460 * 60));
      expect(accounting, containsPair('wake_sec', 50 * 60));
      final window = jsonDecode(day['window_json'] as String) as Map;
      expect(
        window['onset_ms'],
        DateTime.utc(2026, 3, 5, 22).millisecondsSinceEpoch,
      );
      expect(
        window['offset_ms'],
        DateTime.utc(2026, 3, 6, 6).millisecondsSinceEpoch,
      );

      final start = DateTime.utc(2026, 3, 6, 17).millisecondsSinceEpoch ~/ 1000;
      final workout = await LocalDb.session('whoop_$start');
      expect(workout, containsPair('type', 'running'));
      expect(workout, containsPair('duration_min', 45));
      expect(workout, containsPair('max_hr', 160));
      expect(workout, containsPair('strain', 10.5));
      expect(workout, containsPair('calories', 340));
    });
  }
  test('an unread file is named by what was picked, not by its base name',
      () async {
    final tmp = await Directory.systemTemp.createTemp('whoop_import_unread');
    LocalDb.dbName = p.join(tmp.path, 'test.db');
    SharedPreferences.setMockInitialValues({});
    addTearDown(() async {
      await LocalDb.close();
      await tmp.delete(recursive: true);
    });
    File mk(String dir, String name, String body) {
      final d = Directory(p.join(tmp.path, dir))..createSync();
      return File(p.join(d.path, name))..writeAsStringSync(body);
    }

    // Two picked files share a base name; only the second is unknown.
    final good = mk('a', 'data.csv', '${_englishHeaders['workouts.csv']}\n');
    final junk = mk('b', 'data.csv', 'foo,bar\n1,2\n');
    // An archive with one supported CSV and one unknown member is read; an
    // archive of only unknown members is not.
    zipFile(String name, Map<String, String> files) {
      final archive = Archive();
      for (final e in files.entries) {
        final bytes = utf8.encode(e.value);
        archive.addFile(ArchiveFile(e.key, bytes.length, bytes));
      }
      return File(p.join(tmp.path, name))
        ..writeAsBytesSync(ZipEncoder().encode(archive));
    }

    final mixed = zipFile('mixed.zip', {
      'workouts.csv': '${_englishHeaders['workouts.csv']}\n',
      'journal.csv': 'foo,bar\n1,2\n',
    });
    final empty = zipFile('none.zip', {'x.csv': 'foo,bar\n1,2\n'});

    final r = await WhoopImporter.importFiles(
        [good.path, junk.path, mixed.path, empty.path]);
    expect(r.unrecognisedFiles, unorderedEquals([junk.path, empty.path]));
  });

  // A cell that will not convert fails that file, not the batch: the file
  // before it stays written and the one after it is still read.
  test('a workouts file that throws does not stop the files around it',
      () async {
    final tmp = await Directory.systemTemp.createTemp('whoop_import_file_err');
    LocalDb.dbName = p.join(tmp.path, 'test.db');
    SharedPreferences.setMockInitialValues({});
    addTearDown(() async {
      await LocalDb.close();
      await tmp.delete(recursive: true);
    });
    File csv(String name, String day, String maxHr) {
      const zone = 'UTC+01:00';
      final header = _englishHeaders['workouts.csv']!;
      final row = '$day 06:00:00,$day 23:00:00,$zone,$day 18:00:00,'
          '$day 18:45:00,45,Running,10.5,340,$maxHr,140,20,20,20,20,20,false';
      return File(p.join(tmp.path, name))..writeAsStringSync('$header\n$row\n');
    }

    final first = csv('w1.csv', '2026-03-06', '160');
    final broken = csv('w2.csv', '2026-03-07', 'NaN');
    final third = csv('w3.csv', '2026-03-08', '150');

    final result =
        await WhoopImporter.importFiles([first.path, broken.path, third.path]);

    expect(result.workouts, 2);
    expect(result.failedFiles.keys, [broken.path]);
    final start = DateTime.utc(2026, 3, 8, 17).millisecondsSinceEpoch ~/ 1000;
    expect(await LocalDb.session('whoop_$start'), isNotNull);
  });
}

// Reading this app's own manual exports back in, beyond the `.db` / `.osbk`
// backups the restore path already handles.
//
// Three shapes the export screen can write that the importer did not know:
//  * a `.zip` of our CSVs (one "Save to…" of a multi-file run) — unpacked
//    here and each CSV routed as if it had been picked on its own, so the
//    journal and lab importers see exactly the files they always did;
//  * the settings sheet (`key,type,value`) — turned back into the same
//    settings-only database the `.db` export writes, so it restores through
//    the same path with the same denylist and type checks;
//  * the read-only sheets (daily metrics, sleep, …) — recognised by header so
//    they get a straight answer instead of the vendor importer's
//    "nothing usable".
//
// Legacy exports are untouched: individual CSVs, `.db`, `.db.gz` and `.osbk`
// of any name still route by content exactly as before.

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart'
    show DatabaseExecutor, deleteDatabase, openDatabase;

import '../data/csv_export.dart' show kCsvExportSets, kHeartRateCsvColumns;
import '../data/db.dart';
import '../data/food_csv_import.dart' show importedFoodIdPrefix;
import '../data/nutrition_store.dart';
import '../stress/breath_phases.dart' show kBreathPatternsByKey;
import '../sync/reset_gate.dart';
import '../ui2/screens/cycle_screen.dart' show kCycleSymptoms;
import 'import_container.dart';
import 'journal_csv_import.dart' show RejectedRow, parseCsv, readCsvText;

/// Header of the settings sheet `exportSettingsCsv` writes.
const kSettingsCsvHeader = ['key', 'type', 'value'];

/// Which of our own CSV exports [path] is, by its header row: `settings`,
/// `heart_rate`, or a `kCsvExportSets` name. Null when it is not one of ours
/// (or cannot be read). Lenient about the BOM, quoting and case, so a file
/// that went through a spreadsheet still matches.
Future<String?> ownCsvKind(String path) async {
  try {
    final raf = await File(path).open();
    final List<int> head;
    try {
      head = await raf.read(4096);
    } finally {
      await raf.close();
    }
    final first = latin1
        .decode(head)
        .split(RegExp(r'\r?\n'))
        .first
        .replaceAll('ï»¿', '');
    final header = [
      for (final h in first.split(','))
        h.replaceAll('"', '').trim().toLowerCase(),
    ].join(',');
    if (header == kSettingsCsvHeader.join(',')) return 'settings';
    if (header == kHeartRateCsvColumns.join(',')) return 'heart_rate';
    for (final s in kCsvExportSets) {
      if (header == s.columns.join(',')) return s.name;
    }
  } catch (_) {}
  return null;
}

/// Ours, as the export screen names them: `openstrap_<anything>.csv`.
final _ownCsvEntry = RegExp(r'^openstrap_[A-Za-z0-9_.\-]+\.csv$');

/// If [path] is a zip the export screen wrote — every entry one of our CSVs,
/// flat — extract it into a fresh directory under [scratch] and return the
/// CSV paths. Null for any other file, including a vendor's ZIP of CSVs,
/// which goes on to the vendor importer as before. Inflated off the UI
/// isolate; nothing in it touches a plugin.
Future<List<String>?> unpackOwnExportZip(String path, Directory scratch) {
  final root = scratch.path;
  return Isolate.run(() => _unpack(path, Directory(root)));
}

Future<List<String>?> _unpack(String path, Directory scratch) async {
  try {
    if (await sniffFile(path) != ImportContainer.zip) return null;
  } catch (_) {
    return null;
  }
  final input = InputFileStream(path);
  try {
    final archive = ZipDecoder().decodeStream(input);
    final files = archive.files.where((f) => f.isFile).toList();
    // A plain basename only: no directories, so no path can escape [scratch].
    if (files.isEmpty || !files.every((f) => _ownCsvEntry.hasMatch(f.name))) {
      return null;
    }
    final dir = await scratch.createTemp('own_zip_');
    final out = <String>[];
    for (final f in files) {
      final dest = p.join(dir.path, f.name);
      final sink = OutputFileStream(dest);
      try {
        f.writeContent(sink);
      } finally {
        await sink.close();
      }
      out.add(dest);
    }
    return out;
  } catch (_) {
    return null;
  } finally {
    await input.close();
  }
}

class SettingsCsvFormatException implements Exception {
  const SettingsCsvFormatException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Turn the settings sheet at [csvPath] into a settings-only database under
/// [scratch], the same shape `exportSettingsCopy` writes, so the ordinary
/// backup restore reads it: keys this phone must not take are skipped and a
/// value of the wrong type is refused there, not here.
Future<String> settingsCsvToBackupDb(String csvPath, Directory scratch) async {
  final records = parseCsv(utf8.decode(await File(csvPath).readAsBytes(),
      allowMalformed: false));
  if (records.isEmpty) throw const SettingsCsvFormatException('Empty file');
  final header = [
    for (final h in records.first) h.replaceAll('﻿', '').trim().toLowerCase(),
  ];
  if (header.join(',') != kSettingsCsvHeader.join(',')) {
    throw const SettingsCsvFormatException('Not a settings export');
  }
  final dir = await scratch.createTemp('settings_csv_');
  final dest = p.join(dir.path, 'openstrap_settings_import.db');
  final db = await openDatabase(dest, singleInstance: false);
  try {
    await db.transaction((tx) async {
      await tx.execute('CREATE TABLE backup_prefs '
          '(key TEXT PRIMARY KEY, type TEXT NOT NULL, value TEXT NOT NULL)');
      for (final r in records.skip(1)) {
        if (r.length < 3 || r[0].trim().isEmpty) continue;
        await tx.rawInsert(
            'INSERT OR REPLACE INTO backup_prefs (key, type, value) '
            'VALUES (?, ?, ?)',
            [r[0].trim(), r[1].trim(), _unNeutral(r[2])]);
      }
    });
  } catch (_) {
    await db.close();
    try {
      await deleteDatabase(dest);
    } catch (_) {}
    rethrow;
  }
  await db.close();
  return dest;
}

/// The export prefixed a cell that would run as a formula with "'". Undo
/// exactly that, the same rule the journal and lab importers use.
String _unNeutral(String s) =>
    s.startsWith("'") && s.length > 1 && RegExp(r'^[=+\-@\t\r]').hasMatch(s[1])
        ? s.substring(1)
        : s;

// ── hand-entered sheets ──────────────────────────────────────────────────────
//
// Only the sheets that carry everything their table needs come back in.
// Medication loses the medicine's definition and schedule, strength sets lose
// the workout they belong to, and habits lose the field definition their
// values are checked against — rebuilding any of those from a sheet would
// store something the user never entered. Those, and every derived sheet,
// stay read-only and say so; the .db is how they are restored.
//
// What does come in never replaces what is already on this phone: a row that
// is already here is counted and left alone, so importing your own export
// back onto the same phone adds nothing twice.

/// Our sheets that can be imported, by `kCsvExportSets` name.
const kImportableOwnSheets = {'breathing', 'cycle', 'nutrition'};

/// What one sheet added, what was already here, and the lines refused.
class OwnSheetImport {
  const OwnSheetImport(this.added, this.alreadyHere, this.rejected);
  final int added;
  final int alreadyHere;
  final List<RejectedRow> rejected;
}

/// Import one of [kImportableOwnSheets]. All of it or none of it: one
/// transaction, rolled back if a reset starts while it runs.
Future<OwnSheetImport> importOwnSheet(String kind, String path,
    {DateTime? today}) async {
  final records = parseCsv(await readCsvText(path));
  if (records.isEmpty) return const OwnSheetImport(0, 0, []);
  final header = [
    for (final h in records.first)
      h.replaceAll('﻿', '').replaceAll('"', '').trim().toLowerCase(),
  ];
  final now = today ?? DateTime.now();
  final todayLabel = '${now.year.toString().padLeft(4, '0')}-'
      '${now.month.toString().padLeft(2, '0')}-'
      '${now.day.toString().padLeft(2, '0')}';
  if (ResetGate.active) throw StateError('a reset is running');
  final gen = ResetGate.generation;
  var added = 0, here = 0;
  final rejected = <RejectedRow>[];
  final db = await LocalDb.instance;
  await db.transaction((tx) async {
    final seen = <String, int>{};
    for (var i = 1; i < records.length; i++) {
      if (ResetGate.changedSince(gen)) throw StateError('a reset is running');
      final r = records[i];
      if (r.length == 1 && r.first.trim().isEmpty) continue; // blank line
      final line = i + 1;
      if (r.length != header.length) {
        rejected.add(RejectedRow(
            line, 'expected ${header.length} columns, found ${r.length}'));
        continue;
      }
      final row = {
        for (var c = 0; c < header.length; c++) header[c]: _unNeutral(r[c].trim()),
      };
      final String? why;
      final bool? wasAdded;
      switch (kind) {
        case 'breathing':
          (why, wasAdded) = await _breathingRow(tx, row);
        case 'cycle':
          (why, wasAdded) = await _cycleRow(tx, row, todayLabel);
        case 'nutrition':
          final content = r.map((c) => c.trim()).join('\u001f');
          final occ = seen[content] = (seen[content] ?? -1) + 1;
          (why, wasAdded) = await _nutritionRow(tx, row, todayLabel, '$content#$occ');
        default:
          throw ArgumentError.value(kind, 'kind', 'not an importable sheet');
      }
      if (why != null) {
        rejected.add(RejectedRow(line, why));
      } else if (wasAdded!) {
        added++;
      } else {
        here++;
      }
    }
  });
  return OwnSheetImport(added, here, rejected);
}

final _isoDay = RegExp(r'^\d{4}-\d{2}-\d{2}$');

/// Null when [d] is a real, past-or-today `YYYY-MM-DD`; otherwise why not.
String? _badDay(String d, String today) {
  if (!_isoDay.hasMatch(d)) return '"$d" is not a date (YYYY-MM-DD)';
  final p = DateTime.tryParse(d);
  if (p == null ||
      '${p.year.toString().padLeft(4, '0')}-${p.month.toString().padLeft(2, '0')}-'
              '${p.day.toString().padLeft(2, '0')}' !=
          d) {
    return '"$d" is not a date (YYYY-MM-DD)';
  }
  if (d.compareTo(today) > 0) return '$d is in the future';
  return null;
}

/// '' is absent; anything else must be a number. Returns (value, error).
(double?, String?) _optNum(Map<String, String> row, String col) {
  final s = row[col] ?? '';
  if (s.isEmpty) return (null, null);
  final v = double.tryParse(s);
  return (v == null || !v.isFinite) ? (null, '$col "$s" is not a number') : (v, null);
}

Future<bool> _exists(DatabaseExecutor tx, String sql, List<Object?> args) async =>
    (await tx.rawQuery('SELECT 1 FROM $sql LIMIT 1', args)).isNotEmpty;

Future<(String?, bool?)> _breathingRow(
    DatabaseExecutor tx, Map<String, String> row) async {
  final start = int.tryParse(row['started_at']!);
  final end = int.tryParse(row['ended_at']!);
  final seconds = int.tryParse(row['seconds']!);
  final pattern = row['pattern']!;
  if (start == null || end == null || end < start) {
    return ('started_at/ended_at are not a time span', null);
  }
  if (!kBreathPatternsByKey.containsKey(pattern)) {
    return ('"$pattern" is not a breathing pattern', null);
  }
  if (seconds == null || seconds < 0) {
    return ('seconds "${row['seconds']}" is not a whole number', null);
  }
  final nums = <String, double?>{};
  for (final c in ['coherence', 'pre_rmssd', 'post_rmssd']) {
    final (v, err) = _optNum(row, c);
    if (err != null) return (err, null);
    nums[c] = v;
  }
  if (await _exists(tx, 'breathing_session WHERE started_at = ?', [start])) {
    return (null, false);
  }
  await tx.insert('breathing_session', {
    'started_at': start,
    'ended_at': end,
    'pattern': pattern,
    'seconds': seconds,
    ...nums,
  });
  return (null, true);
}

Future<(String?, bool?)> _cycleRow(
    DatabaseExecutor tx, Map<String, String> row, String today) async {
  final date = row['date']!;
  final bad = _badDay(date, today);
  if (bad != null) return (bad, null);
  final kind = row['kind']!;
  if (kind.isNotEmpty && kind != 'start') {
    return ('"$kind" is not a cycle marker', null);
  }
  final note = row['note']!;
  var symptoms = const <String>[];
  final raw = row['symptoms']!;
  if (raw.isNotEmpty) {
    try {
      symptoms = (jsonDecode(raw) as List).cast<String>();
    } catch (_) {
      return ('symptoms "$raw" is not a list', null);
    }
    final unknown = symptoms.where((x) => !kCycleSymptoms.contains(x));
    if (unknown.isNotEmpty) return ('"${unknown.first}" is not a symptom', null);
  }
  var wrote = false;
  if (kind.isNotEmpty &&
      !await _exists(tx, 'cycle_log WHERE date = ?', [date])) {
    await tx.insert('cycle_log',
        {'date': date, 'kind': kind, 'note': note.isEmpty ? null : note});
    wrote = true;
  }
  // The export merges the two notes; with a marker the note was the marker's.
  final symNote = kind.isEmpty && note.isNotEmpty ? note : null;
  if ((symptoms.isNotEmpty || symNote != null) &&
      !await _exists(tx, 'cycle_symptom WHERE date = ?', [date])) {
    await tx.insert('cycle_symptom', {
      'date': date,
      'symptoms_json': jsonEncode(symptoms),
      'note': symNote,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    });
    wrote = true;
  }
  return (null, wrote);
}

Future<(String?, bool?)> _nutritionRow(DatabaseExecutor tx,
    Map<String, String> row, String today, String content) async {
  final date = row['date']!;
  final bad = _badDay(date, today);
  if (bad != null) return (bad, null);
  final meal = row['meal']!;
  if (!const {'breakfast', 'lunch', 'dinner', 'snack'}.contains(meal)) {
    return ('"$meal" is not a meal', null);
  }
  final label = row['label']!;
  if (label.isEmpty) return ('no food name', null);
  final atRaw = row['at_ts']!;
  final atTs = atRaw.isEmpty ? null : int.tryParse(atRaw);
  if (atRaw.isNotEmpty && atTs == null) {
    return ('at_ts "$atRaw" is not a time', null);
  }
  final source = FoodSource.values.where((s) => s.name == row['source']);
  if (source.isEmpty) return ('"${row['source']}" is not a food source', null);
  final v = <String, double?>{};
  for (final c in const [
    'quantity', 'kcal', 'protein_g', 'carbs_g', 'fat_g', 'fibre_g',
    'sugar_g', 'sat_fat_g', 'sodium_mg',
  ]) {
    final (n, err) = _optNum(row, c);
    if (err != null) return (err, null);
    v[c] = n;
  }
  // Already logged here — the same food, same day, same time, same energy —
  // whether by hand or by an earlier import of this file.
  if (await _exists(
      tx,
      'food_entry WHERE date = ? AND label = ? AND at_ts IS ? AND kcal IS ?',
      [date, label, atTs, v['kcal']])) {
    return (null, false);
  }
  await NutritionDb.put(
      tx,
      FoodEntry(
        id: '${importedFoodIdPrefix(date)}_own_$content',
        date: date,
        meal: meal,
        label: label,
        atTs: atTs,
        quantity: v['quantity'],
        unit: row['unit']!.isEmpty ? 'g' : row['unit']!,
        kcal: v['kcal'],
        proteinG: v['protein_g'],
        carbsG: v['carbs_g'],
        fatG: v['fat_g'],
        fibreG: v['fibre_g'],
        sugarG: v['sugar_g'],
        satFatG: v['sat_fat_g'],
        sodiumMg: v['sodium_mg'],
        source: source.first,
        // An unconfirmed photo guess exported as a bare name stays one.
        confirmed: source.first != FoodSource.photo || v['kcal'] != null,
      ));
  return (null, true);
}

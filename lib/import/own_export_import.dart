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

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:io' as io show ZLibDecoder;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart'
    show DatabaseExecutor, deleteDatabase, openDatabase;

import '../data/csv_export.dart'
    show kCsvExportSets, kHeartRateCsvColumns, kSettingsCsvSecretType;
import '../data/cycle_symptoms.dart';
import '../data/day_label.dart' show dayLabelOf;
import '../data/db.dart';
import '../data/food_csv_import.dart' show importedFoodIdPrefix;
import '../data/nutrition_store.dart';
import '../stress/breath_phases.dart' show kBreathPatternsByKey;
import '../sync/reset_gate.dart';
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
        .split(RegExp(r'\r\n|\r|\n'))
        .first
        .replaceAll('ï»¿', '');
    final header = [
      for (final h in first.split(','))
        h.replaceAll('"', '').trim().toLowerCase(),
    ].join(',');
    if (header == kSettingsCsvHeader.join(',')) return 'settings';
    if (header == kHeartRateCsvColumns.join(',')) return 'heart_rate';
    for (final s in kCsvExportSets) {
      if (header == s.columns.join(',') ||
          s.olderColumns.any((c) => header == c.join(','))) {
        return s.name;
      }
    }
  } catch (_) {}
  return null;
}

/// Ours, as the export screen names them: `openstrap_<anything>.csv`.
final _ownCsvEntry = RegExp(r'^openstrap_[A-Za-z0-9_.\-]+\.csv$');

/// A zip that is ours — named or listed like one — but could not be read:
/// truncated, damaged, or too big to unpack. Reported against the file the
/// user picked instead of passing it on as somebody else's export.
class OwnExportZipException implements Exception {
  const OwnExportZipException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// More files than any export of ours writes, with room to spare.
const _maxOwnZipEntries = 64;

/// Unpacked size cap. Years of minute heart rate is tens of megabytes; this
/// is far past that and still well short of filling a phone.
const _maxOwnZipBytes = 2 * 1024 * 1024 * 1024;

/// If [path] is a zip the export screen wrote — every entry one of our CSVs,
/// flat — extract it into a fresh directory under [scratch] and return the
/// CSV paths. Null for any other file, including a vendor's ZIP of CSVs,
/// which goes on to the vendor importer as before. Throws
/// [OwnExportZipException] for one of ours that cannot be read. Inflated off
/// the UI isolate; nothing in it touches a plugin.
Future<List<String>?> unpackOwnExportZip(String path, Directory scratch) {
  final root = scratch.path;
  return Isolate.run(() => _unpack(path, Directory(root)));
}

/// A file sink that refuses to take more than [cap] bytes and keeps the
/// CRC-32 of what it was given.
class _CappedOut extends OutputFileStream {
  _CappedOut(String path, this.cap)
      : super.withFileHandle(FileHandle(path, mode: FileAccess.write));

  final int cap;
  int crc = 0;
  int _n = 0;

  void _take(List<int> b, int n) {
    _n += n;
    if (_n > cap) {
      throw const OwnExportZipException(
          'This export is too large to unpack on this phone');
    }
    crc = getCrc32(n == b.length ? b : b.sublist(0, n), crc);
  }

  @override
  void writeByte(int value) {
    _take([value], 1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _take(bytes, length ?? bytes.length);
    super.writeBytes(bytes, length: length);
  }
}

/// The member's raw bytes as a stream, inflated chunk by chunk, or null for
/// anything but a plain stored/deflated entry. archive's `writeContent` holds
/// every inflated chunk in memory before the sink sees one, so the cap has to
/// sit on this stream, not on the sink.
Future<Stream<List<int>>?> _memberStream(String zipPath, ZipFileHeader h) async {
  if ((h.compressionMethod != 0 && h.compressionMethod != 8) ||
      (h.generalPurposeBitFlag & 1) != 0) {
    return null;
  }
  final raf = await File(zipPath).open();
  final int start;
  try {
    await raf.setPosition(h.localHeaderOffset);
    final lh = ByteData.sublistView(await raf.read(30));
    if (lh.lengthInBytes != 30 ||
        lh.getUint32(0, Endian.little) != 0x04034b50) {
      return null;
    }
    start = h.localHeaderOffset +
        30 +
        lh.getUint16(26, Endian.little) +
        lh.getUint16(28, Endian.little);
  } finally {
    await raf.close();
  }
  final raw = File(zipPath).openRead(start, start + h.compressedSize);
  return h.compressionMethod == 8 ? raw.transform(io.ZLibDecoder(raw: true)) : raw;
}

Future<List<String>?> _unpack(String path, Directory scratch) async {
  try {
    if (await sniffFile(path) != ImportContainer.zip) return null;
  } catch (_) {
    return null;
  }
  // Named like ours: a failure to read it is a damaged export of ours, not
  // a vendor file.
  final namedOurs = p.basename(path).toLowerCase().startsWith('openstrap_');
  InputFileStream? input;
  var listedOurs = false;
  try {
    // Opened in here: a file that vanished since it was sniffed fails as this
    // file, not as the whole selection.
    input = InputFileStream(path);
    final decoder = ZipDecoder();
    final archive = decoder.decodeStream(input);
    final files = archive.files.where((f) => f.isFile).toList();
    // A truncated zip can decode to no entries at all rather than throw.
    if (files.isEmpty && namedOurs) {
      throw const OwnExportZipException('This export could not be read');
    }
    // A plain basename only: no directories, so no path can escape [scratch].
    if (files.isEmpty || !files.every((f) => _ownCsvEntry.hasMatch(f.name))) {
      return null;
    }
    listedOurs = true;
    // Checked before anything is written: the sizes are the archive's own
    // claim, and the copy below stops at them too.
    final total = files.fold<int>(0, (n, f) => n + f.size);
    if (files.length > _maxOwnZipEntries || total > _maxOwnZipBytes) {
      throw const OwnExportZipException(
          'This export is too large to unpack on this phone');
    }
    final dir = await scratch.createTemp('own_zip_');
    final out = <String>[];
    for (final f in files) {
      final dest = p.join(dir.path, f.name);
      // Stops at the entry's declared size while inflating, so a crafted
      // entry cannot fill the phone or the heap before the size is looked
      // at, and sums the bytes so a damaged one is caught: this archive
      // version does not check the stored CRC itself.
      var crc = 0;
      ZipFileHeader? h;
      for (final x in decoder.directory.fileHeaders) {
        if (x.filename == f.name) {
          h = x;
          break;
        }
      }
      final stream = h == null ? null : await _memberStream(path, h);
      if (stream != null) {
        var n = 0;
        await stream
            .transform(StreamTransformer<List<int>, List<int>>.fromHandlers(
                handleData: (chunk, sink) {
          n += chunk.length;
          if (n > f.size) {
            sink.addError(const OwnExportZipException(
                'This export is too large to unpack on this phone'));
            return;
          }
          crc = getCrc32(chunk, crc);
          sink.add(chunk);
        }))
            .pipe(File(dest).openWrite());
      } else {
        // Encrypted or an odd method: the buffered path, capped at the sink.
        final sink = _CappedOut(dest, f.size);
        try {
          f.writeContent(sink);
        } finally {
          await sink.close();
        }
        crc = sink.crc;
      }
      if (crc != f.crc32) {
        throw const OwnExportZipException('This export could not be read');
      }
      out.add(dest);
    }
    return out;
  } on OwnExportZipException {
    rethrow;
  } catch (e) {
    if (namedOurs || listedOurs) {
      throw OwnExportZipException('This export could not be read ($e)');
    }
    return null;
  } finally {
    await input?.close();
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
/// value of the wrong type is refused there, not here. A line that is not a
/// setting at all is not written and is added to [skipped], so the report can
/// name it.
Future<String> settingsCsvToBackupDb(String csvPath, Directory scratch,
    {List<RejectedRow>? skipped}) async {
  final starts = <int>[];
  final records = parseCsv(
      utf8.decode(await File(csvPath).readAsBytes(), allowMalformed: false),
      startLines: starts);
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
      await tx.execute('CREATE TABLE backup_secrets (key TEXT PRIMARY KEY)');
      var rowsRead = 0;
      for (var i = 1; i < records.length; i++) {
        final r = records[i];
        if (r.length != 3 || r[0].trim().isEmpty) {
          if (r.any((c) => c.trim().isNotEmpty)) {
            skipped?.add(RejectedRow(starts[i], 'not a setting'));
          }
          continue;
        }
        rowsRead++;
        // A credential the export left behind: presence only, so the restore
        // can say to re-enter it.
        if (r[1].trim() == kSettingsCsvSecretType) {
          await tx.rawInsert(
              'INSERT OR IGNORE INTO backup_secrets (key) VALUES (?)',
              [r[0].trim()]);
          continue;
        }
        await tx.rawInsert(
            'INSERT OR REPLACE INTO backup_prefs (key, type, value) '
            'VALUES (?, ?, ?)',
            [r[0].trim(), r[1].trim(), _unNeutral(r[2])]);
      }
      // Not "every setting is already set": there was no setting in it.
      if (rowsRead == 0) {
        throw const SettingsCsvFormatException('No settings in this file');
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
    RegExp(r"^'+[=+\-@\t\r]").hasMatch(s) ? s.substring(1) : s;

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
  // The physical line each record starts on: a quoted note can span several.
  final starts = <int>[];
  final records = parseCsv(await readCsvText(path), startLines: starts);
  if (records.isEmpty) return const OwnSheetImport(0, 0, []);
  final header = [
    for (final h in records.first)
      h.replaceAll('﻿', '').replaceAll('"', '').trim().toLowerCase(),
  ];
  final now = today ?? DateTime.now();
  final todayLabel = dayLabelOf(now);
  if (ResetGate.active) throw StateError('a reset is running');
  final gen = ResetGate.generation;
  var added = 0, here = 0;
  final rejected = <RejectedRow>[];
  final db = await LocalDb.instance;
  _Row rowOf(List<String> r) => _Row({
        for (var c = 0; c < header.length; c++)
          header[c]: _unNeutral(
              header[c] == 'note' || header[c].endsWith('_note')
                  ? r[c]
                  : r[c].trim()),
      });
  await db.transaction((tx) async {
    final seen = <String, int>{};
    final sameFood = <String, int>{};
    final hereBefore = <String, int>{};
    // Nutrition only: the phone's entries this file's rows already stand for,
    // by id, per kind of food. Counted before any row is decided, so which of
    // two alike rows is "new" never depends on the order of the file.
    final claimed = <String, int>{};
    if (kind == 'nutrition') {
      final seenFirst = <String, int>{};
      for (var i = 1; i < records.length; i++) {
        final r = records[i];
        if (r.length != header.length) continue;
        final content = r.map((c) => c.trim()).join('\u001f');
        final occ = seenFirst[content] = (seenFirst[content] ?? -1) + 1;
        final row = rowOf(r);
        if (_badDay(row['date'], todayLabel) != null) continue;
        final food = _foodIdentity(row);
        if (food == null) continue;
        final id = '${importedFoodIdPrefix(row['date'])}_own_$content#$occ';
        final found = await tx.rawQuery(
            'SELECT date, meal, label, at_ts, kcal FROM food_entry '
            'WHERE id = ? LIMIT 1',
            [id]);
        if (found.isNotEmpty) {
          final m = found.first;
          final storedKey = [
            m['date'], m['meal'], m['label'], m['at_ts'],
            (m['kcal'] as num?)?.toDouble(),
          ].join('\u001f');
          claimed[storedKey] = (claimed[storedKey] ?? 0) + 1;
        }
      }
    }
    for (var i = 1; i < records.length; i++) {
      if (ResetGate.changedSince(gen)) throw StateError('a reset is running');
      final r = records[i];
      if (r.length == 1 && r.first.trim().isEmpty) continue; // blank line
      final line = starts[i];
      if (r.length != header.length) {
        rejected.add(RejectedRow(
            line, 'expected ${header.length} columns, found ${r.length}'));
        continue;
      }
      // A column an older export did not write reads as empty: absent.
      final row = rowOf(r);
      final String? why;
      final bool? wasAdded;
      // A cycle row can be two entries, a marker and a symptom day: one may
      // land while the other was already here.
      var partlyHere = false;
      switch (kind) {
        case 'breathing':
          (why, wasAdded) = await _breathingRow(tx, row);
        case 'cycle':
          (why, wasAdded, partlyHere) = await _cycleRow(tx, row, todayLabel);
        case 'nutrition':
          final content = r.map((c) => c.trim()).join('\u001f');
          final occ = seen[content] = (seen[content] ?? -1) + 1;
          (why, wasAdded) = await _nutritionRow(tx, row, todayLabel,
              '$content#$occ', sameFood, hereBefore, claimed);
        default:
          throw ArgumentError.value(kind, 'kind', 'not an importable sheet');
      }
      if (why != null) {
        rejected.add(RejectedRow(line, why));
      } else if (wasAdded!) {
        added++;
        if (partlyHere) here++;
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
(double?, String?) _optNum(_Row row, String col) {
  final s = row[col];
  if (s.isEmpty) return (null, null);
  final v = double.tryParse(s);
  return (v == null || !v.isFinite) ? (null, '$col "$s" is not a number') : (v, null);
}

/// One sheet row by column name. A column the file does not have is ''.
extension type _Row(Map<String, String> m) {
  String operator [](String col) => m[col] ?? '';
  bool has(String col) => m.containsKey(col);
}

Future<(String?, bool?)> _breathingRow(
    DatabaseExecutor tx, _Row row) async {
  final start = int.tryParse(row['started_at']);
  final end = int.tryParse(row['ended_at']);
  final seconds = int.tryParse(row['seconds']);
  final pattern = row['pattern'];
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
  final wrote = await LocalDb.addBreathingSessionIfAbsent(tx, {
    'started_at': start,
    'ended_at': end,
    'pattern': pattern,
    'seconds': seconds,
    ...nums,
  });
  return (null, wrote);
}

Future<(String?, bool?, bool)> _cycleRow(
    DatabaseExecutor tx, _Row row, String today) async {
  final date = row['date'];
  final bad = _badDay(date, today);
  if (bad != null) return (bad, null, false);
  final kind = row['kind'];
  if (kind.isNotEmpty && kind != 'start' && kind != 'end') {
    return ('"$kind" is not a cycle marker', null, false);
  }
  final note = row['note'];
  var symptoms = const <String>[];
  final raw = row['symptoms'];
  if (raw.isNotEmpty) {
    if (raw.trimLeft().startsWith('[')) {
      // The stored JSON list, which is what older sheets carry.
      try {
        final list = jsonDecode(raw) as List;
        // Checked here, element by element: a lazy cast would throw later,
        // outside this row, and fail the whole file over one cell.
        if (list.any((x) => x is! String)) throw const FormatException();
        symptoms = List<String>.from(list);
      } catch (_) {
        return ('symptoms "$raw" is not a list', null, false);
      }
    } else {
      // Current sheets write `a; b`, the same way the journal's tags go.
      symptoms = [
        for (final x in raw.split(';'))
          if (x.trim().isNotEmpty) x.trim(),
      ];
    }
    final unknown = symptoms.where((x) => !kCycleSymptoms.contains(x));
    if (unknown.isNotEmpty) return ('"${unknown.first}" is not a symptom', null, false);
  }
  // Current exports carry the two notes apart. An older one merged them into
  // `note`, which was the marker's when the date had a marker.
  final markerNote = kind.isNotEmpty && note.isNotEmpty ? note : null;
  final symNote = row['symptom_note'].isNotEmpty
      ? row['symptom_note']
      : (kind.isEmpty && note.isNotEmpty ? note : null);
  var wrote = false, skipped = false;
  if (kind.isNotEmpty) {
    if (await LocalDb.addCycleLogIfAbsent(tx, date, kind, note: markerNote)) {
      wrote = true;
    } else {
      skipped = true;
    }
  }
  if (symptoms.isNotEmpty || symNote != null) {
    if (await LocalDb.addCycleSymptomIfAbsent(tx, date, symptoms,
        note: symNote)) {
      wrote = true;
    } else {
      skipped = true;
    }
  }
  return (null, wrote, wrote && skipped);
}

/// What makes two food entries the same food: day, meal, name, time and
/// energy. Null when a cell does not parse (the row is refused later).
({String key, int? atTs, double? kcal})? _foodIdentity(_Row row) {
  final atRaw = row['at_ts'];
  final atTs = atRaw.isEmpty ? null : int.tryParse(atRaw);
  if (atRaw.isNotEmpty && atTs == null) return null;
  final (kcal, err) = _optNum(row, 'kcal');
  if (err != null) return null;
  final key = [row['date'], row['meal'], row['label'], atTs, kcal].join('\u001f');
  return (key: key, atTs: atTs, kcal: kcal);
}

Future<(String?, bool?)> _nutritionRow(
    DatabaseExecutor tx,
    _Row row,
    String today,
    String content,
    Map<String, int> sameFood,
    Map<String, int> hereBefore,
    Map<String, int> claimed) async {
  final date = row['date'];
  final bad = _badDay(date, today);
  if (bad != null) return (bad, null);
  final meal = row['meal'];
  if (!const {'breakfast', 'lunch', 'dinner', 'snack'}.contains(meal)) {
    return ('"$meal" is not a meal', null);
  }
  final label = row['label'];
  if (label.isEmpty) return ('no food name', null);
  final atRaw = row['at_ts'];
  final atTs = atRaw.isEmpty ? null : int.tryParse(atRaw);
  if (atRaw.isNotEmpty && atTs == null) {
    return ('at_ts "$atRaw" is not a time', null);
  }
  final source = FoodSource.values.where((s) => s.name == row['source']);
  if (source.isEmpty) return ('"${row['source']}" is not a food source', null);
  final v = <String, double?>{};
  for (final c in const [
    'quantity', 'kcal', 'protein_g', 'carbs_g', 'fat_g', 'fibre_g',
    'sugar_g', 'sat_fat_g', 'sodium_mg', 'iron_mg', 'calcium_mg',
  ]) {
    final (n, err) = _optNum(row, c);
    if (err != null) return (err, null);
    v[c] = n;
  }
  // This row, from an earlier import of this file: already here, and never
  // rewritten — the user may have edited it since. Decided first, and the
  // entry it stands for is not available to any other row below.
  final id = '${importedFoodIdPrefix(date)}_own_$content';
  if ((await tx.rawQuery('SELECT 1 FROM food_entry WHERE id = ? LIMIT 1', [id]))
      .isNotEmpty) {
    return (null, false);
  }
  // Already logged here another way: the same food, meal, day, time and
  // energy. Two identical entries in the sheet are matched against two on the
  // phone, not both against one: the first N rows of a kind are "here" only
  // when the phone held N such entries before this import started writing,
  // not counting the ones a row of this file stands for by id.
  final key = [date, meal, label, atTs, v['kcal']].join('\u001f');
  final k = sameFood[key] = (sameFood[key] ?? -1) + 1;
  var before = hereBefore[key];
  if (before == null) {
    final n = (await tx.rawQuery(
            'SELECT COUNT(*) AS n FROM food_entry '
            'WHERE date = ? AND meal = ? AND label = ? AND at_ts IS ? '
            'AND kcal IS ?',
            [date, meal, label, atTs, v['kcal']]))
        .first['n'] as int;
    before = hereBefore[key] = n - (claimed[key] ?? 0);
  }
  if (k < before) return (null, false);
  await NutritionDb.put(
      tx,
      FoodEntry(
        id: id,
        date: date,
        meal: meal,
        label: label,
        atTs: atTs,
        quantity: v['quantity'],
        unit: row['unit'].isEmpty ? 'g' : row['unit'],
        kcal: v['kcal'],
        proteinG: v['protein_g'],
        carbsG: v['carbs_g'],
        fatG: v['fat_g'],
        fibreG: v['fibre_g'],
        sugarG: v['sugar_g'],
        satFatG: v['sat_fat_g'],
        sodiumMg: v['sodium_mg'],
        ironMg: v['iron_mg'],
        calciumMg: v['calcium_mg'],
        source: source.first,
        foodKey: row['food_key'].isEmpty ? null : row['food_key'],
        // An unconfirmed photo guess exported as a bare name stays one.
        confirmed: source.first != FoodSource.photo || v['kcal'] != null,
        note: row['note'],
      ));
  return (null, true);
}

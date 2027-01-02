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
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart'
    show DatabaseExecutor, deleteDatabase, openDatabase;

import '../data/csv_export.dart'
    show kCsvExportSets, kHeartRateCsvColumns, kSettingsCsvSecretType;
import '../data/cycle_symptoms.dart';
import '../data/db.dart';
import '../data/food_csv_import.dart' show importedFoodIdPrefix;
import '../data/nutrition_store.dart';
import '../data/storage_operation.dart' show withStorageOperation;
import '../stress/breath_phases.dart' show isBreathPatternKey;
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

/// A file sink that stops at [cap] bytes. A member can declare a small size
/// and inflate to far more, so the limit has to bite while it is written, not
/// after the scratch disk is already full.
class _CappedOutput extends OutputFileStream {
  _CappedOutput(String path, this.cap)
      : super.withFileHandle(FileHandle(path, mode: FileAccess.write));
  final int cap;

  void _room(int n) {
    if (length + n > cap) {
      throw const OwnExportZipException(
          'This export is too large to unpack on this phone');
    }
  }

  @override
  void writeByte(int value) {
    _room(1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _room(length ?? bytes.length);
    super.writeBytes(bytes, length: length);
  }
}

/// Hands each inflated chunk to the capped file as dart:io produces it.
/// `writeContent` on a deflated member collects the whole output in memory
/// before writing any of it, so the cap would only bite after the fact.
class _ToOutput implements Sink<List<int>> {
  _ToOutput(this.out);
  final OutputFileStream out;
  @override
  void add(List<int> chunk) => out.writeBytes(chunk);
  @override
  void close() {}
}

void _writeMember(ArchiveFile f, OutputFileStream out) {
  if (f.compression != CompressionType.deflate) {
    f.writeContent(out); // stored members are already written in chunks
    return;
  }
  final raw = f.rawContent!.getStream(decompress: false);
  final inflate =
      ZLibCodec(raw: true).decoder.startChunkedConversion(_ToOutput(out));
  while (!raw.isEOS) {
    inflate.add(raw.readBytes(min(65536, raw.length)).toUint8List());
  }
  inflate.close();
}

Future<bool> _precheckOwnZip(String path, bool namedOurs) async {
  RandomAccessFile? raf;
  try {
    raf = await File(path).open();
    final len = await raf.length();
    if (len < 22) {
      if (namedOurs) {
        throw const OwnExportZipException('This export could not be read');
      }
      return false;
    }
    final tailLen = min(len, 65557);
    await raf.setPosition(len - tailLen);
    final tail = await raf.read(tailLen);
    final tailBd = ByteData.sublistView(tail);
    var eocd = -1;
    for (var i = tail.length - 22; i >= 0; i--) {
      if (tailBd.getUint32(i, Endian.little) == 0x06054b50) {
        final commentLen = tailBd.getUint16(i + 20, Endian.little);
        if (i + 22 + commentLen == tail.length) {
          eocd = i;
          break;
        }
      }
    }
    if (eocd < 0) {
      if (namedOurs) {
        throw const OwnExportZipException('This export could not be read');
      }
      return false;
    }
    var entries = tailBd.getUint16(eocd + 10, Endian.little);
    var cdSize = tailBd.getUint32(eocd + 12, Endian.little);
    var cdOffset = tailBd.getUint32(eocd + 16, Endian.little);
    if (entries == 0xffff || cdSize == 0xffffffff || cdOffset == 0xffffffff) {
      final locFilePos = len - tailLen + eocd - 20;
      if (locFilePos < 0) {
        if (namedOurs) {
          throw const OwnExportZipException('This export could not be read');
        }
        return false;
      }
      await raf.setPosition(locFilePos);
      final loc = await raf.read(20);
      if (loc.length < 20) return false;
      final locBd = ByteData.sublistView(loc);
      if (locBd.getUint32(0, Endian.little) != 0x07064b50) {
        if (namedOurs) {
          throw const OwnExportZipException('This export could not be read');
        }
        return false;
      }
      final z64Pos = locBd.getUint64(8, Endian.little);
      if (z64Pos + 56 > len) return false;
      await raf.setPosition(z64Pos);
      final z64 = await raf.read(56);
      if (z64.length < 56) return false;
      final z64Bd = ByteData.sublistView(z64);
      if (z64Bd.getUint32(0, Endian.little) != 0x06064b50) return false;
      entries = z64Bd.getUint64(32, Endian.little);
      cdSize = z64Bd.getUint64(40, Endian.little);
      cdOffset = z64Bd.getUint64(48, Endian.little);
    }
    if (entries == 0) {
      if (namedOurs) {
        throw const OwnExportZipException('This export could not be read');
      }
      return false;
    }
    if (cdSize > 4 * 1024 * 1024 || cdOffset + cdSize > len) {
      if (namedOurs) {
        throw const OwnExportZipException(
            'This export is too large to unpack on this phone');
      }
      return false;
    }
    await raf.setPosition(cdOffset);
    final cd = await raf.read(cdSize);
    if (cd.length < cdSize) {
      if (namedOurs) {
        throw const OwnExportZipException('This export could not be read');
      }
      return false;
    }
    final bd = ByteData.sublistView(cd);
    var off = 0;
    var files = 0;
    var totalBytes = 0;
    while (off + 46 <= cd.length) {
      if (bd.getUint32(off, Endian.little) != 0x02014b50) break;
      var uncompSize = bd.getUint32(off + 24, Endian.little);
      final nameLen = bd.getUint16(off + 28, Endian.little);
      final extraLen = bd.getUint16(off + 30, Endian.little);
      final commentLen = bd.getUint16(off + 32, Endian.little);
      final extAttr = bd.getUint32(off + 38, Endian.little);
      final next = off + 46 + nameLen + extraLen + commentLen;
      if (next > cd.length) {
        if (namedOurs) {
          throw const OwnExportZipException('This export could not be read');
        }
        return false;
      }
      final name = utf8.decode(
          Uint8List.sublistView(cd, off + 46, off + 46 + nameLen),
          allowMalformed: true);
      final modeType = (extAttr >> 16) & 0xF000;
      if (modeType == 0xA000) {
        if (namedOurs) {
          throw const OwnExportZipException('This export could not be read');
        }
        return false;
      }
      final isDir = name.endsWith('/') || modeType == 0x4000;
      if (!isDir) {
        if (!_ownCsvEntry.hasMatch(name)) return false;
        if (uncompSize == 0xffffffff) {
          final extraEnd = off + 46 + nameLen + extraLen;
          var eOff = off + 46 + nameLen;
          while (eOff + 4 <= extraEnd) {
            final tag = bd.getUint16(eOff, Endian.little);
            final size = bd.getUint16(eOff + 2, Endian.little);
            if (tag == 1 && size >= 8 && eOff + 4 + 8 <= extraEnd) {
              uncompSize = bd.getUint64(eOff + 4, Endian.little);
              break;
            }
            eOff += 4 + size;
          }
        }
        files++;
        if (uncompSize < 0 ||
            uncompSize > _maxOwnZipBytes ||
            files > _maxOwnZipEntries ||
            totalBytes > _maxOwnZipBytes - uncompSize) {
          throw const OwnExportZipException(
              'This export is too large to unpack on this phone');
        }
        totalBytes += uncompSize;
      }
      off = next;
    }
    if (files == 0) {
      if (namedOurs) {
        throw const OwnExportZipException('This export could not be read');
      }
      return false;
    }
    return true;
  } on OwnExportZipException {
    rethrow;
  } catch (e) {
    if (namedOurs) {
      throw OwnExportZipException('This export could not be read ($e)');
    }
    return false;
  } finally {
    try {
      await raf?.close();
    } catch (_) {}
  }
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
  // Check the central directory before decodeStream so crafted symlink or
  // oversized entries are rejected without inflating their payloads.
  if (!await _precheckOwnZip(path, namedOurs)) return null;
  // The file can vanish between the sniff and here: that is this file's
  // failure, not the batch's.
  final InputFileStream input;
  try {
    input = InputFileStream(path);
  } catch (e) {
    if (namedOurs) throw OwnExportZipException('This export could not be read ($e)');
    return null;
  }
  var listedOurs = false;
  try {
    final archive = ZipDecoder().decodeStream(input);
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
      final sink = _CappedOutput(dest, f.size);
      try {
        _writeMember(f, sink);
      } catch (_) {
        // A close failure here must not replace the error that got us here.
        try {
          await sink.close();
        } catch (_) {}
        rethrow;
      }
      await sink.close();
      // ZipDecoder does not check the entry's CRC32, and the size cap only
      // counts bytes: a same-size change would otherwise pass as other data.
      final want = f.crc32;
      if (want == null || await _crc32Of(dest) != want) {
        throw const OwnExportZipException('This export is damaged');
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
    try {
      await input.close();
    } catch (_) {}
  }
}

Future<int> _crc32Of(String path) async {
  var crc = 0;
  await for (final chunk in File(path).openRead()) {
    crc = getCrc32(chunk, crc);
  }
  return crc;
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
  final text =
      utf8.decode(await File(csvPath).readAsBytes(), allowMalformed: false);
  if ('"'.allMatches(text).length.isOdd) {
    throw const SettingsCsvFormatException('Unterminated quoted field');
  }
  final starts = <int>[];
  final records = parseCsv(text, startLines: starts);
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
      var settingsRead = 0;
      for (var i = 1; i < records.length; i++) {
        final r = records[i];
        if (r.every((c) => c.trim().isEmpty)) continue; // blank line
        // A row cut short is refused with its line, not dropped: the report
        // would otherwise say every setting is already set. A row with a
        // fourth cell is refused too: the value would be restored without it.
        if (r.length != 3 || r[0].trim().isEmpty) {
          throw SettingsCsvFormatException(r.length > 3
              ? 'Line ${starts[i]} has more than three cells (a value with a '
                  'comma needs quotes)'
              : 'Line ${starts[i]} is not a complete setting');
        }
        settingsRead++;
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
      // A header and nothing else is not "every setting is already set":
      // there was no setting in it.
      if (settingsRead == 0) {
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
  const OwnSheetImport(this.added, this.alreadyHere, this.rejected,
      [this.differing = 0]);
  final int added;
  final int alreadyHere;
  final List<RejectedRow> rejected;

  /// Rows whose place on the phone holds a DIFFERENT entry (another breathing
  /// session at that start, other symptoms on that date). Left alone, as the
  /// phone's copy always is, but not the same entry, so not [alreadyHere].
  final int differing;
}

/// Import one of [kImportableOwnSheets]. All of it or none of it: one
/// transaction, rolled back if a reset starts while it runs.
///
/// [resetGeneration] is [ResetGate.generation] as read before the FIRST file
/// of the import was opened: a reset that finishes while an earlier file is
/// still being read must stop this one too, so it cannot be taken here.
Future<OwnSheetImport> importOwnSheet(String kind, String path,
    {DateTime? today, int? resetGeneration}) async {
  final starts = <int>[];
  final records = parseCsv(await readCsvText(path), startLines: starts);
  if (records.isEmpty) return const OwnSheetImport(0, 0, []);
  final header = [
    for (final h in records.first)
      h.replaceAll('﻿', '').replaceAll('"', '').trim().toLowerCase(),
  ];
  final now = today ?? DateTime.now();
  final todayLabel = '${now.year.toString().padLeft(4, '0')}-'
      '${now.month.toString().padLeft(2, '0')}-'
      '${now.day.toString().padLeft(2, '0')}';
  final gen = resetGeneration ?? ResetGate.generation;
  if (ResetGate.changedSince(gen)) throw StateError('a reset is running');
  // Nutrition: each row's id suffix up front, so a row can tell which stored
  // entries OTHER rows of this sheet claim by id, and leave those out of its
  // count of "already here".
  final nutSuffix = <int, String>{};
  final sheetIds = <String>{};
  final dateAt = header.indexOf('date');
  if (kind == 'nutrition' && dateAt >= 0) {
    final seenContent = <String, int>{};
    for (var i = 1; i < records.length; i++) {
      final r = records[i];
      if (r.length != header.length) continue;
      final content = r.map((c) => c.trim()).join('\u001f');
      final occ = seenContent[content] = (seenContent[content] ?? -1) + 1;
      nutSuffix[i] = '$content#$occ';
      // A row the sheet cannot import claims no id, and building one from a
      // date that is not a date would throw before any row was looked at: the
      // row handler refuses it by line and the rest still lands.
      final date = _unNeutral(r[dateAt].trim());
      if (_badDay(date, todayLabel) != null) continue;
      sheetIds.add('${importedFoodIdPrefix(date)}_own_$content#$occ');
    }
  }
  var added = 0, here = 0, differing = 0;
  final rejected = <RejectedRow>[];
  final db = await LocalDb.instance;
  // Under the storage slot, like every other writer that a reset must not
  // race: the reset raises its gate first and then waits for the slot, so a
  // reset that starts while this runs is seen by the check before the commit.
  await withStorageOperation(() => db.transaction((tx) async {
    final sameFood = <String, int>{};
    final hereBefore = <String, int>{};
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
      final row = _Row({
        for (var c = 0; c < header.length; c++) header[c]: _unNeutral(r[c].trim()),
      });
      final String? why;
      final ImportRowFate? fate;
      switch (kind) {
        case 'breathing':
          (why, fate) = await _breathingRow(tx, row);
        case 'cycle':
          (why, fate) = await _cycleRow(tx, row, todayLabel);
        case 'nutrition':
          final (w, wasAdded) = await _nutritionRow(
              tx, row, todayLabel, nutSuffix[i]!, sheetIds, sameFood, hereBefore);
          why = w;
          fate = wasAdded == null
              ? null
              : wasAdded
                  ? ImportRowFate.added
                  : ImportRowFate.alreadyHere;
        default:
          throw ArgumentError.value(kind, 'kind', 'not an importable sheet');
      }
      if (why != null) {
        rejected.add(RejectedRow(line, why));
      } else {
        switch (fate!) {
          case ImportRowFate.added:
            added++;
          case ImportRowFate.alreadyHere:
            here++;
          case ImportRowFate.differs:
            differing++;
        }
      }
    }
    // The last row's write has no check after it above: without this a reset
    // that began during it would commit and be reported as added.
    if (ResetGate.changedSince(gen)) throw StateError('a reset is running');
  }));
  return OwnSheetImport(added, here, rejected, differing);
}

/// The largest |milliseconds since epoch| `DateTime` accepts.
const _maxDartDateMs = 8640000000000000;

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

Future<(String?, ImportRowFate?)> _breathingRow(
    DatabaseExecutor tx, _Row row) async {
  final start = int.tryParse(row['started_at']);
  final end = int.tryParse(row['ended_at']);
  final seconds = int.tryParse(row['seconds']);
  final pattern = row['pattern'];
  if (start == null || end == null || end < start) {
    return ('started_at/ended_at are not a time span', null);
  }
  // A time DateTime cannot hold would store fine and then fail every dated
  // export of this sheet.
  if (start < -_maxDartDateMs || start > _maxDartDateMs) {
    return ('started_at is outside the range of a date', null);
  }
  if (!isBreathPatternKey(pattern)) {
    return ('"$pattern" is not a breathing pattern', null);
  }
  if (seconds == null || seconds < 0) {
    return ('seconds "${row['seconds']}" is not a whole number', null);
  }
  final nums = <String, double?>{};
  for (final c in ['coherence', 'pre_rmssd', 'post_rmssd', 'confidence']) {
    // An older sheet has no confidence column: absent, not "none", so it is
    // neither written nor compared against the one already here.
    if (c == 'confidence' && !row.has(c)) continue;
    final (v, err) = _optNum(row, c);
    if (err != null) return (err, null);
    nums[c] = v;
  }
  final fate = await LocalDb.addBreathingSessionIfAbsent(tx, {
    'started_at': start,
    'ended_at': end,
    'pattern': pattern,
    'seconds': seconds,
    ...nums,
  });
  return (null, fate);
}

Future<(String?, ImportRowFate?)> _cycleRow(
    DatabaseExecutor tx, _Row row, String today) async {
  final date = row['date'];
  final bad = _badDay(date, today);
  if (bad != null) return (bad, null);
  final kind = row['kind'];
  if (!const {'', 'start', 'end', 'note'}.contains(kind)) {
    return ('"$kind" is not a cycle marker', null);
  }
  final note = row['note'];
  var symptoms = const <String>[];
  final raw = row['symptoms'];
  if (raw.isNotEmpty) {
    try {
      // Exports write `a; b` (like journal tags); older ones the JSON list.
      final list = raw.trimLeft().startsWith('[')
          ? jsonDecode(raw) as List
          : raw.split(';').map((x) => x.trim()).where((x) => x.isNotEmpty).toList();
      // Checked here, element by element: a lazy cast would throw later,
      // outside this row, and fail the whole file over one cell.
      if (list.any((x) => x is! String)) throw const FormatException();
      symptoms = List<String>.from(list);
    } catch (_) {
      return ('symptoms "$raw" is not a list', null);
    }
    final unknown = symptoms.where((x) => !kCycleSymptoms.contains(x));
    if (unknown.isNotEmpty) return ('"${unknown.first}" is not a symptom', null);
  }
  // Absent in an older sheet.
  final end = row['period_end'], bleeding = row['bleeding'];
  if (end.isNotEmpty &&
      (kind != 'start' ||
          _badDay(end, today) != null ||
          end.compareTo(date) < 0)) {
    return ('"$end" is not the end of a period', null);
  }
  if (!const {'', kCycleBled, ...kCycleBleeding}.contains(bleeding)) {
    return ('"$bleeding" is not a bleeding level', null);
  }
  // Current exports carry the two notes apart. An older one merged them into
  // `note`, which was the marker's when the date had a marker.
  final markerNote = kind.isNotEmpty && note.isNotEmpty ? note : null;
  final symNote = row['symptom_note'].isNotEmpty
      ? row['symptom_note']
      : (kind.isEmpty && note.isNotEmpty ? note : null);
  // A date alone says nothing: it would run no lookup and be counted as
  // already here, even on an empty phone.
  if (kind.isEmpty &&
      symptoms.isEmpty &&
      symNote == null &&
      markerNote == null &&
      bleeding.isEmpty) {
    return ('nothing on this row besides the date', null);
  }
  // One row, up to two entries (the marker and the symptoms): anything
  // written makes it added; otherwise anything different makes it differ.
  final fates = [
    if (kind.isNotEmpty)
      await LocalDb.addCycleLogIfAbsent(tx, date, kind,
          note: markerNote,
          end: end.isEmpty ? null : end,
          afterGap: row['after_gap'] == '1'),
    if (symptoms.isNotEmpty || symNote != null || bleeding.isNotEmpty)
      await LocalDb.addCycleSymptomIfAbsent(tx, date, symptoms,
          note: symNote, bleeding: bleeding.isEmpty ? null : bleeding),
  ];
  return (
    null,
    fates.contains(ImportRowFate.added)
        ? ImportRowFate.added
        : fates.contains(ImportRowFate.differs)
            ? ImportRowFate.differs
            : ImportRowFate.alreadyHere,
  );
}

Future<(String?, bool?)> _nutritionRow(
    DatabaseExecutor tx,
    _Row row,
    String today,
    String content,
    Set<String> sheetIds,
    Map<String, int> sameFood,
    Map<String, int> hereBefore) async {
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
  if (atTs != null &&
      (atTs < -(_maxDartDateMs ~/ 1000) || atTs > _maxDartDateMs ~/ 1000)) {
    return ('at_ts "$atRaw" is outside the range of a date', null);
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
    v[c] = n == 0 ? 0.0 : n;
  }
  // Written by current exports; older sheets leave it to the guess below.
  final confirmedCell = row['confirmed'];
  if (confirmedCell.isNotEmpty && confirmedCell != '0' && confirmedCell != '1') {
    return ('confirmed "$confirmedCell" is not 0 or 1', null);
  }
  final unit = row['unit'].isEmpty ? 'g' : row['unit'];
  final note = row.has('note') ? row['note'] : null;
  final key =
      [date, meal, label, atTs, v['quantity'], unit, v['kcal'], note]
          .join('\u001f');
  // This row, from an earlier import of this file: already here, and never
  // rewritten — the user may have edited it since. It takes no place in line:
  // only a row with no id match is counted against the other entries.
  final id = '${importedFoodIdPrefix(date)}_own_$content';
  final byId = await tx.rawQuery(
      'SELECT 1 FROM food_entry WHERE id = ? LIMIT 1', [id]);
  if (byId.isNotEmpty) return (null, false);
  // Already logged here another way: the same entry in every field the sheet
  // carries that a person types (see [_unclaimedSameFood]). Entries that another row of this sheet owns by id are not
  // available to this one, or a row could be called "here" because of an
  // entry that belongs to the row after it and never be added. Counted, so
  // two identical entries in the sheet are matched against two on the phone,
  // not both against one.
  final free = hereBefore[key] ??= await _unclaimedSameFood(
      tx, date, meal, label, atTs, v['quantity'], unit, v['kcal'], note,
      sheetIds);
  final k = sameFood[key] = (sameFood[key] ?? -1) + 1;
  if (k < free) return (null, false);
  await NutritionDb.put(
      tx,
      FoodEntry(
        id: id,
        date: date,
        meal: meal,
        label: label,
        atTs: atTs,
        quantity: v['quantity'],
        unit: unit,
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
        // Absent from sheets written before it was exported.
        foodKey: row['food_key'].isEmpty ? null : row['food_key'],
        // The sheet's own answer when it has one. A sheet from before the
        // column: an unconfirmed photo guess exported as a bare name stays one.
        confirmed: confirmedCell.isNotEmpty
            ? confirmedCell == '1'
            : source.first != FoodSource.photo || v['kcal'] != null,
        note: note ?? '',
      ));
  return (null, true);
}

/// Stored entries that match this food and that no row of the sheet claims by
/// id. The meal, amount, unit and note count too: two entries that differ in
/// any of them are two entries, and calling one "here" would drop the other.
/// The name and the note are compared the way the sheet carries them,
/// trimmed: a stored "Apple " is the sheet's "Apple".
Future<int> _unclaimedSameFood(
    DatabaseExecutor tx,
    String date,
    String meal,
    String label,
    int? atTs,
    double? quantity,
    String unit,
    double? kcal,
    String? note,
    Set<String> sheetIds) async {
  final rows = note == null
      ? await tx.rawQuery(
          'SELECT id FROM food_entry '
          'WHERE date = ? AND meal = ? '
          'AND TRIM(label, char(9, 10, 13, 32)) = ? AND at_ts IS ? '
          'AND quantity IS ? AND unit = ? AND kcal IS ?',
          [date, meal, label, atTs, quantity, unit, kcal])
      : await tx.rawQuery(
          'SELECT id FROM food_entry '
          'WHERE date = ? AND meal = ? '
          'AND TRIM(label, char(9, 10, 13, 32)) = ? AND at_ts IS ? '
          'AND quantity IS ? AND unit = ? AND kcal IS ? '
          'AND TRIM(note, char(9, 10, 13, 32)) = ?',
          [date, meal, label, atTs, quantity, unit, kcal, note]);
  return rows.where((r) => !sheetIds.contains(r['id'])).length;
}

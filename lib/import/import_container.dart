// import_container.dart — what did the user actually hand us?
//
// WHY THIS EXISTS (issues #199, #160)
//
// Every importer took the path from a `FileType.any` picker and piped it
// straight into `utf8.decoder`. Users picked the file their OTHER app told them
// to export — a WHOOP "My Data" export (a ZIP of CSVs) or a NOOP full backup
// (`.noopbak`, a ZIP holding `noop-backup.sqlite`) — and got:
//
//     FormatException: Unexpected extension byte (at offset 10)
//     FormatException: Invalid UTF-8 byte (at offset 10)
//
// Offset 10 is not a coincidence and it is not an encoding problem. A ZIP's
// first ten bytes (`PK\x03\x04`, version, flags, method) are all < 0x80, so the
// UTF-8 decoder always survives exactly that far and then hits byte 10 — the low
// byte of the DOS modification time, the first byte in the file that can have
// its high bit set. Byte 18 (the compressed size) is the next such field, which
// is where the other reported offset comes from. Both reports are ZIPs.
//
// (A genuinely mis-encoded CSV — latin1/cp1252, a Spanish or French export —
// fails differently: "Missing extension byte". None of the reports show that,
// so the "it's a localized CSV" theory does not explain them. Lenient decoding
// is still applied below, but as a separate, smaller fix.)
//
// So: sniff the container before decoding. A ZIP of CSVs is unwrapped and
// imported for real; anything we cannot use gets a message naming the file we
// DO want, instead of a byte offset.

import 'dart:async';
import 'dart:io';
import 'dart:io' as io show ZLibDecoder;
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' hide ZLibDecoder;
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../data/disk_space.dart' show freeDiskBytes;
import '../data/storage_operation.dart';

/// What the first bytes of the picked file say it is.
enum ImportContainer {
  /// Plain text — decode and parse it.
  text,

  /// PKZIP. A WHOOP export, or a `.noopbak`.
  zip,

  /// A raw SQLite database (a `noop-backup.sqlite` extracted by hand, say).
  sqlite,

  /// gzip — not a container we unwrap, but worth naming precisely.
  gzip,

  /// Text, but UTF-16 rather than UTF-8 — re-savable by the user.
  utf16,

  /// Binary of some other kind.
  binary,
}

/// The [ImportFormatException] reasons that have a translated sentence.
enum ImportFault {
  /// Not a file any importer here reads.
  notAnExport,

  /// Incomplete or damaged.
  damaged,

  /// UTF-16 text; the detail is the file name.
  notUtf8,

  /// The right kind of file, holding nothing readable.
  noSamples,

  /// SQLite cannot read any table; the detail is the table names.
  corruptBackup,

  /// CSVs without WHOOP's columns; the detail is the columns found, or null.
  notWhoop,

  /// Rows skipped over unreadable dates; the detail is how many.
  badDates,
}

/// An import that failed for a reason the user can act on. Distinct from a
/// `FormatException` so the UI can show guidance rather than a byte offset.
class ImportFormatException implements Exception {
  const ImportFormatException(this.message, [this.fault, this.detail]);
  final String message;

  /// What went wrong, for a screen that says it in the app's language. Null
  /// has only the English [message].
  final ImportFault? fault;

  /// The value [fault]'s sentence needs, when it needs one.
  final Object? detail;
  @override
  String toString() => message;
}

/// Retrying another parser cannot fix an exhausted extraction budget.
class ImportStorageException extends ImportFormatException {
  const ImportStorageException(super.message);
}

/// Classify a file from its leading bytes. Pure — [head] is the first ~16 bytes.
///
/// Magic numbers: `PK\x03\x04` (and the empty/spanned variants `PK\x05\x06`,
/// `PK\x07\x08`) for ZIP; `SQLite format 3\x00` for SQLite; `\x1f\x8b` for gzip.
/// Everything else is called text unless it holds a NUL or a run of control
/// bytes, which no CSV export contains.
ImportContainer sniffImportContainer(List<int> head) {
  // UTF-16 (what Excel writes for "Unicode text") is full of NUL bytes and
  // would otherwise be called binary — technically true, useless to the user.
  if (head.length >= 2 &&
      ((head[0] == 0xFF && head[1] == 0xFE) ||
          (head[0] == 0xFE && head[1] == 0xFF))) {
    return ImportContainer.utf16;
  }
  if (head.length >= 4 &&
      head[0] == 0x50 &&
      head[1] == 0x4B &&
      (head[2] == 0x03 || head[2] == 0x05 || head[2] == 0x07)) {
    return ImportContainer.zip;
  }
  const sqliteMagic = 'SQLite format 3';
  if (head.length >= sqliteMagic.length &&
      String.fromCharCodes(head.take(sqliteMagic.length)) == sqliteMagic) {
    return ImportContainer.sqlite;
  }
  if (head.length >= 2 && head[0] == 0x1F && head[1] == 0x8B) {
    return ImportContainer.gzip;
  }
  for (final b in head) {
    // NUL, or a control byte that is not tab/LF/CR — not a CSV.
    if (b == 0x00 || (b < 0x09) || (b > 0x0D && b < 0x20)) {
      return ImportContainer.binary;
    }
  }
  return ImportContainer.text;
}

/// Read enough of [path] to classify it.
Future<ImportContainer> sniffFile(String path) async {
  final f = File(path);
  final raf = await f.open();
  try {
    return sniffImportContainer(await raf.read(16));
  } finally {
    await raf.close();
  }
}

/// The header row every NOOP raw-sensor CSV starts with. Same signature the
/// reader itself matches on (noop_import.dart), so the router and the parser
/// cannot disagree about what a NOOP CSV is.
const String kNoopCsvHeader = 'unix_s,';

/// How much of a text file the router reads to find its first record.
const int _headBytes = 4096;

/// True when the first RECORD of [text] is one the NOOP reader accepts.
///
/// The router used to ask whether byte zero began the header. The reader does
/// not: it skips blank and `#` lines first, and it falls back to the
/// documented positional layout when a file carries no header at all. So a
/// NOOP export with a preamble, or a legacy headerless one, was handed to the
/// vendor importer and refused with a confident wrong message — the same class
/// of misroute (#160, #199) this function exists to end.
///
/// [truncated] says the buffer stopped mid-file, in which case the trailing
/// fragment is not a whole line and is not judged.
bool noopCsvFirstRecordMatches(String text, {bool truncated = false}) {
  final lines = text.split('\n');
  if (truncated && !text.endsWith('\n')) lines.removeLast();
  for (var line in lines) {
    line = line.trimRight(); // a CRLF export's \r
    if (line.isEmpty || line.startsWith('#')) continue;
    if (line.startsWith(kNoopCsvHeader)) return true;
    // Headerless, i.e. [NoopImporter._defaultCols]: unix seconds in column 0
    // and the full documented column count behind it. Deliberately structural
    // — a vendor CSV's first field is a formatted date, never an epoch.
    final f = line.split(',');
    final ts = f.isEmpty ? null : int.tryParse(f.first.trim());
    return f.length >= 15 && ts != null && ts > 1000000000 && ts < 4100000000;
  }
  return false;
}

/// True when [path] is a database THIS app wrote: an export, an auto-backup,
/// or a quarantined copy — judged by CONTENT when the name does not say so.
///
/// The router used to go by name alone (`.db`, `.db.gz`, `.db.unopenable-`).
/// A backup that came back off Drive, a mail attachment or a file manager
/// under any other name is still a SQLite file, so it fell through to
/// [isNoopExport], which claims every SQLite file, and the user restoring
/// their own history was told "That database is not a NOOP backup" (#606).
/// `LocalDb.importFromDbFile` already reads by magic bytes for the same
/// reason; this makes the router agree with it.
///
/// A name that says it is ours is still believed without opening the file, so
/// a damaged backup reaches the backup importer and gets ITS message.
///
/// Null means the inspection itself failed (the file would not open or
/// query), which is not the same as "not ours": the caller must not hand it to
/// [isNoopExport], which claims every SQLite file.
/// Storage failures throw [ImportStorageException]; retrying as CSV cannot
/// recover the missing space and must not hide the storage guidance.
Future<bool?> isEdgeBackup(String path) =>
    withStorageOperation(() => _isEdgeBackup(path));

Future<bool?> _isEdgeBackup(String path) async {
  final lower = path.toLowerCase();
  if (lower.endsWith('.db') ||
      lower.endsWith('.db.gz') ||
      lower.contains('.db.unopenable-')) {
    return true;
  }
  // An unreadable file is reported as null. Storage failures must retain
  // their guidance instead of retrying the same extraction as a CSV.
  ResolvedNoopDatabase? resolved;
  try {
    final kind = await sniffFile(path);
    if (kind != ImportContainer.sqlite && kind != ImportContainer.gzip) {
      return false;
    }
    // Unwraps the gzip; null when it does not hold a database.
    resolved = await resolveNoopDatabase(path);
    if (resolved == null) return false;
    final src = await openDatabase(resolved.path,
        readOnly: true, singleInstance: false);
    try {
      final tables = {
        for (final r in await src
            .rawQuery("SELECT name FROM sqlite_master WHERE type = 'table'"))
          r['name'],
      };
      // `hrSample` is NOOP's spine. Ours is the raw ledger, the baselines and
      // a per-day result table TOGETHER: one generic name such as `samples`
      // in somebody else's database must not get its rows merged into the
      // user's history.
      return !tables.contains('hrSample') &&
          tables.contains('samples') &&
          tables.contains('baselines') &&
          (tables.contains('day_result') || tables.contains('derived_day'));
    } finally {
      await src.close();
    }
  } on ImportStorageException {
    rethrow;
  } catch (_) {
    return null;
  } finally {
    await resolved?.dispose();
  }
}

/// True when [path] is a NOOP export — judged by CONTENT, not by name.
///
/// The onboarding router used to switch on the extension: `.noopbak`/`.zip`
/// meant NOOP, anything else meant the vendor importer. Both halves were wrong
/// in opposite directions (#160, #199). NOOP's Android "raw sensor CSV" export
/// is a plain `.csv`, so it went to the vendor importer and the user was told
/// to re-download it with WHOOP set to English. A WHOOP "My Data" export is a
/// ZIP of CSVs — the shape WHOOP actually hands you — so it went to the NOOP
/// importer and was refused for holding too many files. Two confident, wrong
/// messages for two correct files.
///
/// The signatures: a raw-sensor CSV's FIRST RECORD is [kNoopCsvHeader] or the
/// documented positional layout ([noopCsvFirstRecordMatches]); a `.noopbak`
/// (or a backup someone unpacked by hand) is a SQLite database; a WHOOP export
/// is an archive of several named CSVs and matches neither.
Future<bool> isNoopExport(String path) async {
  final List<int> head;
  final raf = await File(path).open();
  try {
    // Enough to reach the first RECORD, not just the first byte — see
    // [noopCsvFirstRecordMatches]. The container sniff still only reads the
    // magic at the front.
    //
    // One byte PAST the window, because "the buffer filled" and "the file
    // stopped" are the same length otherwise: a file of exactly [_headBytes]
    // read as truncated loses its last record, and a one-record export with no
    // trailing newline loses the only record it has.
    head = await raf.read(_headBytes + 1);
  } finally {
    await raf.close();
  }
  switch (sniffImportContainer(head.take(64).toList())) {
    case ImportContainer.text:
      return noopCsvFirstRecordMatches(String.fromCharCodes(head),
          truncated: head.length > _headBytes);
    case ImportContainer.sqlite:
      return true;
    case ImportContainer.zip:
      return _zipHoldsNoopExport(path);
    default:
      // gzip, UTF-16, binary: not something the NOOP path claims. Whatever
      // picks them up owns the message.
      return false;
  }
}

Future<bool> _zipHoldsNoopExport(String path) async {
  final input = InputFileStream(path);
  try {
    final files =
        ZipDecoder().decodeStream(input).files.where((f) => f.isFile);
    // A `.noopbak` is a ZIP around NOOP's SQLite database.
    if (files.any((f) => _isDbMember(f.name))) return true;
    // ponytail: member COUNT, not member content. A ZIP member is deflated and
    // this package can only inflate it whole, so reading one header line off a
    // hundreds-of-megabyte raw export would materialise the entire thing just
    // to classify it. A WHOOP export always ships several named CSVs; the only
    // NOOP CSV-in-a-ZIP is one a user zipped by hand. If a single-file vendor
    // export ever turns up, this needs a bounded member read instead.
    return files.where((f) => _isCsvMember(f.name)).length == 1;
  } catch (_) {
    // Unreadable as an archive. Not a NOOP export as far as routing goes; the
    // importer that takes it produces the message.
    return false;
  } finally {
    await input.close();
  }
}

/// True for a ZIP member we can actually parse as an export.
bool _isCsvMember(String name) {
  final base = p.basename(name).toLowerCase();
  // `__MACOSX/._foo.csv` resource forks are AppleDouble binaries, not CSVs.
  return base.endsWith('.csv') &&
      !base.startsWith('._') &&
      !name.startsWith('__MACOSX/');
}

/// Ceilings for archive extraction. A picked file is local and user-chosen, so
/// this is not a hostile-input boundary — but a malformed or pathological zip
/// should fail with a message rather than take the process out trying to
/// materialise it. The uncompressed ceiling is generous: a 90-day NOOP raw
/// export really is hundreds of megabytes.
const int _kMaxArchiveMembers = 5000;
const int _kMaxUncompressedBytes = 4 * 1024 * 1024 * 1024; // 4 GiB

const int _kFallbackInflatedBytes = 2 * 1024 * 1024 * 1024;
const int _kInflateReserveBytes = 512 * 1024 * 1024;

/// A gzip's ISIZE wraps at 4 GiB, so it cannot budget extraction. The old
/// fixed 2 GiB limit also rejected our own 5.5 GB backups (#1031). Leave at
/// least half the available space for the subsequent merge and its journal,
/// and at least 512 MiB for the rest of the app. This is extraction headroom,
/// not a guarantee that the merge will fit. Unknown capacity retains the
/// conservative fallback rather than allowing unbounded disk consumption.
@visibleForTesting
int gzipInflateByteLimit(int? freeBytes) => freeBytes == null
    ? _kFallbackInflatedBytes
    : math.max(
        0,
        math.min(freeBytes ~/ 2, freeBytes - _kInflateReserveBytes),
      );

/// CSV files on disk for an import, plus the temp directory (if any) that has
/// to be cleaned up once they have been read.
class ResolvedImportFiles {
  ResolvedImportFiles(this.paths, this._tempDir,
      [this.origin = const {}]);

  final List<String> paths;

  /// Each of [paths] mapped back to the file the user picked it from: itself,
  /// or the archive it was unpacked from.
  final Map<String, String> origin;
  final Directory? _tempDir;

  /// Delete anything extracted for this import. Safe to call more than once,
  /// and never throws — a leftover temp file is not worth failing an import
  /// that otherwise succeeded.
  Future<void> dispose() async {
    final dir = _tempDir;
    if (dir == null) return;
    try {
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {
      /* the OS reclaims the temp dir eventually */
    }
  }
}

/// True for a ZIP member that is a database rather than a CSV.
bool _isDbMember(String name) {
  final base = p.basename(name).toLowerCase();
  return (base.endsWith('.sqlite') ||
          base.endsWith('.db') ||
          base.endsWith('.sqlite3')) &&
      !base.startsWith('._') &&
      !name.startsWith('__MACOSX/');
}

/// A NOOP database ready to read, plus the temp directory holding it (if it had
/// to be unpacked). The caller MUST [dispose] once it has finished reading.
class ResolvedNoopDatabase {
  ResolvedNoopDatabase(this.path, this._tempDir);

  final String path;
  final Directory? _tempDir;

  Future<void> dispose() async {
    final dir = _tempDir;
    if (dir == null) return;
    try {
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {
      /* the OS reclaims the temp dir eventually */
    }
  }
}

/// Inflate a gzip file into [dir] and return the path, or null if [path] is not
/// gzip.
///
/// STREAMED with a running ceiling rather than decoded in memory. A gzip
/// declares nothing about its output size, so the only way to refuse a
/// pathological one is to count bytes as they land and stop — and the file this
/// most often is (a full database backup) is exactly the size that must never
/// be buffered twice.
///
/// VERIFIED against the gzip trailer, which the decoder alone does not get to.
/// A gzip ends with a CRC32 and an ISIZE over the uncompressed bytes, and zlib
/// does check them — but only on reaching the end of the stream. A stream that
/// simply STOPS never gets there, and Dart's decoder returns whatever it
/// managed to inflate without raising. So a backup truncated to 99.9% inflated
/// cleanly, sniffed as SQLite, merged, and reported success one row short of
/// what the user was restoring; a half-synced iCloud or Nextcloud copy is
/// exactly the case restore exists for. Cuts between 50% and 99% were caught
/// only incidentally, by sqlite, and surfaced as a raw ffi exception rather
/// than something a user could act on. Reading the trailer off the file instead
/// of waiting for the decoder to reach it catches every cut at the container,
/// where the message can name what is wrong.
///
/// Single-member gzip only, which is what every writer in this app produces.
/// Concatenated members would carry a trailer per member and be rejected here.
///
/// The caller owns [dir] and the file inside it.
Future<String?> inflateGzip(String path, Directory dir) =>
    withStorageOperation(() => _inflateGzip(path, dir));

Future<String?> _inflateGzip(String path, Directory dir) async {
  if (await sniffFile(path) != ImportContainer.gzip) return null;

  var base = p.basename(path);
  if (base.toLowerCase().endsWith('.gz')) {
    base = base.substring(0, base.length - 3);
  }
  if (base.isEmpty) base = 'inflated';
  final destPath = p.join(dir.path, base);
  final freeBytes = await freeDiskBytes(path: dir.path);
  final maxBytes = gzipInflateByteLimit(freeBytes);
  if (maxBytes == 0) throw _gzipNeedsSpace(path);
  final sink = File(destPath).openWrite();
  var written = 0;
  var crc = 0;
  // COUNT INSIDE A TRANSFORMER, then `pipe`. The obvious `await for (…)
  // sink.add(chunk)` reads as streaming but is not: `IOSink.add` queues without
  // back-pressure, so an inflate that outruns the disk buffers the ENTIRE
  // inflated database in memory — the 256 MB-heap OOM this file's header is
  // about, reintroduced by the code meant to avoid it. `pipe` goes through
  // `addStream`, which pauses the source while a write is in flight, and the
  // transformer propagates that pause upstream to the decoder.
  final counted = StreamTransformer<List<int>, List<int>>.fromHandlers(
    handleData: (chunk, out) {
      written += chunk.length;
      if (written > maxBytes) {
        out.addError(
          freeBytes == null
              ? ImportStorageException(
                  'Could not check available storage for '
                  '“${p.basename(path)}”, so unpacking stopped at the '
                  '2 GiB safety limit. Try again, or unpack the file on '
                  'another device and import the uncompressed file.',
                )
              : _gzipNeedsSpace(path),
        );
        out.close();
        return;
      }
      // Folded into the same pass as the ceiling: the inflated bytes are only
      // in memory here, and re-reading the restored file to checksum it would
      // double the I/O on a multi-hundred-MB backup.
      crc = getCrc32(chunk, crc);
      out.add(chunk);
    },
  );
  try {
    await File(path).openRead().transform(gzip.decoder).transform(counted).pipe(sink);
    await _checkGzipTrailer(path, written: written, crc: crc);
  } catch (e) {
    try {
      await sink.close();
    } catch (_) {}
    try {
      final partial = File(destPath);
      if (await partial.exists()) await partial.delete();
    } catch (_) {}
    if (e is ImportFormatException) rethrow;
    if (e is FileSystemException && e.osError?.errorCode == 28) {
      throw _gzipNeedsSpace(path);
    }
    throw ImportFormatException(
      'Could not read “${p.basename(path)}” as a gzip archive: $e',
      ImportFault.damaged,
    );
  }
  return destPath;
}

ImportStorageException _gzipNeedsSpace(String path) => ImportStorageException(
  'Not enough free storage to unpack “${p.basename(path)}” safely. '
  'Free up space on this device and try again; restoring also needs room '
  'for the imported database and temporary files.',
);

/// Compare the gzip trailer of [path] against what actually came out of the
/// decoder, and throw [ImportFormatException] when they disagree.
///
/// The last eight bytes of a gzip member are CRC32 then ISIZE, both
/// little-endian over the UNCOMPRESSED data, ISIZE modulo 2^32. Either one
/// mismatching means the file we read is not the file that was written — the
/// usual cause being a copy that was still syncing.
Future<void> _checkGzipTrailer(
  String path, {
  required int written,
  required int crc,
}) async {
  final file = File(path);
  final length = await file.length();
  // 10-byte header + 2-byte empty deflate block + 8-byte trailer is the
  // smallest possible gzip; anything shorter lost its trailer outright.
  if (length < 18) throw _gzipTruncated(path);

  final raf = await file.open();
  final Uint8List trailer;
  try {
    await raf.setPosition(length - 8);
    trailer = await raf.read(8);
  } finally {
    await raf.close();
  }
  if (trailer.length != 8) throw _gzipTruncated(path);

  final expectedCrc =
      trailer[0] | trailer[1] << 8 | trailer[2] << 16 | trailer[3] << 24;
  final expectedSize =
      trailer[4] | trailer[5] << 8 | trailer[6] << 16 | trailer[7] << 24;
  if (written % 0x100000000 != expectedSize || crc != expectedCrc) {
    throw _gzipTruncated(path);
  }
}

ImportFormatException _gzipTruncated(String path) => ImportFormatException(
  '“${p.basename(path)}” is incomplete or damaged — the compressed data does '
  'not match the checksum stored in the file. If it came from a cloud folder, '
  'wait for it to finish downloading, or export it again.',
  ImportFault.damaged,
);

/// If [path] is a NOOP full backup, return its database ready to open.
///
/// Handles both shapes users arrive with: the `.noopbak` itself (a ZIP whose
/// only member is `noop-backup.sqlite`) and a database someone already unpacked
/// by hand. Returns null for anything else, so the caller falls through to the
/// CSV path.
///
/// The database is EXTRACTED to a temp directory rather than read in place: a
/// ZIP member is deflated, and sqlite needs a real file it can seek in.
Future<ResolvedNoopDatabase?> resolveNoopDatabase(String path) async {
  switch (await sniffFile(path)) {
    case ImportContainer.sqlite:
      return ResolvedNoopDatabase(path, null);
    case ImportContainer.zip:
      break;
    case ImportContainer.gzip:
      // A gzipped database — the shape this app's own auto-backups take, and
      // what `gzip -k` leaves behind for anyone compressing an export by hand.
      // Inflate, then re-sniff: only a real SQLite file is claimed here, so a
      // gzipped CSV still falls through to the CSV path.
      final tempDir = await Directory.systemTemp.createTemp('openstrap_gz_');
      var claimed = false;
      try {
        final inflated = await inflateGzip(path, tempDir);
        if (inflated != null &&
            await sniffFile(inflated) == ImportContainer.sqlite) {
          claimed = true;
          return ResolvedNoopDatabase(inflated, tempDir);
        }
      } on ImportStorageException {
        rethrow;
      } catch (_) {
        // Not readable as gzip — let the CSV path produce the user-facing
        // message rather than throwing a database-flavoured one here.
      } finally {
        if (!claimed) {
          try {
            if (tempDir.existsSync()) await tempDir.delete(recursive: true);
          } catch (_) {}
        }
      }
      return null;
    default:
      return null;
  }

  final input = InputFileStream(path);
  Archive archive;
  try {
    archive = ZipDecoder().decodeStream(input);
  } catch (e) {
    await input.close();
    throw ImportFormatException(
      'Could not read “${p.basename(path)}” as an archive: $e',
      ImportFault.damaged,
    );
  }
  try {
    ArchiveFile? db;
    for (final f in archive.files) {
      if (f.isFile && _isDbMember(f.name)) {
        // Largest member wins: a backup can ship the database alongside a small
        // sidecar (`-wal`, a manifest), and picking the first match could take
        // the wrong one.
        if (db == null || f.size > db.size) db = f;
      }
    }
    if (db == null) return null; // not a backup — let the CSV path try.

    if (db.size > _kMaxUncompressedBytes) {
      throw ImportFormatException(
        '“${p.basename(path)}” unpacks to '
        '${(db.size / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB, which is '
        'not something we can import.',
      );
    }
    final tempDir = await Directory.systemTemp.createTemp('openstrap_noopbak_');
    // Everything past this point owns `tempDir`. An IO failure here is a
    // hundreds-of-megabytes partial copy, so nothing may escape without
    // deleting it — the caller has no handle to clean up with, because the
    // handle is what this function failed to return.
    try {
      final destPath = p.join(tempDir.path, p.basename(db.name));
      await _inflateMember(path, archive.files.indexOf(db), destPath);
    // A 260 MB backup unpacks to a full second copy, and a phone that runs out
    // of space mid-write leaves a TRUNCATED file — which still opens as a valid
    // database and would import a fraction of the history as if that were all
    // of it. Silent partial history is the worst outcome here, so verify the
    // whole member landed. (Dart has no portable free-space API, hence checking
    // after rather than before.)
      // The size is checked in BOTH directions, AFTER the write. Short means it
      // ran out of space, and a truncated database still opens — importing a
      // fraction of someone's history as if it were all of it. Long means the
      // archive's declared size is not what it actually holds, so the ceiling
      // above was checked against a number that turned out to be fiction. Note
      // this REPORTS an over-run rather than preventing it: the bytes are on
      // disk by the time we can compare, and bounding that would need a
      // size-limited sink around the decoder. Rejecting after the fact is still
      // worth it — the file is deleted below and never imported.
      final written = await File(destPath).length();
      if (db.size > 0 && written < db.size) {
        throw ImportFormatException(
          'Unpacking that backup stopped at '
          '${(written / (1024 * 1024)).round()} MB of '
          '${(db.size / (1024 * 1024)).round()} MB — the phone is probably out '
          'of space. Free some up and try again.',
        );
      }
      // CRC is checked whenever the archive gives us one — not only on an
      // over-run. A REAL NOOP export (10.5.0, measured 2026-08) has been seen
      // shaped exactly like the over-run case below: the zip's own
      // uncompressed-size field for `noop-backup.sqlite` undercounts the true
      // content by a few thousand pages, while the archive's CRC-32 —
      // computed over the FULL decompressed stream, not the declared length —
      // matches what actually came out. That is a bug in whatever wrote the
      // zip (its size field went stale before the deflate stream did), not a
      // truncated or tampered file, and `unzip -t` reports the very same file
      // as OK because it validates by CRC. Trust the CRC the same way — but
      // an exact-size extraction can ALSO be silently wrong (same length,
      // different bytes), which checking only `written > db.size` would miss
      // entirely, so this runs for `written >= db.size`, not just the overrun.
      final crc = db.crc32;
      if (db.size > 0 && crc != null && await _fileCrc32(destPath) != crc) {
        throw ImportFormatException(
          '“${p.basename(path)}” does not hold what it says it does — its '
          'database does not match the archive checksum. It is likely '
          'damaged; export it again.',
          ImportFault.damaged,
        );
      }
      return ResolvedNoopDatabase(destPath, tempDir);
    } catch (_) {
      // Delete the partial copy directly, and never let a cleanup failure
      // replace the real exception — the out-of-space message above is the one
      // the user can act on.
      try {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      } catch (_) {
        /* the OS reclaims the temp dir eventually */
      }
      rethrow;
    }
  } finally {
    await input.close();
  }
}

/// Inflates member [index] of the zip at [zipPath] to [destPath] on a
/// background isolate. `writeContent` is one synchronous call over the whole
/// member, and for a backup database or a raw-sensor CSV that is hundreds of
/// MB, long enough on the UI isolate to trip the ANR / iOS watchdog. The
/// archive handle can't cross isolates, so the worker re-reads the central
/// directory by path (cheap) and picks the same member by index.
Future<void> _inflateMember(String zipPath, int index, String destPath) =>
    Isolate.run(() async {
      final input = InputFileStream(zipPath);
      try {
        final dec = ZipDecoder();
        final f = dec.decodeStream(input).files[index];
        ZipFileHeader? h;
        for (final x in dec.directory.fileHeaders) {
          if (x.filename == f.name) {
            h = x;
            break;
          }
        }
        // archive 4.0.9's `writeContent` gathers every inflated chunk in memory
        // and writes at the end (a 909 MB database peaked ~1.1 GB RSS, #1042).
        // Stream the raw deflate straight to disk instead. No size cap here, so
        // a stale zip size field still imports; the caller's CRC check is the
        // integrity gate. Anything unusual falls through to `writeContent`.
        if (h != null &&
            (h.compressionMethod == 0 || h.compressionMethod == 8) &&
            (h.generalPurposeBitFlag & 1) == 0) {
          final raf = await File(zipPath).open();
          final int start;
          try {
            await raf.setPosition(h.localHeaderOffset);
            final lh = ByteData.sublistView(await raf.read(30));
            if (lh.lengthInBytes == 30 &&
                lh.getUint32(0, Endian.little) == 0x04034b50) {
              start = h.localHeaderOffset +
                  30 +
                  lh.getUint16(26, Endian.little) +
                  lh.getUint16(28, Endian.little);
            } else {
              start = -1;
            }
          } finally {
            await raf.close();
          }
          if (start >= 0) {
            Stream<List<int>> s =
                File(zipPath).openRead(start, start + h.compressedSize);
            if (h.compressionMethod == 8) s = s.transform(io.ZLibDecoder(raw: true));
            await s.pipe(File(destPath).openWrite());
            return;
          }
        }
        final sink = OutputFileStream(destPath);
        try {
          f.writeContent(sink);
        } finally {
          await sink.close();
        }
      } finally {
        await input.close();
      }
    });

/// CRC-32 of a file's whole content, read in chunks — this runs on the
/// unpacked database (hundreds of MB to a couple of GB), and loading it whole
/// just to checksum it would double the memory an import already costs.
Future<int> _fileCrc32(String path) async {
  var crc = 0;
  await for (final chunk in File(path).openRead()) {
    crc = getCrc32(chunk, crc);
  }
  return crc;
}

/// Resolve the picked paths into CSV files on disk, unwrapping ZIP archives.
///
/// [flavor] names the importer in error messages ('NOOP', 'WHOOP'). Extracted
/// members are written to a temp directory; the caller MUST `dispose()` the
/// result once it has finished reading them, or a large export leaves a full
/// second copy behind. Nothing is ever copied into app storage.
///
/// Throws [ImportFormatException] with actionable guidance for anything we
/// cannot parse: a database, an archive of databases, a gzip, binary junk.
///
/// With [failures], a path that cannot be resolved is recorded there with its
/// error instead, and the rest are still resolved: a multi-select batch with
/// one bad pick keeps the good ones.
Future<ResolvedImportFiles> resolveImportCsvPaths(
  List<String> paths, {
  required String flavor,
  Map<String, Object>? failures,
}) async {
  final out = <String>[];
  final origin = <String, String>{};
  Directory? tempDir;
  var archiveIndex = 0;
  try {
    for (final path in paths) {
      // This pick's own extraction directory, so a failed pick can be cleared
      // before the next one needs the space.
      Directory? pickDir;
      try {
        final kind = await sniffFile(path);
        switch (kind) {
          case ImportContainer.text:
            out.add(path);
            origin[path] = path;
          case ImportContainer.zip:
            tempDir ??=
                await Directory.systemTemp.createTemp('openstrap_import_');
            // One subdirectory per archive: the multi-select WHOOP path can hand
            // us two exports that each contain `data.csv`, and a shared
            // destination made the second overwrite the first (and returned the
            // survivor's path twice).
            final into = Directory(p.join(tempDir.path, 'a${archiveIndex++}'));
            pickDir = into;
            await into.create(recursive: true);
            final members =
                await _extractCsvMembers(path, flavor: flavor, dir: into);
            out.addAll(members);
            for (final m in members) {
              origin[m] = path;
            }
          case ImportContainer.sqlite:
            // Only reachable for WHOOP now — a NOOP database (loose or inside a
            // `.noopbak`) is claimed by [resolveNoopDatabase] before this runs.
            throw ImportFormatException(
              '“${p.basename(path)}” is a database file, not a $flavor CSV '
              'export.',
              ImportFault.notAnExport,
            );
          case ImportContainer.gzip:
            // Used to be a flat refusal ("unzip it first"). It is inflated now:
            // gzip is what every command-line tool and most file managers produce
            // when someone compresses a CSV, and it is the shape this app's own
            // auto-backups take.
            tempDir ??=
                await Directory.systemTemp.createTemp('openstrap_import_');
            final gzInto = Directory(p.join(tempDir.path, 'a${archiveIndex++}'));
            pickDir = gzInto;
            await gzInto.create(recursive: true);
            final inflated = await inflateGzip(path, gzInto);
            // Re-sniff rather than assume: a gzipped ZIP or database is still not
            // a CSV, and the message for those should say so.
            final inner = inflated == null
                ? ImportContainer.binary
                : await sniffFile(inflated);
            if (inner != ImportContainer.text) {
              throw ImportFormatException(
                '“${p.basename(path)}” unpacks to something that is not a '
                '$flavor CSV export.',
                ImportFault.notAnExport,
              );
            }
            out.add(inflated!);
            origin[inflated] = path;
          case ImportContainer.utf16:
            throw ImportFormatException(
              '“${p.basename(path)}” is saved as UTF-16 text. Re-save it as '
              'UTF-8 CSV and import it again.',
              ImportFault.notUtf8,
              p.basename(path),
            );
          case ImportContainer.binary:
            throw ImportFormatException(
              '“${p.basename(path)}” is not a text file, so there is nothing to '
              'read as a $flavor CSV export.',
              ImportFault.notAnExport,
            );
        }
      } catch (e) {
        if (failures == null) rethrow;
        // Whatever this pick already unpacked is not returned: clear it now,
        // so a later pick is not starved of the space it took. Other picks'
        // directories stay.
        try {
          await pickDir?.delete(recursive: true);
        } catch (_) {}
        failures[path] = e;
      }
    }
  } catch (_) {
    // A later file failing must not strand what an earlier ZIP already wrote.
    await ResolvedImportFiles(const [], tempDir).dispose();
    rethrow;
  }
  return ResolvedImportFiles(out, tempDir, origin);
}

Future<List<String>> _extractCsvMembers(
  String path, {
  required String flavor,
  required Directory dir,
}) async {
  final name = p.basename(path);
  final Archive archive;
  // STREAMED, not `decodeBytes(readAsBytes())`. A 90-day NOOP raw export is
  // hundreds of megabytes; buffering the whole archive AND then each member in
  // memory would OOM the phone on exactly the export this path exists to
  // import — and the rest of the import pipeline is carefully streamed for the
  // same reason. `InputFileStream` reads the archive off disk as it decodes.
  final input = InputFileStream(path);
  try {
    archive = ZipDecoder().decodeStream(input);
  } catch (e) {
    await input.close();
    throw ImportFormatException(
      'Could not read “$name” as an archive: $e',
      ImportFault.damaged,
    );
  }

  // Every exit from here on closes `input`, including the refusals: an
  // ordinary wrong pick (a ZIP of photos) otherwise left a descriptor open on
  // the picked file for the life of the process, one per retry.
  try {
    if (archive.files.length > _kMaxArchiveMembers) {
      throw ImportFormatException(
        '“$name” holds ${archive.files.length} entries, which is far more than '
        'any $flavor export — refusing to unpack it.',
      );
    }

    final csvFiles = [
      for (final f in archive.files)
        if (f.isFile && _isCsvMember(f.name)) f,
    ];

    final declaredBytes =
        csvFiles.fold<int>(0, (sum, f) => sum + (f.size > 0 ? f.size : 0));
    if (declaredBytes > _kMaxUncompressedBytes) {
      throw ImportFormatException(
        '“$name” unpacks to more than '
        '${(declaredBytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB of '
        'CSV, which is not something we can import.',
      );
    }

    if (csvFiles.isEmpty) {
      throw ImportFormatException(
        '“$name” is an archive with no CSV files inside '
        '(${archive.files.length} entr${archive.files.length == 1 ? 'y' : 'ies'}). '
        'Pick the $flavor CSV export instead.',
        ImportFault.notAnExport,
      );
    }

    final out = <String>[];
    final used = <String>{};
    for (final f in csvFiles) {
      // Members can share a basename (`daily/data.csv`, `workouts/data.csv`).
      // Flattening them onto one destination silently dropped one file and
      // parsed the survivor twice.
      var base = p.basename(f.name);
      if (!used.add(base)) {
        final stem = p.basenameWithoutExtension(base);
        final ext = p.extension(base);
        var n = 2;
        while (!used.add(base = '$stem-$n$ext')) {
          n++;
        }
      }
      final destPath = p.join(dir.path, base);
      // `writeContent` decompresses straight to disk — never materialising the
      // member, which for a raw sensor export is the big one.
      await _inflateMember(path, archive.files.indexOf(f), destPath);
      out.add(destPath);
    }
    return out;
  } finally {
    await input.close();
  }
}

/// Delete the copies the file picker made of [paths], and their per-pick
/// folders once empty.
///
/// On Android, `file_picker` copies every picked file into
/// `<cacheDir>/file_picker/<timestamp>/` and hands back that path; nothing
/// else ever deletes it. Only files whose RESOLVED path lies inside
/// `<cacheDir>/file_picker` are touched. The path is resolved first (`..`,
/// symlinks) because the picker builds it from the content provider's display
/// name, which it does not sanitize (CVE-2026-38093, file_picker <= 10.3.10):
/// a crafted name like `../../databases/x.db` must never make this delete a
/// file outside the picker's folder.
///
/// Never throws: a copy that will not delete is not worth failing an import
/// over. It is logged, and the OS may clear the cache later.
Future<void> deletePickerCopies(
  Iterable<String> paths, {
  required String cacheDir,
}) async {
  final String root;
  try {
    root = await Directory(p.join(cacheDir, 'file_picker'))
        .resolveSymbolicLinks();
  } catch (_) {
    return; // no picker folder, so nothing in [paths] is a picker copy
  }
  for (final path in paths) {
    try {
      final f = File(path);
      if (!await f.exists()) continue;
      final real = await f.resolveSymbolicLinks();
      if (!p.isWithin(root, real)) continue;
      await File(real).delete();
      // Walk up the now-empty per-pick folders, never reaching the root.
      var dir = File(real).parent;
      while (p.isWithin(root, dir.path) && await dir.list().isEmpty) {
        await dir.delete();
        dir = dir.parent;
      }
    } catch (e) {
      debugPrint('[OpenStrap] [import] picker copy not deleted: $e');
    }
  }
}

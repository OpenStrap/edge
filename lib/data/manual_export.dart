// The manual export: WHAT goes out (everything, chosen metrics, settings),
// in WHICH shape (.db, CSV, encrypted), and WHERE it lands (a place the user
// picks on Android, the share sheet elsewhere).
//
// The writers already exist — `LocalDb.exportCopy`, `exportCsvFiles`,
// `encryptBackupFile`, `writeBackupPrefs`. This file only adds the two
// shapes that were missing (a settings-only snapshot, and one zip for a
// multi-file CSV run) and the Android "Save as" hand-off.

import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart' show ZipFileEncoder;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show openDatabase, deleteDatabase;

import 'backup_extras.dart' show writeBackupPrefs;
import 'backup_storage.dart' show AndroidBackupStorage;

enum ExportScope { full, metrics, settings }

enum ExportFormat { db, csv, encrypted }

/// Chosen metrics are CSV only: a partial `.db` would restore as a phone that
/// silently lost everything not ticked, which is worse than not offering it.
bool exportFormatSupported(ExportScope scope, ExportFormat format) =>
    scope != ExportScope.metrics || format == ExportFormat.csv;

/// The "metric" key for minute-by-minute heart rate, which is not one of the
/// `kCsvExportSets` and asks for a date range when it runs.
const kHeartRateExportKey = 'heart_rate';

/// A database file holding only the settings tables a full export carries
/// (`backup_prefs`, `backup_secrets`) — what the backup importer restores, so
/// "Import a file" reads it back with no new code path. Same denylist as a
/// full export: no credentials, no install identity.
Future<String> exportSettingsCopy({
  required Directory into,
  DateTime? now,
}) async {
  final stamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
  final dest = p.join(into.path, 'openstrap_settings_$stamp.db');
  try {
    await (await openDatabase(dest, singleInstance: false)).close();
    await writeBackupPrefs(dest);
  } catch (_) {
    try {
      await deleteDatabase(dest);
    } catch (_) {}
    rethrow;
  }
  return dest;
}

/// One zip of [files], written next to the first of them, so a multi-file
/// CSV run is one "Save as" instead of one dialog per file. Streamed from
/// disk, and deflated off the UI isolate: a year of minute heart rate is tens
/// of megabytes.
Future<String> zipExportFiles(List<String> files, String name) =>
    Isolate.run(() => _zip(files, name));

Future<String> _zip(List<String> files, String name) async {
  final dest = p.join(p.dirname(files.first), name);
  final enc = ZipFileEncoder()..create(dest);
  try {
    for (final f in files) {
      await enc.addFile(File(f));
    }
    await enc.close();
  } catch (_) {
    try {
      await enc.close();
    } catch (_) {}
    try {
      await File(dest).delete();
    } catch (_) {}
    rethrow;
  }
  return dest;
}

/// Delete the staged copies of an export once Save as is done with them,
/// then the CSV run's own directory if that left it empty. Never throws: a
/// leftover temp file is not worth failing an export that was saved. The
/// directory goes only when empty, so a file something else still reads
/// keeps its directory with it.
Future<void> discardStagedExport(Iterable<String> files,
    {Directory? runDir}) async {
  for (final f in files) {
    try {
      await File(f).delete();
    } catch (_) {}
  }
  if (runDir == null) return;
  try {
    await runDir.delete(); // not recursive: only an empty one goes
  } catch (_) {}
}

/// Whether this platform can ask where to save. Android only: iOS's share
/// sheet already has "Save to Files", and a save dialog there would need the
/// whole file in memory.
bool get canSaveExportAs => defaultTargetPlatform == TargetPlatform.android;

/// Ask the user where [source] goes and copy it there. Returns the name it
/// was saved under, or null when the dialog was cancelled.
Future<String?> saveExportAs(
  String source, {
  required String name,
  required String mime,
}) async {
  final r = await AndroidBackupStorage.channel
      .invokeMapMethod<String, dynamic>('saveAs', {
    'source': source,
    'name': name,
    'mime': mime,
  });
  return r?['name'] as String?;
}

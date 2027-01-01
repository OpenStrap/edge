// A raw NOOP file imported before the profile exists is scored without strain
// or calories, and its 1 Hz rows are not stored, so nothing can score those
// days again. The file is kept here until the profile is saved
// (AppState._rescoreHeldImports), and only deleted once every day is scored or
// its retries have run out.

import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../data/storage_operation.dart' show withStorageOperation;
import '../sync/reset_gate.dart';

/// Not the cache: the OS may empty that before the profile step is done.
Future<Directory> _dir() async => Directory(
    p.join((await getApplicationSupportDirectory()).path, 'held_imports'));

/// Keep a copy of [path]. [resetGeneration] is the import's: a reset since
/// then has deleted what was imported, and the copy must not outlive it.
Future<void> holdNoopImport(String path, {required int resetGeneration}) =>
    withStorageOperation(() async {
      if (ResetGate.changedSince(resetGeneration)) return;
      final dir = await (await _dir()).create(recursive: true);
      // Named by content alone: two files of one name stay apart, the same
      // file picked twice is kept once, and a long name cannot be too long.
      final name = await _contentId(File(path));
      final dest = p.join(dir.path, name);
      if (await File(dest).exists()) return;
      // Renamed once whole, so a kill mid-copy never leaves half a file.
      final part = File(p.join(dir.path, '$_partPrefix$name'));
      try {
        await File(path).copy(part.path);
        await part.rename(dest);
      } catch (_) {
        try {
          await part.delete();
        } catch (_) {}
        rethrow;
      }
    });

/// A copy still being written. Whole ones start with a digit or [_retry].
const _partPrefix = 'part_';

/// The size and a hash of both ends: these files run to gigabytes, and two
/// exports differ in their first or last rows.
Future<String> _contentId(File f) async {
  const edge = 64 * 1024;
  final size = await f.length();
  final r = await f.open();
  try {
    final head = await r.read(edge);
    await r.setPosition(size > edge ? size - edge : 0);
    final hash = sha256.convert([...head, ...await r.read(edge)]);
    return '$size-${'$hash'.substring(0, 12)}';
  } finally {
    await r.close();
  }
}

Future<List<File>> heldNoopImports() async {
  final dir = await _dir();
  if (!await dir.exists()) return const [];
  return [
    await for (final e in dir.list())
      if (e is File && !p.basename(e.path).startsWith(_partPrefix)) e,
  ];
}

/// `r<n>_` in front of the name: the file was put back by [retryHeldLater].
final _retry = RegExp(r'^r(\d+)_');
const _maxRetries = 4;

int? _retriesOf(File f) =>
    int.tryParse(_retry.firstMatch(p.basename(f.path))?.group(1) ?? '');

/// The held file to score next, or null. One that was put back waits first
/// (1 h, 4 h, 16 h, 64 h): these files are huge, and this is asked on every
/// resume.
Future<File?> nextHeldNoopImport() async {
  for (final f in await heldNoopImports()) {
    final n = _retriesOf(f);
    if (n == null) return f;
    final age = DateTime.now().difference(await f.lastModified()).abs();
    if (age >= Duration(hours: 1 << (2 * n))) return f;
  }
  return null;
}

/// [f] still has days to score: keep it for a later pass. False when it has
/// had its last retry. [counts] is false for a failure that says nothing
/// about the file, such as a full disk.
Future<bool> retryHeldLater(File f, {bool counts = true}) async {
  final before = _retriesOf(f);
  final n = before == null ? 0 : before + (counts ? 1 : 0);
  if (n >= _maxRetries) return false;
  final name = p.basename(f.path).replaceFirst(_retry, '');
  // The time first: a kill in between only delays the next pass.
  await f.setLastModified(DateTime.now());
  await f.rename(p.join(p.dirname(f.path), 'r${n}_$name'));
  return true;
}

final _diskFull =
    RegExp(r'disk is full|sqlite_full|errno = 28\b', caseSensitive: false);

/// Read from the text: a day that failed to score only leaves that behind.
bool saysDiskFull(Object failure) => _diskFull.hasMatch('$failure');

/// Delete every held file, half copies included. Moved out of the way first,
/// in one step: a file that will not delete, or a kill half way, must not
/// bring the deleted days back. Throws when the files could be neither moved
/// nor deleted, so are still there to be scored. False when they can't be, but
/// some are still on the phone.
Future<bool> dropHeldNoopImports() async {
  final dir = await _dir();
  final gone = '${dir.path}_deleted';
  if (await dir.exists()) {
    var n = 0;
    while (await Directory('$gone$n').exists()) {
      n++;
    }
    try {
      await dir.rename('$gone$n');
    } catch (_) {
      await dir.delete(recursive: true);
    }
  }
  // The ones an earlier reset could not delete too.
  var clean = true;
  try {
    await for (final e in dir.parent.list()) {
      if (e is! Directory || !e.path.startsWith(gone)) continue;
      try {
        await e.delete(recursive: true);
      } catch (_) {
        clean = false;
      }
    }
  } catch (_) {
    clean = false;
  }
  return clean;
}

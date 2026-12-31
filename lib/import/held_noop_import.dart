// A raw NOOP file imported before the profile exists is scored without strain
// or calories, and its 1 Hz rows are not stored, so nothing can score those
// days again. The file is kept here until the profile is saved
// (AppState._rescoreHeldImports), and only deleted once every day is scored or
// its retries have run out.

import 'dart:io';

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
      // The size tells two files of one name apart, and the same file picked
      // twice is kept once.
      final size = await File(path).length();
      final dest = p.join(dir.path, '${size}_${p.basename(path)}');
      if (await File(dest).exists()) return;
      // Renamed once whole, so a kill mid-copy never leaves half a file.
      final part = File('$dest.part');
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

Future<List<File>> heldNoopImports() async {
  final dir = await _dir();
  if (!await dir.exists()) return const [];
  return [
    await for (final e in dir.list())
      if (e is File && !e.path.endsWith('.part')) e,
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

/// Delete every held file, half copies included.
Future<void> dropHeldNoopImports() async {
  final dir = await _dir();
  if (await dir.exists()) await dir.delete(recursive: true);
}

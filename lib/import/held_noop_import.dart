// A raw NOOP file imported before the profile exists is scored without strain
// or calories, and its 1 Hz rows are not stored, so nothing can score those
// days again. The file is kept here until the profile is saved
// (AppState._rescoreHeldImports), and only then deleted.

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

/// Delete every held file, half copies included.
Future<void> dropHeldNoopImports() async {
  final dir = await _dir();
  if (await dir.exists()) await dir.delete(recursive: true);
}

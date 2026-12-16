// The Android file picker copies every picked file into
// `<cacheDir>/file_picker/<timestamp>/<name>` and nothing deleted those
// copies: each import attempt of a 0.8 GB NOOP backup left another 0.8 GB in
// the app's cache. [deletePickerCopies] removes exactly those copies and their
// per-pick folders — and nothing outside the picker's own folder.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/import/import_container.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('picker_cleanup_');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<File> fileAt(String rel, [String body = 'x']) async {
    final f = File('${root.path}/$rel');
    await f.parent.create(recursive: true);
    return f.writeAsString(body);
  }

  test('deletes the picker copy and its now-empty per-pick folder', () async {
    final copy = await fileAt('cache/file_picker/1797/backup.noopbak');
    await deletePickerCopies([copy.path]);
    expect(await copy.exists(), isFalse);
    expect(await Directory('${root.path}/cache/file_picker/1797').exists(),
        isFalse);
    // The picker's own root stays: it is the plugin's, not ours.
    expect(await Directory('${root.path}/cache/file_picker').exists(), isTrue);
  });

  test('keeps a per-pick folder that still holds another file', () async {
    final a = await fileAt('cache/file_picker/1797/a.zip');
    final b = await fileAt('cache/file_picker/1797/b.zip');
    await deletePickerCopies([a.path]);
    expect(await a.exists(), isFalse);
    expect(await b.exists(), isTrue);
  });

  test('never touches a file outside the picker cache', () async {
    final original = await fileAt('Download/backup.noopbak');
    final otherCache = await fileAt('cache/other/backup.noopbak');
    await deletePickerCopies([original.path, otherCache.path]);
    expect(await original.exists(), isTrue);
    expect(await otherCache.exists(), isTrue);
  });

  test('a missing copy is not an error', () async {
    await deletePickerCopies(['${root.path}/cache/file_picker/1/gone.zip']);
  });
}

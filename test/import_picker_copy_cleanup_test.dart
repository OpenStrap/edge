// The Android file picker copies every picked file into
// `<cacheDir>/file_picker/<timestamp>/<name>` and nothing deleted those
// copies: each import attempt of a large NOOP backup left another full copy in
// the app's cache. [deletePickerCopies] removes exactly those copies and their
// per-pick folders — and never anything whose resolved path lies outside the
// picker's own folder, whatever the path string claims (CVE-2026-38093: the
// picker builds the path from an unsanitized content-provider display name).

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/import/import_container.dart';

void main() {
  late Directory root;
  late String cache;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('picker_cleanup_');
    cache = '${root.path}/cache';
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
    await deletePickerCopies([copy.path], cacheDir: cache);
    expect(await copy.exists(), isFalse);
    expect(await Directory('$cache/file_picker/1797').exists(), isFalse);
    // The picker's own root stays: it is the plugin's, not ours.
    expect(await Directory('$cache/file_picker').exists(), isTrue);
  });

  test('keeps a per-pick folder that still holds another file', () async {
    final a = await fileAt('cache/file_picker/1797/a.zip');
    final b = await fileAt('cache/file_picker/1797/b.zip');
    await deletePickerCopies([a.path], cacheDir: cache);
    expect(await a.exists(), isFalse);
    expect(await b.exists(), isTrue);
  });

  test('never touches a file outside the picker cache', () async {
    await fileAt('cache/file_picker/keep');
    final original = await fileAt('Download/backup.noopbak');
    final otherCache = await fileAt('cache/other/backup.noopbak');
    await deletePickerCopies([original.path, otherCache.path], cacheDir: cache);
    expect(await original.exists(), isTrue);
    expect(await otherCache.exists(), isTrue);
  });

  test('a path that only CLAIMS the picker folder via .. is left alone',
      () async {
    await fileAt('cache/file_picker/1/keep');
    final db = await fileAt('databases/openstrap.db');
    // What a crafted display name turns into: the marker, then a climb out.
    final crafted = '$cache/file_picker/1/../../../databases/openstrap.db';
    expect(File(crafted).existsSync(), isTrue);
    await deletePickerCopies([crafted], cacheDir: cache);
    expect(await db.exists(), isTrue);
  });

  test('a symlink inside the picker folder to an outside file is left alone',
      () async {
    final target = await fileAt('databases/openstrap.db');
    await Directory('$cache/file_picker/2').create(recursive: true);
    final link = Link('$cache/file_picker/2/backup.noopbak');
    await link.create(target.path);
    await deletePickerCopies([link.path], cacheDir: cache);
    expect(await target.exists(), isTrue);
  });

  test('another cache directory\'s picker folder is not ours', () async {
    final elsewhere = await fileAt('other/cache/file_picker/3/b.zip');
    await Directory('$cache/file_picker').create(recursive: true);
    await deletePickerCopies([elsewhere.path], cacheDir: cache);
    expect(await elsewhere.exists(), isTrue);
  });

  test('a missing copy, or no picker folder at all, is not an error', () async {
    await deletePickerCopies(['$cache/file_picker/1/gone.zip'], cacheDir: cache);
    await Directory('$cache/file_picker').create(recursive: true);
    await deletePickerCopies(['$cache/file_picker/1/gone.zip'], cacheDir: cache);
  });
}

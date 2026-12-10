import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/voice/voice_catalog.dart';
import 'package:openstrap_edge/voice/voice_models.dart';
import 'package:openstrap_edge/voice/voice_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _base = Uri.parse('https://voices.openstrap.org/v1/');

Map<String, dynamic> _entry(String id, String lang, [String sha = '']) => {
      'id': id,
      'lang': lang,
      'gender': 'male',
      'version': 1,
      'clips': 2,
      'bytes': 100,
      'sha256': sha.isEmpty ? 'a' * 64 : sha,
      'demoBytes': 10,
      'pack': 'packs/$id/1/pack.zip',
      'demo': 'packs/$id/1/demo.m4a',
    };

Uint8List _zip(Map<String, List<int>> files) {
  final a = Archive();
  files.forEach((n, b) => a.addFile(ArchiveFile.noCompress(n, b.length, b)));
  return Uint8List.fromList(ZipEncoder().encode(a));
}

VoicePack _packFor(Uint8List z, {int? bytes, String? sha}) {
  final e = _entry('en-male', 'en', sha ?? sha256.convert(z).toString());
  e['bytes'] = bytes ?? z.length;
  return VoicePack.fromJson(e, _base);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('catalog', () {
    test('parses and skips a malformed entry', () {
      final body = jsonEncode({
        'schema': 1,
        'packs': [
          _entry('en-male', 'en'),
          {'id': '../evil', 'lang': 'en'},
          _entry('de-female', 'de')..['pack'] = 'https://evil.example/p.zip',
          _entry('de-male', 'de'),
        ],
      });
      final p = VoiceCatalog.parse(body)!;
      expect(p.map((e) => e.id), ['en-male', 'de-male']);
      expect(p.first.packUrl.toString(),
          'https://voices.openstrap.org/v1/packs/en-male/1/pack.zip');
    });

    test('unusable document is null', () {
      expect(VoiceCatalog.parse('nope'), isNull);
      expect(VoiceCatalog.parse('{"schema":2,"packs":[]}'), isNull);
    });

    test('orderedFor puts the language first, stable by id', () {
      final all = ['fr-b', 'de-b', 'en-a', 'de-a']
          .map((i) => VoicePack.fromJson(_entry(i, i.substring(0, 2)), _base))
          .toList();
      expect(VoiceCatalog.orderedFor(all, 'de').map((e) => e.id),
          ['de-a', 'de-b', 'en-a', 'fr-b']);
      expect(VoiceCatalog.orderedFor(all, 'de_DE').first.id, 'de-a');
    });

    test('falls back to cache offline, throws with none', () async {
      final ok = MockClient((_) async => http.Response(
          jsonEncode({'schema': 1, 'packs': [_entry('en-male', 'en')]}), 200));
      expect((await VoiceCatalog.load(client: ok, forceRefresh: true)).length, 1);
      final down = MockClient((_) async => http.Response('', 403));
      expect((await VoiceCatalog.load(client: down, forceRefresh: true)).length, 1);
      SharedPreferences.setMockInitialValues({});
      expect(VoiceCatalog.load(client: down, forceRefresh: true),
          throwsA(isA<VoiceCatalogUnavailable>()));
    });
  });

  group('zip validation', () {
    late Directory d;
    setUp(() => d = Directory.systemTemp.createTempSync('voice_zip'));
    tearDown(() => d.deleteSync(recursive: true));

    final ok = {'manifest.json': utf8.encode('{}'), 'go.m4a': [1, 2, 3]};
    test('accepts a flat pack', () {
      extractVoiceZip(_zip(ok), d);
      expect(File('${d.path}/go.m4a').existsSync(), isTrue);
    });
    for (final bad in ['../x.m4a', '/abs.m4a', 'sub/a.m4a', 'a.txt', r'..\a.m4a']) {
      test('rejects $bad', () {
        expect(() => extractVoiceZip(_zip({...ok, bad: [1]}), d),
            throwsA(isA<VoiceInstallException>()));
        expect(d.listSync(), isEmpty);
      });
    }
    test('rejects garbage and missing manifest', () {
      expect(() => extractVoiceZip(Uint8List.fromList([1, 2, 3]), d),
          throwsA(isA<VoiceInstallException>()));
      expect(() => extractVoiceZip(_zip({'a.m4a': [1]}), d),
          throwsA(isA<VoiceInstallException>()));
    });
  });

  group('install', () {
    late Directory d;
    setUp(() => d = Directory.systemTemp.createTempSync('voice_store'));
    tearDown(() => d.deleteSync(recursive: true));

    VoiceStore store(Uint8List served) => VoiceStore(
        client: MockClient((_) async => http.Response.bytes(served, 200)),
        baseDir: () async => d);

    test('install, active, files, remove', () async {
      final z = _zip({'manifest.json': [123, 125], 'go.m4a': [1, 2, 3]});
      final s = store(z);
      await s.init();
      await s.install(_packFor(z));
      expect(s.isInstalled('en-male'), isTrue);
      expect(s.activeId, 'en-male');
      expect(File('${d.path}/voices/en-male/go.m4a').existsSync(), isTrue);
      expect(Directory('${d.path}/voices/.tmp-en-male').existsSync(), isFalse);
      expect(await s.bytesOnDisk('en-male'), greaterThan(0));
      expect(s.cueFile('go'), isNull); // not enabled
      await s.setEnabled(true);
      expect(s.cueFile('go'), isNotNull);
      expect(s.cueFile('missing'), isNull);
      final again = VoiceStore(baseDir: () async => d);
      await again.init();
      expect(again.activeId, 'en-male');
      expect(again.enabled, isTrue);
      await s.remove('en-male');
      expect(Directory('${d.path}/voices/en-male').existsSync(), isFalse);
      expect(s.activeId, isNull);
    });

    test('wrong sha256 and wrong size leave nothing behind', () async {
      final z = _zip({'manifest.json': [123, 125], 'go.m4a': [1]});
      for (final p in [_packFor(z, sha: 'b' * 64), _packFor(z, bytes: z.length + 1)]) {
        final s = store(z);
        await expectLater(s.install(p), throwsA(isA<VoiceInstallException>()));
        expect(s.installedIds, isEmpty);
        expect(Directory('${d.path}/voices').listSync(), isEmpty);
      }
    });
  });
}

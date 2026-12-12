import 'dart:async';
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

const _cues = ['rest', 'rest_over', 'done'];
Map<String, List<int>> _good([Map<String, List<int>> extra = const {}]) => {
      'manifest.json': [123, 125],
      for (final c in _cues) '$c.m4a': [1, 2, 3],
      ...extra,
    };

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

    test('orderedFor matches region and script tags on both sides', () {
      final all = [
        VoicePack.fromJson(_entry('de-a', 'de'), _base),
        VoicePack.fromJson(_entry('us-a', 'en-US'), _base),
        VoicePack.fromJson(_entry('zh-a', 'zh-Hans'), _base),
      ];
      expect(VoiceCatalog.orderedFor(all, 'en').first.id, 'us-a');
      expect(VoiceCatalog.orderedFor(all, 'zh_Hant').first.id, 'zh-a');
      expect(voiceLangOf('en-US'), 'en');
    });

    test('catalog: redirect and oversized bodies are refused, cache survives', () async {
      final ok = MockClient((_) async => http.Response(
          jsonEncode({'schema': 1, 'packs': [_entry('en-male', 'en')]}), 200));
      await VoiceCatalog.load(client: ok, forceRefresh: true);
      final redirect = MockClient((_) async =>
          http.Response('', 302, headers: {'location': 'https://evil.example/x'}));
      expect((await VoiceCatalog.load(client: redirect, forceRefresh: true)).length, 1);
      final huge = MockClient((_) async =>
          http.Response.bytes(List.filled(600 * 1024, 32), 200));
      expect((await VoiceCatalog.load(client: huge, forceRefresh: true)).length, 1);
    });

    test('loadChecked: fetched is current, cache after a failed fetch is not', () async {
      final ok = MockClient((_) async => http.Response(
          jsonEncode({'schema': 1, 'packs': [_entry('en-male', 'en')]}), 200));
      expect((await VoiceCatalog.loadChecked(client: ok, forceRefresh: true)).current, isTrue);
      // within the hour and not forced: the cache is served and counts as current
      expect((await VoiceCatalog.loadChecked(client: ok)).current, isTrue);
      final down = MockClient((_) async => http.Response('', 403));
      final r = await VoiceCatalog.loadChecked(client: down, forceRefresh: true);
      expect(r.packs.length, 1);
      expect(r.current, isFalse);
    });

    test('a cache stamped in the future is not fresh', () async {
      final ok = MockClient((_) async => http.Response(
          jsonEncode({'schema': 1, 'packs': [_entry('en-male', 'en')]}), 200));
      await VoiceCatalog.loadChecked(client: ok, forceRefresh: true);
      var hits = 0;
      final c = MockClient((_) async {
        hits++;
        return http.Response('', 403);
      });
      // the clock "moved back": the stored stamp is now a day ahead of now
      final past = DateTime.now().subtract(const Duration(days: 1));
      final r = await VoiceCatalog.loadChecked(client: c, now: past);
      expect(hits, 1, reason: 'must fetch, not trust a future stamp');
      expect(r.current, isFalse);
      expect(r.packs.length, 1);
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

    final ok = _good();
    test('accepts a flat pack', () {
      extractVoiceZip(_zip(ok), d);
      expect(File('${d.path}/rest.m4a').existsSync(), isTrue);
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
    test('rejects a pack missing a cue the app plays', () {
      expect(() => extractVoiceZip(_zip({..._good()}..remove('done.m4a')), d),
          throwsA(isA<VoiceInstallException>().having((e) => e.message, 'm', contains('done'))));
    });
    test('accepts a pack the size of the published ones (287 files)', () {
      final real = {..._good(), for (var i = 0; i < 280; i++) 'clip$i.m4a': [1]};
      extractVoiceZip(_zip(real), d);
      expect(File('${d.path}/clip279.m4a').existsSync(), isTrue);
    });
    test('rejects too many entries and oversized entries', () {
      final many = {..._good(), for (var i = 0; i < kVoiceMaxEntries; i++) 'x$i.m4a': [1]};
      expect(() => extractVoiceZip(_zip(many), d), throwsA(isA<VoiceInstallException>()));
      final big = _good({'big.m4a': List.filled(kVoiceMaxEntryBytes + 1, 0)});
      expect(() => extractVoiceZip(_zip(big), d), throwsA(isA<VoiceInstallException>()));
      expect(d.listSync(), isEmpty);
    });
    test('rejects a pack whose total unpacked size is over the cap', () {
      final each = List.filled(kVoiceMaxEntryBytes, 0);
      final all = {
        ..._good(),
        for (var i = 0; i < kVoiceMaxUnpackedBytes ~/ kVoiceMaxEntryBytes + 1; i++)
          'b$i.m4a': each,
      };
      expect(() => extractVoiceZip(_zip(all), d), throwsA(isA<VoiceInstallException>()));
      expect(d.listSync(), isEmpty);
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
      final z = _zip(_good());
      final s = store(z);
      await s.init();
      await s.install(_packFor(z));
      expect(s.isInstalled('en-male'), isTrue);
      expect(s.activeId, 'en-male');
      expect(File('${d.path}/voices/en-male/rest.m4a').existsSync(), isTrue);
      expect(Directory('${d.path}/voices/.tmp-en-male').existsSync(), isFalse);
      expect(await s.bytesOnDisk('en-male'), greaterThan(0));
      expect(s.cueFile('rest'), isNull); // not enabled
      await s.setEnabled(true);
      expect(s.cueFile('rest'), isNotNull);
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
      final z = _zip(_good());
      for (final p in [_packFor(z, sha: 'b' * 64), _packFor(z, bytes: z.length + 1)]) {
        final s = store(z);
        await expectLater(s.install(p), throwsA(isA<VoiceInstallException>()));
        expect(s.installedIds, isEmpty);
        expect(Directory('${d.path}/voices').listSync(), isEmpty);
      }
    });
  });

  group('store hardening', () {
    late Directory d;
    setUp(() => d = Directory.systemTemp.createTempSync('voice_store2'));
    tearDown(() => d.deleteSync(recursive: true));

    test('busy flag is released when setup fails, and a retry installs', () async {
      final z = _zip(_good());
      var fail = true;
      final s = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(z, 200)),
          baseDir: () async {
            if (fail) throw const FileSystemException('no dir');
            return d;
          });
      await expectLater(s.install(_packFor(z)), throwsA(isA<VoiceInstallException>()));
      fail = false;
      await s.install(_packFor(z));
      expect(s.isInstalled('en-male'), isTrue);
    });

    test('timeouts, socket errors and redirects surface as VoiceInstallException', () async {
      final z = _zip(_good());
      final clients = <http.Client>[
        MockClient((_) async => throw TimeoutException('slow')),
        MockClient((_) async => throw const SocketException('down')),
        MockClient((_) async =>
            http.Response('', 301, headers: {'location': 'https://evil.example/p.zip'})),
      ];
      for (final c in clients) {
        final s = VoiceStore(client: c, baseDir: () async => d);
        await expectLater(s.install(_packFor(z)), throwsA(isA<VoiceInstallException>()));
        expect(s.installedIds, isEmpty);
      }
    });

    test('a pack without the cues the app plays is rejected at install', () async {
      final z = _zip({'manifest.json': [123, 125], 'go.m4a': [1]});
      final s = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(z, 200)),
          baseDir: () async => d);
      await expectLater(s.install(_packFor(z)), throwsA(isA<VoiceInstallException>()));
      expect(s.installedIds, isEmpty);
    });

    test('installed pack keeps its metadata across a restart, version included', () async {
      final z = _zip(_good());
      final s = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(z, 200)),
          baseDir: () async => d);
      await s.install(_packFor(z));
      final again = VoiceStore(baseDir: () async => d);
      await again.init();
      expect(again.installedPacks.single.lang, 'en');
      expect(again.installedVersion('en-male'), 1);
    });

    test('init cleans a leftover temp dir before an install can run', () async {
      Directory('${d.path}/voices/.tmp-en-male/out').createSync(recursive: true);
      final z = _zip(_good());
      final s = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(z, 200)),
          baseDir: () async => d);
      await s.init();
      expect(Directory('${d.path}/voices/.tmp-en-male').existsSync(), isFalse);
      await s.install(_packFor(z));
      expect(s.isInstalled('en-male'), isTrue);
    });

    test('reset clears choice, flag and files', () async {
      final z = _zip(_good());
      final s = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(z, 200)),
          baseDir: () async => d);
      await s.install(_packFor(z));
      await s.setEnabled(true);
      var notified = 0;
      s.addListener(() => notified++);
      await s.reset();
      expect(s.enabled, isFalse);
      expect(s.activeId, isNull);
      expect(s.installedIds, isEmpty);
      expect(Directory('${d.path}/voices').existsSync(), isFalse);
      expect(notified, greaterThan(0));
    });
  });
}

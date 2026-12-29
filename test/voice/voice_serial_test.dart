import 'dart:async';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/ui2/activity/live.dart' show liveCueAllowed;
import 'package:openstrap_edge/voice/voice_cues.dart';
import 'package:openstrap_edge/voice/voice_http.dart';
import 'package:openstrap_edge/voice/voice_models.dart';
import 'package:openstrap_edge/voice/voice_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _base = Uri.parse('https://voices.openstrap.org/v1/');

Uint8List _zip(int marker) {
  final a = Archive();
  void add(String n, List<int> b) => a.addFile(ArchiveFile.noCompress(n, b.length, b));
  add('manifest.json', [123, 125]);
  for (final c in ['rest', 'rest_over', 'done']) {
    add('$c.m4a', [marker]);
  }
  return Uint8List.fromList(ZipEncoder().encode(a));
}

VoicePack _pack(Uint8List z, {int version = 1, String? sha}) => VoicePack.fromJson({
      'id': 'en-male',
      'lang': 'en',
      'gender': 'male',
      'version': version,
      'clips': 3,
      'bytes': z.length,
      'sha256': sha ?? sha256.convert(z).toString(),
      'demoBytes': 10,
      'pack': 'packs/en-male/$version/pack.zip',
      'demo': 'packs/en-male/$version/demo.m4a',
    }, _base);

class _Port implements VoicePlayerPort {
  final calls = <String>[];
  final done = StreamController<void>.broadcast(sync: true);
  Completer<void>? holdFirstStop;
  Completer<void>? holdPlay;
  var failPlay = false;
  var _stops = 0;
  @override
  Stream<void> get onComplete => done.stream;
  @override
  Future<void> setContext(AudioContext ctx) async {}
  @override
  Future<void> stop() async {
    calls.add('stop');
    if (_stops++ == 0 && holdFirstStop != null) await holdFirstStop!.future;
  }

  @override
  Future<void> play(String path) async {
    calls.add('play:${path.split('/').last}');
    if (holdPlay != null) await holdPlay!.future;
    if (failPlay) throw StateError('no player');
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  liveGateTests();

  group('store serialisation', () {
    late Directory d;
    setUp(() => d = Directory.systemTemp.createTempSync('voice_serial'));
    tearDown(() => d.deleteSync(recursive: true));

    test('install racing reset ends with nothing installed', () async {
      final z = _zip(1);
      final gate = Completer<void>();
      final s = VoiceStore(
          client: MockClient((_) async {
            await gate.future;
            return http.Response.bytes(z, 200);
          }),
          baseDir: () async => d);
      final inst = s.install(_pack(z));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final rst = s.reset();
      gate.complete();
      await expectLater(inst, throwsA(isA<VoiceInstallException>()));
      await rst;
      expect(s.installedIds, isEmpty);
      expect(Directory('${d.path}/voices').existsSync(), isFalse);
    });

    test('enabled switch does not wait behind a running install', () async {
      final z = _zip(1);
      final gate = Completer<void>();
      final s = VoiceStore(
          client: MockClient((_) async {
            await gate.future;
            return http.Response.bytes(z, 200);
          }),
          baseDir: () async => d);
      await s.init();
      final inst = s.install(_pack(z));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await s.setEnabled(true).timeout(const Duration(seconds: 2));
      expect(s.enabled, isTrue);
      gate.complete();
      await inst;
      expect(s.enabled, isTrue);
      expect(s.activeId, 'en-male');
      expect((await SharedPreferences.getInstance()).getBool('voice_enabled'), isTrue);
    });

    test('switching voice does not wait behind a running update', () async {
      final z = _zip(1), z2 = _zip(2);
      Completer<void>? gate;
      var current = z;
      final s = VoiceStore(
          client: MockClient((_) async {
            await gate?.future;
            return http.Response.bytes(current, 200);
          }),
          baseDir: () async => d);
      await s.install(_pack(z));
      expect(s.activeId, 'en-male');
      gate = Completer<void>();
      current = z2;
      final inst = s.install(_pack(z2, version: 2));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await s.setActive(null).timeout(const Duration(seconds: 2));
      expect(s.activeId, isNull);
      gate.complete();
      await inst;
      expect(s.activeId, isNull); // the update does not override the choice
      expect(s.installedVersion('en-male'), 2);
    });

    test('install called after reset still installs', () async {
      final z = _zip(1);
      final s = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(z, 200)),
          baseDir: () async => d);
      unawaited(s.reset());
      await s.install(_pack(z));
      expect(s.isInstalled('en-male'), isTrue);
    });

    test('failed update keeps the old pack playable', () async {
      final v1 = _zip(1);
      final v2 = _zip(2);
      var serve = v1;
      final s = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(serve, 200)),
          baseDir: () async => d);
      await s.install(_pack(v1));
      await s.setEnabled(true);
      serve = v2;
      await expectLater(s.install(_pack(v2, version: 2, sha: 'b' * 64)),
          throwsA(isA<VoiceInstallException>()));
      expect(s.installedVersion('en-male'), 1);
      expect(s.cueFile('rest')!.readAsBytesSync(), [1]);
      expect(Directory('${d.path}/voices/.old-en-male').existsSync(), isFalse);
      await s.install(_pack(v2, version: 2));
      expect(s.installedVersion('en-male'), 2);
      expect(s.cueFile('rest')!.readAsBytesSync(), [2]);
      expect(Directory('${d.path}/voices/.old-en-male').existsSync(), isFalse);
    });

    test('init restores a pack left aside by an interrupted update', () async {
      final z = _zip(1);
      final a = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(z, 200)),
          baseDir: () async => d);
      await a.install(_pack(z));
      Directory('${d.path}/voices/en-male').renameSync('${d.path}/voices/.old-en-male');
      final b = VoiceStore(baseDir: () async => d);
      await b.init();
      expect(b.isInstalled('en-male'), isTrue);
      expect(b.installedIds, {'en-male'});
    });

    test('failed init is retried, by init and by install', () async {
      final z = _zip(1);
      var fail = true;
      final s = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(z, 200)),
          baseDir: () async {
            if (fail) throw const FileSystemException('no dir');
            return d;
          });
      await expectLater(s.init(), throwsA(isA<FileSystemException>()));
      await expectLater(s.install(_pack(z)), throwsA(isA<VoiceInstallException>()));
      fail = false;
      await s.install(_pack(z));
      expect(s.isInstalled('en-male'), isTrue);
    });

    test('reset removes the files without touching preferences', () async {
      final z = _zip(1);
      final s = VoiceStore(
          client: MockClient((_) async => http.Response.bytes(z, 200)),
          baseDir: () async => d);
      await s.install(_pack(z));
      await s.reset();
      expect(Directory('${d.path}/voices').existsSync(), isFalse);
    });
  });

  group('download write errors', () {
    test('a failing disk aborts before the next network chunk arrives', () async {
      final d = Directory.systemTemp.createTempSync('voice_dl');
      addTearDown(() => d.deleteSync(recursive: true));
      final z = _zip(1);
      final second = Completer<void>();
      var secondSent = false;
      final c = MockClient.streaming((req, _) async {
        Stream<List<int>> body() async* {
          yield z.sublist(0, 10);
          await second.future; // never released: the 2nd chunk never arrives
          secondSent = true;
          yield z.sublist(10);
        }

        return http.StreamedResponse(body(), 200);
      });
      final s = VoiceStore(client: c, baseDir: () async => d);
      // the directory does not exist, so the very first write fails
      final out = File('${d.path}/missing/pack.zip');
      await expectLater(
          s.downloadForTest(c, _pack(z), out).timeout(const Duration(seconds: 5)),
          throwsA(isA<VoiceInstallException>()));
      expect(secondSent, isFalse);
    });
  });

  group('overall deadline', () {
    test('a host that drips bytes is cut at the overall deadline', () async {
      final c = MockClient.streaming((req, _) async {
        final body = Stream<List<int>>.periodic(const Duration(milliseconds: 30), (_) => [1]);
        return http.StreamedResponse(body, 200);
      });
      await expectLater(
          voiceGetBytes(c, Uri.parse('https://voices.openstrap.org/x'),
              maxBytes: 1 << 20,
              timeout: const Duration(seconds: 5),
              overall: const Duration(milliseconds: 200)),
          throwsA(isA<TimeoutException>()));
    });
  });

  group('VoiceCues queue', () {
    late _Port port;
    final f1 = File('/tmp/a.m4a');
    final f2 = File('/tmp/b.m4a');
    setUp(() {
      VoiceCues.resetForTest();
      port = _Port();
      VoiceCues.portFactory = () => port;
    });
    tearDown(VoiceCues.resetForTest);

    test('a second cue cuts the first and plays in call order', () async {
      final a = VoiceCues.playFile(f1);
      final b = VoiceCues.playFile(f2);
      await a; // cut by the second
      await Future<void>.delayed(const Duration(milliseconds: 20));
      port.done.add(null);
      await b;
      expect(port.calls.where((c) => c.startsWith('play')), ['play:b.m4a']);
    });

    test('stop while the player is stopping prevents the clip from starting', () async {
      port.holdFirstStop = Completer<void>();
      final a = VoiceCues.playFile(f1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final s = VoiceCues.stop();
      port.holdFirstStop!.complete();
      await Future.wait([a, s]);
      expect(port.calls.any((c) => c.startsWith('play')), isFalse);
    });

    test('stop while play is starting cuts the clip', () async {
      port.holdPlay = Completer<void>();
      final a = VoiceCues.playFile(f1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final s = VoiceCues.stop();
      port.holdPlay!.complete();
      await Future.wait([a, s]);
      expect(port.calls.last, 'stop');
      expect(port.calls.where((c) => c.startsWith('play')), hasLength(1));
    });

    test('a clip that cannot start reports it, and the next one plays',
        () async {
      port.failPlay = true;
      await expectLater(VoiceCues.playFile(f1), throwsStateError);
      port.failPlay = false;
      final b = VoiceCues.playFile(f2);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(port.calls.last, 'play:b.m4a');
      port.done.add(null);
      await b;
    });

    test('cancelPending drops a cue still queued behind another', () async {
      port.holdFirstStop = Completer<void>();
      final a = VoiceCues.playFile(f1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final b = VoiceCues.playFile(f2); // queued behind a
      VoiceCues.cancelPending();
      port.holdFirstStop!.complete();
      await Future.wait([a, b]);
      expect(port.calls.any((c) => c.startsWith('play')), isFalse);
    });

    test('a completion from the old clip does not cut its replacement', () async {
      final a = VoiceCues.playFile(f1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      port.holdPlay = Completer<void>();
      final b = VoiceCues.playFile(f2);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      port.done.add(null); // the old clip's natural end, while b is starting
      port.holdPlay!.complete();
      await a;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(port.calls.last, 'play:b.m4a');
      port.done.add(null); // b's own end
      await b;
    });

    test('cancelPending during startup still releases the audio session', () async {
      var releases = 0;
      VoiceCues.isIosForTest = () => true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('openstrap/device_actions'),
              (c) async {
        if (c.method == 'release_audio_session') releases++;
        return null;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('openstrap/device_actions'), null));
      port.holdFirstStop = Completer<void>();
      final a = VoiceCues.playFile(f1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      VoiceCues.cancelPending();
      port.holdFirstStop!.complete();
      await a;
      expect(port.calls.any((c) => c.startsWith('play')), isFalse);
      expect(releases, 1);
    });

    test('an error on the completion stream is swallowed', () async {
      final a = VoiceCues.playFile(f1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      port.done.addError(StateError('boom'));
      port.done.add(null);
      await a;
    });
  });
}

void liveGateTests() {
  testWidgets('no spoken cue without a live draft', (t) async {
    expect(liveCueAllowed(), isFalse);
  });
}

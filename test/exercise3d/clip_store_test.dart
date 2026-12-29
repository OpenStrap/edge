import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/exercise3d/clip_store.dart';

Uint8List _clip(Map<String, Object?> header) {
  final json = utf8.encode(jsonEncode(header));
  final start = (8 + json.length + 15) ~/ 16 * 16;
  final out = Uint8List(start + 16)..fillRange(8, start, 0x20);
  out.setAll(0, ascii.encode('TTF1'));
  ByteData.sublistView(out).setUint32(4, start, Endian.little);
  out.setAll(8, json);
  return out;
}

const _rig = 'body-grip-male';
final _squat = _clip({'rig': _rig, 'prop': 'bar'});
final _row = _clip({'rig': _rig, 'stationary': 'machine'});
const _shared = {'rigs/$_rig.json.gz', 'rigs/$_rig.bin.gz', 'skins/male.jpg'};

/// The host, and the paths asked of it.
class _Host {
  final asked = <String>[];
  final missing = <String>{};
  bool offline = false;
  Future<void> Function(String path)? before;

  late final client = MockClient((r) async {
    final path = r.url.path.replaceFirst('/v1/$kClipVersion/', '');
    asked.add(path);
    await before?.call(path);
    if (offline) throw const SocketException('offline');
    if (missing.contains(path)) return http.Response('', 404);
    return http.Response.bytes(
        gzip.encode(switch (path) {
          'clips/squat-male.bin.gz' => _squat,
          'clips/row-male.bin.gz' => _row,
          _ => utf8.encode(path),
        }),
        200);
  });
}

void main() {
  late Directory base;
  late _Host host;
  late ClipStore store;
  ClipStore open() => ClipStore(client: host.client, baseDir: () async => base);

  setUp(() {
    base = Directory.systemTemp.createTempSync('clips');
    host = _Host();
    store = open();
  });
  tearDown(() => base.deleteSync(recursive: true));

  Set<String> files() => {
        for (final f in base.listSync(recursive: true))
          if (f is File) f.path.split('/$kClipVersion/').last,
      };

  test('a clip names all it needs once, and unsafe names are refused', () {
    expect(
        clipNeeds(_clip({
          'rig': 'body-palm-female',
          'prop': 'bar',
          'stationary': 'set-1',
          'pieces': [
            ['bench', 0, 0, 0, 0, 0, 0, 1],
          ],
          'rigid': ['arm', 'arm'],
        })),
        {
          'rigs/body-palm-female.json.gz', 'rigs/body-palm-female.bin.gz', 'skins/female.jpg', //
          for (final e in ['bar', 'set-1', 'bench', 'arm']) ...['equipment/$e.json.gz', 'equipment/$e.bin.gz'],
        });
    expect(() => clipNeeds(Uint8List(32)), throwsFormatException);
    expect(() => clipNeeds(_clip({'rig': _rig, 'prop': '../x'})), throwsFormatException);
    expect(() => clipNeeds(_clip({'prop': 'bar'})), throwsFormatException);
  });

  test('fetches a clip once and finds it after a restart', () async {
    var told = 0;
    store.addListener(() => told++);
    await store.sync({'squat-male'});
    expect(store.isReady('squat-male'), isTrue);
    expect(told, 1);
    expect(host.asked, hasLength(6));
    await store.sync({'squat-male'});
    final again = open();
    await again.sync({'squat-male'});
    expect(again.isReady('squat-male'), isTrue);
    expect(host.asked, hasLength(6));
  });

  test('a clip no longer wanted goes, what others need stays', () async {
    await store.sync({'squat-male', 'row-male'});
    expect(host.asked.toSet(), hasLength(host.asked.length));
    final old = File('${base.path}/exercise_clips/older/clips/a')..createSync(recursive: true);
    await store.sync({'row-male'});
    expect(store.isReady('squat-male'), isFalse);
    expect(store.isReady('row-male'), isTrue);
    expect(old.existsSync(), isFalse);
    expect(files(), {
      ..._shared, 'clips/row-male.bin.gz', //
      'equipment/machine.json.gz', 'equipment/machine.bin.gz',
    });
    await store.sync({});
    expect(files(), isEmpty);
  });

  test('one clip that fails does not stop the next', () async {
    host.missing.add('equipment/bar.bin.gz');
    await store.sync({'squat-male', 'row-male'});
    expect(store.isReady('squat-male'), isFalse);
    expect(store.isReady('row-male'), isTrue);
  });

  test('offline stops quietly, and the next time goes on', () async {
    host.offline = true;
    await store.sync({'squat-male', 'row-male'});
    expect(host.asked, hasLength(1));
    expect(store.isReady('squat-male'), isFalse);
    host.offline = false;
    await store.sync({'squat-male'});
    expect(store.isReady('squat-male'), isTrue);
  });

  test('a damaged clip and a half-written file are replaced', () async {
    await store.sync({'squat-male'});
    final dir = store.dir!.path;
    File('$dir/clips/squat-male.bin.gz').writeAsStringSync('no');
    File('$dir/skins/male.jpg.tmp').writeAsStringSync('half');
    await store.sync({'squat-male'});
    expect(store.isReady('squat-male'), isTrue);
    expect(files(), isNot(contains('skins/male.jpg.tmp')));
  });

  test('only the newest of the waiting sets runs', () async {
    await Future.wait([
      store.sync({'squat-male'}),
      store.sync({'squat-male'}),
      store.sync({'row-male'}),
    ]);
    expect(host.asked, isNot(contains('clips/squat-male.bin.gz')));
    expect(store.isReady('row-male'), isTrue);
  });

  test('a reset throws away what is on its way', () async {
    final hold = Completer<void>(), reached = Completer<void>();
    host.before = (path) async {
      if (path != 'skins/male.jpg') return;
      reached.complete();
      await hold.future;
    };
    final sync = store.sync({'squat-male'});
    await reached.future;
    final reset = store.reset();
    hold.complete();
    await Future.wait([sync, reset]);
    expect(store.isReady('squat-male'), isFalse);
    expect(files(), isEmpty);
    expect(host.asked, isNot(contains('equipment/bar.json.gz')));
    await open().reset(); // nothing there
  });
}

// The player in a view that changes size, on a made-up clip of one triangle.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/exercise3d/clip_player.dart';

(Uint8List, Map<String, List<int>>) _pack(Map<String, TypedData> arrays) {
  final out = BytesBuilder();
  final layout = <String, List<int>>{};
  arrays.forEach((name, a) {
    layout[name] = [out.length, a.lengthInBytes];
    out.add(a.buffer.asUint8List(a.offsetInBytes, a.lengthInBytes));
    while (out.length % 4 != 0) {
      out.addByte(0);
    }
  });
  return (out.takeBytes(), layout);
}

Future<void> _write(Directory dir) async {
  void put(String path, List<int> bytes) => File('${dir.path}/$path')
    ..createSync(recursive: true)
    ..writeAsBytesSync(bytes);

  List<double> at(double y) => [1, 0, 0, 0, 0, 1, 0, y, 0, 0, 1, 0];
  final (clip, clipLayout) = _pack({
    'depth': Float32List.fromList([0, .5, 1, .5]),
    'good': Float32List.fromList([...at(0), ...at(1)]),
    'faces': Uint16List.fromList([0]),
  });
  var header = jsonEncode({
    'rig': 'body-grip-male',
    'fps': 2,
    'paths': {'good': 'good'},
    'counts': [0, 3],
    'colors': [0, 0],
    'camera': {
      'center': [0, 1, 0],
      'from': [0, 0, 1],
      'height': 4,
      'width': 4,
    },
    'layout': clipLayout,
  });
  header = header.padRight((header.length + 8 + 15) ~/ 16 * 16 - 8);
  final start = ByteData(4)..setUint32(0, header.length + 8, Endian.little);
  put('clips/tri-male.bin.gz', gzip.encode([
    ...ascii.encode('TTF1'),
    ...start.buffer.asUint8List(),
    ...ascii.encode(header),
    ...clip,
  ]));

  final (rig, rigLayout) = _pack({
    'weld': Uint16List.fromList([0, 1, 2]),
    'uv': Uint16List(6),
    'indices': Uint16List.fromList([0, 1, 2]),
    'spans': Uint8List.fromList([1, 1, 1]),
    'bones': Uint8List(3),
    'bind': Float32List.fromList([-.5, 0, 0, 1, .5, 0, 0, 1, 0, 1, 0, 1]),
  });
  put('rigs/body-grip-male.json.gz',
      gzip.encode(utf8.encode(jsonEncode({'joints': ['pelvis'], 'layout': rigLayout}))));
  put('rigs/body-grip-male.bin.gz', gzip.encode(rig));

  final paint = ui.PictureRecorder();
  Canvas(paint).drawColor(const Color(0xFFCCAA99), BlendMode.src);
  final skin = await paint.endRecording().toImage(4, 4);
  put('skins/male.jpg', (await skin.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List());
}

void main() {
  for (final still in [false, true]) {
    testWidgets('the picture follows the view, ${still ? 'standing still' : 'moving'}', (t) async {
      final dir = Directory.systemTemp.createTempSync('clip');
      addTearDown(() => dir.deleteSync(recursive: true));
      await t.runAsync(() => _write(dir));

      Widget view(double height) => MediaQuery(
            data: MediaQueryData(disableAnimations: still),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Center(
                child: SizedBox(
                  width: 100,
                  child: ClipPlayer(
                    dir: dir.path,
                    clip: 'tri-male',
                    shares: const [1],
                    height: height,
                    fallback: const Text('drawing'),
                  ),
                ),
              ),
            ),
          );
      ui.Image? shown() => t.widgetList<RawImage>(find.byType(RawImage)).firstOrNull?.image;
      Future<void> until(bool Function() done) async {
        for (var i = 0; i < 200 && !done(); i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      await t.pumpWidget(view(120));
      await until(() => shown() != null);
      expect(find.text('drawing'), findsNothing);
      expect((shown()!.width, shown()!.height), (300, 360));

      // A height for every frame of the way, and only the last one is drawn.
      for (final h in [150.0, 180.0, 200.0]) {
        await t.pumpWidget(view(h));
        await t.pump(const Duration(milliseconds: 40));
        expect(shown(), isNotNull, reason: 'the figure stays up');
      }
      await until(() => shown()!.height == 600);
      expect((shown()!.width, shown()!.height), (300, 600));

      await t.pumpWidget(const SizedBox());
    });
  }
}

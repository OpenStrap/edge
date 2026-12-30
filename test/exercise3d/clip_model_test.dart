// A made-up clip of one joint and one triangle: small enough to work out by
// hand where it stands and what colour it gets.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/exercise3d/clip_model.dart';
import 'package:openstrap_edge/exercise3d/clip_raster.dart';
import 'package:openstrap_edge/exercise3d/exercise_clips.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';

/// Arrays one after the other, and the layout that finds them.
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

ClipAsset _asset(Map<String, dynamic> header, Map<String, TypedData> arrays) {
  final (bytes, layout) = _pack(arrays);
  return ClipAsset({...header, 'layout': layout}, bytes);
}

/// 3x4 matrix of a turn by nothing and a move to (0, y, 0).
List<double> _at(double y) => [1, 0, 0, 0, 0, 1, 0, y, 0, 0, 1, 0];

/// A triangle one metre wide that looks at +z and climbs one metre.
ClipModel _model({
  bool bar = false,
  List<double> shares = const [1],
  List<double> depth = const [0, .5, 1, .5],
  List<double> path = const [0, 1],
}) => ClipModel(
      _asset({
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
        if (bar) 'prop': 'bar',
      }, {
        'depth': Float32List.fromList(depth),
        'good': Float32List.fromList([for (final y in path) ..._at(y)]),
        'faces': Uint16List.fromList([0]),
        if (bar) 'goodBar': Float32List.fromList([0, 0, 0, 0, 2, 0]),
      }),
      _asset({
        'joints': ['pelvis'],
      }, {
        'weld': Uint16List.fromList([0, 1, 2]),
        'uv': Uint16List(6),
        'indices': Uint16List.fromList([0, 1, 2]),
        'spans': Uint8List.fromList([1, 1, 1]),
        'bones': Uint8List(3),
        'bind': Float32List.fromList([-.5, 0, 0, 1, .5, 0, 0, 1, 0, 1, 0, 1]),
      }),
      (_) => _asset({
            'counts': [3],
            'colors': [0x00ff00],
          }, {
            'positions': Float32List.fromList([1, 0, 0, 1.5, 0, 0, 1, .5, 0]),
            'normals': Float32List.fromList([0, 0, 1, 0, 0, 1, 0, 0, 1]),
            'indices': Uint16List.fromList([0, 1, 2]),
          }),
      shares,
    );

void main() {
  test('the pose follows the path, and between two frames', () {
    final m = _model(bar: true);
    expect(m.seconds, 2);
    m.pose(1); // third frame: the end of the path
    expect(m.points.sublist(6), [0, 2, 0]);
    expect(m.normals.sublist(0, 3), [0, 0, 1]);
    expect(m.meshes.single.points[1], 2);
    m.pose(.25); // half way from the first frame to the second
    expect(m.points[7], closeTo(1.25, 1e-6));
    m.pose(2); // round again
    expect(m.points[7], 1);
  });

  test('a round path runs into its start, not back through itself', () {
    // Up and down again: the last frame is three quarters along.
    final m = _model(depth: [0, .25, .5, .75], path: [0, 1, 0]);
    m.pose(1.5);
    expect(m.points[7], closeTo(1.5, 1e-6));
    m.pose(1.75); // half way from the last frame to the first
    expect(m.points[7], closeTo(1.25, 1e-6));
    m.pose(1.9999);
    expect(m.points[7], closeTo(1, 1e-3));
  });

  test('draws where the figure stands, muscle in the muscle colour', () {
    final m = _model(bar: true);
    final r = ClipRaster(m, Uint8List(4)..fillRange(0, 4, 255), 1, 100, 100);
    m.pose(0);
    // The bar reaches 1.5 m out, plus 5 %, so 3.15 m over 100 pixels. All of it
    // moves between y = 0 and 2.5, so a point 0.3 m up is at row 80.
    final rgba = Uint8List.fromList(r.draw(0));
    List<int> at(int x, int y) => rgba.sublist(4 * (y * 100 + x), 4 * (y * 100 + x) + 4);
    expect(at(5, 5), [0, 0, 0, 0]);
    final [red, green, _, alpha] = at(50, 80);
    expect(alpha, 255);
    expect(red, greaterThan(green + 60));
    final [barRed, barGreen, _, _] = at(85, 86);
    expect(barGreen, greaterThan(barRed + 60));
    // From behind, a closed body shows nothing here; the bar is on the left.
    final back = r.draw(3.14159265);
    expect(back[4 * (80 * 100 + 50) + 3], 0);
    expect(back[4 * (86 * 100 + 15) + 3], 255);
  });

  test('a rested muscle keeps the colour of the skin', () {
    expect(_model(shares: const [0]).paint, everyElement(0));
    expect(_model().paint, everyElement(closeTo(1, 1e-6)));
  });

  test('damaged files are refused', () {
    expect(() => ClipAsset.clip(Uint8List(8)), throwsFormatException);
    expect(() => ClipAsset.clip(utf8.encode('TTF1${'x' * 40}')), throwsFormatException);
    final a = ClipAsset({
      'layout': {
        'far': [0, 64],
        'odd': [0, 6],
      },
    }, Uint8List(8));
    expect(() => a.floats('far'), throwsFormatException);
    expect(() => a.floats('odd'), throwsFormatException);
    expect(() => a.floats('none'), throwsFormatException);
  });

  test('every clip belongs to an exercise of the app', () {
    final keys = {for (final e in exerciseLibrary) e.key};
    expect(exerciseClips.keys.where((k) => !keys.contains(k)), isEmpty);
    for (final (name, shares) in exerciseClips.values) {
      expect(name, matches(RegExp(r'^[a-z0-9-]+$')));
      expect(shares, isNotEmpty);
    }
  });
}

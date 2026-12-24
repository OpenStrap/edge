import 'support/ring_harness.dart';
// Rings retain their raw reading and paint one visible circle. A plus marks
// excess. Cap overlap, draw-in, gradient seams and repaint behaviour remain
// covered at small and large sizes.

import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/charts.dart';

Future<ByteData> _raster(CustomPainter p, {int px = 200}) =>
    rasterRingBytes(p, px);

List<int> _at(ByteData d, double lap, double radius, {int px = 200}) {
  final x = (px / 2 + radius * sin(2 * pi * lap)).floor().clamp(0, px - 1);
  final y = (px / 2 - radius * cos(2 * pi * lap)).floor().clamp(0, px - 1);
  final index = (y * px + x) * 4;
  return [for (var i = 0; i < 4; i++) d.getUint8(index + i)];
}

void main() {
  group('render smoke', () {
    const side = 100.0;

    Future<List<int>> raster(CustomPainter p) async =>
        (await rasterRing(p, const Size(side, side), ratio: 1)).bytes;

    testWidgets('pixels: the draw-in progress t scales every arc, never past '
        'the value', (tester) async {
      await tester.runAsync(() async {
        const tr = Color(0x00000000);
        Future<List<int>> ring(double v, {double t = 1}) =>
            raster(Ring(v, Colors.green, tr, t: t, solid: true));
        expect(await ring(1.5, t: .5), await ring(.75));
        expect(await ring(1.5, t: 2), await ring(1.5));
        Future<List<int>> stage(double f, {double t = 1}) => raster(
          StageRing(
            [RingArc(Colors.blue, f), RingArc(Colors.red, f)],
            tr,
            t: t,
          ),
        );
        expect(await stage(.8, t: .5), await stage(.4));
      });
    });
  });

  // ── fix round: the RENDERED shape, not just the helper maths ──────────────

  group('single visible lap geometry', () {
    testWidgets('empty and invalid readings paint no fabricated arc', (
      tester,
    ) async {
      // why: the one-lap rewrite must preserve the absent-input contract.
      // catches: make a full plus or bar from zero or nonfinite inputs
      // reaches: when a reading is empty or invalid, then no arc paints while a supported reading still does.
      await tester.runAsync(() async {
        final positive = await _raster(
          Ring(.3, Colors.green, Colors.transparent, solid: true),
        );
        expect(_at(positive, .1, 95)[3], greaterThan(200));
        for (final value in [0.0, -1.0, double.nan, double.infinity]) {
          final empty = await _raster(
            Ring(value, Colors.green, Colors.transparent),
          );
          expect(empty.buffer.asUint8List().every((b) => b == 0), isTrue);
        }
        final emptyStages = await _raster(StageRing([], Colors.transparent));
        expect(emptyStages.buffer.asUint8List().every((b) => b == 0), isTrue);
      });
    });

    test(
      'very large excess has the same bounded drawing work as a small excess',
      () {
        // why: the numeric reading must not turn into work proportional to unpainted extra laps.
        // catches: iterate and draw every old lap before covering it
        // reaches: when excess grows from 101to20000 percent, then the same visible topology uses the same drawing calls.
        int draws(double value) {
          final canvas = _Draws();
          Ring(
            value,
            Colors.green,
            Colors.transparent,
            stroke: 3,
            solid: true,
            background: Colors.black,
          ).paint(canvas, const Size(20, 20));
          return canvas.draws;
        }

        final one = draws(1.01);
        expect(one, greaterThan(0));
        for (final value in [1.5, 3.0, 10.0, 200.0]) {
          expect(
            draws(value),
            one,
            reason: 'the same plus and single visible lap at$value',
          );
        }
      },
    );
  });

  group('shouldRepaint covers every input', () {
    test('Ring: track, stroke, v, t, solid, color, background', () {
      final base = Ring(.5, Colors.green, Colors.grey);
      expect(Ring(.5, Colors.green, Colors.grey).shouldRepaint(base), isFalse);
      expect(Ring(.5, Colors.green, Colors.black).shouldRepaint(base), isTrue);
      expect(Ring(.6, Colors.green, Colors.grey).shouldRepaint(base), isTrue);
      expect(Ring(.5, Colors.blue, Colors.grey).shouldRepaint(base), isTrue);
      expect(
        Ring(.5, Colors.green, Colors.grey, t: .5).shouldRepaint(base),
        isTrue,
      );
      expect(
        Ring(.5, Colors.green, Colors.grey, solid: true).shouldRepaint(base),
        isTrue,
      );
      expect(
        Ring(.5, Colors.green, Colors.grey, stroke: 4).shouldRepaint(base),
        isTrue,
      );
      expect(
        Ring(
          .5,
          Colors.green,
          Colors.grey,
          background: Colors.white,
        ).shouldRepaint(base),
        isTrue,
      );
      expect(
        Ring(.5, Colors.green, Colors.grey, plus: .5).shouldRepaint(base),
        isTrue,
      );
      expect(
        Ring(
          .5,
          Colors.green,
          Colors.grey,
          ink: Colors.white,
        ).shouldRepaint(base),
        isTrue,
      );
    });
    test('StageRing repaints when its plus or ink changes', () {
      // why: stage overflow can change only decoration between adjacent animation frames.
      // production: StageRing.shouldRepaint on the mounted CustomPaint path.
      // catches: ignore plus or ink in stage painter invalidation
      // reaches: when the stage model is equal but the plus or its ink changes, then repaint is required.
      final arcs = [
        const RingArc(Colors.blue, .3),
        const RingArc(Colors.red, .4),
      ];
      final base = StageRing(arcs, Colors.grey);
      expect(StageRing(arcs, Colors.grey).shouldRepaint(base), isFalse);
      expect(
        StageRing(arcs, Colors.grey, plus: .5).shouldRepaint(base),
        isTrue,
      );
      expect(
        StageRing(arcs, Colors.grey, ink: Colors.white).shouldRepaint(base),
        isTrue,
      );
    });
  });

  testWidgets('raw Ring and StageRing values stay unclamped while both render', (
    t,
  ) async {
    // why: keeping the raw ratio is separate from drawing only one physical lap.
    // catches: clamp the painter input or restore a separate inset lap for stages
    // reaches: when both painters mount at 66, 100, 150 and 200 percent, then each keeps its earned raw value.
    for (final staged in [false, true]) {
      for (final value in [.66, 1.0, 1.5, 2.0]) {
        final CustomPainter p = staged
            ? StageRing([RingArc(Colors.green, value)], Colors.grey)
            : Ring(value, Colors.green, Colors.grey);
        await t.pumpWidget(
          MaterialApp(
            home: Center(
              child: SizedBox.square(
                dimension: 100,
                child: CustomPaint(painter: p),
              ),
            ),
          ),
        );
        final actual = switch (p) {
          Ring r => r.v,
          StageRing r => r.arcs.fold<double>(0, (s, a) => s + a.fraction),
          _ => throw StateError('not a ring'),
        };
        expect(actual, value);
      }
    }
  });

  testWidgets('one visible bar keeps its bounds from tiny to very large excess', (
    t,
  ) async {
    // why: a second lap can reappear at small size, a large ratio, or on a value boundary.
    // catches: add inner laps, enlarge the outer edge, or clamp excess into the full picture
    // reaches: when all shipped scales draw a range of excess values, then the original bar stays painted and inner/outer probes stay empty; only full has no plus.
    await t.runAsync(() async {
      final images = <double, List<int>>{};
      for (final value in [1.0, 1.0001, 1.01, 1.5, 2.0, 3.0]) {
        images[value] = (await rasterRing(
          Ring(
            value,
            Colors.green,
            Colors.transparent,
            stroke: 10,
            solid: true,
          ),
          const Size(100, 100),
          ratio: 1,
        )).bytes;
      }
      expect(images[1.01], isNot(images[1.0]));
      for (final value in [1.0001, 1.5, 2.0, 3.0]) {
        expect(images[value], images[1.01]);
      }
      for (final (side, stroke) in [(20, 3.0), (100, 10.0), (200, 20.0)]) {
        for (final value in [1.01, 1.3, 1.5, 2.0, 3.0, 5.0, 10.0]) {
          final image = await rasterRing(
            Ring(
              value,
              Colors.green,
              Colors.transparent,
              stroke: stroke,
              solid: true,
              background: Colors.black,
            ),
            Size.square(side.toDouble()),
            ratio: 1,
          );
          for (final lap in [.2, .4, .6, .8]) {
            expect(image.lap(lap, stroke).a, 1.0);
            for (final radius in [
              .5,
              side / 2 - stroke / 2 - .8 * stroke,
              side / 2 - stroke / 2 - 1.2 * stroke,
            ]) {
              expect(
                image
                    .at(
                      Offset(side / 2, side / 2) +
                          Offset(sin(2 * pi * lap), -cos(2 * pi * lap)) *
                              radius,
                    )
                    .a,
                0.0,
              );
            }
          }
          expect(
            image
                .at(
                  Offset(side / 2, side / 2) +
                      Offset(sin(pi / 4), -cos(pi / 4)) * (side / 2 + 1),
                )
                .a,
            0.0,
          );
        }
      }
      final partial = await rasterRing(
        Ring(.66, Colors.green, Colors.transparent, stroke: 10, solid: true),
        const Size(100, 100),
        ratio: 1,
      );
      expect(partial.at(const Offset(5, 50)).a, 0.0);
      expect(partial.at(const Offset(95, 50)).a, greaterThan(200 / 255));
      final empty = await rasterRing(
        Ring(1.5, Colors.green, Colors.transparent, t: 0, solid: true),
        const Size(100, 100),
        ratio: 1,
      );
      expect(empty.bytes.every((b) => b == 0), isTrue);
      final big = await rasterRing(
        Ring(3, Colors.green, Colors.transparent, stroke: 10, solid: true),
        const Size(100, 100),
        ratio: 1,
      );
      for (final point in [
        const Offset(1, 1),
        const Offset(98, 1),
        const Offset(1, 98),
        const Offset(98, 98),
      ]) {
        expect(big.at(point).a, 0.0);
      }
    });
  });
}

class _Draws implements Canvas {
  var draws = 0;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName.toString().contains('draw')) draws++;
    return null;
  }
}

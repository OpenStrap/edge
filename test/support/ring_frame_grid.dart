import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

// Timing landmarks remain explicit even between regular motion frames.
const ringClockMarks = [
  0,
  100,
  110,
  119,
  120,
  125,
  149,
  150,
  199,
  200,
  249,
  250,
  330,
  350,
  400,
  470,
  480,
  580,
  690,
  730,
  799,
  800,
  816,
];

Future<ui.Image> ringFrameImage(
  WidgetTester t, {
  required RenderRepaintBoundary Function() boundary,
  int duration = 1400,
  List<int> origins = const [0, 250],
  Rect Function()? crop,
  List<int>? moments,
  String Function(int)? label,
  int columns = 10,
  Future<void> Function(int)? onFrame,
}) async {
  final marked = {
    for (final origin in origins)
      for (final ms in ringClockMarks)
        if (origin + ms <= duration) origin + ms,
    duration,
  };
  final times =
      moments ??
            {
              for (var ms = 0; ms <= duration; ms += 40) ms,
              for (var ms = 0; ms <= duration; ms += 100) ms,
              ...marked,
            }.toList()
        ..sort();
  final frames = <ui.Image>[];
  final keptTimes = <int>[];
  List<int>? lastPixels;
  var previous = 0;
  for (final ms in times) {
    await t.pump(Duration(milliseconds: ms - previous));
    previous = ms;
    await onFrame?.call(ms);
    final frame = (await t.runAsync(() async {
      final image = await boundary().toImage(pixelRatio: 1);
      if (crop == null) return image;
      final rect = crop().intersect(
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      );
      final recorder = ui.PictureRecorder();
      Canvas(
        recorder,
      ).drawImageRect(image, rect, Offset.zero & rect.size, Paint());
      final picture = recorder.endRecording();
      final clipped = await picture.toImage(
        rect.width.ceil(),
        rect.height.ceil(),
      );
      image.dispose();
      picture.dispose();
      return clipped;
    }))!;
    final pixels = (await t.runAsync(
      () => frame.toByteData(format: ui.ImageByteFormat.rawRgba),
    ))!.buffer.asUint8List();
    if (label == null &&
        !marked.contains(ms) &&
        ms % 100 != 0 &&
        listEquals(lastPixels, pixels)) {
      frame.dispose();
      continue;
    }
    frames.add(frame);
    keptTimes.add(ms);
    lastPixels = pixels;
  }
  final width = frames.map((f) => f.width).reduce(math.max);
  final height = frames.map((f) => f.height).reduce(math.max);
  final scale = math.min(1.0, math.min(130 / width, 90 / height));
  final cell = Size(
    (width * scale).ceilToDouble() + 6,
    (height * scale).ceilToDouble() + 24,
  );
  final recorder = ui.PictureRecorder();
  // A separate recording keeps no renderer objects alive after the image is made.
  final surface = Canvas(recorder);
  final size = Size(
    cell.width * columns,
    cell.height * ((frames.length + columns - 1) ~/ columns),
  );
  surface.drawRect(
    Offset.zero & size,
    Paint()..color = const Color(0xFF0B1017),
  );
  for (final (i, frame) in frames.indexed) {
    final origin = Offset(
      (i % columns) * cell.width,
      (i ~/ columns) * cell.height,
    );
    surface.save();
    surface.translate(origin.dx + 3, origin.dy + 3);
    surface.scale(scale);
    surface.drawImage(frame, Offset.zero, Paint());
    surface.restore();
    final highlighted = label == null && marked.contains(keptTimes[i]);
    if (highlighted) {
      surface.drawRect(
        origin & Size(cell.width, cell.height - 1),
        Paint()
          ..color = const Color(0xFF88B9FF)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1,
      );
    }
    final text = TextPainter(
      textDirection: TextDirection.ltr,
      text: TextSpan(
        text: label?.call(keptTimes[i]) ?? '${keptTimes[i]} ms',
        style: TextStyle(
          fontFamily: 'Manrope',
          fontSize: 10,
          color: Colors.white,
          fontWeight: highlighted ? FontWeight.bold : FontWeight.normal,
        ),
      ),
    )..layout();
    text.paint(surface, origin + Offset(3, cell.height - 18));
    text.dispose();
  }
  final picture = recorder.endRecording();
  final grid = (await t.runAsync(
    () => picture.toImage(size.width.ceil(), size.height.ceil()),
  ))!;
  for (final frame in frames) {
    frame.dispose();
  }
  picture.dispose();
  return grid;
}

RenderRepaintBoundary ringPaintBoundary(Element element) {
  RenderRepaintBoundary? result;
  element.visitAncestorElements((e) {
    if (e.renderObject is RenderRepaintBoundary) {
      result = e.renderObject as RenderRepaintBoundary;
      return false;
    }
    return true;
  });
  if (result == null) {
    throw StateError('the shipped ring has no repaint boundary');
  }
  return result!;
}

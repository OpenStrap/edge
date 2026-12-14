import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';

const capture = ValueKey('parity-capture');
const region = ValueKey('parity-region');
const background = Color(0xff0b1017);

Widget parityHost(
  Widget child, {
  bool reduced = false,
  bool ticking = true,
  double width = 300,
  double scale = 1,
}) => MaterialApp(
  theme: ThemeData.dark(),
  home: MediaQuery(
    data: MediaQueryData(
      disableAnimations: reduced,
      textScaler: TextScaler.linear(scale),
    ),
    child: TickerMode(
      enabled: ticking,
      child: Scaffold(
        backgroundColor: background,
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: width, child: child),
        ),
      ),
    ),
  ),
);

Widget paintRegion(Widget child, {bool pending = true, Object? query}) => Align(
  alignment: Alignment.topLeft,
  child: RepaintBoundary(
    key: capture,
    child: ColoredBox(
      color: background,
      child: SizedBox(
        width: 120,
        height: 50,
        child: Align(
          alignment: Alignment.topLeft,
          child: PendingContent(
            key: region,
            pending: pending,
            query: query,
            child: child,
          ),
        ),
      ),
    ),
  ),
);

Future<List<int>> rgba(
  WidgetTester t, {
  Key frameKey = capture,
  Rect? rgbCrop,
}) async {
  final box = t.renderObject<RenderRepaintBoundary>(find.byKey(frameKey));
  return (await t.runAsync(() async {
    final image = await box.toImage(pixelRatio: 1);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final bytes = data!.buffer.asUint8List();
      if (rgbCrop == null) return bytes.toList();
      return [
        for (var y = rgbCrop.top.ceil(); y < rgbCrop.bottom.floor(); y++)
          for (var x = rgbCrop.left.ceil(); x < rgbCrop.right.floor(); x++)
            ...bytes.sublist(
              (y * image.width + x) * 4,
              (y * image.width + x) * 4 + 3,
            ),
      ];
    } finally {
      image.dispose();
    }
  }))!;
}

List<int> pixel(List<int> bytes, int x, int y) =>
    bytes.sublist((y * 120 + x) * 4, (y * 120 + x) * 4 + 3);

Future<ui.Image> solidImage(WidgetTester t, Color color) async =>
    (await t.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(
        recorder,
      ).drawRect(const Rect.fromLTWH(0, 0, 24, 24), Paint()..color = color);
      final picture = recorder.endRecording();
      final image = await picture.toImage(24, 24);
      picture.dispose();
      return image;
    }))!;

class SecretPlot extends CustomPainter {
  const SecretPlot(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) =>
      canvas.drawRect(Offset.zero & size, Paint()..color = color);
  @override
  bool shouldRepaint(SecretPlot old) => old.color != color;
}

// Optional evidence export; normal test runs perform no filesystem writes.
Future<void> recordFrame(WidgetTester t, String name) async {
  const directory = String.fromEnvironment('TIMING_CAPTURES');
  if (directory.isEmpty) return;
  final box = t.renderObject<RenderRepaintBoundary>(find.byKey(capture));
  await t.runAsync(() async {
    final image = await box.toImage(pixelRatio: 1);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await File(
      '$directory/$name.png',
    ).writeAsBytes(bytes!.buffer.asUint8List());
  });
}

bool spokenAction(WidgetTester t, String label) {
  var found = false;
  void visit(SemanticsNode node) {
    if (node.getSemanticsData().label == label) found = true;
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  visit(t.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!);
  return found;
}

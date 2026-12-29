// A Slow region draws through a layer of its own. A FittedBox above it has to
// know that, or its scale is lost and the figure is painted at full size: at
// large text the Recovery score ran out of its ring.

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/ui2/skeleton/shown.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

void main() {
  testWidgets('a figure shrunk to fit is painted at the size it was given',
      (t) async {
    const at = ValueKey('shot');
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: const Center(
        child: RepaintBoundary(
          key: at,
          child: ColoredBox(
            color: Color(0xFFFFFFFF),
            child: SizedBox.square(
              dimension: 100,
              child: Align(
                alignment: Alignment.topLeft,
                child: SizedBox.square(
                  dimension: 50,
                  child: FittedBox(
                    child: Slow(
                      pending: false,
                      child: ColoredBox(
                        color: Color(0xFFFF0000),
                        child: SizedBox.square(dimension: 200),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ));
    await t.pumpAndSettle();
    final box = t.renderObject<RenderRepaintBoundary>(find.byKey(at));
    final bytes = (await t.runAsync(() async {
      final image = await box.toImage();
      return image.toByteData(format: ui.ImageByteFormat.rawRgba);
    }))!;
    int green(int x, int y) => bytes.getUint8((y * 100 + x) * 4 + 1);
    expect(green(25, 25), 0, reason: 'inside: red');
    expect(green(75, 75), 255, reason: 'outside: still white');
  });
}

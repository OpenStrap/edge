import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const after = ValueKey('parity-after');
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

Widget geometryPage(
  Widget child, {
  bool reduced = false,
  double width = 300,
  double scale = 1,
}) => parityHost(
  Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      child,
      const SizedBox(key: after, height: 10),
    ],
  ),
  reduced: reduced,
  width: width,
  scale: scale,
);

double followingTop(WidgetTester t) => t.getTopLeft(find.byKey(after)).dy;

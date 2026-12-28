// The big live number shrinks at large text instead of being cut to "…".

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

void main() {
  testWidgets('the whole number stays at 2x text in a narrow slot', (t) async {
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Builder(
        builder: (c) => MediaQuery(
          data: MediaQuery.of(c)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: Scaffold(
            body: Center(
              child: SizedBox(
                  width: 200, child: bigNum(P.of(c), '102.5', 'kg')),
            ),
          ),
        ),
      ),
    ));
    expect(t.renderObject<RenderParagraph>(find.text('102.5')).didExceedMaxLines,
        isFalse);
    expect(t.takeException(), isNull);
  });
}

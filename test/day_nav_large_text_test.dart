// The date on the day control has to be readable in full at every text size: a
// date cut off after "28 De" can name the wrong day.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/metric_detail.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _day = '2026-09-30'; // a Wednesday: the longest weekday name

/// The real type. The test font draws every letter a full em wide, which no
/// date would fit.
Future<void> _loadType() async {
  final files = Directory(
    'assets/fonts/Manrope',
  ).listSync().whereType<File>().where((f) => f.path.endsWith('.ttf'));
  for (final family in const ['Manrope', '.SF Pro Text']) {
    final loader = FontLoader(family);
    for (final f in files) {
      loader.addFont(
        f.readAsBytes().then(
          (b) => ByteData.sublistView(Uint8List.fromList(b)),
        ),
      );
    }
    await loader.load();
  }
}

Future<RenderParagraph> _date(WidgetTester t, double scale) async {
  t.view.physicalSize = const Size(320, 640);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.light),
      builder: (c, child) => MediaQuery(
        data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(
        body: ListView(
          padding: const EdgeInsets.all(S.x4),
          children: [
            DayNav(day: _day, days: const ['2026-10-01', _day], onDay: (_) {}),
          ],
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return t.renderObject<RenderParagraph>(
    find.descendant(
      of: find.text(dayNavLabel(_day)),
      matching: find.byType(RichText),
    ),
  );
}

void main() {
  setUpAll(_loadType);

  // 3.1 is the largest size iOS offers. 1.12 and 1.24 are its steps below the
  // app's own large text layout.
  for (final scale in [1.0, 1.12, 1.24, 1.3, 1.35, 2.0, 3.1]) {
    testWidgets('the whole date shows at text size $scale', (t) async {
      final p = await _date(t, scale);
      expect(p.text.toPlainText(), 'Wednesday, 30 September');
      expect(p.didExceedMaxLines, isFalse);
      if (scale == 1.0) {
        // One line.
        expect(p.size.height,
            p.getFullHeightForCaret(const TextPosition(offset: 0)));
      }
      expect(t.takeException(), isNull);
    });
  }
}

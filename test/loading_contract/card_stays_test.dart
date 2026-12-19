import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';

import 'parity_fixture.dart';

const _card = Color(0xff3366aa);

// A card the size of the region with one reading on it. The reading sits
// at (40..64, 12..36); the card's own surface is sampled at (4, 4).
Widget _region(ui.Image image, {required bool pending, bool refreshing = false,
        bool reduced = false}) =>
    parityHost(
      reduced: reduced,
      Align(
        alignment: Alignment.topLeft,
        child: RepaintBoundary(
          key: capture,
          child: ColoredBox(
            color: background,
            child: SizedBox(
              width: 120,
              height: 50,
              child: PendingContent(
                pending: pending,
                refreshing: refreshing,
                query: 'same',
                child: Container(
                  width: 120,
                  height: 50,
                  color: _card,
                  padding: const EdgeInsets.fromLTRB(40, 12, 0, 0),
                  alignment: Alignment.topLeft,
                  child: RawImage(image: image, width: 24, height: 24),
                ),
              ),
            ),
          ),
        ),
      ),
    );

List<int> _rgb(Color c) => [
  (c.r * 255).round(),
  (c.g * 255).round(),
  (c.b * 255).round(),
];

void main() {
  // why: the owner, on the l1 capture: "The content should fade in and out
  // like that, but the card itself should not."
  testWidgets('the card stays solid while its reading fades in', (t) async {
    final green = await solidImage(t, const Color(0xff00ff00));
    addTearDown(green.dispose);
    await t.pumpWidget(_region(green, pending: true));
    await t.pump(const Duration(milliseconds: 200));
    await t.pumpWidget(_region(green, pending: false));
    final reading = <List<int>>[];
    for (var ms = 0; ms <= 540; ms += 20) {
      await t.pump(const Duration(milliseconds: 20));
      final frame = await rgba(t);
      expect(pixel(frame, 4, 4), _rgb(_card), reason: 'card at $ms ms');
      reading.add(pixel(frame, 52, 24));
    }
    // The reading itself did fade in over the card, not over the background.
    expect(reading.last, [0, 255, 0]);
    final mid = reading.firstWhere((p) => p[1] > 60 && p[1] < 200);
    expect(mid[2], greaterThan(40), reason: 'blends with the card, not the page');
  });

  testWidgets('the card stays solid while its old reading fades out',
      (t) async {
    final red = await solidImage(t, const Color(0xffff0000));
    addTearDown(red.dispose);
    await t.pumpWidget(_region(red, pending: false));
    await t.pumpWidget(_region(red, pending: true, refreshing: true));
    var faded = false;
    for (var ms = 0; ms <= 500; ms += 20) {
      await t.pump(const Duration(milliseconds: 20));
      final frame = await rgba(t);
      expect(pixel(frame, 4, 4), _rgb(_card), reason: 'card at $ms ms');
      final p = pixel(frame, 52, 24);
      faded |= p[0] > 70 && p[0] < 230;
    }
    expect(faded, isTrue, reason: 'the old reading did fade');
  });

  testWidgets('reduced motion still swaps the reading without a fade',
      (t) async {
    final green = await solidImage(t, const Color(0xff00ff00));
    addTearDown(green.dispose);
    Widget host(bool pending) =>
        _region(green, pending: pending, reduced: true);
    await t.pumpWidget(host(true));
    await t.pump(const Duration(milliseconds: 200));
    await t.pumpWidget(host(false));
    await t.pump();
    final frame = await rgba(t);
    expect(pixel(frame, 4, 4), _rgb(_card));
    expect(pixel(frame, 52, 24), [0, 255, 0]);
  });
}

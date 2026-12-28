// Films a held read one 20 ms frame at a time and says which placeholder each
// frame shows, and whether the card under it stayed solid.
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:openstrap_edge/ui2/skeleton/load_memory.dart';
import 'package:openstrap_edge/ui2/skeleton/shown.dart';

class PlaceholderFrame {
  PlaceholderFrame(this.ms, this.kind, this.cards, this.cardSolid);
  final int ms;

  /// `stand-in` (a lone "—" box, with or without text bars below it),
  /// `card-shaped`, `other-pending` or `content`.
  final String kind;
  final int cards;

  /// The first card's surface, 3 px inside its left edge, is the settled
  /// card colour. True when no card is mounted to sample.
  final bool cardSolid;

  @override
  String toString() => '$ms ms $kind cards=$cards solid=$cardSolid';
}

Future<int> _px(WidgetTester t, Offset p) async {
  final b = t.renderObject<RenderRepaintBoundary>(
      find.byKey(const ValueKey('loading-tab-capture')));
  final img = (await t.runAsync(() => b.toImage(pixelRatio: 1)))!;
  try {
    final bytes = (await t.runAsync(
        () => img.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    final i = ((p.dy.round() * img.width) + p.dx.round()) * 4;
    return (bytes.getUint8(i) << 16) |
        (bytes.getUint8(i + 1) << 8) |
        bytes.getUint8(i + 2);
  } finally {
    img.dispose();
  }
}

// A region by its memory id, or by the section detailRegion remembers it
// under ('read:<section>').
Finder _region(String memoryId) => find.byWidgetPredicate((w) =>
    w is RememberedLayout && (w.id == memoryId || w.id == 'read:$memoryId'));

Finder _cards(String memoryId) =>
    find.descendant(of: _region(memoryId), matching: find.byType(Surface));

/// Where to sample a card's own surface: 3 px inside its left edge.
Offset _surfacePoint(Rect card) => Offset(card.left + 3, card.center.dy);

/// The settled card colour under [memoryId], once a value is on screen.
Future<int> settledCardColour(WidgetTester t, String memoryId) =>
    _px(t, _surfacePoint(t.getRect(_cards(memoryId).first)));

Future<PlaceholderFrame> classifyFrame(
    WidgetTester t, int ms, String memoryId, int? cardColour) async {
  final region = _region(memoryId);
  if (region.evaluate().isEmpty) {
    return PlaceholderFrame(ms, 'no-region', 0, true);
  }
  final pending = t.widget<RememberedLayout>(region.first).pending;
  final standIn = find
      .descendant(
          of: region.first,
          matching: find.byWidgetPredicate(
              (w) => w is Figure && w.text == Figure.absent))
      .evaluate()
      .isNotEmpty;
  final cards = _cards(memoryId).evaluate().length;
  var solid = true;
  if (cardColour != null && cards > 0) {
    solid = await _px(t, _surfacePoint(t.getRect(_cards(memoryId).first))) ==
        cardColour;
  }
  final kind = !pending
      ? 'content'
      : standIn
          ? 'stand-in'
          : (cards > 0 ? 'card-shaped' : 'other-pending');
  return PlaceholderFrame(ms, kind, cards, solid);
}

/// Starts a held read, films 0..1200 ms and releases the read at 600 ms.
Future<List<PlaceholderFrame>> filmHeldRead(
  WidgetTester t,
  String memoryId,
  int cardColour, {
  required void Function() start,
  required void Function() release,
  void Function(int ms)? whileHeld,
}) async {
  final frames = <PlaceholderFrame>[];
  start();
  await t.pump();
  for (var ms = 0; ms <= 1200; ms += 20) {
    if (ms > 0) await t.pump(const Duration(milliseconds: 20));
    if (ms == 600) {
      release();
      await t.pump();
    }
    if (ms < 600) whileHeld?.call(ms);
    frames.add(await classifyFrame(t, ms, memoryId, cardColour));
  }
  return frames;
}

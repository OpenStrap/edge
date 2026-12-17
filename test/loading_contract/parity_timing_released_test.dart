import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'parity_fixture.dart';

void main() {
  // why: repeated effective query changes each invalidate the previous ink deadline.
  // proves: CLAIM(pending-query-delay)
  // catches: M-T04
  // reaches: the third pending identity begins one millisecond before its predecessor's deadline.
  testWidgets('private timing variation 1', (t) async {
    final image = await solidImage(t, Colors.red);
    addTearDown(image.dispose);
    Widget page(String query) => parityHost(
      paintRegion(RawImage(image: image, width: 24, height: 24), query: query),
    );
    await t.pumpWidget(page('A'));
    await t.pump(const Duration(milliseconds: 199));
    await t.pumpWidget(page('B'));
    await t.pump(const Duration(milliseconds: 199));
    await t.pumpWidget(page('C'));
    await t.pump(const Duration(milliseconds: 199));
    final before = pixel(await rgba(t), 12, 12);
    // Dispatch the ink-deadline frame before sampling the animation125ms later.
    // Total virtual elapsed remains325ms; a single126ms pump would start
    // Flutter's first ticker frame at the endpoint instead of the deadline.
    await t.pump(const Duration(milliseconds: 1));
    await t.pump(const Duration(milliseconds: 125));
    final ink = pixel(await rgba(t), 12, 12);
    expect(before[0], inInclusiveRange(34, 44));
    expect(ink[0], greaterThan(20));
  });
  // why: accessibility changes do not restart or bypass the logical deadline.
  // proves: CLAIM(pending-reduced-delay)
  // catches: M-T07
  // reaches: reduced motion becomes active100ms into an existing pending interval.
  testWidgets('private timing variation 2', (t) async {
    final image = await solidImage(t, Colors.red);
    addTearDown(image.dispose);
    Widget page(bool reduced) => parityHost(
      paintRegion(RawImage(image: image, width: 24, height: 24)),
      reduced: reduced,
    );
    await t.pumpWidget(page(false));
    await t.pump(const Duration(milliseconds: 100));
    await t.pumpWidget(page(true));
    await t.pump(const Duration(milliseconds: 99));
    final before = pixel(await rgba(t), 12, 12);
    await t.pump(const Duration(milliseconds: 1));
    final ink = pixel(await rgba(t), 12, 12);
    expect(before[0], inInclusiveRange(34, 44));
    expect(ink, [44, 47, 52]);
    expect(t.binding.transientCallbackCount, 0);
  });
}

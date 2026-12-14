import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'parity_geometry_fixture.dart';

void main() {
  // why: quarter-duration shrink discriminates cubic from symmetric or linear easing.
  // proves: CLAIM(pending-height-curve)
  // catches: M-G01
  // reaches:240->80 is sampled50ms into200ms.
  testWidgets('private geometry variation 1', (t) async {
    Widget page(double h) => geometryPage(
      PendingContent(pending: false, child: SizedBox(height: h)),
    );
    await t.pumpWidget(page(240));
    await t.pumpWidget(page(80));
    await t.pump(const Duration(milliseconds: 50));
    // Independent Bezier inverse at .25=.600300053202.
    expect(followingTop(t), closeTo(143.9519915, .25));
    await t.pump(const Duration(milliseconds: 150));
    expect(followingTop(t), 80);
  });
  // why: a fixed sibling dominates Row until the actual moving height crosses it.
  // proves: CLAIM(pending-height-contribution)
  // catches: M-G04
  // reaches: shrinking Row240->40 crosses its120dp static sibling during the interval.
  testWidgets('private geometry variation 2', (t) async {
    Widget page(double h) => geometryPage(
      PendingContent(
        pending: false,
        child: Row(
          children: [
            PendingContent(
              pending: false,
              child: SizedBox(width: 100, height: h),
            ),
            const SizedBox(width: 10, height: 100),
          ],
        ),
      ),
    );
    await t.pumpWidget(page(240));
    await t.pumpWidget(page(40));
    final start = followingTop(t);
    await t.pump(const Duration(milliseconds: 50));
    final quarter = followingTop(t);
    await t.pump(const Duration(milliseconds: 150));
    expect(start, 240);
    expect(quarter, closeTo(119.9399894, .25));
    expect(followingTop(t), 100);
  });
}

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/skeleton/settling_height.dart';
import 'parity_geometry_fixture.dart';

Widget _box(double height, {Key? key, bool pending = false, Widget? child}) =>
    PendingContent(
      key: key ?? region,
      pending: pending,
      child: SizedBox(width: 100, height: height, child: child),
    );

void main() {
  // why: size interpolation must be real layout, with natural24dp contents and following siblings.
  // proves: CLAIM(pending-height-curve)
  // catches: M-201 jump-or-linear-height
  // reaches: rendered100 ->180 ->60 sampled at0/100/200ms, not a controller value.
  testWidgets('growth and shrink settle over200ms easeOutCubic', (t) async {
    const marker = ValueKey('natural-content-marker');
    Widget page(double height) => geometryPage(
      _box(
        height,
        child: const Align(
          alignment: Alignment.topLeft,
          child: SizedBox(key: marker, width: 24, height: 24),
        ),
      ),
    );
    await t.pumpWidget(page(100));
    expect(followingTop(t), 100);
    final actual = <double>[];
    for (final target in [180.0, 60.0]) {
      await t.pumpWidget(page(target));
      actual.add(followingTop(t));
      await t.pump(const Duration(milliseconds: 100));
      actual.add(followingTop(t));
      final content = t.renderObject<RenderBox>(find.byKey(marker));
      expect(content.size, const Size(24, 24));
      final origin = content.localToGlobal(Offset.zero);
      final horizontal = content.localToGlobal(const Offset(24, 0)) - origin;
      final vertical = content.localToGlobal(const Offset(0, 24)) - origin;
      expect(horizontal.dx, closeTo(24, .000001));
      expect(horizontal.dy, closeTo(0, .000001));
      expect(vertical.dx, closeTo(0, .000001));
      expect(vertical.dy, closeTo(24, .000001));
      // The clip consumed by semantics/visibility must match actual painting.
      final boundary = t.renderObject<RenderProxyBox>(
        find.byType(SettlingHeight).first,
      );
      final clip = boundary.describeApproximatePaintClip(boundary.child!);
      expect(clip?.top, target == 180 ? 0 : isNull);
      expect(clip?.left, target == 180 ? 0 : isNull);
      expect(clip?.width, target == 180 ? 100 : isNull);
      expect(clip?.height, target == 180 ? closeTo(170.0075293, .25) : isNull);

      await t.pump(const Duration(milliseconds: 100));
      actual.add(followingTop(t));
    }
    // Flutter easeOutCubic is Bezier(.215,.61,.355,1). Independent inversion at .5
    // gives .875094116257; these literals do not call the production curve.
    expectHeights(actual, [100, 170.0075293, 180, 180, 74.9887060, 60]);
  });

  // why: retargeting must begin from the painted height, never the previous endpoint.
  // proves: CLAIM(pending-height-retarget)
  // catches: M-G02 retarget-from-old-natural-target
  // reaches:100->180 reaches170 at100ms then retargets60 at that exact frame.
  testWidgets('mid-tween retarget is continuous', (t) async {
    await t.pumpWidget(geometryPage(_box(100)));
    await t.pumpWidget(geometryPage(_box(180)));
    await t.pump(const Duration(milliseconds: 100));
    final middle = followingTop(t);
    await t.pumpWidget(geometryPage(_box(60)));
    final retarget = followingTop(t);
    await t.pump(const Duration(milliseconds: 100));
    final half = followingTop(t);
    await t.pump(const Duration(milliseconds: 100));
    expectHeights(
      [middle, retarget, half, followingTop(t)],
      [170.0075293, 170.0075293, 73.7405877, 60],
    );
  });

  // why: no placeholder flash does not mean no reserved-height correction.
  // proves: CLAIM(pending-fast-height)
  // catches: M-G03 only-settle-height-after-ink-visible
  // reaches: pending100 settles to180 at150ms, before200ms ink deadline.
  testWidgets('fast completion still settles height', (t) async {
    await t.pumpWidget(geometryPage(_box(100, pending: true)));
    await t.pump(const Duration(milliseconds: 150));
    await t.pumpWidget(geometryPage(_box(180)));
    final start = followingTop(t);
    await t.pump(const Duration(milliseconds: 100));
    final middle = followingTop(t);
    await t.pump(const Duration(milliseconds: 100));
    expectHeights([start, middle, followingTop(t)], [100, 170.0075293, 180]);
  });

  // why: nested contributions sum in Column, max in Row/Stack; tight and positioned do not contribute.
  // proves: CLAIM(pending-height-contribution)
  // catches: M-G04 sum-every-child-or-double-tween-ancestor
  // reaches: same80->180 child is composed through five actual Flutter layout policies.
  testWidgets('nested layout obeys sum max and constraint boundaries', (
    t,
  ) async {
    final actual = <List<double>>[];
    for (final kind in ['column', 'row', 'stack', 'tight', 'positioned']) {
      Widget page(double height) {
        final moving = _box(height, key: ValueKey('moving-$kind'));
        final Widget layout;
        switch (kind) {
          case 'column':
            layout = Column(
              mainAxisSize: MainAxisSize.min,
              children: [moving, const SizedBox(height: 20)],
            );
          case 'row':
            layout = Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                moving,
                Expanded(
                  child: LayoutBuilder(
                    builder: (_, _) => const SizedBox(height: 120),
                  ),
                ),
              ],
            );
          case 'stack':
            layout = Stack(
              children: [
                moving,
                const SizedBox(width: 10, height: 120),
                const Positioned(
                  top: 0,
                  child: SizedBox(width: 10, height: 400),
                ),
              ],
            );
          case 'tight':
            layout = SizedBox(height: 140, child: moving);
          default:
            layout = Stack(
              children: [
                const SizedBox(width: 100, height: 120),
                Positioned(top: 0, child: moving),
              ],
            );
        }
        return geometryPage(
          PendingContent(
            key: ValueKey('outer-$kind'),
            pending: false,
            child: layout,
          ),
        );
      }

      await t.pumpWidget(page(80));
      await t.pumpWidget(page(180));
      final start = followingTop(t);
      await t.pump(const Duration(milliseconds: 100));
      final middle = followingTop(t);
      await t.pump(const Duration(milliseconds: 100));
      actual.add([start, middle, followingTop(t)]);
      await t.pumpWidget(const SizedBox());
    }
    expectHeights(actual.expand((row) => row).toList(), [
      100, 187.5094116, 200, // child80->180 at100ms=167.5 plus20
      120, 167.5094116, 180, // max(moving,120), not sum
      120, 167.5094116, 180,
      140, 140, 140, // tight140 is authoritative
      120, 120, 120, // positioned400/180 never affects Stack height
    ]);
  });

  // why: nested motion must not freeze a separate parent's own size change or tween it twice.
  // proves: CLAIM(pending-height-independent)
  // catches: M-G05 suppress-parent-delta-when-child-animates
  // reaches: nested80+20 ->180+120 then shrink to80+20, following row tracks actual combined layout.
  testWidgets('independent sibling delta remains authoritative', (t) async {
    Widget page(double inner, double sibling) => geometryPage(
      PendingContent(
        pending: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _box(inner, key: const ValueKey('inner')),
            SizedBox(height: sibling),
          ],
        ),
      ),
    );
    await t.pumpWidget(page(80, 20));
    final actual = <double>[];
    for (final sizes in [(180.0, 120.0), (80.0, 20.0)]) {
      await t.pumpWidget(page(sizes.$1, sizes.$2));
      actual.add(followingTop(t));
      await t.pump(const Duration(milliseconds: 100));
      actual.add(followingTop(t));
      await t.pump(const Duration(milliseconds: 100));
      actual.add(followingTop(t));
    }
    expectHeights(actual, [100, 275.0188233, 300, 300, 124.9811767, 100]);
  });

  // why: contribution routes must follow GlobalKey reparenting and new width/scale, not stale geometry.
  // proves: CLAIM(pending-height-topology)
  // catches: M-G06 cached-old-ancestry-or-width-scale-height
  // reaches: one mounted owner moves Column->Stack mid-growth, then width/scale changes natural height.
  testWidgets('reparent width scale and disposal release old layout state', (
    t,
  ) async {
    final key = GlobalKey();
    Widget page(
      bool stack,
      double height, {
      double width = 300,
      double scale = 1,
    }) {
      final body = PendingContent(
        key: key,
        pending: false,
        child: LayoutBuilder(
          builder: (context, constraints) => SizedBox(
            width: constraints.maxWidth,
            height:
                height * MediaQuery.textScalerOf(context).scale(1) +
                (300 - constraints.maxWidth),
          ),
        ),
      );
      return geometryPage(
        PendingContent(
          pending: false,
          child: stack
              ? Stack(
                  children: [
                    body,
                    const Positioned(top: 0, child: SizedBox(height: 500)),
                  ],
                )
              : Column(mainAxisSize: MainAxisSize.min, children: [body]),
        ),
        width: width,
        scale: scale,
      );
    }

    await t.pumpWidget(page(false, 80));
    await t.pumpWidget(page(false, 180));
    await t.pump(const Duration(milliseconds: 100));
    final before = followingTop(t);
    await t.pumpWidget(page(true, 180));
    final moved = followingTop(t);
    await t.pump(const Duration(milliseconds: 200));
    final settled = followingTop(t);
    await t.pumpWidget(page(true, 180, width: 240, scale: 1.5));
    await t.pump(const Duration(milliseconds: 200));
    final changed = followingTop(t);
    await t.pumpWidget(page(false, 60, width: 240, scale: 1.5));
    await t.pump(const Duration(milliseconds: 200));
    final returned = followingTop(t);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(milliseconds: 300));
    expectHeights(
      [before, moved, settled, changed, returned],
      [167.5094116, 167.5094116, 180, 330, 150],
    );
    expect(t.binding.transientCallbackCount, 0);
    await t.pumpWidget(page(false, 40));
    expect(
      followingTop(t),
      40,
      reason: 'fresh mount must not restore disposed geometry',
    );
  });

  // why: caller constraints and accessibility suppression are pre-existing green controls.
  // Mid-tween mode changes must also retain nested routes and authored control state.
  // proves: CLAIM(pending-height-native-controls)
  // catches: M-G07 animate-reduced-or-override-tight-constraint
  // reaches: reduced80->180 settles immediately; parent fixes height140 during child growth.
  testWidgets('control reduced and tightly constrained layouts stay natural', (
    t,
  ) async {
    await t.pumpWidget(geometryPage(_box(80), reduced: true));
    await t.pumpWidget(geometryPage(_box(180), reduced: true));
    expect(followingTop(t), 180);
    await t.pumpWidget(geometryPage(SizedBox(height: 140, child: _box(80))));
    await t.pumpWidget(geometryPage(SizedBox(height: 140, child: _box(180))));
    expect(followingTop(t), 140);
    await t.pumpWidget(const SizedBox());

    Widget nested(double height, bool reduced) => geometryPage(
      PendingContent(
        pending: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(height: 40, child: TextFormField(initialValue: 'draft')),
            _box(height, key: const ValueKey('mode-inner')),
            const SizedBox(height: 20),
          ],
        ),
      ),
      reduced: reduced,
    );
    await t.pumpWidget(nested(80, false));
    final retained = t.state(find.byType(TextFormField));
    await t.enterText(find.byType(TextFormField), 'retained draft');
    await t.pumpWidget(nested(180, false));
    await t.pump(const Duration(milliseconds: 100));
    expect(followingTop(t), closeTo(227.5094116, .25));
    await t.pumpWidget(nested(180, true));
    expect(followingTop(t), 240);
    expect(t.state(find.byType(TextFormField)), same(retained));
    expect(find.text('retained draft'), findsOneWidget);
    await t.pumpWidget(nested(60, true));
    expect(followingTop(t), 120);
    await t.pumpWidget(nested(60, false));
    expect(followingTop(t), 120);
    expect(t.state(find.byType(TextFormField)), same(retained));
    expect(find.text('retained draft'), findsOneWidget);
    await t.pumpWidget(nested(180, false));
    expect(followingTop(t), 120);
    await t.pump(const Duration(milliseconds: 100));
    expect(followingTop(t), closeTo(225.0112939, .25));
    await t.pump(const Duration(milliseconds: 200));
    expect(followingTop(t), 240);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(milliseconds: 300));
    expect(t.binding.transientCallbackCount, 0);
  });
}

// The pinned Flutter Cubic inverse-x solver stops within .001. At these sampled
// points its resulting layout uncertainty is below .25dp for the largest200dp delta.
void expectHeights(List<double> actual, List<num> expected) {
  expect(actual.length, expected.length);
  for (var i = 0; i < expected.length; i++) {
    expect(actual[i], closeTo(expected[i], .25), reason: 'layout sample $i');
  }
}

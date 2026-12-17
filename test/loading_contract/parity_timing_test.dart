import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'parity_fixture.dart';

class _ReadContent implements AsyncSectionContent<String> {
  const _ReadContent({this.reading});
  final Widget? reading;
  @override
  Widget loaded(BuildContext context, String value) => reading ?? Text(value);
  @override
  Widget pending(BuildContext context) => const Text('888');
  @override
  Widget empty(BuildContext context) => const Text('Empty');
  @override
  Widget failed(BuildContext context) => const Text('Failed');
}

void main() {
  // why: immediate ink cannot defer privacy; images, painters, glyphs and icons all carry values.
  // proves: CLAIM(pending-immediate-secrecy)
  // catches: M-T01 delay-the-mask-instead-of-ink
  // reaches: the settled red and green images differ before both enter their first pending frame.
  testWidgets('all value leaves hide on the first pending frame', (t) async {
    final red = await solidImage(t, Colors.red);
    final green = await solidImage(t, Colors.green);
    addTearDown(red.dispose);
    addTearDown(green.dispose);
    final settled = <List<int>>[], masked = <List<int>>[];
    final semantics = t.ensureSemantics();
    try {
      var taps = 0;
      for (final secret in [false, true]) {
        final leaf = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            RawImage(image: secret ? green : red, width: 24, height: 24),
            CustomPaint(
              size: const Size(24, 24),
              painter: SecretPlot(secret ? Colors.green : Colors.red),
            ),
            Text(secret ? '8' : '1'),
            Icon(secret ? Icons.add : Icons.remove, size: 16),
          ],
        );
        Widget page(bool pending) => parityHost(
          paintRegion(
            GestureDetector(
              onTap: () => taps++,
              child: Semantics(label: 'secret', child: leaf),
            ),
            pending: pending,
          ),
        );
        await t.pumpWidget(page(false));
        settled.add(await rgba(t));
        await t.tap(find.byType(GestureDetector).last);
        await t.pumpWidget(page(true));
        masked.add(await rgba(t));
        expect(find.bySemanticsLabel('secret'), findsNothing);
        await t.tap(find.byType(GestureDetector).last, warnIfMissed: false);
        await t.pumpWidget(const SizedBox());
      }
      expect(
        taps,
        2,
        reason: 'settled positive controls activate; pending cannot',
      );
      expect(pixel(settled[0], 12, 12), [244, 67, 54]);
      expect(pixel(settled[1], 12, 12), [76, 175, 80]);
      expect(listEquals(settled[0], settled[1]), isFalse);
      expect(listEquals(masked[0], masked[1]), isTrue);
      // Immediate ink replaces values on the first frame, including the image footprint.
      expect(pixel(masked[0], 12, 12)[0], inInclusiveRange(34, 44));
    } finally {
      semantics.dispose();
    }
  });

  // why: initial ink has no debounce, but real values must respect minimum visible time.
  testWidgets(
    'initial ink is immediate and held until 200ms before value fade',
    (t) async {
    // catches: M-T02 initial-delay; M-T03 early-reveal [patch: tool/loading_contract/faults/minimum-ink-hold.patch]
      final image = await solidImage(t, const Color(0xffff0000));
      addTearDown(image.dispose);
      Widget page(bool pending) => parityHost(
        paintRegion(
          RawImage(image: image, width: 24, height: 24),
          pending: pending,
        ),
      );
      await t.pumpWidget(page(true));
      await recordFrame(t, 'initial-first-ink');
      expect(pixel(await rgba(t), 12, 12)[0], inInclusiveRange(34, 44));
      await t.pump(const Duration(milliseconds: 80));
      await t.pumpWidget(page(false));
      await t.pump(const Duration(milliseconds: 119));
      expect(pixel(await rgba(t), 12, 12)[0], inInclusiveRange(34, 44));
      await t.pump(const Duration(milliseconds: 1));
      expect(pixel(await rgba(t), 12, 12)[0], inInclusiveRange(34, 44));
      await t.pump(const Duration(milliseconds: 125));
      expect(pixel(await rgba(t), 12, 12)[0], inInclusiveRange(22, 28));
      await t.pump(const Duration(milliseconds: 125));
      expect(pixel(await rgba(t), 12, 12), [11, 16, 23]);
      await t.pump(const Duration(milliseconds: 50));
      final fifth = pixel(await rgba(t), 12, 12);
      expect(fifth[0], closeTo(60, 1));
      expect(fifth[1], closeTo(13, 1));
      expect(fifth[2], closeTo(18, 1));
      await t.pump(const Duration(milliseconds: 75));
      final half = pixel(await rgba(t), 12, 12);
      expect(half[0], closeTo(133, 1));
      expect(half[1], closeTo(8, 1));
      await t.pump(const Duration(milliseconds: 125));
      expect(pixel(await rgba(t), 12, 12), [255, 0, 0]);
      await t.pumpWidget(const SizedBox());
      await _reducedBoundary(t);
      await t.pumpWidget(const SizedBox());
      Widget nested(bool pending) => parityHost(
        paintRegion(
          PendingContent(
            pending: pending,
            child: RawImage(image: image, width: 24, height: 24),
          ),
          pending: pending,
        ),
      );
      await t.pumpWidget(nested(true));
      await t.pump(const Duration(milliseconds: 200));
      await t.pumpWidget(nested(false));
      await t.pump(const Duration(milliseconds: 250));
      await t.pump(const Duration(milliseconds: 125));
      expect(
        pixel(await rgba(t), 12, 12)[0],
        closeTo(133, 1),
        reason: 'one directional fade, not two multiplied opacity masks',
      );
    },
  );

  // why: replacing the result during fade-out must not paint new data as old.
  // catches: M-T10 mutable-old-child; M-T11 ink-on-fast-refresh
  testWidgets(
    'warm refresh under 250ms fades immutable old then new without ink',
    (t) async {
      final red = await solidImage(t, const Color(0xffff0000));
      final green = await solidImage(t, const Color(0xff00ff00));
      addTearDown(red.dispose);
      addTearDown(green.dispose);
      for (final arrival in [80, 180, 220]) {
        final identity = GlobalKey();
        Widget page(bool pending, bool latest) => parityHost(
          paintRegion(
            AsyncSection<String>(
              pending: pending,
              value: latest ? 'new' : 'old',
              query: 'same',
              valueQuery: 'same',
              content: _ReadContent(
                reading: RawImage(
                  key: identity,
                  image: latest ? green : red,
                  width: 24,
                  height: 24,
                ),
              ),
            ),
            pending: false,
          ),
        );
        await t.pumpWidget(page(false, false));
        expect(pixel(await rgba(t), 12, 12), [255, 0, 0]);
        await t.pumpWidget(page(true, false));
        await recordFrame(t, 'refresh-$arrival-start-fade');
        final dim = pixel(await rgba(t), 12, 12);
        expect(dim, [255, 0, 0]);
        await t.pump(Duration(milliseconds: arrival));
        await t.pumpWidget(page(false, true));
        await recordFrame(t, 'refresh-$arrival-old-after-result');
        expect(find.byKey(identity), findsOneWidget);
        final outgoing = await rgba(t);
        final old = pixel(outgoing, 12, 12);
        expect(
          pixel(outgoing, 12, 4),
          pixel(outgoing, 12, 20),
          reason: 'outgoing opacity stays uniform across the old reading',
        );
        expect(old[0], closeTo(11 + 244 * (1 - arrival / 250), 1));
        expect(old[1], closeTo(16 * arrival / 250, 1));
        await t.pump(Duration(milliseconds: 249 - arrival));
        final lastOld = pixel(await rgba(t), 12, 12);
        expect(lastOld[0], closeTo(12, 1));
        expect(lastOld[1], closeTo(16, 1));
        await t.pump(const Duration(milliseconds: 1));
        expect(pixel(await rgba(t), 12, 12), [11, 16, 23]);
        await t.pump(const Duration(milliseconds: 125));
        await recordFrame(t, 'refresh-$arrival-new-half-fade');
        final half = pixel(await rgba(t), 12, 12);
        // Byte alpha quantization contributes at most one channel unit.
        for (var i = 0; i < 3; i++) {
          expect(half[i], closeTo([6, 135, 12][i], 1));
        }
        await t.pump(const Duration(milliseconds: 125));
        expect(pixel(await rgba(t), 12, 12), [0, 255, 0]);
        await t.pumpWidget(const SizedBox());
      }
    },
  );

  // why: readiness can complete while visible ink still owes minimum display time.
  // catches: M-T12 refresh-hold-from-request-start
  testWidgets(
    '270ms refresh holds ink then fades it out before releasing actions',
    (t) async {
      final semantics = t.ensureSemantics();
      final image = await solidImage(t, const Color(0xffff0000));
      addTearDown(image.dispose);
      var taps = 0;
      Widget page(bool pending) => parityHost(
        paintRegion(
          AsyncSection<String>(
            pending: pending,
            value: 'known',
            query: 'same',
            valueQuery: 'same',
            content: _ReadContent(
              reading: GestureDetector(
                onTap: () => taps++,
                child: Semantics(
                  label: 'reading',
                  child: RawImage(image: image, width: 24, height: 24),
                ),
              ),
            ),
          ),
          pending: false,
        ),
      );
      try {
        await t.pumpWidget(page(false));
        await t.tap(find.byType(GestureDetector).last);
        expect(find.bySemanticsLabel('reading'), findsOneWidget);
        await t.pumpWidget(page(true));
        await t.pump(const Duration(milliseconds: 250));
        expect(pixel(await rgba(t), 12, 12), [11, 16, 23]);
        await recordFrame(t, 'refresh-250-ink-entry');
        await t.pump(const Duration(milliseconds: 20));
        await t.pumpWidget(page(false));
        await t.pump(const Duration(milliseconds: 179));
        await recordFrame(t, 'refresh-449-held-ink');
        expect(pixel(await rgba(t), 12, 12)[0], inInclusiveRange(29, 38));
        expect(find.bySemanticsLabel('reading'), findsNothing);
        expect(find.bySemanticsLabel('Loading'), findsOneWidget);
        await t.tap(find.byType(GestureDetector).last, warnIfMissed: false);
        expect(taps, 1);
        await t.pump(const Duration(milliseconds: 1));
        await t.pump(const Duration(milliseconds: 250));
        expect(pixel(await rgba(t), 12, 12), [11, 16, 23]);
        await t.pump(const Duration(milliseconds: 250));
        expect(pixel(await rgba(t), 12, 12), [255, 0, 0]);
        expect(find.bySemanticsLabel('reading'), findsOneWidget);
        await t.tap(find.byType(GestureDetector).last);
        expect(taps, 2);
      } finally {
        semantics.dispose();
      }
      await t.pumpWidget(const SizedBox());
      await _refreshEdges(t);
    },
  );

  // why: AsyncSection owns effective identity; child rebuilds cannot postpone ink indefinitely.
  // proves: CLAIM(pending-query-delay)
  // catches: M-104 restart-on-build-or-ignore-effective-query
  // reaches: pendingA150 -> pendingB60 -> sameB rebuild -> B199/B200/B325.
  testWidgets(
    'effective query immediately replaces ink and same query preserves it',
    (t) async {
      Widget page(String query) => parityHost(
        RepaintBoundary(
          key: capture,
          child: const ColoredBox(
            color: background,
            child: SizedBox(width: 120, height: 50),
          ),
        ),
      );
      Widget section(String query) => parityHost(
        RepaintBoundary(
          key: capture,
          child: ColoredBox(
            color: background,
            child: SizedBox(
              width: 120,
              height: 50,
              child: AsyncSection<String>(
                pending: true,
                value: null,
                query: query,
                valueQuery: query,
                content: const _ReadContent(),
              ),
            ),
          ),
        ),
      );
      await t.pumpWidget(page('blank'));
      final blank = await rgba(t);
      await t.pumpWidget(section('A'));
      await t.pump(const Duration(milliseconds: 150));
      await t.pumpWidget(section('B'));
      await t.pump(const Duration(milliseconds: 60));
      final b60 = await rgba(t);
      await t.pumpWidget(section('B'));
      await t.pump(const Duration(milliseconds: 139));
      final b199 = await rgba(t);
      await t.pump(const Duration(milliseconds: 1));
      final b200 = await rgba(t);
      await t.pump(const Duration(milliseconds: 125));
      final b325 = await rgba(t);
      expect(
        [
          listEquals(b60, blank),
          listEquals(b199, blank),
          listEquals(b200, blank),
        ],
        [false, false, false],
      );
      expect(
        listEquals(b325, blank),
        isFalse,
        reason:
            'new-query ink is immediate and same-query rebuild cannot remove it',
      );
    },
  );

  // why: cancelled/replaced regions must release timers, not resurrect ink in another subtree.
  // proves: CLAIM(pending-cancel-dispose)
  // catches: M-T05 uncancelled-timer-or-pulse-subscription
  // reaches: pending -> settle -> pending -> unmount all occur before the old delay expires.
  testWidgets('cancellation and disposal invalidate pending work', (t) async {
    final semantics = t.ensureSemantics();
    try {
      await t.pumpWidget(parityHost(paintRegion(const Text('888'))));
      await t.pump(const Duration(milliseconds: 150));
      await t.pumpWidget(
        parityHost(paintRegion(const Text('new'), pending: false)),
      );
      await t.pump(const Duration(milliseconds: 300));
      expect(find.bySemanticsLabel('new'), findsOneWidget);
      await t.pumpWidget(parityHost(paintRegion(const Text('888'))));
      await t.pump(const Duration(milliseconds: 100));
      await t.pumpWidget(
        parityHost(paintRegion(const SizedBox(), pending: false)),
      );
      await t.pump(const Duration(milliseconds: 500));
      final cancelled = await rgba(t);
      expect(
        cancelled,
        List.generate(120 * 50 * 4, (i) => [11, 16, 23, 255][i % 4]),
      );
      await t.pumpWidget(parityHost(paintRegion(const Text('888'))));
      await t.pump(const Duration(milliseconds: 100));
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
      expect(t.binding.transientCallbackCount, 0);
      expect(t.binding.hasScheduledFrame, isFalse);
    } finally {
      semantics.dispose();
    }
  });

  // why: attached is not visible; pulse clocks must stop on real viewport exit too.
  // proves: CLAIM(pending-pulse-eligibility)
  // catches: M-T06 static-or-attached-only-pulse
  // reaches: visible pending ink -> viewport exit -> return -> TickerMode off -> reduced motion.
  testWidgets('2200ms value pulse runs only while eligible', (t) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    Widget page({bool reduced = false, bool ticking = true}) => parityHost(
      SizedBox(
        height: 100,
        child: SingleChildScrollView(
          controller: controller,
          child: Column(
            children: [
              paintRegion(const Text('888')),
              const SizedBox(height: 1000),
            ],
          ),
        ),
      ),
      reduced: reduced,
      ticking: ticking,
    );
    await t.pumpWidget(page());
    await t.pump(const Duration(milliseconds: 450));
    await t.pump(const Duration(milliseconds: 2200));
    final start = await rgba(t);
    await t.pump(const Duration(milliseconds: 1100));
    final opposite = await rgba(t);
    await t.pump(const Duration(milliseconds: 1100));
    final cycle = await rgba(t);
    expect(
      listEquals(start, opposite),
      isFalse,
      reason: 'visible ink is the positive motion control',
    );
    expect(
      listEquals(start, cycle),
      isTrue,
      reason: 'one full2200ms triangle returns to the same brightness',
    );
    expect(t.binding.transientCallbackCount, greaterThan(0));
    final peaks = <int>[];
    for (var frame = 0; frame < 9; frame++) {
      final bytes = await rgba(t);
      peaks.add(
        [
          for (var i = 0; i < bytes.length; i += 4) bytes[i],
        ].reduce((a, b) => a > b ? a : b),
      );
      await t.pump(const Duration(milliseconds: 275));
    }
    // Eight samples across a2200ms triangle get within .0275 of each endpoint.
    // Pigment red44 therefore reaches <=36 and >=43, never outside34..44.
    expect(peaks, everyElement(inInclusiveRange(34, 44)));
    expect(peaks.reduce((a, b) => a < b ? a : b), lessThanOrEqualTo(36));
    expect(peaks.reduce((a, b) => a > b ? a : b), greaterThanOrEqualTo(43));
    controller.jumpTo(600);
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(
      t.binding.transientCallbackCount,
      0,
      reason: 'the pending region is still mounted but outside the viewport',
    );
    controller.jumpTo(0);
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(t.binding.transientCallbackCount, greaterThan(0));
    for (final state in [(false, false), (true, true)]) {
      await t.pumpWidget(page(reduced: state.$1, ticking: state.$2));
      await t.pump(const Duration(milliseconds: 500));
      expect(t.binding.transientCallbackCount, 0);
    }
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
    expect(t.binding.hasScheduledFrame, isFalse);
    await _mountedVisibility(t);
    await _sharedPulse(t);
  });
}

// why: staggered pending cards share pigment phase and one repaint clock.
// catches: M-T09 independent-pulse-clocks
Future<void> _sharedPulse(WidgetTester t) async {
  final image = await solidImage(t, Colors.red);
  addTearDown(image.dispose);
  final second = ValueNotifier(false);
  addTearDown(second.dispose);
  Widget card(String id) => PendingContent(
    key: ValueKey(id),
    pending: true,
    child: RawImage(image: image, width: 24, height: 24),
  );
  final first = card('first');
  await t.pumpWidget(
    parityHost(
      RepaintBoundary(
        key: capture,
        child: ColoredBox(
          color: background,
          child: SizedBox(
            width: 120,
            child: ValueListenableBuilder(
              valueListenable: second,
              builder: (_, ready, _) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [first, if (ready) card('second')],
              ),
            ),
          ),
        ),
      ),
      width: 120,
    ),
  );
  await t.pump(const Duration(milliseconds: 200));
  await t.pump(const Duration(milliseconds: 500));
  second.value = true;
  await t.pump();
  await t.pump(const Duration(milliseconds: 200));
  await t.pump(); // Start the newly scheduled fade at its zero-time frame.
  await t.pump(const Duration(milliseconds: 250));
  final pixels = await rgba(t);
  expect(pixel(pixels, 12, 12)[0], greaterThan(20));
  expect(pixel(pixels, 12, 36), pixel(pixels, 12, 12));
  await t.pump(
    const Duration(milliseconds: 1),
  ); // Flutter retires fades after 250ms.
  expect(t.binding.transientCallbackCount, 1);
  await t.pumpWidget(const SizedBox());
  await t.pump();
  expect(t.binding.transientCallbackCount, 0);
}

Future<void> _reducedBoundary(WidgetTester t) async {
  final reducedImage = await solidImage(t, Colors.red);
  addTearDown(reducedImage.dispose);
  await t.pumpWidget(
    parityHost(
      paintRegion(RawImage(image: reducedImage, width: 24, height: 24)),
      reduced: true,
    ),
  );
  await t.pump(const Duration(milliseconds: 199));
  final before = pixel(await rgba(t), 12, 12);
  await t.pump(const Duration(milliseconds: 1));
  final ink = pixel(await rgba(t), 12, 12);
  expect(before, [44, 47, 52]);
  await recordFrame(t, 'reduced-static-ink');
  expect(ink, [44, 47, 52]);
  expect(t.binding.transientCallbackCount, 0);
}

// why: cached children can return through ancestor layout/Offstage without rebuilding;
// sliver clipping is distinct from the physical display boundary.
Future<void> _mountedVisibility(WidgetTester t) async {
  final placement = ValueNotifier<double>(0);
  addTearDown(placement.dispose);
  final child = RepaintBoundary(child: paintRegion(const Text('888')));
  await t.pumpWidget(
    parityHost(
      ValueListenableBuilder<double>(
        valueListenable: placement,
        child: child,
        builder: (_, top, child) => SizedBox(
          height: 100,
          child: SingleChildScrollView(
            child: Column(
              children: [
                SizedBox(height: top.abs()),
                Offstage(offstage: top < 0, child: child),
                const SizedBox(height: 1000),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  await t.pump(const Duration(milliseconds: 450));
  expect(t.binding.transientCallbackCount, greaterThan(0));
  for (final hidden in [200.0, -1.0]) {
    placement.value = hidden;
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(t.binding.transientCallbackCount, 0);
    placement.value = 0;
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(
      t.binding.transientCallbackCount,
      greaterThan(0),
      reason: 'mounted cached child resumes after ancestor layout or Offstage',
    );
  }
  await t.pumpWidget(const SizedBox());
  final scroll = ScrollController();
  addTearDown(scroll.dispose);
  await t.pumpWidget(
    parityHost(
      SizedBox(
        height: 100,
        child: CustomScrollView(
          controller: scroll,
          cacheExtent: 1000,
          slivers: [
            const SliverToBoxAdapter(child: SizedBox(height: 200)),
            SliverToBoxAdapter(child: paintRegion(const Text('888'))),
            const SliverToBoxAdapter(child: SizedBox(height: 1000)),
          ],
        ),
      ),
    ),
  );
  await t.pump(const Duration(milliseconds: 450));
  expect(
    t.binding.transientCallbackCount,
    0,
    reason:
        'cached sliver lies inside physical display but outside its viewport',
  );
  scroll.jumpTo(200);
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
  expect(t.binding.transientCallbackCount, greaterThan(0));
  scroll.jumpTo(0);
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
  expect(t.binding.transientCallbackCount, 0);
  await t.pumpWidget(const SizedBox());
  await t.pump();
  expect(t.binding.transientCallbackCount, 0);
}

// why: mount, repeated requests and identity replacement share the same presentation deadlines.
// catches: M-T13 mounted-refresh-blank; M-T14 stale-release; M-T15 long-read-extra-hold
Future<void> _refreshEdges(WidgetTester t) async {
  final red = await solidImage(t, const Color(0xffff0000));
  final green = await solidImage(t, const Color(0xff00ff00));
  addTearDown(red.dispose);
  addTearDown(green.dispose);
  Widget page(
    bool pending, {
    bool latest = false,
    String query = 'A',
    bool reduced = false,
  }) => parityHost(
    paintRegion(
      PendingContent(
        pending: pending,
        refreshing: true,
        query: query,
        child: RawImage(image: latest ? green : red, width: 24, height: 24),
      ),
      pending: false,
    ),
    reduced: reduced,
  );
  await t.pumpWidget(page(true));
  expect(pixel(await rgba(t), 12, 12)[0], closeTo(255, 1));
  await t.pump(const Duration(milliseconds: 100));
  expect(pixel(await rgba(t), 12, 12)[0], closeTo(157, 1));
  await t.pumpWidget(page(false, latest: true));
  await t.pump(const Duration(milliseconds: 50));
  await t.pumpWidget(page(true, latest: true));
  await t.pump(const Duration(milliseconds: 100));
  expect(pixel(await rgba(t), 12, 12), [11, 16, 23]);
  await t.pump(const Duration(milliseconds: 20));
  await t.pumpWidget(page(true, latest: true, query: 'B'));
  expect(pixel(await rgba(t), 12, 12)[0], inInclusiveRange(34, 44));
  await t.pump(const Duration(milliseconds: 80));
  await t.pumpWidget(page(false, latest: true, query: 'B'));
  await t.pump(
    const Duration(milliseconds: 100),
  ); // original refresh hold expires
  expect(pixel(await rgba(t), 12, 12)[0], inInclusiveRange(34, 44));
  await t.pump(const Duration(milliseconds: 20)); // B's own minimum ends
  expect(pixel(await rgba(t), 12, 12)[0], inInclusiveRange(34, 44));
  await t.pump(const Duration(milliseconds: 250));
  expect(pixel(await rgba(t), 12, 12), [11, 16, 23]);
  await t.pump(const Duration(milliseconds: 250));
  expect(pixel(await rgba(t), 12, 12), [0, 255, 0]);
  await t.pumpWidget(const SizedBox());
  for (final reduced in [false, true]) {
    await t.pumpWidget(page(false, reduced: reduced));
    await t.pumpWidget(page(true, reduced: reduced));
    await t.pump(const Duration(milliseconds: 250));
    await t.pump(const Duration(milliseconds: 1000));
    expect(pixel(await rgba(t), 12, 12)[0], inInclusiveRange(34, 44));
    await t.pumpWidget(page(false, latest: true, reduced: reduced));
    expect(
      pixel(await rgba(t), 12, 12)[1],
      reduced ? 255 : inInclusiveRange(40, 47),
    );
    await t.pump(const Duration(milliseconds: 250));
    await t.pump(const Duration(milliseconds: 250));
    expect(pixel(await rgba(t), 12, 12), [0, 255, 0]);
    await t.pumpWidget(const SizedBox());
  }
  // Accepted content can change again during outgoing ink. Choose at the boundary.
  await t.pumpWidget(page(true, query: 'latest'));
  await t.pump(const Duration(milliseconds: 250));
  await t.pump(const Duration(milliseconds: 20));
  await t.pumpWidget(page(false, latest: true, query: 'latest'));
  await t.pump(const Duration(milliseconds: 180));
  await t.pump(const Duration(milliseconds: 125));
  await t.pumpWidget(page(false, latest: false, query: 'latest'));
  await t.pump(const Duration(milliseconds: 125));
  expect(pixel(await rgba(t), 12, 12), [11, 16, 23]);
  await t.pump(const Duration(milliseconds: 125));
  expect(pixel(await rgba(t), 12, 12)[0], closeTo(133, 1));
  await t.pump(const Duration(milliseconds: 125));
  expect(pixel(await rgba(t), 12, 12), [255, 0, 0]);
  await t.pumpWidget(const SizedBox());
  await t.pumpWidget(page(true));
  await t.pump(const Duration(milliseconds: 200));
  await t.pumpWidget(
    const SizedBox(),
  ); // disposal with active minimum-ink deadline
  await t.pump(const Duration(seconds: 1));
  expect(t.takeException(), isNull);
  expect(t.binding.transientCallbackCount, 0);
}

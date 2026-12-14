import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';

Widget host(Widget child, {bool reduced = true, bool visible = true}) =>
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: reduced),
        child: TickerMode(
          enabled: visible,
          child: Scaffold(body: child),
        ),
      ),
    );

class Content implements AsyncSectionContent<String> {
  Content({this.retry});
  final VoidCallback? retry;
  @override
  Widget loaded(BuildContext context, String value) => Text(value);
  @override
  Widget pending(BuildContext context) => const Text('Pending');
  @override
  Widget empty(BuildContext context) => const Text('No recorded data');
  @override
  Widget failed(BuildContext context) =>
      TextButton(onPressed: retry, child: const Text('Try again'));
}

void main() {
  // Existing-green control: settled donor-compatible content stays usable.
  testWidgets('settled content control', (t) async {
    var taps = 0;
    await t.pumpWidget(
      host(
        PendingContent(
          pending: false,
          child: TextButton(
            onPressed: () => taps++,
            child: const Text('87 bpm'),
          ),
        ),
      ),
    );
    await t.tap(find.text('87 bpm'));
    expect(taps, 1);
  });
  // why: current-query date/count/order are structural; readings cannot activate.
  // catches: M-L01 mask-all-or-leak-actions
  // reaches: pending=true wraps a known two-row layout with a live date action.
  testWidgets(
    'retained structure remains usable while readings are inaccessible',
    (t) async {
      final semantics = t.ensureSemantics();
      try {
        var dates = 0, readings = 0;
        final focus = FocusNode();
        addTearDown(focus.dispose);
        Widget page(bool pending) => host(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextButton(
                onPressed: () => dates++,
                child: const Text('2026-12-13'),
              ),
              const Text('2 sessions · bpm'),
              for (final label in ['Morning', 'Evening'])
                SizedBox(
                  key: ValueKey(label),
                  height: 64,
                  child: Row(
                    children: [
                      Text(label),
                      PendingContent(
                        pending: pending,
                        child: TextButton(
                          focusNode: label == 'Morning' ? focus : null,
                          onPressed: () => readings++,
                          child: const Text('87 bpm'),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
        await t.pumpWidget(page(false));
        expect(focus.canRequestFocus, isTrue);
        expect(find.bySemanticsLabel('87 bpm'), findsNWidgets(2));
        await t.tap(find.text('87 bpm').first);
        expect(readings, 1);
        final morning = t.getRect(find.byKey(const ValueKey('Morning')));
        final evening = t.getRect(find.byKey(const ValueKey('Evening')));
        await t.pumpWidget(page(true));
        await t.tap(find.text('2026-12-13'));
        expect(dates, 1);
        expect(find.bySemanticsLabel('2 sessions · bpm'), findsOneWidget);
        expect(t.getRect(find.byKey(const ValueKey('Morning'))), morning);
        expect(t.getRect(find.byKey(const ValueKey('Evening'))), evening);
        await t.tap(find.text('87 bpm').first, warnIfMissed: false);
        expect(readings, 1);
        focus.requestFocus();
        await t.pump();
        expect(focus.hasFocus, isFalse);
        expect(focus.canRequestFocus, isFalse);
        expect(find.bySemanticsLabel('87 bpm'), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        // why: temporary masking must release semantics, focus and input on settlement.
        // catches: R1 sticky pending focus/activation/semantics after settlement
        await t.pumpWidget(page(false));
        await t.pump(const Duration(milliseconds: 200));
        expect(find.bySemanticsLabel('87 bpm'), findsNWidgets(2));
        expect(focus.canRequestFocus, isTrue);
        focus.requestFocus();
        await t.pump();
        expect(focus.hasFocus, isTrue);
        await t.tap(find.text('87 bpm').first);
        expect(readings, 2);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        expect(readings, 3);
      } finally {
        semantics.dispose();
      }
    },
  );

  // why: hiding semantics alone still paints fabricated data; use equal-width secrets.
  // catches: M-L02 paint-secret-text
  // reaches: two equal-layout values produce different settled pixels before masking.
  testWidgets('pending pixels do not depend on the hidden real reading', (
    t,
  ) async {
    final font = FontLoader('LoadingTest')
      ..addFont(rootBundle.load('assets/fonts/Manrope/Manrope-400.ttf'));
    await font.load();
    const boundary = ValueKey('capture');
    const surface = Color(0xff142536);
    Widget page(bool pending, String value) => host(
      RepaintBoundary(
        key: boundary,
        child: ColoredBox(
          color: surface,
          child: SizedBox(
            width: 220,
            height: 80,
            child: Align(
              alignment: Alignment.topLeft,
              child: PendingContent(
                pending: pending,
                child: Text(
                  value,
                  style: const TextStyle(
                    fontFamily: 'LoadingTest',
                    fontFeatures: [ui.FontFeature.tabularFigures()],
                    fontSize: 24,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    Future<List<int>> pixels(bool pending, String value) async {
      await t.pumpWidget(page(pending, value));
      await t.pump(const Duration(seconds: 1));
      final render = t.renderObject<RenderRepaintBoundary>(
        find.byKey(boundary),
      );
      return (await t.runAsync(() async {
        final image = await render.toImage();
        final bytes = await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        image.dispose();
        return bytes!.buffer.asUint8List().toList();
      }))!;
    }

    final settledA = await pixels(false, '111');
    final settledB = await pixels(false, '888');
    expect(listEquals(settledA, settledB), isFalse);
    final blank = await pixels(false, '');
    final pendingA = await pixels(true, '111');
    final pendingB = await pixels(true, '888');
    expect(listEquals(pendingA, pendingB), isTrue);
    // The 3-digit paragraph occupies the top-left 50x32, not the whole card.
    final changed = <Offset>[];
    for (var i = 0; i < pendingA.length; i += 4) {
      if (!listEquals(pendingA.sublist(i, i + 4), blank.sublist(i, i + 4))) {
        changed.add(
          Offset((i ~/ 4 % 220).toDouble(), (i ~/ 4 ~/ 220).toDouble()),
        );
      }
    }
    // Donor paint rule: surface + .14 * (255 - 2*surface), rounded.
    // For RGB(20,37,54), the opaque bar interior is RGB(50,62,75).
    expect(
      [
        for (var i = 0; i < pendingA.length; i += 4)
          if ((pendingA[i] - 50).abs() <= 1 &&
              (pendingA[i + 1] - 62).abs() <= 1 &&
              (pendingA[i + 2] - 75).abs() <= 1)
            i,
      ],
      isNotEmpty,
      reason: 'placeholder pigment must follow the surface theme',
    );
    expect(changed, isNotEmpty, reason: 'a blank mask is not a placeholder');
    expect(
      changed.every(
        (point) => const Rect.fromLTWH(0, 0, 50, 32).contains(point),
      ),
      isTrue,
    );
    expect(
      changed.map((point) => point.dx).reduce((a, b) => a > b ? a : b),
      greaterThan(20),
    );
  });

  // why: the retry action must trigger the transition it promises, not a swapped fixture.
  // catches: M-L03 disconnected-retry-or-refresh-never-marked
  // reaches: a failed FutureBuilder read invokes the rendered retry, then settles.
  testWidgets('empty error retry and refresh publish actual transitions', (
    t,
  ) async {
    final semantics = t.ensureSemantics();
    try {
      final key = GlobalKey<ReadHarnessState>();
      await t.pumpWidget(host(ReadHarness(key: key)));
      expect(find.text('Pending'), findsOneWidget);
      key.currentState!.request.complete(null);
      await t.pump();
      await t.pump();
      expect(find.text('No recorded data'), findsOneWidget);
      key.currentState!.read();
      await t.pump();
      expect(find.text('Pending'), findsOneWidget);
      key.currentState!.request.completeError(StateError('offline'));
      await t.pump();
      await t.pump();
      await t.pump(const Duration(milliseconds: 200));
      expect(find.text('Try again'), findsOneWidget);
      final before = key.currentState!.attempts;
      await t.tap(find.text('Try again'));
      await t.pump();
      expect(key.currentState!.attempts, before + 1);
      expect(find.text('Pending'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
      key.currentState!.request.complete('87 bpm');
      await t.pump();
      await t.pump();
      expect(find.text('87 bpm'), findsOneWidget);
      key.currentState!.read();
      await t.pump();
      expect(find.text('87 bpm'), findsOneWidget);
      expect(find.bySemanticsLabel('Updating'), findsOneWidget);
      // Warm refresh dims the old value; status remains accessible without an eyebrow.
      expect(find.text('Updating'), findsNothing);
      key.currentState!.request.complete('91 bpm');
      await t.pump();
      await t.pump();
      await t.pump(const Duration(milliseconds: 250));
      expect(find.text('91 bpm'), findsOneWidget);
      expect(find.bySemanticsLabel('Updating'), findsNothing);
      expect(find.text('Updating'), findsNothing);
    } finally {
      semantics.dispose();
    }
  });

  // why: previous query facts cannot masquerade as the selected query's structure.
  // catches: M-L12 old-query-structure-retained
  // reaches: loaded old day has three identified rows; next query knows one new row.
  testWidgets('new query uses its own date count and row identities', (
    t,
  ) async {
    const oldRows = '2026-12-12 · 3 sessions · run-A cycle-B swim-C';
    await t.pumpWidget(host(const Text(oldRows)));
    expect(find.text(oldRows), findsOneWidget);
    const selected = (device: 'band-B', day: '2026-12-13', filter: 'sleep');
    await t.pumpWidget(
      host(
        AsyncSection<String>(
          pending: true,
          value: oldRows,
          valueQuery: (device: 'band-A', day: '2026-12-12', filter: 'all'),
          query: selected,
          content: Content(),
          structure: const Column(
            children: [Text('2026-12-13'), Text('1 session'), Text('sleep-D')],
          ),
        ),
      ),
    );
    expect(find.text('2026-12-13'), findsOneWidget);
    expect(find.text('1 session'), findsOneWidget);
    expect(find.text('sleep-D'), findsOneWidget);
    expect(find.text(oldRows), findsNothing);
    // An unknown query count is not borrowed from the previous query.
    await t.pumpWidget(
      host(
        AsyncSection<String>(
          pending: true,
          value: oldRows,
          valueQuery: selected,
          query: (device: 'band-C', day: '2026-12-14', filter: 'all'),
          content: Content(),
          structure: const Text('2026-12-14'),
        ),
      ),
    );
    expect(find.text('2026-12-14'), findsOneWidget);
    expect(find.text('1 session'), findsNothing);
    expect(find.text(oldRows), findsNothing);
  });

  // why: a changed device, day OR filter invalidates held values even after pending ends.
  // catches: M-L06 partial-query-comparison-or-pending-only-guard
  // reaches: matching result is visible first; exactly one query field changes per row.
  testWidgets('each query dimension gates held values independently', (
    t,
  ) async {
    const held = (device: 'band-A', day: '2026-12-12', filter: 'all');
    for (final next in [
      (device: 'band-B', day: '2026-12-12', filter: 'all'),
      (device: 'band-A', day: '2026-12-13', filter: 'all'),
      (device: 'band-A', day: '2026-12-12', filter: 'sleep'),
    ]) {
      Widget page(Object query, bool pending) => host(
        AsyncSection<String>(
          pending: pending,
          value: '87 bpm',
          valueQuery: held,
          query: query,
          content: Content(),
        ),
      );
      await t.pumpWidget(page(held, false));
      expect(find.text('87 bpm'), findsOneWidget);
      for (final pending in [true, false]) {
        await t.pumpWidget(page(next, pending));
        expect(find.text('87 bpm'), findsNothing);
        expect(find.bySemanticsLabel('87 bpm'), findsNothing);
      }
    }
  });

  // why: reduced motion and hidden subtrees must stop decorative clocks.
  // Visible pending motion is covered by parity_timing_test (owner parity amendment).
  // catches: M-L04 inherited-pulse-clock
  // reaches: the same pending subtree is tested visible, reduced and TickerMode-off.
  testWidgets(
    'reduced and hidden pending content schedule no decorative frames',
    (t) async {
      for (final state in [(true, true), (false, false)]) {
        await t.pumpWidget(
          host(
            const PendingContent(pending: true, child: Text('Reading')),
            reduced: state.$1,
            visible: state.$2,
          ),
        );
        await t.pump(const Duration(seconds: 1));
        expect(find.byType(PendingContent), findsOneWidget);
        expect(t.binding.transientCallbackCount, 0);
        expect(t.binding.hasScheduledFrame, isFalse);
      }
    },
  );
}

// Test-only read owner: the production presentation is never mocked.
class ReadHarness extends StatefulWidget {
  const ReadHarness({super.key});
  @override
  State<ReadHarness> createState() => ReadHarnessState();
}

class ReadHarnessState extends State<ReadHarness> {
  Completer<String?> request = Completer<String?>();
  int attempts = 1;
  void read() => setState(() {
    attempts++;
    request = Completer<String?>();
  });
  @override
  Widget build(BuildContext context) => FutureBuilder<String?>(
    future: request.future,
    builder: (context, snapshot) => AsyncSection<String>(
      pending: snapshot.connectionState != ConnectionState.done,
      value: snapshot.data,
      failed: snapshot.hasError,
      query: 'band-A/day-12/all',
      valueQuery: 'band-A/day-12/all',
      content: Content(retry: read),
    ),
  );
}

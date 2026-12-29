import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'support/dart_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

// A region under a ShownScope with no section key infers its key from the
// nearest Slow, and fails loudly in debug when there is none, instead of
// showing values unmasked.

class _Source extends ChangeNotifier implements SectionSource {
  SectionState<Object?> state = SectionUnread<Object?>(
    About.undated('core'),
    LoadCause.day,
  );
  @override
  SectionState<Object?>? section(Object key) => key == #core ? state : null;
}

Future<Object?> _mount(
  WidgetTester t,
  Widget child, {
  bool scoped = true,
}) async {
  final source = _Source();
  addTearDown(source.dispose);
  await t.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: scoped ? ShownScope(source: source, builder: (_) => child) : child,
    ),
  );
  return t.takeException();
}

// Source ownership comes from parsed class ranges, so another widget in the
// same screen file cannot borrow a ring's exception.
List<String> _forbiddenMotionOwners(String path, String source) {
  if (!source.contains('RingLoadMotion')) return const [];
  final unit = parseString(content: source).unit;
  final classes = unit.declarations.whereType<ClassDeclaration>();
  final code = stripCommentsAndStrings(source);
  const allowed = {
    'lib/ui2/screens/home_screen.dart': {
      '_DialState',
      '_RingColumn',
      '_RingRow',
    },
    'lib/ui2/ring_dial.dart': {'_RingDialState'},
    'lib/ui2/skeleton/load_motion.dart': {'RingLoadMotion'},
  };
  return [
    for (final use in RegExp(
      r'\bRingLoadMotion\s*(?:\(|\.\s*new\b)',
    ).allMatches(code))
      if (!classes.any(
        (c) =>
            use.start >= c.offset &&
            use.end <= c.end &&
            (allowed[path]?.contains(c.namePart.typeName.lexeme) ?? false),
      ))
        '$path:${use.start}',
  ];
}

List<dynamic> _masks(WidgetTester t, Key key) => t
    .widgetList(
      find.ancestor(
        of: find.byKey(key),
        matching: find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_PendingMask',
        ),
      ),
    )
    .toList();

void main() {
  testWidgets(
    'visible empty regions fade with text while clipped text exits immediately',
    (t) async {
      // why: an empty region can receive text and must keep its neighbours' timing.
      // production: PendingContent's visibility check during the outgoing fade.
      // catches: cut empty regions as off-screen, or keep fading text outside its clip
      // reaches: when four held regions exit together, then visible text and empty space share a partial fade at 100 ms while scrolled and collapsed text are at zero.
      const visible = Key('visible-text'), empty = Key('visible-empty');
      const scrolled = Key('scrolled-text'), collapsed = Key('collapsed-text');
      final scroll = ScrollController(initialScrollOffset: 200);
      addTearDown(scroll.dispose);
      Widget region(Key key, bool pending, Widget child) => PendingContent(
        pending: pending,
        refreshing: pending,
        query: key,
        child: child,
      );
      Widget page(bool pending) => MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              region(visible, pending, const Text('Visible', key: visible)),
              region(empty, pending, const SizedBox.shrink(key: empty)),
              SizedBox(
                width: 180,
                height: 60,
                child: SingleChildScrollView(
                  controller: scroll,
                  child: Column(
                    children: [
                      region(
                        scrolled,
                        pending,
                        const Text('Scrolled', key: scrolled),
                      ),
                      const SizedBox(height: 600),
                    ],
                  ),
                ),
              ),
              ClipRect(
                child: Align(
                  heightFactor: 0,
                  alignment: Alignment.topLeft,
                  child: region(
                    collapsed,
                    pending,
                    const Text('Collapsed', key: collapsed),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      double fade(Key key) => _masks(t, key).single.fade as double;
      await t.pumpWidget(page(false));
      await t.pumpAndSettle();
      expect(
        scroll.offset,
        200,
        reason: 'the scrolled text is still mounted outside the viewport',
      );
      expect(t.getSize(find.byKey(empty)), Size.zero);
      expect(
        t.getSize(find.byKey(collapsed)).height,
        greaterThan(0),
        reason:
            'the clip hides real text rather than making the region itself empty',
      );
      expect(fade(visible), 1);
      expect(fade(empty), 1);
      await t.pumpWidget(page(true));
      await t.pump(const Duration(milliseconds: 100));
      expect(
        fade(visible),
        allOf(greaterThan(0), lessThan(1)),
        reason:
            'positive control: the sample is inside the exit, before its timer ends',
      );
      expect(fade(empty), fade(visible));
      expect(fade(scrolled), 0);
      expect(fade(collapsed), 0);
      await t.pumpWidget(const SizedBox());
    },
  );

  test('custom loading motion is constructed only by ring widgets', () {
    // why: the same Home file contains both ring and non-ring widgets.
    // production: every RingLoadMotion constructor or constructor tear-off in lib.
    // catches: permit an unrelated widget in an allowed ring screen file
    // reaches: when a non-ring widget constructs or tears off RingLoadMotion, then the guard rejects it.
    const path = 'lib/ui2/screens/home_screen.dart';
    expect(_forbiddenMotionOwners(path, 'class _RingColumn { final m = RingLoadMotion(); }'), isEmpty);
    expect(_forbiddenMotionOwners(path, 'class _RingText { final m = RingLoadMotion(); }'), hasLength(1));
    expect(_forbiddenMotionOwners(path, 'class _RingText { final m = RingLoadMotion.new; }'), hasLength(1));
    expect(_forbiddenMotionOwners(path, 'final m = RingLoadMotion.new;'), hasLength(1));
    const dialPath = 'lib/ui2/ring_dial.dart';
    expect(_forbiddenMotionOwners(dialPath, 'class _RingDialState { final m = RingLoadMotion(); }'), isEmpty);
    expect(_forbiddenMotionOwners(dialPath, 'class _RingText { final m = RingLoadMotion(); }'), hasLength(1));
    expect(_forbiddenMotionOwners(dialPath, 'class _RingText { final m = RingLoadMotion.new; }'), hasLength(1));
    expect(_forbiddenMotionOwners(dialPath, 'final m = RingLoadMotion.new;'), hasLength(1));
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()
        .where((f) => f.path.endsWith('.dart'))) {
      expect(_forbiddenMotionOwners(file.path, file.readAsStringSync()), isEmpty, reason: file.path);
    }
    expect(const PendingContent(pending: false, child: SizedBox()).motion, same(LoadMotion.fade));
    expect(LoadMotionRegion.of(const Slow(child: SizedBox()).child), same(LoadMotion.fade));
  });

  testWidgets('ring resolve arrives on the loading decision frame after minimum ink', (t) async {
    // why: observing raw data arrival is too early; observing mask fade-out is too late.
    // production: PendingContent's minimum-ink timer and loading decision.
    // catches: delay resolve until the ordinary mask exit timer
    // reaches: when data arrives at 100 ms, then resolve is withheld until the 200 ms loading decision.
    final frames = <LoadMotionFrame>[], scheduler = <SchedulerPhase>[];
    final slot = RingLoadMotion(onFrame: (frame) { frames.add(frame); scheduler.add(SchedulerBinding.instance.schedulerPhase); });
    Widget page(bool pending) => MaterialApp(home: PendingContent(
      pending: pending, query: 'night', child: LoadMotionRegion(motion: slot, child: const SizedBox(width: 96, height: 96))));
    await t.pumpWidget(page(false));
    expect(frames, isEmpty, reason: 'settled mounting is not a resolve/refresh/leave');
    await t.pumpWidget(page(true));
    await t.pump(const Duration(milliseconds: 100));
    frames.clear(); scheduler.clear();
    await t.pumpWidget(page(false));
    expect(frames, isEmpty, reason: 'the shared minimum ink time has not ended');
    await t.pump(const Duration(milliseconds: 100));
    expect(frames.map((f) => f.phase), [LoadMotionPhase.resolve]);
    expect(scheduler, hasLength(1));
    expect(scheduler.single, isNot(SchedulerPhase.postFrameCallbacks));
    await t.pump(const Duration(milliseconds: 100));
    expect(frames.map((f) => f.phase), [LoadMotionPhase.resolve], reason: 'resolve is sent once, not on every fade frame');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('ring refresh and day leave are exclusive and leave uses default fade', (t) async {
    // why: a query change must never retain last day's arc as a refreshing value.
    // production: PendingContent.didUpdateWidget and default paint mask.
    // catches: classify an identity change as a same-day refresh
    // reaches: when a settled query refreshes and another day is selected, then refresh and leave are exclusive.
    final frames = <LoadMotionFrame>[], phases = <SchedulerPhase>[];
    final slot = RingLoadMotion(onFrame: (frame) {frames.add(frame); phases.add(SchedulerBinding.instance.schedulerPhase);});
    const child = Key('day-ring');
    Widget page(bool pending, String day, {bool refreshing = false}) => MaterialApp(home: PendingContent(
      pending: pending, refreshing: refreshing, query: day,
      child: LoadMotionRegion(motion: slot, child: const SizedBox(key: child, width: 96, height: 96))));
    await t.pumpWidget(page(false, '2026-12-21'));
    expect(frames, isEmpty);
    await t.pumpWidget(page(true, '2026-12-21', refreshing: true));
    expect(frames.map((f) => f.phase), [LoadMotionPhase.refresh]);
    expect(phases, hasLength(1));
    expect(phases.single, isNot(SchedulerPhase.postFrameCallbacks));
    frames.clear(); phases.clear();
    await t.pumpWidget(page(true, '2026-12-20', refreshing: false));
    expect(frames.map((f) => f.phase), [LoadMotionPhase.leave]);
    expect(phases, hasLength(1));
    expect(phases.single, isNot(SchedulerPhase.postFrameCallbacks));
    final masks = _masks(t, child);
    expect(masks, isNotEmpty);
    expect(masks.any((m) => m.pending as bool || (m.fade as double) < 1), isTrue);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('Slow forwards the ring motion slot through scoped and legacy paths', (t) async {
    // why: a slot lost in either Slow branch wraps the ring in a second animation.
    // production: both branches of Slow.build -> PendingContent.
    // catches: drop the motion when constructing PendingContent
    // reaches: when Slow builds in both contexts, then its PendingContent receives the identical motion.
    final slot = RingLoadMotion(onFrame: (_) {});
    for (final scoped in [true, false]) {
      await _mount(t, Slow(section: #core, child: LoadMotionRegion(motion: slot, child: const Text('7h'))), scoped: scoped);
      expect(find.byType(PendingContent), findsOneWidget);
      expect(t.widget<PendingContent>(find.byType(PendingContent)).motion, same(slot));
      await t.pumpWidget(const SizedBox());
    }
  });

  testWidgets('ring slot bypasses its mask while sibling text keeps the fade', (t) async {
    // why: only the dial owns its handoff; the numeric caption keeps the normal fade.
    // production: PendingContent.build and its production render mask.
    // catches: retain the ordinary mask around the ring override
    // reaches: when two regions resolve together after minimum ink, then only the dial bypasses the mask.
    const ring = Key('ring-region'), text = Key('text-region');
    Widget page(bool pending) => MaterialApp(home: Column(children: [
      PendingContent(pending: pending, child: LoadMotionRegion(motion: const RingLoadMotion(), child: const SizedBox(key: ring, width: 96, height: 96))),
      PendingContent(pending: pending, child: const Text('82', key: text)),
    ]));
    await t.pumpWidget(page(true));
    await t.pump(const Duration(milliseconds: 300));
    final pendingMasks = _masks(t, ring);
    expect(pendingMasks, isNotEmpty);
    expect(pendingMasks.every((m) => m.pending as bool), isTrue, reason: 'positive control: a ring shows placeholder ink before data');
    await t.pumpWidget(page(false));
    expect(_masks(t, ring).every((m) => !(m.pending as bool) && (m.fade as double) == 1), isTrue,
      reason: 'the bypass begins on the loading decision frame');
    await t.pump(const Duration(milliseconds: 125));
    final textMasks = _masks(t, text);
    expect(textMasks, isNotEmpty);
    expect(textMasks.any((m) => m.pending as bool || (m.fade as double) < 1), isTrue);
    expect(_masks(t, ring).every((m) => !(m.pending as bool) && (m.fade as double) == 1), isTrue);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'refreshing ring regions share pulse without outgoing masks or stale children',
    (t) async {
      // why: refreshing holds an arc in place on the one placeholder oscillator.
      // production: PendingContent refresh branch and _PendingPulse.shared.
      // catches: restart a private pulse for each refreshing region
      // reaches: when two regions refresh 300 ms apart, then their 660 ms pulse samples agree exactly after both decide ink.
      final a = <LoadMotionFrame>[], b = <LoadMotionFrame>[];
      final first = RingLoadMotion(onFrame: a.add),
          second = RingLoadMotion(onFrame: b.add);
      const ka = Key('pulse-a'),
          kb = Key('pulse-b'),
          old = Key('old-child'),
          fresh = Key('fresh-child');
      Widget page(bool ra, bool rb, {bool arrived = false}) => MaterialApp(
        home: Column(
          children: [
            PendingContent(
              pending: ra,
              refreshing: ra,
              query: 'a',
              child: LoadMotionRegion(
                motion: first,
                child: SizedBox(
                  key: ka,
                  width: 96,
                  height: 96,
                  child: Text(
                    arrived ? 'new' : 'old',
                    key: arrived ? fresh : old,
                  ),
                ),
              ),
            ),
            PendingContent(
              pending: rb,
              refreshing: rb,
              query: 'b',
              child: LoadMotionRegion(
                motion: second,
                child: const SizedBox(key: kb, width: 96, height: 96),
              ),
            ),
          ],
        ),
      );
      await t.pumpWidget(page(false, false));
      await t.pumpWidget(page(true, false));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      await t.pumpWidget(page(true, true));
      await t.pump(const Duration(milliseconds: 100));
      expect(a, isNotEmpty);
      expect(b, isNotEmpty);
      expect(a.last.phase, LoadMotionPhase.refresh);
      expect(b.last.phase, LoadMotionPhase.refresh);
      // The shared oscillator may join when visible; peers share its phase.
      expect(a.last.pulse, closeTo(b.last.pulse, 1e-9));
      for (final key in [ka, kb]) {
        expect(
          _masks(t, key).every(
            (m) =>
                !(m.pending as bool) &&
                !(m.outgoing as bool) &&
                (m.fade as double) == 1,
          ),
          isTrue,
        );
      }
      final previous = a.last.pulse;
      await t.pump(const Duration(milliseconds: 110));
      expect(a.last.pulse - previous, closeTo(.22 * 110 / 1100, 1e-9));
      expect(a.last.pulse, closeTo(b.last.pulse, 1e-9));
      expect(a.last.pulse, isNot(previous));
      a.clear();
      await t.pumpWidget(page(false, true, arrived: true));
      expect(a.map((f) => f.phase), [LoadMotionPhase.resolve]);
      expect(find.byKey(fresh), findsOneWidget);
      expect(find.byKey(old), findsNothing);
      expect(
        _masks(t, ka).every(
          (m) =>
              !(m.pending as bool) &&
              !(m.outgoing as bool) &&
              (m.fade as double) == 1,
        ),
        isTrue,
        reason: 'refresh resolution skips the mask on its decision frame',
      );
      await t.pump(const Duration(milliseconds: 125));
      expect(
        _masks(t, ka).every(
          (m) =>
              !(m.pending as bool) &&
              !(m.outgoing as bool) &&
              (m.fade as double) == 1,
        ),
        isTrue,
        reason: 'no delayed outgoing or incoming mask begins',
      );
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('ring resolution obeys reduced motion and disabled tickers on that frame', (t) async {
    // why: decorative timing cannot postpone accessibility or hidden-region state.
    // production: PendingContent.didChangeDependencies and its resolution decision.
    // catches: defer resolution to an animation ticker while motion is disabled
    // reaches: when an unread section resolves with reduced motion or disabled tickers, then its event is synchronous.
    for (final reduced in [true, false]) {
      final frames = <LoadMotionFrame>[], phases = <SchedulerPhase>[];
      final slot = RingLoadMotion(onFrame: (frame) {frames.add(frame); phases.add(SchedulerBinding.instance.schedulerPhase);});
      Widget page(bool pending, {bool refreshing = false}) => MaterialApp(home: MediaQuery(
        data: MediaQueryData(disableAnimations: reduced), child: TickerMode(enabled: reduced,
          child: PendingContent(pending: pending, refreshing: refreshing, child: LoadMotionRegion(motion: slot, child: const SizedBox(width: 96, height: 96))))));
      await t.pumpWidget(page(true));
      await t.pump(const Duration(milliseconds: 300));
      frames.clear(); phases.clear();
      await t.pumpWidget(page(false));
      expect(frames.map((f) => f.phase), [LoadMotionPhase.resolve]);
      expect(phases, hasLength(1));
      expect(phases.single, isNot(SchedulerPhase.postFrameCallbacks));
      frames.clear();
      await t.pumpWidget(page(true, refreshing: true));
      expect(frames.map((f) => f.phase), [LoadMotionPhase.refresh]);
      expect(frames.last.pulse, 1);
      await t.pump(const Duration(milliseconds: 550));
      expect(frames.last.pulse, 1, reason: 'reduced motion and disabled tickers keep refresh ink still');
      await t.pumpWidget(const SizedBox());
    }
  });

  testWidgets(
    'nested ring loading overrides are rejected instead of silently dropped',
    (t) async {
      // why: an outer loading owner cannot mask a child that owns its own ring motion.
      // production: PendingContent nested boundary and Slow section-less branch.
      // catches: silently discard a nested override or apply two animations
      // reaches: when a custom slot is nested under another owner, then a debug assertion rejects the ambiguity.
      await t.pumpWidget(
        MaterialApp(
          home: PendingContent(
            pending: true,
            child: PendingContent(
              pending: true,
              child: LoadMotionRegion(
                motion: const RingLoadMotion(),
                child: const Text('42'),
              ),
            ),
          ),
        ),
      );
      expect(t.takeException(), isA<AssertionError>());
      await t.pumpWidget(const SizedBox());
      final error = await _mount(
        t,
        const Slow(
          section: #core,
          child: Slow(
            child: LoadMotionRegion(
              motion: RingLoadMotion(),
              child: Text('7h'),
            ),
          ),
        ),
      );
      expect(error, isA<AssertionError>());
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(
        MaterialApp(
          home: PendingContent(
            pending: false,
            child: PendingContent(
              pending: false,
              child: LoadMotionRegion(
                motion: const RingLoadMotion(),
                child: const Text('42'),
              ),
            ),
          ),
        ),
      );
      expect(t.takeException(), isA<AssertionError>());
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('resolve after leaving a day bypasses the placeholder mask', (t) async {
    // why: after departure the old day is gone; resolve owns a fresh ring load-in.
    // production: PendingContent query-change -> resolve mask decision.
    // catches: apply another mask fade when a departed day resolves
    // reaches: when a new day has shown placeholder ink, then its resolve skips ink-out and content fade-in.
    final frames = <LoadMotionFrame>[];
    final slot = RingLoadMotion(onFrame: frames.add);
    const key = Key('departed-day');
    Widget page(String query, bool pending) => MaterialApp(home: PendingContent(
      query: query, pending: pending,
      child: LoadMotionRegion(motion: slot, child: const SizedBox(key: key, width: 96, height: 96))));
    await t.pumpWidget(page('old', false));
    await t.pumpWidget(page('new', true));
    expect(frames.map((f) => f.phase), [LoadMotionPhase.leave]);
    await t.pump(const Duration(milliseconds: 300));
    expect(_masks(t, key), isNotEmpty);
    expect(_masks(t, key).every((m) => m.pending as bool), isTrue);
    frames.clear();
    await t.pumpWidget(page('new', false));
    expect(frames.map((f) => f.phase), [LoadMotionPhase.resolve]);
    expect(_masks(t, key).every((m) => !(m.pending as bool) && !(m.outgoing as bool) && (m.fade as double) == 1), isTrue);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('cached day arrival reports only resolve on that frame', (t) async {
    // why: cached data has no outstanding read or departure animation to await.
    // production: PendingContent.didUpdateWidget with a new query and pending false.
    // catches: treat a new cached day as refresh or omit its resolve
    // reaches: when query changes with data already present, then a single resolve is delivered synchronously.
    final frames = <LoadMotionFrame>[], phases = <SchedulerPhase>[];
    final slot = RingLoadMotion(onFrame: (frame) {frames.add(frame); phases.add(SchedulerBinding.instance.schedulerPhase);});
    Widget page(String day) => MaterialApp(home: PendingContent(query: day,
      pending: false, child: LoadMotionRegion(motion: slot, child: Text(day, key: ValueKey(day)))));
    await t.pumpWidget(page('old'));
    expect(frames, isEmpty);
    await t.pumpWidget(page('cached'));
    expect(frames.map((f) => f.phase), [LoadMotionPhase.resolve]);
    expect(phases, hasLength(1));
    expect(phases.single, isNot(SchedulerPhase.postFrameCallbacks));
    expect(find.byKey(const ValueKey('cached')), findsOneWidget);
    expect(find.byKey(const ValueKey('old')), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a Slow with no section and no enclosing Slow asserts', (t) async {
    final error = await _mount(t, const Slow(child: Text('7h')));
    expect(error, isA<AssertionError>());
    expect('$error', contains('section'));
  });

  testWidgets('a Figure with no section and no enclosing Slow asserts', (t) async {
    final error = await _mount(t, const Figure('42'));
    expect(error, isA<AssertionError>());
    expect('$error', contains('section'));
  });

  testWidgets('a Slow inside a keyed Slow takes its section, one mask only',
      (t) async {
    final error = await _mount(t,
        const Slow(section: #core, child: Slow(child: Figure('42'))));
    expect(error, isNull);
    final masks = find.ancestor(of: find.text('42'),
        matching: find.byWidgetPredicate((w) => w is PendingContent));
    expect(masks, findsOneWidget,
        reason: 'the inner Slow belongs to the outer one, not a second mask');
    expect(t.widget<PendingContent>(masks).pending, isTrue,
        reason: 'a requested read of an unshown section masks');
  });

  testWidgets('a Slow outside any ShownScope keeps the legacy path', (t) async {
    final error = await _mount(t, const Slow(pending: true, child: Text('7h')),
        scoped: false);
    expect(error, isNull);
    expect(t.widget<PendingContent>(find.byType(PendingContent)).pending,
        isTrue);
  });

  testWidgets('a value read outside the model is declared Fast and does not assert',
      (t) async {
    final error = await _mount(t, const Fast(child: Slow(child: Figure('7:00'))));
    expect(error, isNull);
  });

  testWidgets('retry after a failed first read shows the ring placeholder', (
    t,
  ) async {
    // why: a failed first read has no accepted reading for the ring to hold.
    // production: ShownScope retry decision through RingDial and PendingContent.
    // catches: treat an empty ring as a retained value and bypass its retry placeholder
    // reaches: when the first read fails and is retried, then the pending mask is present from the first frame until a reading lands.
    final source = _Source();
    addTearDown(source.dispose);
    final about = About.undated('core');
    source.state = SectionFailed<double>(about, LoadCause.initial);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ShownScope(
            source: source,
            builder: (c) => RingDial(
              RingReading(color: C.green, frac: Shown.data<double>(c, #core)),
              section: #core,
              placeholder: C.green,
              stroke: 7,
              size: 96,
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    source.state = SectionUnread<double>(about, LoadCause.retry);
    source.notifyListeners();
    await t.pump();
    final masks = find.byWidgetPredicate(
      (w) => w.runtimeType.toString() == '_PendingMask',
    );
    expect(masks, findsOneWidget);
    expect((t.widget(masks) as dynamic).pending, isTrue);
    await t.pump(const Duration(milliseconds: 100));
    expect((t.widget(masks) as dynamic).pending, isTrue);
    source.state = SectionValue<double>(about, LoadCause.retry, .7);
    source.notifyListeners();
    await t.pumpAndSettle();
    expect(
      (t.widget(masks) as dynamic).pending,
      isFalse,
      reason: 'positive control: an accepted answer ends the placeholder',
    );
    final ring =
        t
                .widget<CustomPaint>(
                  find.byWidgetPredicate(
                    (w) => w is CustomPaint && w.painter is Ring,
                  ),
                )
                .painter!
            as Ring;
    expect(ring.v * ring.t, closeTo(.7, 1e-9));
    await t.pumpWidget(const SizedBox());
  });
}

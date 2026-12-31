// Ghost run, the live gap against a fake feed: the card must say ahead /
// behind / level in words, refuse a gap it can not compute, buzz the band
// once per change of lead (never spam), and congratulate at the finish.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:openstrap_edge/gps/ghost_math.dart';
import 'package:openstrap_edge/gps/route_models.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/ghost.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _mPerDeg = 111319.49;

/// 3000 m due east at 3 m/s, a fix every 5 s.
List<RoutePoint> _ghostPts() => [
  for (var i = 0; i < 201; i++)
    RoutePoint(
      seq: i,
      tsMs: 1000000 + i * 5000,
      lat: 0,
      lng: 15.0 * i / _mPerDeg,
    ),
];

LatLng at(double m) => LatLng(0, m / _mPerDeg);

Widget _screen(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildTheme(Brightness.light),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: child,
);

Widget _frame(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildTheme(Brightness.light),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

/// A fake feed: set [feed.value] and the panel is rebuilt with it, exactly
/// as the live screen rebuilds it each second.
class _Feed {
  final value = ValueNotifier<(int, LatLng?)>((0, null));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final track = GhostTrack.tryBuild(_ghostPts())!;

  Future<_Feed> mount(
    WidgetTester t, {
    Future<void> Function()? buzz,
    bool buzzOn = true,
  }) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    final f = _Feed();
    await t.pumpWidget(
      _frame(
        ValueListenableBuilder<(int, LatLng?)>(
          valueListenable: f.value,
          builder: (_, v, _) => GhostPanel(
            track: track,
            elapsedSec: v.$1,
            fix: v.$2,
            buzz: buzz,
            buzzOn: buzzOn,
          ),
        ),
      ),
    );
    return f;
  }

  Future<void> feed(WidgetTester t, _Feed f, int sec, LatLng? fix) async {
    f.value.value = (sec, fix);
    await t.pump();
  }

  String gap(WidgetTester t) =>
      (t.widget(find.byKey(const Key('ghost-gap'))) as Text).data!;

  testWidgets('no fix: says so and shows no number', (t) async {
    final f = await mount(t);
    await feed(t, f, 30, null);
    expect(gap(t), 'Waiting for GPS');
    expect(find.byKey(const Key('ghost-gap-sec')), findsNothing);
  });

  testWidgets('ahead reads in metres and seconds', (t) async {
    final f = await mount(t);
    await feed(t, f, 0, at(0));
    await feed(t, f, 100, at(360)); // ghost is at 300 m
    expect(gap(t), '60 m ahead');
    expect(find.text('20 s ahead of your ghost'), findsOneWidget);
  });

  testWidgets('behind reads in metres and seconds', (t) async {
    final f = await mount(t);
    await feed(t, f, 0, at(0));
    await feed(t, f, 100, at(270));
    expect(gap(t), '30 m behind');
    expect(find.text('10 s behind your ghost'), findsOneWidget);
  });

  testWidgets('a gap inside GPS wander is level', (t) async {
    final f = await mount(t);
    await feed(t, f, 0, at(0));
    await feed(t, f, 100, at(303));
    expect(gap(t), 'Level with your ghost');
  });

  testWidgets('somewhere else entirely: refuses a gap', (t) async {
    final f = await mount(t);
    await feed(t, f, 20, const LatLng(0.05, 0.003));
    expect(gap(t), contains('no gap to show'));
    expect(find.byKey(const Key('ghost-gap-sec')), findsNothing);
  });

  testWidgets('buzzes once when the lead changes, not on every tick', (
    t,
  ) async {
    var buzzes = 0;
    final f = await mount(t, buzz: () async => buzzes++);
    await feed(t, f, 0, at(0));
    await feed(t, f, 100, at(360)); // +60 m: first side, no buzz
    expect(buzzes, 0);
    await feed(t, f, 200, at(540)); // ghost 600 m: -60 m, lead flips
    expect(buzzes, 1);
    await feed(t, f, 201, at(543));
    await feed(t, f, 202, at(546));
    expect(buzzes, 1, reason: 'same side, and inside the cooldown');
    await t.pumpAndSettle();
  });

  testWidgets('the buzz toggle off means no buzz', (t) async {
    var buzzes = 0;
    final f = await mount(t, buzz: () async => buzzes++, buzzOn: false);
    await feed(t, f, 0, at(0));
    await feed(t, f, 100, at(360));
    await feed(t, f, 200, at(540));
    expect(buzzes, 0);
  });

  testWidgets('a buzz callback that throws does not break the screen', (
    t,
  ) async {
    final f = await mount(t, buzz: () async => throw StateError('no band'));
    await feed(t, f, 0, at(0));
    await feed(t, f, 100, at(360));
    await feed(t, f, 200, at(540));
    expect(gap(t), '60 m behind');
  });

  testWidgets('crossing the line first is a win with the real margin', (
    t,
  ) async {
    final f = await mount(t);
    await feed(t, f, 0, at(0));
    await feed(t, f, 900, at(2700));
    await feed(t, f, 950, at(3000));
    expect(gap(t), 'You beat your ghost by 50 s');
    await t.pumpAndSettle();
  });

  testWidgets('finishing behind says so plainly', (t) async {
    final f = await mount(t);
    await feed(t, f, 0, at(0));
    await feed(t, f, 1000, at(2700));
    await feed(t, f, 1060, at(3000));
    expect(gap(t), 'Your ghost won by 1:00');
  });

  group('inside the live screen', () {
    final a = activityByName('running')!;

    testWidgets('a chosen ghost shows its gap from the feed', (t) async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.ensureLoaded();
      t.view.physicalSize = const Size(390 * 3, 2600 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      var pos = at(0);
      final host = ActivityHost(
        feed: () => LiveFeed(position: pos, gpsActive: true),
        ghostRoute: (id) async => id == 'old' ? _ghostPts() : null,
      );
      await t.pumpWidget(_screen(liveFor(a, host: host, ghostId: 'old')));
      await t.pump();
      await t.pump();
      expect(find.byKey(const Key('ghost-panel')), findsOneWidget);
      // 100 s on the clock, standing 60 m up the road from the ghost.
      for (var i = 0; i < 100; i++) {
        // A real runner: 3.6 m/s, not a teleport.
        pos = at((i + 1) * 3.6);
        await t.pump(const Duration(seconds: 1));
      }
      expect(find.text('60 m ahead'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('a ghost route that can not be read says so', (t) async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.ensureLoaded();
      t.view.physicalSize = const Size(390 * 3, 2600 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final host = ActivityHost(
        feed: () => const LiveFeed(),
        ghostRoute: (id) async => null,
      );
      await t.pumpWidget(_screen(liveFor(a, host: host, ghostId: 'gone')));
      await t.pump();
      await t.pump();
      expect(find.text('Could not load that ghost\'s route'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    });
  });

  group('summary card', () {
    testWidgets('a win names the margin and the best and worst stretch', (
      t,
    ) async {
      const cmp = GhostComparison(
        23,
        3000,
        [
          GhostSplit(1, 0, 1000, 320, 333),
          GhostSplit(2, 1000, 2000, 350, 333),
          GhostSplit(3, 2000, 3000, 310, 333),
        ],
        GhostSplit(3, 2000, 3000, 310, 333),
        GhostSplit(2, 1000, 2000, 350, 333),
      );
      await t.pumpWidget(_frame(const GhostSummaryCard(cmp)));
      await t.pump();
      expect(find.text('You beat your ghost by 23 s'), findsOneWidget);
      expect(find.text('+23 s'), findsOneWidget);
      expect(find.text('-17 s'), findsOneWidget);
      expect(find.textContaining('Most time gained: km 3'), findsOneWidget);
      expect(find.textContaining('Most time lost: km 2'), findsOneWidget);
      await t.pumpAndSettle();
    });

    // why: CodeRabbit on #1390: a held read draws the card with no comparison
    // and keeps its State when the comparison arrives, so the win check that
    // ran only in initState never fired.
    // catches: a winning result that arrives after the card was built, silent.
    testWidgets('a win that arrives after the card was built plays its haptic',
        (t) async {
      final haptics = <String?>[];
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'HapticFeedback.vibrate') {
            haptics.add(call.arguments as String?);
          }
          return null;
        },
      );
      addTearDown(() => t.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      const win = GhostComparison(
        23,
        3000,
        [
          GhostSplit(1, 0, 1000, 320, 333),
          GhostSplit(2, 1000, 2000, 350, 333),
          GhostSplit(3, 2000, 3000, 310, 333),
        ],
        GhostSplit(3, 2000, 3000, 310, 333),
        GhostSplit(2, 1000, 2000, 350, 333),
      );
      await t.pumpWidget(_frame(
          const GhostSummaryCard(null, hapticKey: 'late-win', held: true)));
      await t.pump();
      expect(haptics, isEmpty);
      await t.pumpWidget(
          _frame(const GhostSummaryCard(win, hapticKey: 'late-win')));
      await t.pump();
      expect(haptics.where((h) => h?.contains('heavy') ?? false), hasLength(1));
      // Rebuilt with the same result: once per key, not again.
      await t.pumpWidget(
          _frame(const GhostSummaryCard(win, hapticKey: 'late-win')));
      await t.pump();
      expect(haptics.where((h) => h?.contains('heavy') ?? false), hasLength(1));
      await t.pumpAndSettle();
    });

    testWidgets('no comparison is a refusal, not a time', (t) async {
      await t.pumpWidget(_frame(const GhostSummaryCard(null)));
      await t.pump();
      expect(find.textContaining('Not compared'), findsOneWidget);
      expect(find.byKey(const Key('ghost-result')), findsNothing);
    });
  });

  // why: CodeRabbit on #1214: the route's read identity held locale and
  // units, so changing either mid-race read the route again and replaced the
  // live panel with a dash for that read.
  // catches: a display setting starting a read of stored values.
  testWidgets('a locale change redraws the live panel without a new read',
      (t) async {
    var reads = 0;
    Widget race(Locale locale) => MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildTheme(Brightness.light),
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: GhostLive(
                ghostId: 'past',
                elapsedSec: 0,
                fix: null,
                loadRoute: (id) async {
                  reads++;
                  return _ghostPts();
                },
              ),
            ),
          ),
        );
    await t.pumpWidget(race(const Locale('en')));
    await t.pumpAndSettle();
    expect(reads, 1);
    expect(find.text('—'), findsNothing);

    await t.pumpWidget(race(const Locale('de')));
    await t.pump();
    expect(find.text('—'), findsNothing, reason: 'the panel stays up');
    await t.pumpAndSettle();
    expect(reads, 1);
  });

  testWidgets('live route retries a failed read without leaving the race',
      (t) async {
    var attempts = 0;
    final retry = Completer<List<RoutePoint>?>();
    await t.pumpWidget(_frame(GhostLive(
      ghostId: 'past', elapsedSec: 0, fix: null,
      loadRoute: (id) async {
        expect(id, 'past');
        if (++attempts == 1) throw StateError('read failed');
        if (attempts == 2) return retry.future;
        return _ghostPts();
      },
    )));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('Tap to retry'));
    await t.pump();
    expect(attempts, 2);
    expect(find.textContaining('Tap to retry'), findsNothing);
    retry.complete(null);
    await t.pumpAndSettle();
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(gap(t), 'Waiting for GPS');
  });

  // Why: a route still on disk cannot establish a result or a refusal.
  // catches: retaining the failed future's error during a fresh read.
  testWidgets('live route and comparison wait for their own reads', (t) async {
    final track = Completer<List<RoutePoint>?>();
    await t.pumpWidget(_frame(GhostLive(
      ghostId: 'past', loadRoute: (_) => track.future, elapsedSec: 0, fix: null,
    )));
    expect(t.widget<PendingContent>(find.byType(PendingContent)).pending, isTrue);
    expect(find.textContaining('Could not load'), findsNothing);
    track.complete(null);
    await t.pumpAndSettle();
    expect(find.textContaining('Could not load'), findsOneWidget);

    final first = Completer<List<RoutePoint>?>();
    final retry = Completer<List<RoutePoint>?>();
    var calls = 0;
    await t.pumpWidget(_frame(GhostSummary(
      ghostId: 'past', sessionId: 'current',
      loadRoute: (_) => ++calls == 1 ? first.future : retry.future,
    )));
    expect(t.widget<PendingContent>(find.byType(PendingContent)).pending, isTrue);
    first.completeError(StateError('refused'));
    await t.pumpAndSettle();
    final error = find.text('Could not read your saved routes. Tap to retry.');
    expect(error, findsOneWidget);
    await t.tap(error);
    await t.pump();
    expect(error, findsNothing);
    expect(t.widget<PendingContent>(find.byType(PendingContent)).pending, isTrue);
    expect(find.textContaining('Not compared'), findsNothing);
    retry.complete(null);
    await t.pumpAndSettle();
    expect(find.textContaining('Not compared'), findsOneWidget);
  });

  group('picker', () {
    testWidgets('lists usable runs, greys refused ones with the reason', (
      t,
    ) async {
      GhostPick? got;
      await t.pumpWidget(
        _screen(
          Builder(
            builder: (c) => TextButton(
              onPressed: () async => got = await pickGhost(
                c,
                typeKey: 'running',
                load: (_) async => [
                  GhostCandidate(
                    id: 'good',
                    start: DateTime(2026, 11, 1, 7),
                    durationSec: 1500,
                    distanceM: 5000,
                  ),
                  GhostCandidate(
                    id: 'short',
                    start: DateTime(2026, 10, 1, 7),
                    durationSec: 200,
                    distanceM: 300,
                    refusal: GhostRefusal.tooShort,
                  ),
                ],
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      expect(find.text('Too short to race'), findsOneWidget);
      await t.tap(find.textContaining('25:00'));
      await t.pumpAndSettle();
      expect(got?.picked?.id, 'good');
    });

    // Why: the heading is known before we can say there are no matches.
    testWidgets('no runs with a route: says what to do', (t) async {
      final candidates = Completer<List<GhostCandidate>>();
      var calls = 0;
      await t.pumpWidget(
        _screen(
          Builder(
            builder: (c) => TextButton(
              onPressed: () =>
                  pickGhost(c, typeKey: 'running', load: (_) {
                    calls++;
                    return candidates.future;
                  }),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await t.tap(find.text('open'));
      await t.pump(const Duration(milliseconds: 400));
      expect(find.text('Pick a ghost'), findsOneWidget);
      expect(t.widget<PendingContent>(find.byType(PendingContent)).pending, isTrue);
      expect(find.textContaining('recorded route yet'), findsNothing);
      candidates.complete([]);
      await t.pumpAndSettle();
      expect(calls, 1);
      expect(find.textContaining('recorded route yet'), findsOneWidget);
    });
  });

  test('gap and time text', () {
    expect(ghostGapText(-12.4), '12 m');
    expect(ghostGapText(1234), '1.2 km');
    expect(ghostTimeText(-8), '8 s');
    expect(ghostTimeText(65), '1:05');
  });

  test('a partial split is labelled by its real stretch, not km 1', () {
    expect(ghostSplitKm(const GhostSplit(1, 0, 1000, 300, 300)), '1');
    expect(ghostSplitKm(const GhostSplit(2, 1000, 2000, 300, 300)), '2');
    expect(ghostSplitKm(const GhostSplit(1, 0, 600, 100, 100)), '0.0-0.6');
    expect(ghostSplitKm(const GhostSplit(1, 100, 1100, 300, 300)), '0.1-1.1');
  });

  testWidgets('a stray keep-alive timer stops with its own session', (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    LiveDraft.debugForget();
    final d1 = LiveDraft.begin(activityByName('running')!);
    var reads = 0;
    var buzzes = 0;
    await t.pumpWidget(_frame(GhostPanel(
      track: track,
      elapsedSec: 0,
      fix: at(0),
      buzz: () async => buzzes++,
      keep: GhostKeep('g@1', ownDraftClock(d1), () {
        reads++;
        return at(0);
      }, paused: () => LiveDraft.current?.pausedAt != null),
    )));
    await t.pumpWidget(_frame(const SizedBox())); // minimised: timer runs
    await t.pump(const Duration(seconds: 2));
    expect(reads, greaterThan(0));
    // Save failed: the draft is kept but paused. The timer must go quiet.
    d1.setPaused(true);
    await t.pump(const Duration(seconds: 2));
    final frozen = reads;
    // A later workout (no ghost) replaces the draft.
    LiveDraft.begin(activityByName('running')!);
    await t.pump(const Duration(seconds: 5));
    expect(reads, frozen, reason: 'the old timer still ticks');
    expect(buzzes, 0);
    LiveDraft.clear();
  });

  testWidgets('a locked phone keeps the race and the buzz going', (t) async {
    addTearDown(() => t.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    int? sec = 0;
    var m = 0.0;
    var buzzes = 0;
    Widget panel() => _frame(GhostPanel(
          track: track,
          elapsedSec: sec!,
          fix: at(m),
          buzz: () async => buzzes++,
          keep: GhostKeep('g@lock', () => sec, () => at(m)),
        ));
    await t.pumpWidget(panel());
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    // 3.6 m/s to 1080 m, then standing still: the ghost (3 m/s) comes past.
    for (var i = 1; i <= 420; i++) {
      sec = i;
      if (i <= 300) m = i * 3.6;
      await t.pump(const Duration(seconds: 1));
    }
    expect(buzzes, 1);
    for (final s in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    await t.pumpWidget(panel());
    expect(gap(t), '180 m behind');
    expect(buzzes, 1, reason: 'the unlock does not buzz again');
    sec = null; // the session is over
    await t.pumpWidget(_frame(const SizedBox()));
  });

  testWidgets('pause then minimise then reopen keeps the race', (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    LiveDraft.debugForget();
    final d = LiveDraft.begin(activityByName('running')!);
    GhostPanel panel(int sec, double m) => GhostPanel(
          track: track,
          elapsedSec: sec,
          fix: at(m),
          keep: GhostKeep('g@2', ownDraftClock(d), () => at(m),
              paused: () => LiveDraft.current?.pausedAt != null),
        );
    await t.pumpWidget(_frame(panel(0, 0)));
    await t.pumpWidget(_frame(panel(450, 1500)));
    await t.pumpWidget(_frame(panel(840, 2800)));
    await t.pumpWidget(_frame(panel(900, 3000))); // ghost needs 1000 s
    expect(find.text('You beat your ghost by 1:40'), findsOneWidget);
    d.setPaused(true);
    await t.pumpWidget(_frame(const SizedBox())); // minimised while paused
    await t.pump(const Duration(seconds: 3));
    await t.pumpWidget(_frame(panel(960, 3000))); // reopened at the line
    expect(find.text('You beat your ghost by 1:40'), findsOneWidget,
        reason: 'the finish gap must survive pause + minimise');
    await t.pumpWidget(_frame(const SizedBox()));
    LiveDraft.clear();
    await t.pump(const Duration(seconds: 3));
  });
}

// The streak screens: tile, sheet body, heat map, share card, home badge.
//
// Each is pumped in both themes at several text scales with fixtures that
// cover the states (no sessions, a Spark teaser, a tier exactly reached, a
// run with kept days, a year). Nothing may overflow, every tap target is at
// least 44 pt, the heat map is one semantics node, and the share card is
// exactly the Story canvas.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/streak/award_tier.dart';
import 'package:openstrap_edge/ui2/streak/streak_card.dart';
import 'package:openstrap_edge/ui2/streak/streak_gallery_screens.dart';
import 'package:openstrap_edge/ui2/streak/streak_heatmap.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';
import 'package:openstrap_edge/ui2/streak/streak_sheet.dart';
import 'package:openstrap_edge/ui2/streak/streak_strings.dart';
import 'package:openstrap_edge/ui2/streak/streak_tile.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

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

final _shot = GlobalKey();

Widget _app(
  Widget child,
  Brightness b, {
  double scale = 1,
  Locale locale = const Locale('en'),
}) => MediaQuery(
  data: MediaQueryData(textScaler: TextScaler.linear(scale)),
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    locale: locale,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: buildTheme(b),
    home: Builder(
      builder: (c) => Scaffold(
        backgroundColor: P.of(c).bg,
        body: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(S.x4),
            child: RepaintBoundary(key: _shot, child: child),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _loadType();
  });

  final fixtures = <String, StreakData>{
    'no sessions': streakFixture(run: 0, history: false),
    '3 days': streakFixture(run: 3, doneToday: false),
    '7 days exactly': streakFixture(run: 7),
    '45 days with kept days': streakFixture(run: 45, missEvery: 9),
    '400 days': streakFixture(run: 400),
  };

  Widget panel(Widget w) => Builder(
    builder: (c) => ColoredBox(
      color: P.of(c).card,
      child: Padding(padding: const EdgeInsets.all(S.x5), child: w),
    ),
  );

  final widgets = <String, Widget Function(StreakData)>{
    'tile': (d) => StreakTile(d, onTap: () {}),
    'sheet body': (d) => panel(StreakSheetBody(d, onShare: (_) {})),
    'heat map': (d) => panel(StreakHeatMap(d)),
    'heat map, card': (d) => ColoredBox(
      color: C.n900,
      child: StreakHeatMap(d, width: kHeatCardW, card: true),
    ),
    'home badge': (d) => StreakHomeBadge(d),
    'card': (d) => Align(alignment: Alignment.topLeft, child: StreakCard(d)),
  };

  group('layout', () {
    for (final scale in const [1.0, 2.0, 3.1]) {
      testWidgets('nothing overflows and every tap target clears 44 pt at '
          '${scale}x', (tester) async {
        tester.view.physicalSize = const Size(390 * 3, 6000 * 3);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);
        for (final b in Brightness.values) {
          for (final f in fixtures.entries) {
            for (final w in widgets.entries) {
              final where = '${w.key} / ${f.key} / ${b.name} / ${scale}x';
              await tester.pumpWidget(_app(w.value(f.value), b, scale: scale));
              await tester.pump();
              expect(tester.takeException(), isNull, reason: where);
              for (final p in tester.widgetList<Pressable>(
                find.byType(Pressable),
              )) {
                if (p.onTap == null) continue;
                final size = tester.getSize(find.byWidget(p));
                expect(size.width, greaterThanOrEqualTo(S.tap), reason: where);
                expect(size.height, greaterThanOrEqualTo(S.tap), reason: where);
              }
            }
          }
        }
      });
    }

    testWidgets('long German strings fit the tile, the card and the sheet', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390 * 3, 6000 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final d = fixtures['45 days with kept days']!;
      for (final scale in const [1.0, 2.0]) {
        for (final w in ['tile', 'sheet body', 'card']) {
          await tester.pumpWidget(
            _app(
              widgets[w]!(d),
              Brightness.light,
              scale: scale,
              locale: const Locale('de'),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull, reason: '$w de ${scale}x');
        }
      }
    });
  });

  group('gallery cases', () {
    // What the component sweep will do to them once the lead merges them.
    for (final scale in const [1.0, 1.4, 2.0, 3.0, 3.1]) {
      testWidgets('build without overflow at ${scale}x', (tester) async {
        tester.view.physicalSize = const Size(390 * 3, 4000 * 3);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);
        for (final e in streakScreensGalleryCases().entries) {
          await tester.pumpWidget(
            _app(e.value, Brightness.light, scale: scale),
          );
          await tester.pump();
          expect(tester.takeException(), isNull, reason: e.key);
          for (final p in tester.widgetList<Pressable>(
            find.byType(Pressable),
          )) {
            if (p.onTap == null) continue;
            final size = tester.getSize(find.byWidget(p));
            expect(
              size.shortestSide,
              greaterThanOrEqualTo(S.tap),
              reason: e.key,
            );
          }
        }
      });
    }
  });

  group('tile', () {
    testWidgets('names the state in one label and hides the parts', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(
        _app(
          StreakTile(fixtures['45 days with kept days']!, onTap: () {}),
          Brightness.light,
        ),
      );
      await tester.pump();
      expect(
        find.bySemanticsLabel(
          RegExp(
            r'^Fire tier, 45 day streak\. Done today\. '
            r'Thunder, locked\. 45 of 60 days\. 15 days to go\.$',
          ),
        ),
        findsOneWidget,
      );
      handle.dispose();
    });

    testWidgets('below 7 days it is the Spark teaser with its progress', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(StreakTile(fixtures['3 days']!, onTap: () {}), Brightness.light),
      );
      expect(find.text('3'), findsOneWidget);
      expect(find.text('Spark in 4 days'), findsOneWidget);
      expect(find.text('3 of 7'), findsOneWidget);
      expect(find.text('Today still open'), findsOneWidget);
    });

    testWidgets('no streak says so and has no progress line', (tester) async {
      await tester.pumpWidget(
        _app(
          StreakTile(fixtures['no sessions']!, onTap: () {}),
          Brightness.light,
        ),
      );
      expect(find.text('No streak yet'), findsOneWidget);
      expect(find.text('Record a workout today (not private) to start one'), findsOneWidget);
      expect(find.textContaining(' in '), findsNothing);
    });

    testWidgets('the top tier has no next-tier line', (tester) async {
      await tester.pumpWidget(
        _app(StreakTile(fixtures['400 days']!, onTap: () {}), Brightness.light),
      );
      expect(find.textContaining(' of '), findsNothing);
      expect(find.text('Done today'), findsOneWidget);
    });
  });

  group('sheet', () {
    testWidgets('the share icon shows only once a tier is held', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390 * 3, 3000 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final handle = tester.ensureSemantics();
      for (final e in fixtures.entries) {
        await tester.pumpWidget(
          _app(StreakSheetBody(e.value, onShare: (_) {}), Brightness.light),
        );
        expect(
          find.bySemanticsLabel('Share streak'),
          e.value.tier >= 0 ? findsOneWidget : findsNothing,
          reason: e.key,
        );
      }
      handle.dispose();
    });

    testWidgets('the share icon calls back with its own context', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390 * 3, 3000 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      BuildContext? got;
      await tester.pumpWidget(
        _app(
          StreakSheetBody(fixtures['7 days exactly']!, onShare: (c) => got = c),
          Brightness.light,
        ),
      );
      await tester.tap(find.bySemanticsLabel('Share streak'));
      expect(got, isNotNull);
    });

    testWidgets('three rows, the heat map and all five tiers', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 3000 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final d = fixtures['45 days with kept days']!;
      await tester.pumpWidget(
        _app(StreakSheetBody(d, onShare: (_) {}), Brightness.light),
      );
      expect(find.text('Best streak'), findsOneWidget);
      expect(find.text('${d.best} days'), findsOneWidget);
      expect(find.text('Active days, last 26 weeks'), findsOneWidget);
      expect(
        find.text('${d.activeDays} of ${d.windowDays} days'),
        findsOneWidget,
      );
      expect(find.text('Tiers earned'), findsOneWidget);
      expect(find.text('2 of 5'), findsOneWidget);
      for (final t in AwardTier.values) {
        expect(find.text(awardTierName(null, t)), findsWidgets, reason: t.name);
      }
      expect(find.text('Thunder in 15 days'), findsWidgets);
      expect(find.text('180 days'), findsOneWidget);
      expect(find.text('365 days'), findsOneWidget);
    });
  });

  group('heat map', () {
    testWidgets('is one semantics node with the day count', (tester) async {
      final handle = tester.ensureSemantics();
      final d = fixtures['45 days with kept days']!;
      await tester.pumpWidget(_app(StreakHeatMap(d), Brightness.light));
      final label =
          'Workout days, last 26 weeks, ${d.activeDays} of ${d.windowDays} days';
      expect(find.bySemanticsLabel(label), findsOneWidget);
      // The month names, legend and cells add no node of their own.
      expect(find.bySemanticsLabel('Less'), findsNothing);
      expect(find.bySemanticsLabel('Jul'), findsNothing);
      handle.dispose();
    });

    testWidgets('puts each day where the rule says, and draws no future', (
      tester,
    ) async {
      // Today is Saturday 19 Dec 2026, so the last column has six cells and
      // the first column starts on Monday 22 Jun.
      final d = buildStreak(
        minutesByDay: {
          '2026-12-19': 65, // level 4, last column, row 5 (Saturday)
          '2026-12-14': 30, // level 2, last column, row 0 (Monday)
          '2026-06-22': 10, // level 1, first column, row 0
        },
        workoutsByDay: {'2026-12-19': 1, '2026-12-14': 1, '2026-06-22': 1},
        today: '2026-12-19',
        weekday: 6,
      );
      tester.view.physicalSize = const Size(400, 400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildTheme(Brightness.dark),
          home: Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(
              key: _shot,
              child: ColoredBox(
                color: C.n900,
                child: StreakHeatMap(d, width: kHeatCardW, card: true),
              ),
            ),
          ),
        ),
      );
      final pal = streakHeatPalette(const P(true), card: true);
      final pitch = kHeatCardW / 26;
      const top = 14.0 + 2.0; // month row + gap
      final px = <(int, int), Color>{};
      await tester.runAsync(() async {
        final b =
            _shot.currentContext!.findRenderObject() as RenderRepaintBoundary;
        final img = await b.toImage();
        final bytes = (await img.toByteData())!;
        Color at(int col, int row) {
          final x = (col * pitch + pitch * .42).floor();
          final y = (top + row * pitch + pitch * .42).floor();
          final o = (y * img.width + x) * 4;
          return Color.fromARGB(
            255,
            bytes.getUint8(o),
            bytes.getUint8(o + 1),
            bytes.getUint8(o + 2),
          );
        }

        px[(25, 5)] = at(25, 5);
        px[(25, 0)] = at(25, 0);
        px[(0, 0)] = at(0, 0);
        px[(25, 6)] = at(25, 6); // Sunday: still to come
        px[(1, 1)] = at(1, 1); // a day with nothing
      });
      bool near(Color a, Color b) =>
          (a.r - b.r).abs() * 255 < 2 &&
          (a.g - b.g).abs() * 255 < 2 &&
          (a.b - b.b).abs() * 255 < 2;
      expect(near(px[(25, 5)]!, pal[4]), isTrue, reason: 'level 4');
      expect(near(px[(25, 0)]!, pal[2]), isTrue, reason: 'level 2');
      expect(near(px[(0, 0)]!, pal[1]), isTrue, reason: 'level 1');
      expect(near(px[(1, 1)]!, pal[0]), isTrue, reason: 'empty');
      expect(near(px[(25, 6)]!, C.n900), isTrue, reason: 'future is not drawn');
    });

    test('the palette steps are monotonic in both themes', () {
      double luma(Color c) => c.computeLuminance();
      final light = streakHeatPalette(const P(false));
      final dark = streakHeatPalette(const P(true));
      for (var i = 1; i < 5; i++) {
        expect(
          luma(light[i]),
          lessThan(luma(light[i - 1])),
          reason: 'light level $i is darker',
        );
        expect(
          luma(dark[i]),
          greaterThan(luma(dark[i - 1])),
          reason: 'dark level $i is brighter',
        );
      }
    });
  });

  group('share card', () {
    testWidgets('lays out at 300 x 533.33 pt and exports 1080 x 1920 px', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390 * 3, 800 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final cardKey = GlobalKey();
      await tester.pumpWidget(
        _app(
          Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(
              key: cardKey,
              child: StreakCard(fixtures['45 days with kept days']!),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      final size = tester.getSize(find.byType(StreakCard));
      expect(size.width, 300);
      expect(size.height, closeTo(300 * 16 / 9, 1e-9));
      late int w, h;
      await tester.runAsync(() async {
        final boundary =
            cardKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
        final img = await boundary.toImage(pixelRatio: kStreakCardRatio);
        w = img.width;
        h = img.height;
        img.dispose();
      });
      expect((w, h), (1080, 1920));
    });

    testWidgets('is dark and square whatever the theme and the text scale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390 * 3, 800 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      for (final b in Brightness.values) {
        await tester.pumpWidget(
          _app(
            Align(
              alignment: Alignment.topLeft,
              child: StreakCard(fixtures['400 days']!),
            ),
            b,
            scale: 3,
          ),
        );
        await tester.pump();
        expect(tester.getSize(find.byType(StreakCard)).width, 300);
        final box = tester.widget<ColoredBox>(
          find
              .descendant(
                of: find.byType(StreakCard),
                matching: find.byType(ColoredBox),
              )
              .first,
        );
        expect(box.color, C.n900);
        expect(
          find.descendant(
            of: find.byType(StreakCard),
            matching: find.byType(PhysicalModel),
          ),
          findsNothing,
          reason: 'no shadow',
        );
      }
    });

    testWidgets('prints no personal data', (tester) async {
      await tester.pumpWidget(
        _app(
          Align(
            alignment: Alignment.topLeft,
            child: StreakCard(fixtures['45 days with kept days']!),
          ),
          Brightness.light,
        ),
      );
      final texts = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byType(StreakCard),
              matching: find.byType(Text),
            ),
          )
          .map((t) => t.data ?? '')
          .join(' | ');
      expect(texts, contains('openstrap.org'));
      expect(texts, isNot(contains('bpm')));
      expect(texts, isNot(contains('kg')));
    });
  });

  group('strings', () {
    testWidgets('a date range prints the year once when it can', (
      tester,
    ) async {
      late String same, across;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (c) {
              same = streakDateRange(
                c,
                DateTime(2026, 6, 22),
                DateTime(2026, 12, 19),
              );
              across = streakDateRange(
                c,
                DateTime(2025, 12, 22),
                DateTime(2026, 6, 19),
              );
              return const SizedBox();
            },
          ),
          Brightness.light,
        ),
      );
      expect(same, 'Jun 22 \u2013 Dec 19, 2026');
      expect(across, 'Dec 22, 2025 \u2013 Jun 19, 2026');
    });

    test('tier names and numerals', () {
      expect(awardTierName(null, AwardTier.phoenix), 'Phoenix');
      expect(awardTierName(null, AwardTier.spark), 'Spark');
      expect(streakNumStyle(F.n48).letterSpacing, closeTo(-0.96, 1e-9));
      expect(streakNumStyle(F.n17).letterSpacing, F.n17.letterSpacing);
    });
  });
}

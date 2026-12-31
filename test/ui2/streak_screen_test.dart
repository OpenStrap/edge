// The streak is a pushed page with the app's back bar, not a bottom sheet:
// a sheet that fills a tall scroll view cannot be swiped away.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/streak/award_hero.dart';
import 'package:openstrap_edge/ui2/streak/award_tier.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';
import 'package:openstrap_edge/ui2/streak/streak_sheet.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

String _d(int back) {
  final t = DateTime(2026, 12, 22).subtract(Duration(days: back));
  return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
}

StreakData _run(int days) => buildStreak(
      minutesByDay: {for (var b = 0; b < days; b++) _d(b): 30},
      workoutsByDay: {for (var b = 0; b < days; b++) _d(b): 1},
      today: _d(0),
      weekday: 1,
    );

Future<void> _open(WidgetTester t, StreakData d, {double textScale = 1}) async {
  await t.pumpWidget(MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: buildTheme(Brightness.light),
    builder: (c, child) => MediaQuery(
      data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: Builder(
      builder: (c) => Scaffold(
        body: TextButton(onPressed: () => openStreak(c, d), child: const Text('open')),
      ),
    ),
  ));
  await t.tap(find.text('open'));
  await _settle(t);
}

// The award art loops forever, so the page never "settles": pump the route
// transition by time instead.
Future<void> _settle(WidgetTester t) async {
  await t.pump();
  await t.pump(const Duration(milliseconds: 700));
}

void main() {
  testWidgets('opens as a page with a back button, and back returns', (t) async {
    await _open(t, _run(40));
    expect(find.byType(StreakScreen), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.byIcon(LucideIcons.chevronLeft), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.chevronLeft));
    await _settle(t);
    expect(find.byType(StreakScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('the share icon shows once a tier is held, not before', (t) async {
    await _open(t, _run(40));
    expect(find.byIcon(LucideIcons.share), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.chevronLeft));
    await _settle(t);
    await _open(t, _run(3));
    expect(find.byIcon(LucideIcons.share), findsNothing);
  });

  void screen(WidgetTester t, Size size) {
    t.view.physicalSize = size * 3;
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  // The tier shelf further down has small awards of its own.
  Finder hero() => find.byType(AwardHero).first;

  test('the hero size on a phone, a small phone, a tablet and on its side', () {
    expect(streakHeroSize(const Size(390, 844)), closeTo(280.8, .01));
    expect(streakHeroSize(const Size(320, 568)), closeTo(230.4, .01));
    expect(streakHeroSize(const Size(820, 1180)), 320);
    expect(streakHeroSize(const Size(844, 390)), 234);
  });

  testWidgets('the award is the hero: big, centred, above the count',
      (t) async {
    screen(t, const Size(390, 844));
    await _open(t, _run(40));
    final award = t.widget<AwardHero>(hero());
    expect(award.tier, AwardTier.fire);
    expect(award.mode, AwardMode.idle);
    final box = t.getRect(hero());
    expect(box.width, closeTo(280.8, .01));
    expect(box.center.dx, closeTo(195, .5));
    expect(t.getTopLeft(find.text('40')).dy, greaterThan(box.bottom));
  });

  testWidgets('an earned tier is not read out as the current streak',
      (t) async {
    screen(t, const Size(390, 3000));
    // 40 days, a long gap, then 3 days.
    final days = [for (var b = 0; b < 3; b++) b, for (var b = 20; b < 60; b++) b];
    final d = buildStreak(
      minutesByDay: {for (final b in days) _d(b): 30},
      workoutsByDay: {for (final b in days) _d(b): 1},
      today: _d(0),
      weekday: 1,
    );
    expect((d.days, d.bestTier), (3, AwardTier.fire.index));
    await _open(t, d);
    expect(find.bySemanticsLabel(RegExp('30 day streak')), findsNothing);
    expect(find.bySemanticsLabel(RegExp('Fire, 30 days')), findsOneWidget);
  });

  testWidgets('no tier yet: the locked teaser is the hero', (t) async {
    screen(t, const Size(390, 844));
    await _open(t, _run(3));
    final award = t.widget<AwardHero>(hero());
    expect(award.tier, AwardTier.spark);
    expect(award.mode, AwardMode.locked);
    expect(award.warmth, greaterThan(0));
    expect(award.size, closeTo(280.8, .01));
  });

  for (final (name, size) in [
    ('320 wide', const Size(320, 568)),
    ('a phone on its side', const Size(844, 390)),
  ]) {
    testWidgets('$name with large text: nothing overflows, the end is reachable',
        (t) async {
      screen(t, size);
      await _open(t, _run(40), textScale: 3.1);
      expect(t.takeException(), isNull);
      final page = t
          .state<ScrollableState>(find
              .descendant(
                  of: find.byType(StreakScreen),
                  matching: find.byType(Scrollable))
              .first)
          .position;
      expect(page.maxScrollExtent, greaterThan(0));
      page.jumpTo(page.maxScrollExtent);
      await t.pump();
      expect(t.takeException(), isNull);
      expect(t.getRect(find.byType(StreakSheetBody)).bottom,
          lessThanOrEqualTo(size.height));
    });
  }
}

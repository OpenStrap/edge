import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/reading_actions.dart';
import 'package:openstrap_edge/ui2/theme.dart';

import '../support/loading_tabs_repo.dart';

// why: Home and Sleep share one reading action; each tab must draw it as the
// centred calendar pill in its own accent, and as the red refresh pill when
// the stored read fails, with real repository reads behind both states.
// catches: a bare left-aligned link, a fixed colour across tabs, or a failure
// that keeps the calendar icon.
typedef Tab = ({String name, Color accent, Widget screen, String Function(String) key});

final tabs = <Tab>[
  (name: 'Home', accent: C.domHome, screen: const HomeScreen(hour: 9),
      key: (d) => 'home:$d'),
  (name: 'Sleep', accent: C.domSleep,
      screen: SleepDetail(embedded: true, day: loadingYesterday),
      key: (d) => 'sleep:$d'),
];

Color ink(WidgetTester t, Color accent) =>
    P.of(t.element(find.byType(ReadingActions))).on(accent);

void expectCentred(WidgetTester t) {
  final slot = t.getRect(find.byType(ReadingActions));
  final pill = t.getRect(find.descendant(
      of: find.byType(ReadingActions), matching: find.byType(TextButton)));
  expect(pill.center.dx, moreOrLessEquals(slot.center.dx, epsilon: 0.5));
}

void main() {
  for (final tab in tabs) {
    testWidgets('${tab.name}: Back to today is the centred calendar pill in the tab accent',
        (t) async {
      final repo = LoadingTabsRepo();
      await mountLoadingTab(t, repo, tab.screen);
      selectLoadingDay(t, loadingOlder);
      await loadingFrames(t);
      await t.pump(const Duration(seconds: 1));
      final icon = find.descendant(of: find.byType(ReadingActions),
          matching: find.byIcon(LucideIcons.calendarDays));
      expect(icon, findsOneWidget);
      final want = ink(t, tab.accent);
      expect(t.widget<Icon>(icon).color, want);
      expect(t.renderObject<RenderParagraph>(find.text('Back to today'))
          .text.style?.color, want);
      expectCentred(t);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('${tab.name}: a failed read turns the pill into a red retry',
        (t) async {
      final repo = LoadingTabsRepo();
      final app = await mountLoadingTab(t, repo, tab.screen);
      selectLoadingDay(t, loadingOlder);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      final failed = repo.hold(tab.key(loadingOlder));
      app.bumpInsights();
      await t.pump();
      failed.completeError(StateError('stored read unavailable'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      final scope = find.byType(ReadingActions);
      expect(find.descendant(of: scope,
          matching: find.byIcon(LucideIcons.calendarDays)), findsNothing);
      final icon = find.descendant(of: scope,
          matching: find.byIcon(LucideIcons.refreshCw));
      expect(icon, findsOneWidget);
      final red = ink(t, C.red);
      expect(t.widget<Icon>(icon).color, red);
      expect(t.renderObject<RenderParagraph>(find.descendant(
          of: scope, matching: find.text('Try again'))).text.style?.color, red);
      expectCentred(t);
      await t.pumpWidget(const SizedBox());
    });
  }
}

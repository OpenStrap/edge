import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/ui2/skeleton/reading_actions.dart';
import 'package:openstrap_edge/ui2/theme.dart';

// why: the loading work turned "Back to today" into a bare left-aligned text
// link; the owner wants the pill back: a calendar icon in the tab's accent,
// centred, and a refresh icon with red text when the read failed.
Future<void> pumpActions(WidgetTester t,
    {required Color accent, bool failed = false, bool showBack = true}) =>
  t.pumpWidget(MaterialApp(
    theme: ThemeData(brightness: Brightness.light),
    home: Scaffold(body: Column(children: [
      ReadingActions(
        failed: failed,
        showBack: showBack,
        accent: accent,
        backLabel: 'Back to today',
        onBack: () {},
        onRetry: () {},
      ),
    ])),
  ));

Color? textColor(WidgetTester t, String text) =>
    t.renderObject<RenderParagraph>(find.text(text)).text.style?.color;

Color expected(WidgetTester t, Color accent) =>
    P.of(t.element(find.byType(ReadingActions))).on(accent);

void main() {
  for (final (tab, accent) in [('Home', C.domHome), ('Sleep', C.domSleep)]) {
    testWidgets('$tab: calendar icon and label take the tab accent', (t) async {
      await pumpActions(t, accent: accent);
      final icon = find.byIcon(LucideIcons.calendarDays);
      expect(icon, findsOneWidget);
      final want = expected(t, accent);
      expect(t.widget<Icon>(icon).color, want);
      expect(textColor(t, 'Back to today'), want);
    });
  }

  testWidgets('the two tab accents give different colours', (t) async {
    await pumpActions(t, accent: C.domHome);
    final home = t.widget<Icon>(find.byIcon(LucideIcons.calendarDays)).color;
    await pumpActions(t, accent: C.domSleep);
    final sleep = t.widget<Icon>(find.byIcon(LucideIcons.calendarDays)).color;
    expect(home, isNot(sleep));
  });

  testWidgets('the pill is centred in its 48 dp slot', (t) async {
    await pumpActions(t, accent: C.domHome);
    final slot = t.getRect(find.byType(ReadingActions));
    expect(slot.height, 48);
    final pill = t.getRect(find.byType(TextButton));
    expect(pill.center.dx, moreOrLessEquals(slot.center.dx, epsilon: 0.5));
    expect(pill.width, lessThan(slot.width / 2));
  });

  // why: on today there is no pill, and a reserved blank band under the day bar
  // read as a layout bug; the slot opens only when a pill needs it.
  testWidgets('the slot collapses with no pill and opens when one is needed',
      (t) async {
    await pumpActions(t, accent: C.domHome, showBack: false);
    expect(t.getRect(find.byType(ReadingActions)).height, 0);
    expect(find.byType(TextButton), findsNothing);

    await pumpActions(t, accent: C.domHome, showBack: true);
    await t.pumpAndSettle();
    expect(t.getRect(find.byType(ReadingActions)).height, 48);

    await pumpActions(t, accent: C.domHome, showBack: false);
    await t.pumpAndSettle();
    expect(t.getRect(find.byType(ReadingActions)).height, 0);

    await pumpActions(t, accent: C.domHome, showBack: false, failed: true);
    await t.pumpAndSettle();
    expect(t.getRect(find.byType(ReadingActions)).height, 48);
  });

  // why: CodeRabbit on #1212/#1213: vertical padding inside the fixed 48 dp
  // slot left 24 dp for the label, clipping it from about 1.34x text size.
  for (final failed in [false, true]) {
    testWidgets('the ${failed ? 'retry' : 'back'} label is not clipped at 2x text',
        (t) async {
      await t.pumpWidget(MaterialApp(
          builder: (c, child) => MediaQuery(
            data: MediaQuery.of(c).copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(body: Column(children: [
            ReadingActions(
              failed: failed,
              showBack: true,
              accent: C.domHome,
              backLabel: 'Back to today',
              onBack: () {},
              onRetry: () {},
            ),
          ])),
      ));
      final label = t.renderObject<RenderParagraph>(
          find.text(failed ? 'Try again' : 'Back to today'));
      expect(label.size.height,
          greaterThanOrEqualTo(label.getMinIntrinsicHeight(label.size.width)));
    });
  }

  testWidgets('a failed read shows a refresh icon and red text', (t) async {
    await pumpActions(t, accent: C.domSleep, failed: true);
    expect(find.byIcon(LucideIcons.calendarDays), findsNothing);
    final icon = find.byIcon(LucideIcons.refreshCw);
    expect(icon, findsOneWidget);
    final red = expected(t, C.red);
    expect(t.widget<Icon>(icon).color, red);
    expect(textColor(t, 'Try again'), red);
    final slot = t.getRect(find.byType(ReadingActions));
    expect(t.getRect(find.byType(TextButton)).center.dx,
        moreOrLessEquals(slot.center.dx, epsilon: 0.5));
  });

  testWidgets('today with nothing failed draws no pill', (t) async {
    await pumpActions(t, accent: C.domHome, showBack: false);
    expect(find.byType(TextButton), findsNothing);
    // no pill, no slot: the band used to stay 48 dp tall and read as a gap
    expect(t.getRect(find.byType(ReadingActions)).height, 0);
  });
}

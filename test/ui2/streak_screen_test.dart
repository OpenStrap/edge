// The streak is a pushed page with the app's back bar, not a bottom sheet:
// a sheet that fills a tall scroll view cannot be swiped away.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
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

Future<void> _open(WidgetTester t, StreakData d) async {
  await t.pumpWidget(MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: buildTheme(Brightness.light),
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
}

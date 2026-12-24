// The share card is captured from an overlay entry, where no Material sits
// above it. Text there is drawn with the framework's fallback style, a yellow
// double underline, and the exported image keeps it. The card's own tests sit
// inside a Scaffold, which hides the problem, so this builds the real entry.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/streak/streak_card.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

String _d(int back) {
  final t = DateTime(2026, 12, 22).subtract(Duration(days: back));
  return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
}

void main() {
  testWidgets('text on the exported card carries no underline', (t) async {
    final data = buildStreak(
      minutesByDay: {for (var b = 0; b < 40; b++) _d(b): 30},
      workoutsByDay: {for (var b = 0; b < 40; b++) _d(b): 1},
      today: _d(0),
      weekday: 1,
    );
    late BuildContext ctx;
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: buildTheme(Brightness.dark),
      home: Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      }),
    ));
    final entry = streakCardOverlayEntry(GlobalKey(), data);
    Overlay.of(ctx).insert(entry);
    await t.pump();
    final texts = find.descendant(of: find.byType(StreakCard), matching: find.byType(Text));
    expect(texts, findsWidgets);
    for (final e in texts.evaluate()) {
      final w = e.widget as Text;
      final style = DefaultTextStyle.of(e).style.merge(w.style);
      expect(style.decoration ?? TextDecoration.none, TextDecoration.none,
          reason: '"${w.data}" would be underlined in the exported image');
    }
    entry.remove();
  });
}

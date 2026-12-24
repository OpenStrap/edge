// The Today streak card is drawn from the workout list, not the load model, so
// it must declare itself Fast: under a ShownScope an unkeyed region asserts in
// debug and the card loses its number.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';
import 'package:openstrap_edge/ui2/streak/streak_tile.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _Source extends ChangeNotifier implements SectionSource {
  @override
  SectionState<Object?>? section(Object key) => null;
}

String _d(int back) {
  final t = DateTime(2026, 12, 22).subtract(Duration(days: back));
  return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
}

void main() {
  testWidgets('the Home streak card shows its number under a ShownScope', (t) async {
    final data = buildStreak(
      minutesByDay: {for (var b = 0; b < 12; b++) _d(b): 30},
      workoutsByDay: {for (var b = 0; b < 12; b++) _d(b): 1},
      today: _d(0),
      weekday: 1,
    );
    final source = _Source();
    addTearDown(source.dispose);
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: buildTheme(Brightness.light),
      home: Scaffold(
        body: ShownScope(
          source: source,
          builder: (_) => StreakHomeCard(data, onTap: () {}),
        ),
      ),
    ));
    expect(t.takeException(), isNull);
    expect(find.text('12'), findsOneWidget);
  });
}

// The unlock sheet's behaviour around it: a tier reached while another route
// covers the screen is held back and offered later, and the sheet stays usable
// on a short screen without taking the swipe-down on a normal one.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/streak/award_tier.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';
import 'package:openstrap_edge/ui2/streak/streak_unlock.dart';
import 'package:openstrap_edge/ui2/streak/streak_unlock_gate.dart';
import 'package:openstrap_edge/ui2/streak/streak_unlock_sheet.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _d(int back) {
  final t = DateTime(2026, 12, 22).subtract(Duration(days: back));
  return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
}

StreakData _fire() => buildStreak(
      minutesByDay: {for (var b = 0; b < 40; b++) _d(b): 30},
      workoutsByDay: {for (var b = 0; b < 40; b++) _d(b): 1},
      today: _d(0),
      weekday: 1,
    );

Widget _app(Widget home) => MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: buildTheme(Brightness.light),
      home: Scaffold(body: home),
    );

void main() {
  setUp(() async {
    debugResetStreakGate();
    SharedPreferences.setMockInitialValues({'streak.tier_shown': 0});
    await Prefs.ensureLoaded();
    await Prefs.reload();
  });

  testWidgets('a tier reached under another route is held back, then shown when uncovered',
      (t) async {
    final d = _fire();
    late BuildContext covered, open;
    await t.pumpWidget(_app(Column(children: [
      TickerMode(enabled: false, child: Builder(builder: (c) { covered = c; return const SizedBox(); })),
      Builder(builder: (c) { open = c; return const SizedBox(); }),
    ])));
    expect(maybeShowStreakUnlock(covered, d), isTrue, reason: 'held back, caller must ask again');
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byType(StreakUnlockSheet), findsNothing);
    expect(Prefs.getInt('streak.tier_shown', -2), 0, reason: 'the marker is not spent on a held-back tier');
    expect(hasPendingStreakTier(d), isTrue);

    expect(maybeShowStreakUnlock(open, d), isFalse);
    await t.pump(const Duration(milliseconds: 600));
    expect(find.byType(StreakUnlockSheet), findsOneWidget);
    expect(Prefs.getInt('streak.tier_shown', -2), 1);
    // Close it so the next test starts with no sheet up.
    Navigator.of(t.element(find.byType(StreakUnlockSheet))).pop();
    await t.pump(const Duration(milliseconds: 600));
    expect(find.byType(StreakUnlockSheet), findsNothing);
  });

  Future<void> sheet(WidgetTester t, double height) async {
    t.view.physicalSize = Size(360, height);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(_app(Align(
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: height),
        child: StreakUnlockSheet(
          tier: AwardTier.fire,
          days: 39,
          next: nextTierOf(39),
          levels: List.filled(14, 2),
          onShare: () {},
          onDone: () {},
        ),
      ),
    )));
    await t.pump(const Duration(milliseconds: 600));
  }

  testWidgets('on a short screen Done and Share can still be reached', (t) async {
    await sheet(t, 380);
    await t.scrollUntilVisible(find.text('Share'), 100,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Done'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('on a normal screen nothing scrolls, so the swipe-down is not taken',
      (t) async {
    await sheet(t, 900);
    final position = t.state<ScrollableState>(find.byType(Scrollable).first).position;
    expect(position.maxScrollExtent, 0);
    expect(t.takeException(), isNull);
  });
}

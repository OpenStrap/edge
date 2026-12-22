// A settings re-read that lands just after the "shown" write must not replay
// the unlock sheet on the next screen.
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/streak/award_tier.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';
import 'package:openstrap_edge/ui2/streak/streak_unlock_gate.dart';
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

void main() {
  setUp(() async {
    debugResetStreakGate();
    SharedPreferences.setMockInitialValues({'streak.tier_shown': 0});
    await Prefs.ensureLoaded();
    await Prefs.reload();
  });

  test('plays once even if a re-read puts the old value back', () {
    final d = _fire();
    expect(tierToCelebrate(d), AwardTier.fire);
    markStreakTierShown(AwardTier.fire);
    // The stale re-read: the stored value is the old one again.
    Prefs.setInt(Prefs.streakTierShown, 0);
    expect(tierToCelebrate(d), isNull);
  });

  test('a higher tier still plays after a lower one was shown', () {
    markStreakTierShown(AwardTier.fire);
    final d = buildStreak(
      minutesByDay: {for (var b = 0; b < 65; b++) _d(b): 30},
      workoutsByDay: {for (var b = 0; b < 65; b++) _d(b): 1},
      today: _d(0),
      weekday: 1,
    );
    expect(tierToCelebrate(d), AwardTier.thunder);
  });
}

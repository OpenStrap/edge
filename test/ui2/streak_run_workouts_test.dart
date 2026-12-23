// The share card's "Workouts" is the workouts inside the current streak, not a
// window total: a 39 day streak shows the workouts of those 39 days.
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';

String _d(int back) {
  final t = DateTime(2026, 12, 22).subtract(Duration(days: back));
  return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
}

void main() {
  test('counts the workouts inside the current run only', () {
    // Days 0..9 are one run (two workouts a day on day 3, one otherwise);
    // day 10 is missed and 11 is missed, so the run before it does not count.
    final workouts = {
      for (var b = 0; b < 10; b++) _d(b): b == 3 ? 2 : 1,
      for (var b = 12; b < 20; b++) _d(b): 5,
    };
    final minutes = {for (final k in workouts.keys) k: 30};
    final d = buildStreak(
      minutesByDay: minutes,
      workoutsByDay: workouts,
      today: _d(0),
      weekday: 1,
    );
    expect(d.days, 10);
    expect(d.streakWorkouts, 11);
    expect(d.workouts, greaterThan(d.streakWorkouts),
        reason: 'the window total still includes the older run');
  });

  test('no streak, no streak workouts', () {
    final d = buildStreak(
      minutesByDay: {_d(5): 30},
      workoutsByDay: {_d(5): 3},
      today: _d(0),
      weekday: 1,
    );
    expect(d.days, 0);
    expect(d.streakWorkouts, 0);
  });
}

// streak_logic.dart: the activity streak as a pure function of workout days.
//
// Rule (owner, Dec 22): a local calendar day counts when it has at least one
// workout. The streak is the number of counted days in the current run,
// walking back from today. Today still open never breaks it. A missed day is
// KEPT (it does not break the run and is not added to the count) when the day
// before it is counted and no other day was kept in the 6 days after it, so one
// miss a week is free and two in a row, or two inside a week, end the run.
//
// Nothing here is stored: it is recomputed from sessions, so importing or
// backfilling a workout changes it. No dart:ui, no Flutter, no I/O.

import '../../data/day_label.dart';

/// Streak lengths that earn a tier, in order: a week, a month, two months,
/// six months, a year.
const List<int> kStreakTierDays = [7, 30, 60, 180, 365];

/// How many weeks the heat map and the "active days" row look back.
const int kStreakWeeks = 26;

/// What a calendar day was, for the rule above.
enum StreakDay {
  /// At least one workout.
  active,

  /// No workout.
  missed,

  /// No workout, but the app had said "Rest today". Only used when the caller
  /// supplies rest days.
  rest,

  /// Today, with no workout yet. Never breaks the run.
  open,
}

/// How a rest day is treated.
enum StreakRestMode {
  /// Kept free: it neither breaks the run nor uses the weekly allowance.
  free,

  /// Like any other missed day.
  ordinary,

  /// Ends the run.
  breaks,
}

class StreakResult {
  /// Counted days in the current run.
  final int days;

  /// Indexes (into the cell list, oldest first) of missed days kept inside the
  /// current run. These are the outlined cells on the heat map.
  final List<int> kept;

  /// Index of the first cell of the current run.
  final int from;

  const StreakResult(this.days, this.kept, this.from);
}

/// The streak for [cells] (oldest first, last = today). Direct port of the
/// reviewed design rule; see the file header.
StreakResult streakOf(
  List<StreakDay> cells, {
  StreakRestMode rest = StreakRestMode.free,
}) {
  var i = cells.length - 1;
  var n = 0;
  int? lastBridge;
  final kept = <int>[];
  while (i >= 0 && cells[i] == StreakDay.open) {
    i--;
  }
  for (; i >= 0; i--) {
    final d = cells[i];
    if (d == StreakDay.active) {
      n++;
      continue;
    }
    if (d == StreakDay.rest && rest == StreakRestMode.breaks) break;
    final free = d == StreakDay.rest && rest == StreakRestMode.free;
    final canKeep = i > 0 &&
        cells[i - 1] == StreakDay.active &&
        (lastBridge == null || lastBridge - i >= 7);
    if (!(free || canKeep)) break;
    kept.add(i);
    if (!free) lastBridge = i;
  }
  return StreakResult(n, kept, i + 1);
}

/// The longest streak ever reached: the best of [streakOf] over every prefix of
/// [cells], in one pass over them instead of one scan per prefix.
///
/// A run's length at a worked day depends only on the cells to its left, so it
/// is carried forward: [base] is what the latest missed day, kept as a bridge,
/// brings in from further left, and [since] counts the workout days after it.
/// What a bridge brings in is read from [bridged], filled as each missed day
/// goes by. A prefix that ends on a missed or rest day never beats the one
/// before it, because a bridge only makes later bridges stricter.
int bestStreakOf(
  List<StreakDay> cells, {
  StreakRestMode rest = StreakRestMode.free,
}) {
  final n = cells.length;
  // bridged[i]: workout days in the run that continues left of a missed day i
  // kept as its latest bridge.
  final bridged = List<int>.filled(n, 0);
  var best = 0, base = 0, since = 0;
  for (var i = 0; i < n; i++) {
    final c = cells[i];
    if (c == StreakDay.active) {
      since++;
      if (base + since > best) best = base + since;
      continue;
    }
    if (c == StreakDay.open) continue;
    if (c == StreakDay.rest && rest == StreakRestMode.free) continue;
    if (c == StreakDay.rest && rest == StreakRestMode.breaks) {
      base = 0;
      since = 0;
      continue;
    }
    // A missed day, or a rest day that counts as one.
    var a = 0, k = i - 1;
    while (k >= 0) {
      final d = cells[k];
      if (d == StreakDay.active) {
        a++;
        k--;
        continue;
      }
      if (d == StreakDay.rest && rest == StreakRestMode.breaks) break;
      if (d == StreakDay.rest && rest == StreakRestMode.free) {
        k--;
        continue;
      }
      if (k > 0 && cells[k - 1] == StreakDay.active && i - k >= 7) {
        a += bridged[k];
      }
      break;
    }
    bridged[i] = a;
    base = i > 0 && cells[i - 1] == StreakDay.active ? a : 0;
    since = 0;
  }
  return best;
}

/// Index of the tier held at [days], or -1 before the first tier.
int tierIndexOf(int days) {
  var t = -1;
  for (var i = 0; i < kStreakTierDays.length; i++) {
    if (days >= kStreakTierDays[i]) t = i;
  }
  return t;
}

/// Where the streak stands against the next tier. Null at the top tier.
class NextTier {
  /// Index of the next tier.
  final int tier;

  /// Days that tier needs.
  final int need;

  /// Days still to go.
  final int left;

  /// Progress from the tier already held (or from 0) to the next one, 0..1.
  /// This is the progress bar's fraction.
  final double fraction;

  const NextTier(this.tier, this.need, this.left, this.fraction);
}

NextTier? nextTierOf(int days) {
  final held = tierIndexOf(days);
  final next = held + 1;
  if (next >= kStreakTierDays.length) return null;
  final need = kStreakTierDays[next];
  final from = held < 0 ? 0 : kStreakTierDays[held];
  return NextTier(next, need, need - days, (days - from) / (need - from));
}

/// How warm the next locked tier's ember is, 0..0.85. Cold when far away, and
/// the last two days add a step (a coal about to catch). Uses the progress
/// toward the tier's own day count, not the bar's fraction.
double lockWarmth(int days, int need) {
  final left = need - days;
  if (left <= 0) return 0.85;
  final p = days / need;
  final w = 0.5 * p * p + (left == 1 ? 0.38 : (left == 2 ? 0.2 : 0));
  return w > 0.85 ? 0.85 : w;
}

/// The reduce-motion version of [lockWarmth]: fixed steps, nothing animates.
double lockWarmthStep(double warmth) {
  if (warmth <= 0) return 0;
  if (warmth < 0.12) return 0.08;
  if (warmth < 0.3) return 0.2;
  if (warmth < 0.5) return 0.38;
  if (warmth < 0.7) return 0.6;
  return 0.82;
}

/// Heat-map level for a day's workout minutes: 0 empty, 1 is 1-19 minutes,
/// 2 is 20-39, 3 is 40-59, 4 is 60 or more. Fixed, not relative to the user.
int heatLevelOf(int minutes) {
  if (minutes <= 0) return 0;
  if (minutes < 20) return 1;
  if (minutes < 40) return 2;
  if (minutes < 60) return 3;
  return 4;
}

/// Everything the tile, sheet, heat map and share card read.
class StreakData {
  /// Counted days in the current run.
  final int days;

  /// Longest run over all stored history, under the same rule.
  final int best;

  /// Index of the tier held now (-1 before the first).
  final int tier;

  /// Highest tier index the longest run has reached (-1 before the first).
  final int bestTier;

  /// Whether today already has a workout.
  final bool doneToday;

  /// Whether any workout exists at all.
  final bool hasAnySession;

  /// Workout minutes by local day label, for the last [kStreakWeeks] weeks.
  final Map<String, int> minutes;

  /// Day labels kept inside the current run (outlined on the heat map).
  final Set<String> keptDays;

  /// Local label of today.
  final String today;

  /// Days with a workout in the heat-map window, and the window's length in
  /// days (25 whole weeks plus the days of this week so far).
  final int activeDays;
  final int windowDays;

  /// Workouts in the window.
  final int workouts;

  /// Workouts inside the current run (the streak the number above counts).
  final int streakWorkouts;

  const StreakData({
    required this.days,
    required this.best,
    required this.tier,
    required this.bestTier,
    required this.doneToday,
    required this.hasAnySession,
    required this.minutes,
    required this.keptDays,
    required this.today,
    required this.activeDays,
    required this.windowDays,
    required this.workouts,
    this.streakWorkouts = 0,
  });

  NextTier? get next => nextTierOf(days);
}

/// Builds [StreakData] from workout minutes keyed by local day label
/// ('YYYY-MM-DD') and the workout count per day. [today] is the local label
/// of today and [weekday] its weekday (Monday = 1). Days after [today] are
/// ignored. [restDays] (optional) are days the app told the user to rest.
StreakData buildStreak({
  required Map<String, int> minutesByDay,
  required Map<String, int> workoutsByDay,
  required String today,
  required int weekday,
  Set<String> restDays = const {},
  StreakRestMode rest = StreakRestMode.free,
}) {
  final counted = <String>{
    for (final e in workoutsByDay.entries)
      if (e.value > 0 && e.key.compareTo(today) <= 0) e.key,
  };
  if (counted.isEmpty) {
    return StreakData(
      days: 0,
      best: 0,
      tier: -1,
      bestTier: -1,
      doneToday: false,
      hasAnySession: false,
      minutes: const {},
      keptDays: const {},
      today: today,
      activeDays: 0,
      windowDays: (kStreakWeeks - 1) * 7 + weekday,
      workouts: 0,
    );
  }
  final first = counted.reduce((a, b) => a.compareTo(b) < 0 ? a : b);
  final span = calendarDaysBetween(
    DateTime.parse(first),
    DateTime.parse(today),
  );
  // Cells oldest first: index 0 is [first], the last is [today].
  final labels = <String>[
    for (var k = span; k >= 0; k--) dayLabelBefore(today, k)!,
  ];
  final cells = <StreakDay>[
    for (final l in labels)
      if (counted.contains(l))
        StreakDay.active
      else if (l == today)
        StreakDay.open
      else if (restDays.contains(l))
        StreakDay.rest
      else
        StreakDay.missed,
  ];
  final cur = streakOf(cells, rest: rest);
  final best = bestStreakOf(cells, rest: rest);
  final windowDays = (kStreakWeeks - 1) * 7 + weekday;
  final windowStart = dayLabelBefore(today, windowDays - 1)!;
  final inWindow = <String, int>{
    for (final e in minutesByDay.entries)
      if (e.key.compareTo(windowStart) >= 0 && e.key.compareTo(today) <= 0)
        e.key: e.value,
  };
  var active = 0;
  var workouts = 0;
  for (final l in counted) {
    if (l.compareTo(windowStart) >= 0) {
      active++;
      workouts += workoutsByDay[l] ?? 0;
    }
  }
  var inRun = 0;
  for (var i = cur.from; i < labels.length; i++) {
    inRun += workoutsByDay[labels[i]] ?? 0;
  }
  return StreakData(
    days: cur.days,
    best: best,
    tier: tierIndexOf(cur.days),
    bestTier: tierIndexOf(best),
    doneToday: counted.contains(today),
    hasAnySession: true,
    minutes: inWindow,
    keptDays: {for (final i in cur.kept) labels[i]},
    today: today,
    activeDays: active,
    windowDays: windowDays,
    workouts: workouts,
    streakWorkouts: cur.days == 0 ? 0 : inRun,
  );
}

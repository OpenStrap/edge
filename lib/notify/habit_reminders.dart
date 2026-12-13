// habit_reminders.dart — a time the user chose for a habit they track.
//
// Stored beside the habit, not in it: `journal_field_def` is a table of
// definitions and a reminder is a preference, so it lives in SharedPreferences
// as one JSON map of habit key -> minute of day. A habit that no longer exists
// simply stops being armed; its entry is ignored until it is overwritten.
//
// Armed as ONE-SHOT instants for the next few days, never as a daily repeat,
// for the same reason the medication slots are: whether today's habit is
// already ticked changes every day, and a repeat would go on asking for
// something already done. Re-armed on every foreground pass.

import 'dart:convert';

import '../data/habit_schedule.dart';

const String kHabitRemindersKey = 'habit_reminders';

/// How many days ahead the one-shots are armed. Today is only armed while its
/// time is still ahead and the habit is not yet done; the days after cannot
/// know, so they are armed and corrected by the next pass.
const int habitReminderHorizonDays = 3;

/// Habit key -> minute of day (0..1439), from its stored JSON. Anything
/// malformed is dropped, so a bad value can only remove a reminder, never
/// throw out of the scheduler.
Map<String, int> parseHabitReminders(String? raw) {
  if (raw == null || raw.isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const {};
    return {
      for (final e in decoded.entries)
        if (e.key is String && e.value is int && e.value >= 0 && e.value < 1440)
          e.key as String: e.value as int,
    };
  } catch (_) {
    return const {};
  }
}

String encodeHabitReminders(Map<String, int> reminders) =>
    jsonEncode(reminders);

/// The reminders to arm, soonest first, at most [max].
///
/// [labels] is the habits that exist right now (key -> name); a reminder whose
/// habit is gone is skipped. [doneToday] is the habits already ticked on the
/// log day [todayLog], and [logDayOf] gives the log day an instant falls on
/// (a tick is filed under the log day, which can run past midnight), so only
/// a slot on that same log day is skipped for a habit already done.
/// [schedules] is each habit's weekday mask (key -> mask); a date the habit is
/// not scheduled on is skipped, so a weekday-restricted habit is not asked
/// about on an off-day. A habit absent from the map (or masked every-day) is
/// armed on every day, as before. The weekday is taken from the local `at`, to
/// match the LOCAL day-label rule.
/// Calendar arithmetic (`DateTime(y, m, d + n, h, min)`), not added hours, so a
/// DST day keeps its wall-clock time.
List<({String key, String label, DateTime at})> habitReminderSlots({
  required Map<String, int> reminders,
  required Map<String, String> labels,
  required Set<String> doneToday,
  required String todayLog,
  required String Function(DateTime) logDayOf,
  required DateTime now,
  Map<String, int> schedules = const {},
  int max = 4,
}) {
  final out = <({String key, String label, DateTime at})>[];
  for (final e in reminders.entries) {
    final label = labels[e.key];
    if (label == null) continue;
    final mask = schedules[e.key] ?? kHabitEveryDay;
    for (var d = 0; d < habitReminderHorizonDays; d++) {
      final at =
          DateTime(now.year, now.month, now.day + d, e.value ~/ 60, e.value % 60);
      if (!at.isAfter(now)) continue;
      if (!habitScheduledOn(mask, at)) continue;
      if (doneToday.contains(e.key) && logDayOf(at) == todayLog) continue;
      out.add((key: e.key, label: label, at: at));
    }
  }
  out.sort((a, b) => a.at.compareTo(b.at));
  return out.length > max ? out.sublist(0, max) : out;
}

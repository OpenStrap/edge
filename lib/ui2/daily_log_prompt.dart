// Daily log prompt: the "is this day already written?" check.

import '../data/day_label.dart';
import '../data/db.dart';
import '../notify/notification_center.dart';

/// Whether [day] (a local YYYY-MM-DD label) already has a reflection: a rating
/// in `journal_metric` (water and caffeine alone do not count) or a journal
/// note/tag.
Future<bool> dayLogged(String day) async =>
    NotificationCenter.checkInDone(await LocalDb.journalMetricsForDay(day)) ||
    await LocalDb.journalHasEntry(day);

/// Whether the opt-in "How was yesterday?" prompt should show now: enabled,
/// not already shown today, and yesterday still has no entry. Comparing
/// [lastShownOn] to [today] (not "is it morning") keeps this correct if the
/// app stays open across midnight.
bool dailyLogPromptDue({
  required bool enabled,
  required String today,
  required String lastShownOn,
  required bool yesterdayLogged,
}) => enabled && lastShownOn != today && !yesterdayLogged;

/// Local label of the day before [now]; calendar math, not `Duration(days:)`.
String yesterdayLabel(DateTime now) =>
    dayLabelOf(DateTime(now.year, now.month, now.day - 1));

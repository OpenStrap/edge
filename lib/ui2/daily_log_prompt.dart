// Daily log prompt: the "is this day already written?" check.

import '../data/db.dart';
import '../notify/notification_center.dart';

/// Whether [day] (a local YYYY-MM-DD label) already has a reflection: a rating
/// in `journal_metric` (water and caffeine alone do not count) or a journal
/// note/tag.
Future<bool> dayLogged(String day) async =>
    NotificationCenter.checkInDone(await LocalDb.journalMetricsForDay(day)) ||
    await LocalDb.journalHasEntry(day);

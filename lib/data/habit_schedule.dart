/// Weekday scheduling for habits, stored as a bitmask on `journal_field_def`
/// (`weekdays`). A habit is a custom journal field with a ceiling of one; this
/// adds *which* weekdays it is expected on.
///
/// Bit `(weekday - 1)` set means the habit is scheduled that weekday, using
/// `DateTime.weekday` numbering (1 = Monday … 7 = Sunday). A mask of 0 means
/// "every day" — the default — so every habit that predates scheduling keeps
/// behaving exactly as before. The all-seven-bits mask is normalised to 0 so
/// "every day" has one representation.
///
/// This mirrors `MedSchedule.days` (where an empty list means every day), so
/// the two schedulers read the same to a user. The math is pure and local:
/// a day's weekday is read from its own local date, never UTC.
library;

const int kHabitEveryDay = 0;
const int _allDaysMask = 0x7F; // bits 0..6 → Mon..Sun

/// The weekdays [mask] schedules, as `DateTime.weekday` values (1..7), sorted.
/// An every-day mask (0, or all seven bits) returns the empty list — matching
/// `MedSchedule.days`' "empty means every day" convention.
List<int> habitDaysFromMask(int mask) {
  if (mask == kHabitEveryDay || (mask & _allDaysMask) == _allDaysMask) {
    return const [];
  }
  return [for (var d = 1; d <= 7; d++) if ((mask >> (d - 1)) & 1 == 1) d];
}

/// Weekdays (`DateTime.weekday` 1..7) → mask. Empty, or all seven, ⇒ every day
/// (0). Values outside 1..7 are ignored.
int habitMaskFromDays(Iterable<int> days) {
  final set = days.where((d) => d >= 1 && d <= 7).toSet();
  if (set.isEmpty || set.length == 7) return kHabitEveryDay;
  var m = 0;
  for (final d in set) {
    m |= 1 << (d - 1);
  }
  return m;
}

/// Is a habit with [mask] scheduled on [d]'s (local) weekday? An every-day mask
/// is always scheduled.
bool habitScheduledOn(int mask, DateTime d) =>
    mask == kHabitEveryDay || (mask >> (d.weekday - 1)) & 1 == 1;

/// Over a window of `(date, done)` days, how many SCHEDULED days were done and
/// how many scheduled days there were. Unscheduled days count toward neither —
/// a habit set to Mon/Wed/Fri is "3 of 3", not "3 of 7". [days] order is
/// irrelevant; each date is read in its own local frame.
({int done, int total}) habitConsistency(
  int mask,
  Iterable<({DateTime date, bool done})> days,
) {
  var done = 0, total = 0;
  for (final day in days) {
    if (!habitScheduledOn(mask, day.date)) continue;
    total++;
    if (day.done) done++;
  }
  return (done: done, total: total);
}

// day_label.dart — THE one local-calendar day-label helper.
//
// The whole day model is keyed by LOCAL calendar dates: LocalDb labels days in
// the device's timezone, the DerivationEngine buckets raw by those labels, and
// getToday() serves the local label. A "today" computed in UTC diverges from
// that key whenever the local date != the UTC date (for a UTC+5:30 user, every
// day until ~05:30), making detail cards/trends/coach look up a day_id that
// doesn't exist (or worse, yesterday's). ALWAYS compute day labels through
// these helpers — never `DateTime.now().toUtc()...substring(0, 10)`.
//
// Epoch timestamps (session bounds, rec_ts, prune cutoffs) are absolute and are
// NOT day labels — leave those alone.

/// 'YYYY-MM-DD' of [dt]'s LOCAL calendar date. A UTC instant is converted to
/// local time first so the label always matches the device-local day model.
String dayLabelOf(DateTime dt) {
  final local = dt.isUtc ? dt.toLocal() : dt;
  String two(int x) => x.toString().padLeft(2, '0');
  return '${local.year.toString().padLeft(4, '0')}-${two(local.month)}-${two(local.day)}';
}

/// Today's LOCAL day label — the key `LocalDb`/the derivation engine file days
/// under. [now] is injectable for tests (defaults to the real clock).
String todayLabel([DateTime? now]) => dayLabelOf(now ?? DateTime.now());

/// The day label a USER ENTRY (habit tick, journal, check-in) files under, for
/// someone whose day ends after midnight: before [rolloverMin] (minutes past
/// local midnight, 0 = off) it is still the previous calendar day. Never a
/// derive/day_result key — those stay calendar. The subtraction runs on the
/// local clock fields, not a Duration, so a DST day cannot skew the cut.
String logDayLabel([DateTime? now, int rolloverMin = 0]) {
  final t = now ?? DateTime.now();
  final local = t.isUtc ? t.toLocal() : t;
  if (rolloverMin <= 0) return dayLabelOf(local);
  return dayLabelOf(DateTime(
      local.year, local.month, local.day, local.hour, local.minute - rolloverMin));
}

/// The digit counts are bounded so a restored '999999999-01-01' is malformed,
/// not an out-of-range DateTime that throws.
final _labelShape = RegExp(r'^\d{4}-\d{1,2}-\d{1,2}$');

/// Parse a 'YYYY-MM-DD' label into its (year, month, day) parts, or null if it
/// isn't one. Deliberately strict — a malformed label must not silently become
/// epoch 0 and delete/export the wrong window.
List<int>? _partsOf(String dayId) {
  if (!_labelShape.hasMatch(dayId)) return null;
  final p = dayId.split('-');
  final y = int.tryParse(p[0]);
  final m = int.tryParse(p[1]);
  final d = int.tryParse(p[2]);
  if (y == null || m == null || d == null) return null;
  return [y, m, d];
}

/// The `YYYY-MM-DD` label [back] CALENDAR days before [dayId], or null for a
/// malformed label.
///
/// CALENDAR arithmetic, never `Duration`. `DateTime.subtract(Duration(days: n))`
/// is ABSOLUTE: from local midnight on 2026-03-10 (US), subtracting 48 h lands
/// at 23:00 on 2026-03-07 because 2026-03-08 was only 23 h long, so a walk
/// back SKIPS 2026-03-08 entirely. Feeding an out-of-range day field to the
/// local `DateTime` constructor normalises correctly.
String? dayLabelBefore(String dayId, int back) {
  final p = _partsOf(dayId);
  if (p == null) return null;
  return dayLabelOf(DateTime(p[0], p[1], p[2] - back));
}

/// Epoch SECONDS of the LOCAL midnight that STARTS day [dayId] ('YYYY-MM-DD').
/// Returns null for a malformed label.
int? localDayStartSec(String dayId) {
  final p = _partsOf(dayId);
  if (p == null) return null;
  return DateTime(p[0], p[1], p[2]).millisecondsSinceEpoch ~/ 1000;
}

/// Epoch SECONDS of the LOCAL midnight that ENDS day [dayId] — i.e. the start
/// of the NEXT local calendar day. Returns null for a malformed label.
///
/// This is deliberately NOT `localDayStartSec(dayId) + 86400`. A local calendar
/// day is only 86 400 s when there is no DST transition inside it: a
/// spring-forward day is 23 h and a fall-back day is 25 h. Using `+86400` made
/// day-window deletes/exports overrun into the NEXT day's first hour on
/// spring-forward, and leave the last hour behind on fall-back. `DateTime`'s
/// local constructor normalizes day/month/year rollover AND the wall-clock
/// offset, so "midnight of the next calendar date" is the only correct end.
int? localDayEndSec(String dayId) {
  final p = _partsOf(dayId);
  if (p == null) return null;
  return DateTime(p[0], p[1], p[2] + 1).millisecondsSinceEpoch ~/ 1000;
}

/// True local length of day [dayId] in seconds (86400 / 82800 / 90000 …), or
/// null for a malformed label.
int? localDayLengthSec(String dayId) {
  final lo = localDayStartSec(dayId);
  final hi = localDayEndSec(dayId);
  if (lo == null || hi == null) return null;
  return hi - lo;
}

/// Whole CALENDAR days from [a] to [b] (negative if [b] precedes [a]).
///
/// Anchors both dates at UTC midnight of their own year/month/day before
/// diffing, so a local-midnight `DateTime.difference(...).inDays` — which
/// floors real elapsed hours by 24 — can't undercount by 1 across a
/// spring-forward day (23h) or overcount across a fall-back day (25h). Works
/// for both local `DateTime`s and the naive local `DateTime`s produced by
/// `DateTime.tryParse('YYYY-MM-DD')`.
int calendarDaysBetween(DateTime a, DateTime b) {
  return DateTime.utc(
    b.year,
    b.month,
    b.day,
  ).difference(DateTime.utc(a.year, a.month, a.day)).inDays;
}

// Quit tracker: a person's own nights before a quit date against the last week.
// Means and counts over stored nightly values, nothing more.

import '../data/day_label.dart';

const int kQuitBeforeDays = 14;
const int kQuitNowDays = 7;
const int kQuitMinBefore = 5;
const int kQuitMinNow = 3;

/// [before] and [now] are null below their minimum night count, so a mean of
/// too few nights cannot reach the screen. The counts are always real, and
/// [importedBefore] is how many nights before the quit date were left out.
typedef QuitCompare = ({
  double? before,
  int beforeNights,
  int importedBefore,
  double? now,
  int nowNights,
});

/// [nights] is one `metric_series` key by wake day. "Before" is the 14 calendar
/// days ending the day before [quitDate]; "now" is the 7 calendar days ending
/// [today], cut at [quitDate].
QuitCompare quitCompare(
  Map<String, double> nights, {
  required String quitDate,
  required String today,
  Set<String> imported = const {},
}) {
  final beforeFrom = dayLabelBefore(quitDate, kQuitBeforeDays);
  final weekFrom = dayLabelBefore(today, kQuitNowDays - 1);
  final before = <double>[], now = <double>[];
  var importedBefore = 0;
  if (beforeFrom != null && weekFrom != null) {
    for (final MapEntry(key: day, value: v) in nights.entries) {
      if (day.compareTo(quitDate) < 0) {
        if (day.compareTo(beforeFrom) < 0) continue;
        if (imported.contains(day)) {
          importedBefore++;
        } else {
          before.add(v);
        }
      } else if (imported.contains(day)) {
        continue;
      } else if (day.compareTo(weekFrom) >= 0 && day.compareTo(today) <= 0) {
        now.add(v);
      }
    }
  }
  double? mean(List<double> v, int min) =>
      v.length < min ? null : v.reduce((a, b) => a + b) / v.length;
  return (
    before: mean(before, kQuitMinBefore),
    beforeNights: before.length,
    importedBefore: importedBefore,
    now: mean(now, kQuitMinNow),
    nowNights: now.length,
  );
}

/// The quit date itself is day 1. Never below 1: travel west can put today's
/// label a day behind a date picked before the flight.
int quitDayNumber(String quitDate, String today) {
  final n = calendarDaysBetween(DateTime.parse(quitDate), DateTime.parse(today));
  return n < 0 ? 1 : n + 1;
}

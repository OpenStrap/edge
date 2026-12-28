// year_data.dart: which days the year wrap covers and the few totals it shows.
// Pure except for [loadYearWrap], which reads the stored daily series.

import '../../data/day_label.dart';
import '../../data/local_repository.dart';

/// Fewer days than this and there is no story to tell.
const kYearWrapMinDays = 14;

/// Steps in a day for it to count towards the run shown to people who logged
/// no lifting.
const kYearRunSteps = 5000;

/// Days in a row before the run is worth a card: it is drawn with one peg for
/// each day, and fewer do not read as a number.
const kYearRunMin = 20;

/// The year on offer today, and whether it is still running.
typedef YearWindow = ({int year, bool open});

/// 26 to 31 December: the year so far. January: the year just finished.
/// Null in between (Profile keeps the finished one).
YearWindow? yearWindowOf(DateTime now) => now.month == 12 && now.day >= 26
    ? (year: now.year, open: true)
    : now.month == 1
        ? (year: now.year - 1, open: false)
        : null;

/// The year Profile opens on any day.
YearWindow yearInProfile(DateTime now) =>
    yearWindowOf(now) ?? (year: now.year - 1, open: false);

/// One stored day. A null figure was not recorded, which is not zero.
typedef YearDay = ({String date, double? steps, double? sleepMin});

class YearWrap {
  final YearWindow window;

  /// First and last day with anything in it, as local dates.
  final DateTime first, last;

  /// Days left in the year, today included; 0 once it is over.
  final int daysToGo;

  final int? steps;
  final int? bestSteps;
  final DateTime? bestDay;
  final double? liftedKg;
  final int liftDays;
  final int run;
  final int? sleepHours;

  /// Steps and sleep of each day, 0 to 1 within this year, for the line on the
  /// last card. Days without a figure take the middle.
  final List<({double steps, double sleep})> line;

  const YearWrap({
    required this.window,
    required this.first,
    required this.last,
    required this.daysToGo,
    this.steps,
    this.bestSteps,
    this.bestDay,
    this.liftedKg,
    this.liftDays = 0,
    this.run = 0,
    this.sleepHours,
    this.line = const [],
  });

  /// Joined during the year.
  bool get partial => first.month > 1 || first.day > 7;

  int get sleepDays => (sleepHours ?? 0) ~/ 24;

  int get cards =>
      (steps == null ? 0 : 1) +
      (liftedKg != null || run >= kYearRunMin ? 1 : 0) +
      (sleepHours == null ? 0 : 1);
}

DateTime _date(String d) => DateTime(int.parse(d.substring(0, 4)),
    int.parse(d.substring(5, 7)), int.parse(d.substring(8, 10)));

/// The story, or null when there is too little for one. [lifted] is volume by
/// local day.
YearWrap? buildYearWrap({
  required DateTime now,
  required YearWindow window,
  required Iterable<YearDay> days,
  Map<String, double> lifted = const {},
}) {
  final from = '${window.year}-01-01';
  // Today is still filling up, so an open year stops at yesterday.
  final to = window.open ? dayLabelBefore(todayLabel(now), 1)! : '${window.year}-12-31';
  bool inYear(String d) => d.compareTo(from) >= 0 && d.compareTo(to) <= 0;
  final byDate = {
    for (final d in days)
      if (inYear(d.date) && (d.steps != null || d.sleepMin != null)) d.date: d,
  };
  final lifts = {
    for (final e in lifted.entries)
      if (inYear(e.key) && e.value > 0) e.key: e.value,
  };
  final dates = {...byDate.keys, ...lifts.keys}.toList()..sort();
  if (dates.length < kYearWrapMinDays) return null;

  final walked = [
    for (final d in byDate.values)
      if ((d.steps ?? 0) > 0) (date: d.date, n: d.steps!.round()),
  ]..sort((a, b) => a.date.compareTo(b.date));
  final slept = [
    for (final d in byDate.values)
      if ((d.sleepMin ?? 0) > 0) d.sleepMin!,
  ];
  final hasSteps = walked.length >= kYearWrapMinDays;
  final best = hasSteps ? walked.reduce((a, b) => b.n > a.n ? b : a) : null;

  var run = 0, top = 0;
  String? before;
  for (final d in walked) {
    if (d.n < kYearRunSteps) continue;
    run = before != null && dayLabelBefore(d.date, 1) == before ? run + 1 : 1;
    before = d.date;
    if (run > top) top = run;
  }

  final kg = lifts.values.fold(0.0, (a, b) => a + b);
  final wrap = YearWrap(
    window: window,
    first: _date(dates.first),
    last: _date(dates.last),
    daysToGo: window.open ? 32 - now.day : 0,
    steps: hasSteps ? walked.fold<int>(0, (a, d) => a + d.n) : null,
    bestSteps: best?.n,
    bestDay: best == null ? null : _date(best.date),
    liftedKg: kg >= 1 ? kg : null,
    liftDays: lifts.length,
    run: top,
    sleepHours: slept.length >= kYearWrapMinDays
        ? slept.fold(0.0, (a, b) => a + b) ~/ 60
        : null,
    line: _line(dates, byDate),
  );
  return wrap.cards < 2 ? null : wrap;
}

List<({double steps, double sleep})> _line(
    List<String> dates, Map<String, YearDay> byDate) {
  List<double> norm(List<double?> v) {
    final seen = v.whereType<double>().toList();
    if (seen.isEmpty) return List.filled(v.length, .5);
    final lo = seen.reduce((a, b) => a < b ? a : b);
    final hi = seen.reduce((a, b) => a > b ? a : b);
    return [
      for (final x in v) x == null || hi == lo ? .5 : (x - lo) / (hi - lo),
    ];
  }

  // Each day averaged with its neighbours, so one odd day is not a spike.
  List<double> smooth(List<double> v, int r) => [
        for (var i = 0; i < v.length; i++)
          () {
            var sum = 0.0, n = 0;
            for (var j = i - r; j <= i + r; j++) {
              if (j < 0 || j >= v.length) continue;
              sum += v[j];
              n++;
            }
            return sum / n;
          }(),
      ];

  final steps = norm(smooth(norm([for (final d in dates) byDate[d]?.steps]), 19));
  final sleep =
      norm(smooth(norm([for (final d in dates) byDate[d]?.sleepMin]), 24));
  return [
    for (var i = 0; i < dates.length; i++) (steps: steps[i], sleep: sleep[i]),
  ];
}

/// Null when there is no story for [window], or when it cannot be read.
Future<YearWrap?> loadYearWrap(LocalRepository? repo, YearWindow window,
    {DateTime? now}) async {
  if (repo == null) return null;
  try {
    final r = await repo.yearWrapRows(window.year);
    return buildYearWrap(
        now: now ?? DateTime.now(),
        window: window,
        days: r.days,
        lifted: r.lifted);
  } catch (_) {
    return null;
  }
}

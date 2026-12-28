// Nights after bad-air days against nights after clean days.
//
// Grouping and means over nightly values that are already stored, worked out
// each time the screen opens. A description of two groups of nights: it says
// nothing about why they differ, and it is never written anywhere.

import '../data/day_label.dart';

/// Daily mean PM2.5 (ug/m3) above which a day counts as bad air: the top of the
/// US EPA 24-hour "moderate" band, so anything over it is AQI 101 or more.
const kBadAirPm25 = 35.4;

/// Hours with a reading before a day has a daily mean. The EPA's own rule: a
/// 24-hour PM2.5 average needs 75% of its hours (40 CFR Part 50, Appendix N).
const kMinAirHours = 18;

/// Nights needed on each side before the two are compared.
const kMinAirNights = 5;

/// One nightly value split by the air of the day before. The means are null
/// until BOTH sides have [kMinAirNights].
typedef AirSplit = ({
  int badNights,
  int cleanNights,
  double? badMean,
  double? cleanMean,
});

/// [days] is how many days had enough hourly readings to be judged at all.
typedef AirNights = ({int days, int badDays, AirSplit rhr, AirSplit hrv});

/// Mean PM2.5 per local calendar day, the days nights are filed under, from an
/// hourly reply in Unix seconds. A day with too few hours is left out, and so are [today] (not over yet) and later.
Map<String, double> dailyPm25(Map reply, {required String today}) {
  final h = reply['hourly'] as Map?;
  final times = (h?['time'] as List?)?.cast<int>() ?? const <int>[];
  final vals = h?['pm2_5'] as List? ?? const [];
  final byDay = <String, List<double>>{};
  for (var i = 0; i < times.length && i < vals.length; i++) {
    final v = vals[i];
    final day =
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(times[i] * 1000));
    if (v is num && day.compareTo(today) < 0) {
      (byDay[day] ??= []).add(v.toDouble());
    }
  }
  return {
    for (final e in byDay.entries)
      if (e.value.length >= kMinAirHours) e.key: _mean(e.value),
  };
}

/// Pairs each day in [pm25] with the next wake day's value in [rhr] and [hrv]
/// (keyed by wake day). A night that is missing or in [imported] is skipped.
AirNights compareAirNights({
  required Map<String, double> pm25,
  required Map<String, double> rhr,
  required Map<String, double> hrv,
  required Set<String> imported,
}) {
  AirSplit split(Map<String, double> nights) {
    final bad = <double>[], clean = <double>[];
    for (final e in pm25.entries) {
      final wake = dayLabelBefore(e.key, -1);
      final v = nights[wake];
      if (v == null || imported.contains(wake)) continue;
      (e.value > kBadAirPm25 ? bad : clean).add(v);
    }
    final enough =
        bad.length >= kMinAirNights && clean.length >= kMinAirNights;
    return (
      badNights: bad.length,
      cleanNights: clean.length,
      badMean: enough ? _mean(bad) : null,
      cleanMean: enough ? _mean(clean) : null,
    );
  }

  return (
    days: pm25.length,
    badDays: pm25.values.where((v) => v > kBadAirPm25).length,
    rhr: split(rhr),
    hrv: split(hrv),
  );
}

double _mean(List<double> v) => v.reduce((a, b) => a + b) / v.length;

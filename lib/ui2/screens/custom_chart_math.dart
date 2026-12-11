// Pure helpers for the "build your own chart" screen.

/// A series needs this many points in the window before it is drawn.
const kCustomChartMinPoints = 3;

/// One slot per calendar day in [days] (oldest first), `null` where [byDay]
/// has no value. A missing day stays a gap; nothing is filled in.
List<double?> denseByDay(Map<String, double> byDay, List<String> days) =>
    [for (final d in days) byDay[d]];

/// The median of the non-null values, or null when there are none.
double? medianOf(List<double?> v) {
  final s = [for (final x in v) ?x]..sort();
  if (s.isEmpty) return null;
  final m = s.length ~/ 2;
  return s.length.isOdd ? s[m] : (s[m - 1] + s[m]) / 2;
}

/// Each value as a percent of the series' OWN median over the window, so
/// series in different units share one axis. Gaps stay gaps. Returns all
/// nulls when there are fewer than [kCustomChartMinPoints] values or the
/// median is not above zero (a percent of it would mean nothing).
List<double?> percentOfMedian(List<double?> v) {
  final have = v.where((x) => x != null).length;
  final med = medianOf(v);
  if (have < kCustomChartMinPoints || med == null || med <= 0) {
    return List<double?>.filled(v.length, null);
  }
  return [for (final x in v) x == null ? null : x / med * 100];
}

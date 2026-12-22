/// Rolling History periods (include today) and Monday-based week grouping.
enum HistoryPeriod { today, days7, days30, months12 }

extension HistoryPeriodPref on HistoryPeriod {
  String get pref => switch (this) {
    HistoryPeriod.today => 'today',
    HistoryPeriod.days7 => '7d',
    HistoryPeriod.days30 => '30d',
    HistoryPeriod.months12 => '12m',
  };

  bool get needsYear => this == HistoryPeriod.months12;
}

HistoryPeriod historyPeriodFromPref(String s) => HistoryPeriod.values
    .firstWhere((p) => p.pref == s, orElse: () => HistoryPeriod.days30);

/// Local midnight of the first day of the period; periods include [now]'s day.
DateTime historyPeriodStart(HistoryPeriod p, DateTime now) => switch (p) {
  HistoryPeriod.today => DateTime(now.year, now.month, now.day),
  HistoryPeriod.days7 => DateTime(now.year, now.month, now.day - 6),
  HistoryPeriod.days30 => DateTime(now.year, now.month, now.day - 29),
  HistoryPeriod.months12 => DateTime(now.year - 1, now.month, now.day),
};

/// Local midnight of the Monday of [d]'s week.
DateTime mondayOf(DateTime d) =>
    DateTime(d.year, d.month, d.day - (d.weekday - 1));

class HistoryWeek<T> {
  /// First day of the week inside the window (local midnight).
  final DateTime from;

  /// Last day of the week inside the window (local midnight, <= today).
  final DateTime to;

  /// Newest first.
  final List<T> items;

  const HistoryWeek(this.from, this.to, this.items);
}

/// Groups [items] (assumed newest first) by Monday week, newest week first.
/// Empty weeks are omitted.
List<HistoryWeek<T>> groupHistoryByWeek<T>(
  List<T> items,
  DateTime Function(T) startOf, {
  required DateTime windowStart,
  required DateTime today,
}) {
  final byWeek = <DateTime, List<T>>{};
  for (final it in items) {
    (byWeek[mondayOf(startOf(it))] ??= []).add(it);
  }
  final mondays = byWeek.keys.toList()..sort((a, b) => b.compareTo(a));
  return [
    for (final m in mondays)
      HistoryWeek<T>(
        m.isBefore(windowStart) ? windowStart : m,
        _min(DateTime(m.year, m.month, m.day + 6), today),
        byWeek[m]!,
      ),
  ];
}

DateTime _min(DateTime a, DateTime b) => a.isBefore(b) ? a : b;

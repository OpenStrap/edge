import 'dart:convert';

import '../compute/findings.dart' show servedReadiness;
import 'db.dart';

/// `metric_series` readiness rows from [from], as the ring and the recovery
/// chart serve them: today's frozen pin wins over the stored value, and today
/// is left out while the night is held (recheck window open, no pin yet).
/// Outbound surfaces (intervals.icu, doctor report) read this, not the raw
/// series.
Future<List<Map<String, Object?>>> servedReadinessRows(String from) async {
  final today = LocalDb.localDayLabelNow();
  final rows = await LocalDb.metricSeries('readiness', from: from, measuredOnly: true);
  // pin read after the series, so a pin frozen in between is never missed
  final pinValue = await LocalDb.headlinePinFor(today);
  final pin = pinValue == null ? null : (day: today, value: pinValue);
  var held = false;
  if (pin == null) {
    try {
      final raw = (await LocalDb.computeFreshness('today'))?['payload_json'];
      final f = raw is String ? jsonDecode(raw) : null;
      final at = f is Map ? (f['overnight_recheck_at'] as num?)?.toInt() : null;
      held = at != null &&
          DateTime.now().millisecondsSinceEpoch ~/ 1000 < at &&
          f['today_day']?.toString() == today;
    } catch (_) {
      held = true; // unreadable freshness: withhold today rather than send a maybe-partial night
    }
  }
  final stored = {for (final r in rows) r['date'] as String: (r['value'] as num).toDouble()};
  final dates = {...stored.keys, if (pin != null && pin.day.compareTo(from) >= 0) pin.day}.toList()..sort();
  return [
    for (final d in dates)
      if (!(held && d == today))
        if (servedReadiness(d, pin: pin, stored: stored[d]) case final v?) {'date': d, 'value': v},
  ];
}

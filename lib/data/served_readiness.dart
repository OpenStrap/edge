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
  final held = pin == null && await _nightHeld(today);
  final stored = {for (final r in rows) r['date'] as String: (r['value'] as num).toDouble()};
  final dates = {...stored.keys, if (pin != null && pin.day.compareTo(from) >= 0) pin.day}.toList()..sort();
  return [
    for (final d in dates)
      if (!(held && d == today))
        if (servedReadiness(d, pin: pin, stored: stored[d]) case final v?) {'date': d, 'value': v},
  ];
}

const kOvernightSeriesKeys = {'rhr', 'rmssd', 'tst_min', 'spo2', 'resp_rate', 'skin_temp_z'};

/// True while today's overnight is held: recheck window open, or freshness unreadable.
Future<bool> _nightHeld(String today) async {
  try {
    final raw = (await LocalDb.computeFreshness('today'))?['payload_json'];
    final f = raw is String ? jsonDecode(raw) : null;
    final at = f is Map ? (f['overnight_recheck_at'] as num?)?.toInt() : null;
    return at != null &&
        DateTime.now().millisecondsSinceEpoch ~/ 1000 < at &&
        f['today_day']?.toString() == today;
  } catch (_) {
    return true; // unreadable freshness: withhold today rather than send a maybe-partial night
  }
}

/// `metric_series` rows for an overnight key ([kOvernightSeriesKeys]), with
/// today left out while the night is held. A pinned day is final, so it is served.
Future<List<Map<String, Object?>>> servedOvernightRows(String key, String from) async {
  final today = LocalDb.localDayLabelNow();
  final rows = await LocalDb.metricSeries(key, from: from, measuredOnly: true);
  if (!rows.any((r) => r['date'] == today)) return rows;
  if (await LocalDb.headlinePinFor(today) != null || !await _nightHeld(today)) return rows;
  return [for (final r in rows) if (r['date'] != today) r];
}

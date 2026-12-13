import 'battery_forecast.dart';

/// Usage requires a reading within 30 minutes and gaps no longer than two hours.
/// These coverage limits are independent of the forecaster's 48-hour lookback.
const batteryUsageFreshness = Duration(minutes: 30);
const batteryUsageMaxGap = Duration(hours: 2);
// Keep the existing detail reader's 400-point budget for the quadratic estimator.
// Reports and charts retain their separately bounded observation inventory.
const batteryUsageMaxSamples = 400;

BatteryForecast forecastBatteryUsage({
  required List<Map<String, dynamic>> rows,
  required String physicalBandId,
  required DateTime now,
  DateTime? wakeAt,
}) {
  final nowSec = now.millisecondsSinceEpoch ~/ 1000;
  final sorted = [...rows]
    ..sort((a, b) => (b['ts'] as int).compareTo(a['ts'] as int));
  if (sorted.isEmpty) {
    return const BatteryForecast.abstain('need_history');
  }
  final newest = sorted.first['ts'] as int;
  if (newest > nowSec || nowSec - newest > batteryUsageFreshness.inSeconds) {
    return const BatteryForecast.abstain('stale_reading');
  }
  final signatures = <int, Record>{};
  final conflicts = <int>{};
  for (final row in sorted) {
    final ts = row['ts'] as int;
    final charge = row['charging'];
    final signature = (
      row['physical_band_id'],
      row['battery_pct'],
      charge == false
          ? 0
          : charge == true
          ? 1
          : charge,
      row['firmware_version'],
      row['firmware_observed_at'],
      row['timestamp_domain'],
    );
    if (signatures.containsKey(ts) && signatures[ts] != signature) {
      conflicts.add(ts);
    }
    signatures[ts] = signature;
  }
  final run = <BatterySample>[];
  final seen = <int>{};
  (String?, Object?, Object?)? context;
  int? previousTs;
  double? previousPct;
  for (final row in sorted) {
    final ts = row['ts'] as int;
    if (!seen.add(ts)) {
      continue;
    }
    if (conflicts.contains(ts)) {
      break;
    }
    final pct = (row['battery_pct'] as num?)?.toDouble();
    final charging = row['charging'];
    final fw = row['firmware_version'] as String?;
    final currentContext = (
      fw,
      row['firmware_observed_at'],
      row['timestamp_domain'],
    );
    if (row['physical_band_id'] != physicalBandId ||
        pct == null ||
        pct < 0 ||
        pct > 100 ||
        (charging != 0 && charging != false) ||
        (previousTs != null &&
            previousTs - ts > batteryUsageMaxGap.inSeconds) ||
        (previousPct != null && pct < previousPct) ||
        (run.isNotEmpty && currentContext != context)) {
      break;
    }
    context = currentContext;
    run.add(BatterySample(tsSec: ts, pct: pct, charging: false));
    previousTs = ts;
    previousPct = pct;
  }
  return const BatteryForecaster().forecast(
    samples: run.take(batteryUsageMaxSamples).toList(),
    now: now,
    wakeAt: wakeAt ?? now,
  );
}

/// Serial evidence is connection-scoped; remembered firmware is insufficient.
Map<String, Object?> batteryEvidenceAt({
  required String? serial,
  required String? connectionSerial,
  required String? firmware,
  required int? firmwareObservedAt,
  required int sampleTs,
}) {
  final valid =
      serial != null &&
      serial == connectionSerial &&
      RegExp(r'^[A-Za-z0-9]+$').hasMatch(serial) &&
      !RegExp(r'^0+$').hasMatch(serial);
  return {
    'physical_band_id': valid ? serial : null,
    'firmware_version':
        valid && firmwareObservedAt != null && sampleTs >= firmwareObservedAt
        ? firmware
        : null,
  };
}

/// Historical comparisons include only observation-time firmware witnesses.
List<({String firmware, BatteryForecast forecast})> firmwareBatteryUsage({
  required List<Map<String, dynamic>> rows,
  required String physicalBandId,
}) {
  final ordered = [...rows]
    ..sort((a, b) => (a['ts'] as int).compareTo(b['ts'] as int));
  final result = <({String firmware, BatteryForecast forecast})>[];
  var window = <Map<String, dynamic>>[];
  String? firmware;
  Record? context;
  void finish() {
    if (window.isEmpty || firmware == null) {
      return;
    }
    final at = DateTime.fromMillisecondsSinceEpoch(
      (window.last['ts'] as int) * 1000,
    );
    final forecast = forecastBatteryUsage(
      rows: window,
      physicalBandId: physicalBandId,
      now: at,
    );
    if (forecast.isUsable) {
      result.add((firmware: firmware, forecast: forecast));
    }
    window = [];
  }

  for (final row in ordered) {
    final knownAt = row['firmware_observed_at'] as int?;
    final version = row['firmware_version'] as String?;
    final proven =
        version != null &&
        knownAt != null &&
        row['timestamp_domain'] != null &&
        (row['ts'] as int) >= knownAt &&
        row['physical_band_id'] == physicalBandId;
    final currentContext = (version, knownAt, row['timestamp_domain']);
    if (!proven || currentContext != context) {
      finish();
    }
    firmware = proven ? version : null;
    context = currentContext;
    if (proven) {
      window.add(row);
    }
  }
  finish();
  return result.reversed.toList();
}

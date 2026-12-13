import 'battery_forecast.dart';

/// Usage requires a reading within 30 minutes and gaps no longer than two hours.
/// These coverage limits are independent of the forecaster's 48-hour lookback.
const batteryUsageFreshness = Duration(minutes: 30);
const batteryUsageMaxGap = Duration(hours: 2);

BatteryForecast forecastBatteryUsage({
  required List<Map<String, dynamic>> rows,
  required String physicalBandId,
  required DateTime now,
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
  final run = <BatterySample>[];
  final seen = <int>{};
  String? firmware;
  int? previousTs;
  double? previousPct;
  for (final row in sorted) {
    final ts = row['ts'] as int;
    if (!seen.add(ts)) {
      continue;
    }
    final pct = (row['battery_pct'] as num?)?.toDouble();
    final charging = row['charging'];
    final fw = row['firmware_version'] as String?;
    if (row['physical_band_id'] != physicalBandId ||
        pct == null ||
        pct < 0 ||
        pct > 100 ||
        (charging != 0 && charging != false) ||
        (previousTs != null &&
            previousTs - ts > batteryUsageMaxGap.inSeconds) ||
        (previousPct != null && pct < previousPct) ||
        (run.isNotEmpty && fw != firmware)) {
      break;
    }
    firmware = fw;
    run.add(BatterySample(tsSec: ts, pct: pct, charging: false));
    previousTs = ts;
    previousPct = pct;
  }
  return const BatteryForecaster().forecast(
    samples: run,
    now: now,
    wakeAt: now,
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
    if (!proven || version != firmware) {
      finish();
    }
    firmware = proven ? version : null;
    if (proven) {
      window.add(row);
    }
  }
  finish();
  return result.reversed.toList();
}

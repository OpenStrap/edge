import 'battery_forecast.dart';

/// Usage requires a reading within 30 minutes and gaps no longer than two hours.
/// These coverage limits are independent of the forecaster's 48-hour lookback.
const batteryUsageFreshness = Duration(minutes: 30);
const batteryUsageMaxGap = Duration(hours: 2);
// Keep the existing detail reader's 400-point budget for the quadratic estimator.
// Reports and charts retain their separately bounded observation inventory.
const batteryUsageMaxSamples = 400;

final _validSerialRe = RegExp(r'^(?!0+$)[A-Za-z0-9]+$');

String? validPhysicalBandId(String? serial) =>
    serial != null && _validSerialRe.hasMatch(serial) ? serial : null;

Duration? batteryFreshnessTimeout(
  List<Map<String, dynamic>> rows,
  DateTime now,
) {
  if (rows.isEmpty) return null;
  final seconds =
      (rows.first['ts'] as int) +
      batteryUsageFreshness.inSeconds -
      now.millisecondsSinceEpoch ~/ 1000 +
      1;
  return seconds > 0 ? Duration(seconds: seconds) : null;
}

String? _contextOf(Map<String, dynamic> row) => row['firmware_version'] as String?;

Object? _normCharge(Object? c) => c is bool ? (c ? 1 : 0) : c;

BatteryForecast forecastBatteryUsage({
  required List<Map<String, dynamic>> rows,
  required String physicalBandId,
  required DateTime now,
  DateTime? wakeAt,
}) {
  final nowSec = now.millisecondsSinceEpoch ~/ 1000;
  final sorted = [...rows]
    ..sort((a, b) => (b['ts'] as int).compareTo(a['ts'] as int));
  if (sorted.isEmpty) return const BatteryForecast.abstain('need_history');
  if (validPhysicalBandId(physicalBandId) == null) {
    return const BatteryForecast.abstain('unknown_band');
  }
  if ((sorted.first['ts'] as int) > nowSec) {
    return const BatteryForecast.abstain('stale_reading');
  }
  final signatures = <int, Record>{};
  final conflicts = <int>{};
  for (final row in sorted) {
    final ts = row['ts'] as int;
    final signature = (
      row['physical_band_id'],
      row['battery_pct'],
      _normCharge(row['charging']),
      _contextOf(row),
    );
    if (signatures.containsKey(ts) && signatures[ts] != signature) {
      conflicts.add(ts);
    }
    signatures[ts] = signature;
  }
  final run = <BatterySample>[];
  final seen = <int>{};
  String? context;
  int? previousTs;
  for (final row in sorted) {
    final ts = row['ts'] as int;
    if (!seen.add(ts)) continue;
    if (conflicts.contains(ts)) break;
    final pct = (row['battery_pct'] as num?)?.toDouble();
    final charging = row['charging'];
    final currentContext = _contextOf(row);
    if (row['physical_band_id'] != physicalBandId ||
        pct == null ||
        pct < 0 ||
        pct > 100 ||
        (previousTs != null &&
            previousTs - ts > batteryUsageMaxGap.inSeconds) ||
        (run.isNotEmpty && currentContext != context)) {
      break;
    }
    context = currentContext;
    run.add(BatterySample(
      tsSec: ts, pct: pct, charging: charging == true || charging == 1,
      resolutionPct: row['source'] == 'accepted_event' || row['source'] == 'band_event'
          ? 0.1 : 1.0,
    ));
    previousTs = ts;
  }
  return const BatteryForecaster().forecast(
    samples: run.take(batteryUsageMaxSamples).toList(),
    now: now,
    maxReadingAge: batteryUsageFreshness,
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
  final band = serial == connectionSerial ? validPhysicalBandId(serial) : null;
  return {
    'physical_band_id': band,
    'firmware_version':
        band != null &&
            firmwareObservedAt != null &&
            sampleTs >= firmwareObservedAt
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
  String? context;
  void finish() {
    if (window.isEmpty || firmware == null) return;
    final at = DateTime.fromMillisecondsSinceEpoch(
      (window.last['ts'] as int) * 1000,
    );
    final forecast = forecastBatteryUsage(
      rows: window,
      physicalBandId: physicalBandId,
      now: at,
    );
    if (forecast.isUsable) result.add((firmware: firmware, forecast: forecast));
    window = [];
  }

  for (final row in ordered) {
    final currentContext = _contextOf(row);
    final version = currentContext;
    final knownAt = row['firmware_observed_at'];
    final domain = row['timestamp_domain'];
    final proven =
        version != null &&
        knownAt is int &&
        domain != null &&
        (row['ts'] as int) >= knownAt &&
        row['physical_band_id'] == physicalBandId;
    if (!proven || currentContext != context) finish();
    firmware = proven ? version : null;
    context = currentContext;
    if (proven) window.add(row);
  }
  finish();
  return result.reversed.toList();
}

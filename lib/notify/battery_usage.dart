import 'battery_forecast.dart';

/// Usage requires a reading within 30 minutes and gaps no longer than two hours.
/// These coverage limits are independent of the forecaster's 48-hour lookback.
const batteryUsageLookback = BatteryForecaster.defaultMaxSampleAge;
const batteryUsageFreshness = BatteryForecaster.maxReadingAge;
const batteryUsageMaxGap = BatteryForecaster.batteryUsageMaxGap;
// Sample budget owner: measured 48 h windows have p50=200, p95=546,
// max=662 rows in a band export kept outside the repo. 400 bounds the fit to 79,800
// pairs; dense windows deliberately use less than 48 h.
// The estimator is quadratic in the rows it fits. Each caller of
// forecastBatteryUsage passes at most this many of the newest rows.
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

String? _contextOf(Map<String, dynamic> row) =>
    row['firmware_version'] as String?;

BatteryForecast forecastBatteryUsage({
  required List<Map<String, dynamic>> rows,
  required String physicalBandId,
  required DateTime now,
  DateTime? wakeAt,
}) => const BatteryForecaster().forecast(
  samples: [
    for (final row in rows)
      BatterySample(
        tsSec: row['ts'] as int,
        pct: (row['battery_pct'] as num?)?.toDouble() ?? double.nan,
        charging: row['charging'] == null
            ? null
            : row['charging'] == true || row['charging'] == 1,
        resolutionPct: (row['resolution_pct'] as num?)?.toDouble(),
        physicalBandId: row['physical_band_id'] as String?,
        firmwareVersion: _contextOf(row),
      ),
  ],
  physicalBandId: validPhysicalBandId(physicalBandId),
  now: now,
  wakeAt: wakeAt ?? now,
);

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
      rows: window.reversed.take(batteryUsageMaxSamples).toList(),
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

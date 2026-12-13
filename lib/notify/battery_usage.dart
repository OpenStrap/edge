import 'battery_forecast.dart';

/// Current usage shares BatteryForecaster; this seam is inert in the red phase.
BatteryForecast forecastBatteryUsage({
  required List<Map<String, dynamic>> rows,
  required String physicalBandId,
  required DateTime now,
}) {
  // tq-mutant M-101 constant-result assumes=A-101 killed-by=stale reading has no current rate or time-left replaces=1
  // | return const BatteryForecast(samplesUsed: 5, spanUsed: Duration(hours: 4), drainPctPerHour: 2, currentPct: 72);
  return const BatteryForecast.abstain('not_loaded');
}

/// Connection-scoped evidence; legacy rows never call this retroactively.
Map<String, Object?> batteryEvidenceAt({
  required String? serial,
  required String? connectionSerial,
  required String? firmware,
  required int? firmwareObservedAt,
  required int sampleTs,
}) {
  // tq-mutant M-102 wrong-fallback assumes=A-102 killed-by=holdout invalid and mismatched serials never become physical identity replaces=1
  // | return {'physical_band_id': serial, 'firmware_version': firmware};
  return const {'physical_band_id': null, 'firmware_version': null};
}

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/battery_forecast.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';

final _now = DateTime.utc(2026, 12, 13, 18);
final _nowSec = _now.millisecondsSinceEpoch ~/ 1000;
List<Map<String, dynamic>> _run({int ageHours = 0}) => [
  for (var hour = 0; hour < 5; hour++) {
    'ts': _nowSec - (4 - hour + ageHours) * 3600,
    'battery_pct': 80.0 - hour * 2,
    'charging': 0, 'physical_band_id': 'BANDA17',
    'firmware_version': '50.1.3', 'source': 'device',
  },
];
BatteryForecast _forecast(List<Map<String, dynamic>> rows) => forecastBatteryUsage(
  rows: rows, physicalBandId: 'BANDA17', now: _now);

void main() {
  // why: independent arithmetic anchors 8 percentage points / 4 hours = 2 pp/h.
  // catches: always abstaining, zero fallback, or a second estimator with wrong units.
  test('current continuous same-band discharge reuses the established rate', () {
    final forecast = _forecast(_run());
    expect(forecast.drainPctPerHour, 2.0);
    expect(forecast.currentPct, 72.0);
    expect(forecast.predictedEmptyAt, _now.add(const Duration(hours: 36)));
    expect(forecast.samplesUsed, 5);
  });

  // why: elapsed time after an old observation is not a current rate measurement.
  // catches: treating every sample in the forecaster 48-hour lookback as current.
  test('stale reading has no current rate or time-left', () {
    expect(_forecast(_run()).isUsable, isTrue);
    final stale = _forecast(_run(ageHours: 30));
    expect(stale.drainPctPerHour, isNull);
    expect(stale.predictedEmptyAt, isNull);
    expect(stale.note, isNotEmpty);
  });

  // why: a gap must not manufacture coverage across a disconnected interval.
  // catches: computing one slope across two clusters separated by 24 hours.
  test('gap splits a discharge window even with an overall linear slope', () {
    expect(_forecast(_run()).drainPctPerHour, 2.0);
    final rows = _run();
    for (var i = 0; i < 3; i++) {
      rows[i]['ts'] = (rows[i]['ts'] as int) - 24 * 3600;
    }
    final split = _forecast(rows);
    expect(split.drainPctPerHour, isNull);
    expect(split.predictedEmptyAt, isNull);
    expect(split.note, isNotEmpty);
  });

  // why: unknown state, charge transitions, firmware and identity split context.
  // catches: null charging coerced to false, or mixing bands/firmware in one run.
  test('holdout each context break withholds an unsupported current estimate', () {
    expect(_forecast(_run()).isUsable, isTrue);
    for (final change in <(String, Object?)>[
      ('charging', null), ('charging', 1), ('battery_pct', 90.0),
      ('physical_band_id', 'BANDB29'),
      ('physical_band_id', null), ('firmware_version', '50.2.4'),
    ]) {
      final rows = _run();
      rows.last[change.$1] = change.$2;
      final forecast = _forecast(rows);
      expect(forecast.drainPctPerHour, isNull, reason: '$change');
      expect(forecast.note, isNotEmpty, reason: '$change');
    }
  });

  // why: two sources reporting a timestamp cannot double the accepted coverage.
  // catches: counting duplicated observations as independent estimator samples.
  test('holdout source duplicates cannot inflate accepted sample coverage', () {
    final once = _forecast(_run());
    expect(once.drainPctPerHour, 2.0);
    final twice = _forecast([
      ..._run(), for (final row in _run()) {...row, 'source': 'band_event'},
    ]);
    expect(twice.drainPctPerHour, 2.0);
    expect(twice.samplesUsed, 5);
    expect(twice.spanUsed, const Duration(hours: 4));
  });
  // why: extra test prevents a context break hidden inside the window from becoming unsupported battery advice.
  // catches: testing only the last row or discarding all future recovery after a break.
  test('interior unknown splits the window and a sufficient trustworthy tail recovers', () {
    final broken = _run();
    broken[2]['charging'] = null;
    expect(_forecast(broken).drainPctPerHour, isNull);
    final recovered = [
      for (var h = 8; h >= 5; h--) {
        'ts': _nowSec - h * 3600, 'battery_pct': 80.0 + (h - 4) * 2,
        'charging': h == 5 ? null : 0, 'physical_band_id': 'BANDA17',
        'firmware_version': '50.1.3', 'source': 'device',
      },
      ..._run(),
    ];
    final result = _forecast(recovered);
    expect(result.drainPctPerHour, 2.0);
    expect(result.samplesUsed, 5);
    expect(result.spanUsed, const Duration(hours: 4));
  });

}

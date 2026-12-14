import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/battery_forecast.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';

final _now = DateTime.utc(2026, 12, 13, 18);
final _nowSec = _now.millisecondsSinceEpoch ~/ 1000;
int _at(int hoursAgo) => _nowSec - hoursAgo * 3600;

Map<String, dynamic> _row(
  int ts,
  double pct, {
  int? charging = 0,
  String? fw = '50.1.3',
  int? obsAt,
  String? domain,
  String? source = 'device',
}) => {
  'ts': ts,
  'battery_pct': pct,
  'charging': charging,
  'physical_band_id': 'BANDA17',
  'firmware_version': fw,
  'firmware_observed_at': ?obsAt,
  'timestamp_domain': ?domain,
  'source': ?source,
};

List<Map<String, dynamic>> _run({int age = 0, int? obsAt, String? domain}) => [
  for (var h = 0; h < 5; h++)
    _row(_at(4 - h + age), 80.0 - h * 2, obsAt: obsAt, domain: domain),
];

BatteryForecast _forecast(List<Map<String, dynamic>> rows) =>
    forecastBatteryUsage(rows: rows, physicalBandId: 'BANDA17', now: _now);

void main() {
  // why: independent arithmetic anchors 8 percentage points / 4 hours = 2 pp/h.
  // catches: always abstaining, zero fallback, or a second estimator with wrong units.
  test('continuous same-band discharge reuses the established rate', () {
    final f = _forecast(_run());
    expect(f.drainPctPerHour, 2.0);
    expect(f.currentPct, 72.0);
    expect(f.predictedEmptyAt, _now.add(const Duration(hours: 36)));
    expect(f.samplesUsed, 5);
  });

  // why: elapsed time and gaps must discriminate inclusive 30m/2h boundaries from stale or split runs.
  // catches: treating 48h lookback as current, off-by-one boundaries, or spanning a 24h gap.
  test('freshness and gap boundaries exclude stale and disconnected runs', () {
    expect(_forecast(_run()).drainPctPerHour, 2.0);
    for (final (age, gap, usable) in [
      (1800, 3600, true),
      (1801, 3600, false),
      (30 * 3600, 3600, false),
      (0, 7200, true),
      (0, 7201, false),
    ]) {
      final f = _forecast([
        for (var i = 0; i < 5; i++)
          _row(_nowSec - age - i * gap, 72.0 + i * 2, source: null),
      ]);
      expect(f.isUsable, usable, reason: 'age=$age gap=$gap');
      if (!usable) {
        expect(f.drainPctPerHour, isNull);
        expect(f.predictedEmptyAt, isNull);
        expect(f.note, isNotEmpty);
      }
    }
    final split = _run();
    for (var i = 0; i < 3; i++) {
      split[i]['ts'] = (split[i]['ts'] as int) - 24 * 3600;
    }
    final gapForecast = _forecast(split);
    expect(gapForecast.drainPctPerHour, isNull);
    expect(gapForecast.predictedEmptyAt, isNull);
    expect(gapForecast.note, isNotEmpty);
  });

  // why: unknown state, charge transitions, firmware, identity, clock domain and knowledge boundary split context, while a valid tail recovers.
  // catches: null charging coerced to false, mixing bands/firmware/domains, or discarding tail recovery.
  test(
    'holdout context breaks withhold estimates and trustworthy tails recover',
    () {
      final base = _run(domain: 'phone_utc', obsAt: _at(6));
      expect(_forecast(base).drainPctPerHour, 2.0);
      for (final (key, value) in <(String, Object?)>[
        ('charging', null),
        ('charging', 1),
        ('battery_pct', 90.0),
        ('physical_band_id', 'BANDB29'),
        ('physical_band_id', null),
        ('firmware_version', '50.2.4'),
        ('timestamp_domain', 'strap_utc'),
        ('firmware_observed_at', _nowSec - 1),
      ]) {
        final rows = [
          for (final r in base) {...r},
        ]..last[key] = value;
        final f = _forecast(rows);
        expect(f.drainPctPerHour, isNull, reason: '$key=$value');
        expect(f.note, isNotEmpty, reason: '$key=$value');
      }
      expect(_forecast(_run()..[2]['charging'] = null).drainPctPerHour, isNull);
      final tail = _forecast([
        for (var h = 8; h >= 5; h--)
          _row(_at(h), 80.0 + (h - 4) * 2, charging: h == 5 ? null : 0),
        ..._run(),
      ]);
      expect(
        (tail.drainPctPerHour, tail.samplesUsed, tail.spanUsed),
        (2.0, 5, const Duration(hours: 4)),
      );
      final domainTail = _forecast([
        {...base.first, 'ts': _at(8), 'timestamp_domain': 'strap_utc'},
        ...base,
      ]);
      expect((domainTail.drainPctPerHour, domainTail.samplesUsed), (2.0, 5));
    },
  );

  // why: two sources reporting a timestamp cannot double the accepted coverage.
  // catches: counting duplicated observations as independent estimator samples.
  test('holdout source duplicates cannot inflate accepted sample coverage', () {
    expect(_forecast(_run()).drainPctPerHour, 2.0);
    final twice = _forecast([
      ..._run(),
      for (final r in _run()) {...r, 'source': 'band_event'},
    ]);
    expect(
      (twice.drainPctPerHour, twice.samplesUsed, twice.spanUsed),
      (2.0, 5, const Duration(hours: 4)),
    );
    final uncertain = _forecast([
      ..._run(),
      {..._run().last, 'charging': null, 'source': 'band_event'},
    ]);
    expect(uncertain.drainPctPerHour, isNull);
  });

  // why: extra test prevents an accepted poll stream turning quadratic forecasting into UI memory exhaustion.
  test(
    'dense observations retain the established 400-point estimation budget',
    () {
      final f = _forecast([
        for (var m = 0; m < 500; m++)
          _row(_nowSec - m * 60, 72.0 + m / 32, source: null),
      ]);
      expect(
        (f.isUsable, f.samplesUsed, f.spanUsed, f.currentPct),
        (true, 400, const Duration(minutes: 399), 72.0),
      );
    },
  );

  // why: extra test prevents unsupported firmware associations and preserves separate same-version domain/reconnect windows.
  test(
    'firmware comparison excludes unknowns and splits domain or knowledge boundaries',
    () {
      final rows = [
        for (var h = 14; h >= 0; h--)
          _row(
            _at(h),
            72.0 + h * 2,
            source: 'accepted_event',
            domain: 'strap_utc',
            fw: h >= 10 ? '50.1.3' : (h >= 5 ? '50.99.7' : '50.2.4'),
            obsAt: h >= 10 ? _at(15) : (h >= 5 ? null : _at(4) + 1),
          ),
      ];
      final windows = firmwareBatteryUsage(
        rows: rows,
        physicalBandId: 'BANDA17',
      );
      expect(
        rows.where((r) => r['firmware_version'] == '50.99.7'),
        hasLength(5),
      );
      expect(
        [
          for (final w in windows)
            (
              w.firmware,
              w.forecast.samplesUsed,
              w.forecast.spanUsed,
              w.forecast.drainPctPerHour,
            ),
        ],
        [
          ('50.2.4', 4, const Duration(hours: 3), 2.0),
          ('50.1.3', 5, const Duration(hours: 4), 2.0),
        ],
      );
      for (final (key, value) in <(String, Object)>[
        ('timestamp_domain', 'strap_utc'),
        ('firmware_observed_at', _at(4)),
      ]) {
        final split = firmwareBatteryUsage(
          physicalBandId: 'BANDA17',
          rows: [
            for (var h = 9; h >= 0; h--)
              {
                ..._row(
                  _at(h),
                  72.0 + h * 2,
                  domain: 'phone_utc',
                  obsAt: _at(10),
                  source: null,
                ),
                if (h < 5) key: value,
              },
          ],
        );
        expect(
          [
            for (final w in split)
              (
                w.forecast.samplesUsed,
                w.forecast.spanUsed,
                w.forecast.drainPctPerHour,
              ),
          ],
          [
            (5, const Duration(hours: 4), 2.0),
            (5, const Duration(hours: 4), 2.0),
          ],
          reason: '$key=$value',
        );
      }
    },
  );
}

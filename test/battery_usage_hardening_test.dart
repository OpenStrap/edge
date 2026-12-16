import 'dart:convert';
import 'dart:io';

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
  'resolution_pct': source == 'accepted_event' || source == 'band_event'
      ? 0.1
      : 1.0,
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
  test(
    'gen5 foreground cadence interleaves null-charging integer polls and fine events',
    () {
      final rows = <Map<String, dynamic>>[];
      for (var ago = 90; ago <= 6 * 3600; ago += 180) {
        rows.add(
          _row(
            _nowSec - ago,
            60 + ago / 1800,
            domain: 'strap_utc',
            source: 'accepted_event',
            obsAt: _at(7),
          ),
        );
      }
      for (var ago = 0; ago <= 6 * 3600; ago += 300) {
        rows.add(
          _row(
            _nowSec - ago,
            (62 + ago / 1800).floorToDouble(),
            charging: null,
            domain: 'phone_utc',
            source: 'accepted_poll',
            obsAt: _at(7),
          ),
        );
      }
      final f = _forecast(rows);
      expect(f.isUsable, isTrue);
      expect(f.currentPct, closeTo(60 + 90 / 1800, 0.0001));
      expect(f.drainPctPerHour, closeTo(2, 0.0001));
      // A poll-only rise must still end the run despite lacking a charging flag.
      rows.removeWhere((r) => r['ts'] == _nowSec);
      rows.add(
        _row(
          _nowSec,
          80,
          charging: null,
          domain: 'phone_utc',
          source: 'accepted_poll',
        ),
      );
      expect(_forecast(rows).isUsable, isFalse);
    },
  );

  test('measured synthetic mixed gauges preserve event fit and anchor', () {
    // Synthetic levels/timestamps with measured event-gap quantiles. Real
    // observations belong only in the external battery_export_replay_test.
    final exported =
        jsonDecode(
              File(
                'test/support/battery_mixed_gauge_rows.json',
              ).readAsStringSync(),
            )
            as List;
    final rows = [
      for (final raw in exported)
        {
          ...Map<String, dynamic>.from(raw as Map),
          'physical_band_id': 'BANDA17',
          'firmware_version': '50.1.3',
          'firmware_observed_at': (raw['ts'] as int) - 1,
          'timestamp_domain': raw['source'] == 'band_event'
              ? 'strap_utc'
              : 'phone_utc',
          'source': raw['source'] == 'band_event'
              ? 'accepted_event'
              : 'accepted_poll',
          'resolution_pct': raw['source'] == 'band_event' ? 0.1 : 1.0,
          // Current GET_BATTERY_LEVEL does not carry the legacy snapshot's state.
          'charging': raw['source'] == 'band_event' ? raw['charging'] : null,
        },
    ];
    final now = DateTime.fromMillisecondsSinceEpoch(
      (rows.last['ts'] as int) * 1000,
      isUtc: true,
    );
    final f = forecastBatteryUsage(
      rows: rows,
      physicalBandId: 'BANDA17',
      now: now,
    );
    final control = const BatteryForecaster().forecast(
      physicalBandId: 'BANDA17',
      samples: [
        for (final r in rows)
          if (r['source'] == 'accepted_event')
            BatterySample(
              physicalBandId: 'BANDA17',
              resolutionPct: 0.1,
              tsSec: r['ts'] as int,
              pct: (r['battery_pct'] as num).toDouble(),
              charging: false,
            ),
      ],
      now: now,
      wakeAt: now,
    );
    expect(control.isUsable, isTrue);
    expect(f.isUsable, isTrue);
    expect(f.currentPct, 60.0);
    expect(f.drainPctPerHour, control.drainPctPerHour);
    expect(f.predictedEmptyAt, control.predictedEmptyAt);
  });

  test('unknown band, thin history and unflagged poll charge abstain', () {
    final base = _run();
    expect(
      forecastBatteryUsage(rows: base, physicalBandId: '', now: _now).isUsable,
      isFalse,
    );
    expect(_forecast(base.take(2).toList()).isUsable, isFalse);
    expect(_forecast(base..last['charging'] = 1).isUsable, isFalse);
    final rows = [
      for (final r in _run()) {...r, 'charging': null},
    ];
    rows.last['battery_pct'] = 95.0;
    expect(_forecast(rows).isUsable, isFalse);
  });

  // why: independent arithmetic anchors 8 percentage points / 4 hours = 2 pp/h.
  // catches: always abstaining, zero fallback, or a second estimator with wrong units.
  test('continuous same-band discharge reuses the established rate', () {
    final f = _forecast(_run());
    expect(f.drainPctPerHour, 2.0);
    expect(f.currentPct, 72.0);
    expect(f.predictedEmptyAt, _now.add(const Duration(hours: 36)));
    expect(f.samplesUsed, 5);
  });

  // why: S11 forbids reconstructing resolution from labels at the row adapter.
  // catches: source-based or generation-based gauge inference.
  test(
    'rewriting source and generation preserves the stored gauge forecast',
    () {
      final base = [
        for (final r in _run())
          {
            ...r,
            'ts': (r['ts'] as int) - 60,
            'source': 'accepted_event',
            'resolution_pct': 0.1,
          },
        {
          ..._row(_nowSec, 73.5, source: 'accepted_poll'),
          'resolution_pct': 1.0,
        },
      ];
      final control = _forecast(base);
      final rewritten = _forecast([
        for (final r in base)
          {...r, 'source': 'accepted_event', 'generation': 'gen5'},
      ]);
      // Fine anchor is 72 at now - 60s; the coarse 73.5 must never anchor.
      expect(
        (
          control.drainPctPerHour,
          control.currentPct,
          rewritten.drainPctPerHour,
          rewritten.currentPct,
        ),
        (2.0, 72.0, 2.0, 72.0),
      );
      final emptyAt = _now
          .subtract(const Duration(minutes: 1))
          .add(const Duration(hours: 36));
      expect(
        (control.predictedEmptyAt, rewritten.predictedEmptyAt),
        (emptyAt, emptyAt),
      );
    },
  );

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

  // why: charge transitions, firmware and identity split context, while a valid tail recovers.
  // catches: charges ignored or bands/firmware mixed, or discarding tail recovery.
  test(
    'holdout context breaks withhold estimates and trustworthy tails recover',
    () {
      final base = _run(domain: 'phone_utc', obsAt: _at(6));
      expect(_forecast(base).drainPctPerHour, 2.0);
      for (final (key, value) in <(String, Object?)>[
        ('charging', 1),
        ('battery_pct', 90.0),
        ('physical_band_id', 'BANDB29'),
        ('physical_band_id', null),
        ('firmware_version', '50.2.4'),
      ]) {
        final rows = [
          for (final r in base) {...r},
        ]..last[key] = value;
        final f = _forecast(rows);
        expect(f.drainPctPerHour, isNull, reason: '$key=$value');
        expect(f.note, isNotEmpty, reason: '$key=$value');
      }
      expect(_forecast(_run()..[2]['charging'] = null).drainPctPerHour, 2.0);
      final tail = _forecast([
        for (var h = 8; h >= 5; h--)
          _row(_at(h), 80.0 + (h - 4) * 2, charging: h == 5 ? 1 : 0),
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
    // S4: null and false mean not known charging; S7 merges the pair.
    expect(uncertain.drainPctPerHour, 2.0);
  });

  // why: A4 requires the whole run; callers bound the input inventory.
  test('dense observations fit the whole supplied run', () {
    final f = _forecast([
      for (var m = 0; m < 500; m++)
        _row(_nowSec - m * 60, 72.0 + m / 32, source: null),
    ]);
    expect(
      (f.isUsable, f.samplesUsed, f.spanUsed, f.currentPct),
      (true, 500, const Duration(minutes: 499), 72.0),
    );
  });

  // why: extra test prevents unsupported firmware associations and keeps same-version domain/reconnect witnesses together.
  test(
    'firmware comparison excludes unproven rows and joins proven same-version witnesses',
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
          [(10, const Duration(hours: 9), 2.0)],
          reason: '$key=$value',
        );
      }
    },
  );
}

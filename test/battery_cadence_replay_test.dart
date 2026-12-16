// Cadence and export replay tests for the battery usage adapter.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';

typedef _ReplayStats = ({
  int connected,
  int connectedStale,
  int inside,
  int totalInside,
  int spans,
  int totalPost,
  int usablePost,
  int outside,
  int totalOutside,
  int stale,
});

int _upper(List<int> xs, int t) {
  var a = 0, b = xs.length;
  while (a < b) {
    final m = (a + b) ~/ 2;
    if (xs[m] <= t) {
      a = m + 1;
    } else {
      b = m;
    }
  }
  return a;
}

Map<int, _ReplayStats> _runReplay(String path) {
  final d = jsonDecode(File(path).readAsStringSync()) as Map;
  final on = (d['on'] as List).cast<int>(),
      off = (d['off'] as List).cast<int>();
  bool charging(int t) {
    final i = _upper(on, t) - 1;
    if (i < 0) return false;
    final j = _upper(off, on[i] - 1);
    return j < off.length && t <= off[j];
  }

  final charges = [
    for (final a in on)
      if (_upper(off, a) < off.length) (a, off[_upper(off, a)]),
  ];
  final results = <int, _ReplayStats>{};
  for (final mode in [0, 2]) {
    final rows = <Map<String, dynamic>>[
      for (final r in d['rows'] as List)
        if (!(mode == 2 && r[3] == 'band_event' && charging(r[0] as int)))
          {
            'ts': r[0] as int,
            'battery_pct': r[1],
            'charging': r[3] == 'band_event'
                ? (mode == 2 ? false : r[2] == 1)
                : null,
            'resolution_pct': r[3] == 'band_event' ? 0.1 : 1.0,
            'physical_band_id': 'BANDA17',
          },
    ]..sort((a, b) => (a['ts'] as int).compareTo(b['ts'] as int));
    final times = [for (final r in rows) r['ts'] as int];
    forecast(int t) {
      final hi = _upper(times, t);
      final lo = math.max(
        _upper(times, t - batteryUsageLookback.inSeconds - 1),
        hi - batteryUsageMaxSamples,
      );
      final at = DateTime.fromMillisecondsSinceEpoch(t * 1000, isUtc: true);
      return forecastBatteryUsage(
        rows: rows.sublist(lo, hi),
        physicalBandId: 'BANDA17',
        now: at,
        wakeAt: at,
      );
    }

    var inside = 0, totalInside = 0, spans = 0, totalPost = 0, usablePost = 0;
    for (final (a, b) in charges) {
      for (var t = a + 60; t <= b; t += 60) {
        totalInside++;
        if (forecast(t).isUsable) inside++;
      }
      for (var t = b + 300; t < b + 3 * 3600; t += 300) {
        totalPost++;
        final f = forecast(t);
        if (f.isUsable) {
          usablePost++;
          final anchorSec =
              (f.predictedEmptyAt!.millisecondsSinceEpoch / 1000 -
                      f.currentPct! / f.drainPctPerHour! * 3600)
                  .round();
          if (anchorSec - f.spanUsed.inSeconds < b) spans++;
        }
      }
    }
    var connected = 0,
        connectedStale = 0,
        outside = 0,
        totalOutside = 0,
        stale = 0;
    final polls = [
      for (final r in d['rows'] as List)
        if (r[3] == 'device_state') r[0] as int,
    ];
    for (var t = polls.first; t < polls.last; t += 60) {
      final i = _upper(polls, t) - 1;
      if (i < 0 || t - polls[i] > 600) continue;
      connected++;
      if (forecast(t).note == 'stale_reading') connectedStale++;
    }
    for (var t = times.first + 3600; t < times.last; t += 300) {
      if (charging(t) || _upper(times, t) == _upper(times, t - 601)) continue;
      totalOutside++;
      final f = forecast(t);
      if (f.isUsable) outside++;
      if (f.note == 'stale_reading') stale++;
    }
    results[mode] = (
      connected: connected,
      connectedStale: connectedStale,
      inside: inside,
      totalInside: totalInside,
      spans: spans,
      totalPost: totalPost,
      usablePost: usablePost,
      outside: outside,
      totalOutside: totalOutside,
      stale: stale,
    );
  }
  return results;
}

void main() {
  // why: uniform event spacing hides sparse real-world gaps and missed
  // charging flags; exercise measured cadence and poll-offset quantiles.
  test('measured cadence and offsets bound flagged and hidden charges', () {
    final fixture =
        jsonDecode(
              File(
                'test/support/battery_measured_cadence.json',
              ).readAsStringSync(),
            )
            as Map;
    final gaps = (fixture['event_gap_seconds'] as List).cast<int>();
    final offsets = (fixture['poll_offset_points'] as List).cast<num>();
    final flags = (fixture['charge_flags'] as List).cast<bool>();
    const end = 2000000000;
    final rows = <Map<String, dynamic>>[
      for (var t = end - 12 * 3600; t <= end; t += 300)
        {
          'ts': t,
          'battery_pct': (60 + (end - t) / 3600).roundToDouble(),
          'resolution_pct': 1.0,
          'charging': null,
          'physical_band_id': 'SYNTHETIC17',
        },
    ];
    for (
      var t = end, i = 0;
      t >= end - 12 * 3600;
      t -= gaps[i++ % gaps.length]
    ) {
      rows.add({
        'ts': t,
        'battery_pct': 60 + (end - t) / 3600,
        'resolution_pct': 0.1,
        'charging': false,
        'physical_band_id': 'SYNTHETIC17',
      });
    }
    final now = DateTime.fromMillisecondsSinceEpoch(end * 1000, isUtc: true);
    expect(
      forecastBatteryUsage(
        rows: rows,
        physicalBandId: 'SYNTHETIC17',
        now: now,
      ).isUsable,
      isTrue,
    );
    for (final flag in flags) {
      for (final offset in offsets) {
        final charged = [
          ...rows,
          for (var m = 5; m <= 20; m += 5)
            {
              'ts': end + m * 60,
              'battery_pct': 60 + m * .5 + offset,
              'resolution_pct': 1.0,
              'charging': flag ? true : null,
              'physical_band_id': 'SYNTHETIC17',
            },
        ];
        expect(
          forecastBatteryUsage(
            rows: charged,
            physicalBandId: 'SYNTHETIC17',
            now: now.add(const Duration(minutes: 20)),
          ).isUsable,
          isFalse,
          reason: 'flag=$flag offset=$offset',
        );
      }
    }
  });

  // why: CI must always exercise the full replay harness on synthetic data
  // generated from aggregate quantiles (no owner observations in the repo).
  test('replay synthetic export through production usage adapter', () {
    final results = _runReplay('test/support/battery_synthetic_replay.json');
    for (final mode in [0, 2]) {
      final r = results[mode]!;
      expect(
        (
          r.connected,
          r.connectedStale,
          r.totalInside,
          r.inside,
          r.totalPost,
          r.spans,
          r.usablePost,
          r.totalOutside,
          r.outside,
          r.stale,
        ),
        (2880, 0, 105, mode == 0 ? 0 : 4, 70, 0, 0, 541, 123, 0),
        reason: 'mode=$mode',
      );
    }
  });

  final path = Platform.environment['BATTERY_REPLAY_INPUT'];
  // why: real flags and missed flags must bound confident forecasts during charge.
  test(
    'replay export through production usage adapter',
    () {
      final results = _runReplay(path!);
      for (final mode in [0, 2]) {
        final r = results[mode]!;
        expect(
          (r.connected, r.connectedStale, r.totalInside),
          (22881, 110, 595),
        );
        expect(r.inside, mode == 0 ? 0 : lessThanOrEqualTo(20));
        expect(r.totalOutside, greaterThan(0));
        expect(r.outside, greaterThan(0), reason: 'usable discharge control');
      }
    },
    skip: path == null ? 'Set BATTERY_REPLAY_INPUT to replay an export' : false,
  );
}

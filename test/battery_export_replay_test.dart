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

Map<int, _ReplayStats> _runReplay(String path) {
  final d = jsonDecode(File(path).readAsStringSync()) as Map;
  final on = (d['on'] as List).cast<int>(),
      off = (d['off'] as List).cast<int>();
  int upper(List<int> xs, int t) {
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

  bool charging(int t) {
    final i = upper(on, t) - 1;
    if (i < 0) return false;
    final j = upper(off, on[i] - 1);
    return j < off.length && t <= off[j];
  }

  final charges = [
    for (final a in on)
      if (upper(off, a) < off.length) (a, off[upper(off, a)]),
  ];
  final results = <int, _ReplayStats>{};
  for (final mode in [0, 2]) {
    final rows = <Map<String, dynamic>>[];
    for (final r in d['rows'] as List) {
      final fine = r[3] == 'band_event';
      final ts = r[0] as int;
      if (mode == 2 && fine && charging(ts)) continue;
      rows.add({
        'ts': ts,
        'battery_pct': r[1],
        'charging': fine ? (mode == 2 ? false : r[2] == 1) : null,
        'resolution_pct': fine ? 0.1 : 1.0,
        'physical_band_id': 'BANDA17',
      });
    }
    rows.sort((a, b) => (a['ts'] as int).compareTo(b['ts'] as int));
    final times = rows.map((r) => r['ts'] as int).toList();
    forecast(int t) {
      final hi = upper(times, t);
      final lo = math.max(
        upper(times, t - batteryUsageLookback.inSeconds - 1),
        hi - batteryUsageMaxSamples,
      );
      return forecastBatteryUsage(
        rows: rows.sublist(lo, hi),
        physicalBandId: 'BANDA17',
        now: DateTime.fromMillisecondsSinceEpoch(t * 1000, isUtc: true),
        wakeAt: DateTime.fromMillisecondsSinceEpoch(t * 1000, isUtc: true),
      );
    }

    var inside = 0,
        totalInside = 0,
        spans = 0,
        totalPost = 0,
        usablePost = 0;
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
    var connected = 0, connectedStale = 0;
    final polls = [
      for (final r in d['rows'] as List)
        if (r[3] == 'device_state') r[0] as int,
    ];
    for (var t = polls.first; t < polls.last; t += 60) {
      final i = upper(polls, t) - 1;
      if (i < 0 || t - polls[i] > 600) continue;
      connected++;
      if (forecast(t).note == 'stale_reading') connectedStale++;
    }
    // ignore: avoid_print
    print(
      'STALE mode=$mode connected_minutes=$connected stale=$connectedStale share=${100 * connectedStale / connected}',
    );
    var outside = 0, totalOutside = 0, stale = 0;
    for (var t = times.first + 3600; t < times.last; t += 300) {
      if (charging(t) || upper(times, t) == upper(times, t - 600 - 1)) {
        continue;
      }
      totalOutside++;
      final f = forecast(t);
      if (f.isUsable) outside++;
      if (f.note == 'stale_reading') stale++;
    }
    // ignore: avoid_print
    print(
      'REPLAY mode=$mode in_charge=$inside/$totalInside spanning_off=$spans/$totalPost usable_post=$usablePost off_charge=$outside/$totalOutside stale=$stale/$totalOutside',
    );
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
  // why: CI must always exercise the full replay harness on synthetic data
  // generated from aggregate quantiles (no owner observations in the repo).
  test('replay synthetic export through production usage adapter', () {
    final results = _runReplay('test/support/battery_synthetic_replay.json');
    for (final mode in [0, 2]) {
      final r = results[mode]!;
      expect(r.connected, 2880, reason: 'mode=$mode');
      expect(r.connectedStale, 0, reason: 'mode=$mode');
      expect(r.totalInside, 105, reason: 'mode=$mode');
      expect(r.inside, mode == 0 ? 0 : 4, reason: 'mode=$mode');
      expect(r.totalPost, 70, reason: 'mode=$mode');
      expect(r.spans, 0, reason: 'mode=$mode');
      expect(r.usablePost, 0, reason: 'mode=$mode');
      expect(r.totalOutside, 541, reason: 'mode=$mode');
      expect(r.outside, 123, reason: 'mode=$mode');
      expect(r.stale, 0, reason: 'mode=$mode');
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
        expect(r.connected, 22881);
        expect(r.connectedStale, 110);
        expect(r.totalInside, 595);
        expect(r.inside, mode == 0 ? 0 : lessThanOrEqualTo(20));
        expect(r.totalOutside, greaterThan(0));
        expect(r.outside, greaterThan(0), reason: 'usable discharge control');
      }
    },
    skip: path == null ? 'Set BATTERY_REPLAY_INPUT to replay an export' : false,
  );
}

import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';

void main() {
  // why: uniform 180-second event fixtures hide the export's sparse cadence
  // and its five missed charging flags among 56 episodes.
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
    final rows = <Map<String, dynamic>>[];
    void add(int t, double pct, double step, bool? charging) => rows.add({
      'ts': t,
      'battery_pct': pct,
      'resolution_pct': step,
      'charging': charging,
      'physical_band_id': 'SYNTHETIC17',
    });
    // Whole polls continue across measured event gaps; levels are synthetic.
    for (var t = end - 12 * 3600; t <= end; t += 300) {
      add(t, (60 + (end - t) / 3600).roundToDouble(), 1, null);
    }
    var t = end;
    var i = 0;
    while (t >= end - 12 * 3600) {
      add(t, 60 + (end - t) / 3600, 0.1, false);
      t -= gaps[i++ % gaps.length];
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
        final charged = [...rows];
        for (var minute = 5; minute <= 20; minute += 5) {
          charged.add({
            'ts': end + minute * 60,
            'battery_pct': 60 + minute * .5 + offset,
            'resolution_pct': 1.0,
            'charging': flag ? true : null,
            'physical_band_id': 'SYNTHETIC17',
          });
        }
        final result = forecastBatteryUsage(
          rows: charged,
          physicalBandId: 'SYNTHETIC17',
          now: now.add(const Duration(minutes: 20)),
        );
        expect(result.isUsable, isFalse, reason: 'flag=$flag offset=$offset');
      }
    }
  });
}

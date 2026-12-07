// Tonight's sleep need is the baseline (p75 of free nights) adjusted by strain
// and naps. The debt (that same p75 minus the habitual night) used to be added
// on top, so the long-night gap counted twice: 7 h weekdays + 9 h weekends read
// as an 11 h need.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/crossday_pipeline.dart';

List<Map<String, dynamic>> _days() {
  final days = <Map<String, dynamic>>[];
  var dt = DateTime(2024, 1, 1); // a Monday
  for (var i = 0; i < 28; i++) {
    final date = '${dt.year.toString().padLeft(4, '0')}-'
        '${dt.month.toString().padLeft(2, '0')}-'
        '${dt.day.toString().padLeft(2, '0')}';
    final weekend =
        dt.weekday == DateTime.saturday || dt.weekday == DateTime.sunday;
    days.add({
      'date': date,
      'rhr': 55.0,
      'rmssd': 45.0,
      'readiness': 70.0,
      'resp_rate': 14.0,
      'skin_temp_z': 0.0,
      'skin_temp_adc': 3000.0,
      'trimp': 100.0,
      'onset_sec': 82800,
      'wake_sec': 111600,
      'tst_min': weekend ? 540 : 420,
      'hypnogram': [
        {'start': 82800, 'end': 111600, 'stage': 'nrem'},
      ],
    });
    dt = dt.add(const Duration(days: 1));
  }
  days.last['is_today'] = true;
  return days;
}

void main() {
  test('need is the free-night baseline, not baseline plus the same gap', () {
    final coach = buildCrossDayBundle(_days(), const {})['sleep_coach'] as Map;
    final value = (coach['need'] as Map)['value'] as Map;
    expect((value['need_sec'] as num).toDouble(), 9 * 3600.0);
  });
}

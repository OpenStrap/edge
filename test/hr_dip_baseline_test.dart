import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/hr_dip_baseline.dart';
import 'package:openstrap_edge/compute/substrate.dart';

void main() {
  test('window runs from the previous wake to sleep onset', () {
    expect(
        dipBaselineWindow(
            previousWakeSec: 70000, dayStartSec: 86400, onsetSec: 140000),
        (70000, 140000));
    for (final stale in [null, 10000, 150000]) {
      expect(
          dipBaselineWindow(
              previousWakeSec: stale, dayStartSec: 86400, onsetSec: 140000),
          (43200, 140000));
    }
  });

  test('workouts, moving minutes and samples outside the window are left out',
      () {
    // Four minutes of 1 Hz: resting, saved workout, moving, resting.
    const bpm = [60, 150, 120, 62];
    final ts = [for (var i = 0; i < 240; i++) i];
    final s = Substrate.fromJson({
      'ts_sec': ts,
      'hr': [for (final t in ts) bpm[t ~/ 60]],
      'ax': [for (final _ in ts) 0.0],
      'ay': [for (final _ in ts) 0.0],
      'az': [for (final t in ts) t ~/ 60 == 2 ? 1.4 : 1.0],
    });
    final kept = dipBaselineHr(s, (0, 230), const [(60, 119)]);
    expect(kept.toSet(), {60, 62});
    expect(kept.length, 110);
  });
}

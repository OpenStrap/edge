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
    // Four hours of 1 Hz: resting, saved workout, moving, resting.
    const bpm = [60, 150, 120, 62];
    final ts = [for (var i = 0; i < 4 * 3600; i++) i];
    bool turned(int t) => t ~/ 3600 == 2 && t.isEven;
    final s = Substrate.fromJson({
      'ts_sec': ts,
      'hr': [for (final t in ts) bpm[t ~/ 3600]],
      // Moving turns the wrist; the length stays 1.03 g, as on the band.
      'ax': [for (final t in ts) turned(t) ? 1.03 : 0.0],
      'ay': [for (final _ in ts) 0.0],
      'az': [for (final t in ts) turned(t) ? 0.0 : 1.03],
    });
    const workout = [(3600, 7199)];
    final kept = dipBaselineHr(s, (0, 14390), workout);
    expect(kept.toSet(), {60, 62});
    expect(kept.length, 7190);
    // The moving hour and half an hour of rest are not a waking day.
    expect(dipBaselineHr(s, (7200, 12600), workout), isEmpty);
  });
}

// What the ring read against what its beats filled in: strain and calories
// rest on the first alone. And a burst of readings is one reading.
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/inputs/garmin_inputs.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';

void main() {
  const t0 = 1782000000;
  final ts = [for (var i = 0; i < 12; i++) t0 + i * 300];
  final hr = List.filled(12, 113);

  /// The minutes that count when the first [n] of the twelve were read.
  int minutes(int n) => wakeMinuteHr(ts, hr, 'oura', 0, 0, 0,
      read: [for (var i = 0; i < 12; i++) i < n ? 113 : 0]).keys.length;

  test('beat-filled minutes never count, and most of them end the day', () {
    expect(wakeMinuteHr(ts, hr, 'oura', 0, 0, 0).keys, hasLength(60));
    expect(minutes(12), 60);
    expect(minutes(6), 30);
    expect(minutes(5), 0);
    expect(minutes(0), 0);
  });

  test('a burst folds to its mean at its first second', () {
    final rows = [
      for (final (t, bpm) in [(0, 60), (2, 62), (4, 70), (300, 80)])
        {'rec_ts': t0 + t, 'hr': bpm, 'skin_temp_c': null},
    ];
    expect([
      for (final r in thinToCadence(rows, 300, minRows: 2)) (r['rec_ts'], r['hr'])
    ], [(t0, 64), (t0 + 300, 80)]);
    expect(thinToCadence(rows, 300), hasLength(4), reason: 'other families');
  });
}

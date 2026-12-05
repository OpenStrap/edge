// The stopwatch display and lap splits are pure; pin them so the readout and
// the per-lap times can't quietly drift.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/activity/stopwatch.dart'
    show formatStopwatch, lapSplits;

void main() {
  group('formatStopwatch', () {
    test('zero', () => expect(formatStopwatch(Duration.zero), '00:00.00'));

    test('sub-minute with centiseconds', () {
      expect(
        formatStopwatch(const Duration(seconds: 9, milliseconds: 870)),
        '00:09.87',
      );
    });

    test('centiseconds truncate, not round', () {
      expect(formatStopwatch(const Duration(milliseconds: 1999)), '00:01.99');
    });

    test('minutes and seconds', () {
      expect(
        formatStopwatch(const Duration(minutes: 12, seconds: 5)),
        '12:05.00',
      );
    });

    test('gains an hours field past 1 h', () {
      expect(
        formatStopwatch(const Duration(hours: 1, minutes: 2, seconds: 3)),
        '1:02:03.00',
      );
    });
  });

  group('lapSplits', () {
    test('empty', () => expect(lapSplits(const []), isEmpty));

    test('first split is the first mark; the rest are differences', () {
      final marks = [
        const Duration(seconds: 30),
        const Duration(seconds: 70),
        const Duration(seconds: 75),
      ];
      expect(lapSplits(marks), [
        const Duration(seconds: 30),
        const Duration(seconds: 40),
        const Duration(seconds: 5),
      ]);
    });
  });
}

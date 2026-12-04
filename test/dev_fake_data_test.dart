// DEV-ONLY: tests lib/dev/fake_data.dart, which is kept on purpose.
//
// The fake data is only useful if it looks like a band: every second covered
// once, nights slower than days, and a beat stream for HRV.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/dev/fake_data.dart';

void main() {
  test('fake seconds cover the window once, with slower nights', () {
    final today = DateTime(2026, 11, 20);
    final until = DateTime(2026, 11, 20, 12);
    final secs = fakeSeconds(today, 3, until).expand((b) => b).toList();

    final first = DateTime(2026, 11, 17, 18).millisecondsSinceEpoch ~/ 1000;
    expect(secs.first.t, first);
    expect(secs.last.t, until.millisecondsSinceEpoch ~/ 1000 - 1);
    expect(secs.length, secs.last.t - first + 1); // no gaps, no repeats

    double meanHr(int fromH, int toH) {
      final xs = secs.where((s) {
        final h = DateTime.fromMillisecondsSinceEpoch(s.t * 1000).hour;
        return h >= fromH && h < toH;
      }).map((s) => s.hr);
      return xs.reduce((a, b) => a + b) / xs.length;
    }

    expect(meanHr(1, 5), lessThan(60)); // asleep
    expect(meanHr(10, 16), greaterThan(65)); // awake
    expect(secs.every((s) => s.hr >= 40 && s.hr <= 190), isTrue);
    expect(secs.where((s) => s.rr.isNotEmpty).length,
        greaterThan(secs.length * 0.9));
  });
}

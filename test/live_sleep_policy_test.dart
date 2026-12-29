import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/live_sleep_policy.dart';

int _s(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;

void main() {
  test('a normal night is ok and lands on the wake day', () {
    final r = LiveSleepPolicy.resolve(
        _s(DateTime(2026, 12, 4, 23, 10)), _s(DateTime(2026, 12, 5, 7, 5)));
    expect(r.verdict, LiveSleepVerdict.ok);
    expect(r.dayId, '2026-12-05');
  });

  test('midnight crossing: bed before midnight belongs to the day it ends', () {
    final r = LiveSleepPolicy.resolve(
        _s(DateTime(2026, 12, 31, 23, 50)), _s(DateTime(2027, 1, 1, 6, 30)));
    expect(r.verdict, LiveSleepVerdict.ok);
    expect(r.dayId, '2027-01-01');
  });

  test('a bed tap after midnight stays on the same day', () {
    final r = LiveSleepPolicy.resolve(
        _s(DateTime(2026, 12, 5, 0, 40)), _s(DateTime(2026, 12, 5, 7, 0)));
    expect(r.dayId, '2026-12-05');
  });

  test('wake right after start (or before it) is a mis-tap', () {
    final t = _s(DateTime(2026, 12, 5, 23, 0));
    expect(LiveSleepPolicy.resolve(t, t + 120).verdict,
        LiveSleepVerdict.tooShort);
    expect(LiveSleepPolicy.resolve(t, t + 599).verdict,
        LiveSleepVerdict.tooShort);
    expect(LiveSleepPolicy.resolve(t, t - 60).verdict,
        LiveSleepVerdict.tooShort);
    // exactly 10 minutes is a real stretch ("under 10 minutes" is the copy)
    expect(LiveSleepPolicy.resolve(t, t + 600).verdict, LiveSleepVerdict.ok);
  });

  test('more than 16 h is not written', () {
    final t = _s(DateTime(2026, 12, 4, 20, 0));
    expect(LiveSleepPolicy.resolve(t, t + 16 * 3600).verdict,
        LiveSleepVerdict.ok);
    expect(LiveSleepPolicy.resolve(t, t + 16 * 3600 + 1).verdict,
        LiveSleepVerdict.tooLong);
  });

  test('a fall-back night is epoch arithmetic, the day is the local wake day',
      () {
    // 2026-11-01 is the US fall-back date; in other zones it is a plain night.
    final bed = DateTime(2026, 11, 1, 0, 30);
    final wake = DateTime(2026, 11, 1, 8, 0);
    final r = LiveSleepPolicy.resolve(_s(bed), _s(wake));
    expect(r.verdict, LiveSleepVerdict.ok);
    expect(r.wakeSec - r.onsetSec, wake.difference(bed).inSeconds);
    expect(r.dayId, '2026-11-01');
  });

  group('a nap or the night', () {
    bool nap(DateTime a, DateTime b, {DateTime? night}) =>
        LiveSleepPolicy.isNap(_s(a), _s(b),
            nightEndSec: night == null ? null : _s(night));
    final day = DateTime(2026, 12, 5);
    DateTime at(int h, [int m = 0]) => DateTime(day.year, day.month, day.day, h, m);

    test('after that day\'s night ended, up to three hours is a nap', () {
      expect(nap(at(8), at(9), night: at(6)), isTrue);
      expect(nap(at(14), at(17), night: at(6)), isTrue);
      expect(nap(at(14), at(17, 1), night: at(6)), isFalse);
    });

    test('a stretch the night runs into is the night', () {
      expect(nap(at(4), at(6), night: at(6)), isFalse);
    });

    test('with no night on record only daytime counts', () {
      expect(nap(at(13), at(14)), isTrue);
      expect(nap(at(3), at(5)), isFalse);
      expect(nap(at(21), at(22)), isFalse);
      expect(nap(at(19, 30), at(20, 30)), isTrue);
    });
  });
}

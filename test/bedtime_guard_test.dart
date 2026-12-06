import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/bedtime_guard.dart';

void main() {
  // Bedtime 23:00, resting 52.
  const bed = 23 * 60;
  final d0 = DateTime(2026, 3, 1);
  DateTime at(int h, int m, [int s = 0]) =>
      DateTime(d0.year, d0.month, d0.day, h, m, s);

  // One reading every 30 s (the keep-alive cadence) from [from] to [to].
  List<(int, int)> feed(BedtimeGuardWatch w, DateTime from, DateTime to, int? hr,
      {bool busy = false, int rest = 52}) {
    final out = <(int, int)>[];
    for (var t = from; !t.isAfter(to); t = t.add(const Duration(seconds: 30))) {
      final l = w.onTick(t,
          hr: hr, restingHr: rest, bedtimeMin: bed, busy: busy);
      if (l > 0) out.add((t.difference(from).inMinutes, l));
    }
    return out;
  }

  test('raised for 10 min after bedtime is level 1, 10 more is level 2', () {
    final w = BedtimeGuardWatch();
    expect(feed(w, at(23, 5), at(23, 50), 75), [(10, 1), (20, 2)]);
  });

  test('before bedtime nothing fires', () {
    final w = BedtimeGuardWatch();
    expect(feed(w, at(21, 0), at(22, 55), 80), isEmpty);
  });

  test('past the three hour window nothing fires', () {
    final w = BedtimeGuardWatch();
    expect(feed(w, at(2, 5), at(3, 0), 80), isEmpty);
  });

  test('works across midnight', () {
    final w = BedtimeGuardWatch();
    final next = DateTime(2026, 3, 2);
    expect(
        feed(w, next.add(const Duration(minutes: 5)),
            next.add(const Duration(minutes: 40)), 75),
        [(10, 1), (20, 2)]);
  });

  test('a calm heart rate, or a workout one, never fires', () {
    expect(feed(BedtimeGuardWatch(), at(23, 5), at(23, 50), 60), isEmpty);
    expect(feed(BedtimeGuardWatch(), at(23, 5), at(23, 50), 120), isEmpty);
    expect(
        feed(BedtimeGuardWatch(), at(23, 5), at(23, 50), 75, busy: true),
        isEmpty);
  });

  test('a dip resets the hold, and a gap in readings does too', () {
    final w = BedtimeGuardWatch();
    feed(w, at(23, 5), at(23, 12), 75);
    feed(w, at(23, 13), at(23, 14), 58);
    expect(feed(w, at(23, 15), at(23, 22), 75), isEmpty);
    final g = BedtimeGuardWatch();
    feed(g, at(23, 5), at(23, 12), 75);
    // 5 minutes of silence, then raised again
    expect(feed(g, at(23, 18), at(23, 25), 75), isEmpty);
  });

  test('two levels a night at most', () {
    final w = BedtimeGuardWatch();
    expect(feed(w, at(23, 5), at(2, 0).add(const Duration(days: 1)), 75).length,
        2);
  });

  test('no bedtime or no resting heart rate judges nothing', () {
    final w = BedtimeGuardWatch();
    expect(w.onTick(at(23, 30), hr: 80, restingHr: null, bedtimeMin: bed), 0);
    expect(w.onTick(at(23, 31), hr: 80, restingHr: 52, bedtimeMin: null), 0);
  });

  test('inWindow covers the three hours after bedtime, across midnight', () {
    final w = BedtimeGuardWatch();
    // bedtime 23:00 = 1380 min
    expect(w.inWindow(DateTime(2026, 3, 1, 22, 59), 1380), isFalse);
    expect(w.inWindow(DateTime(2026, 3, 1, 23), 1380), isTrue);
    expect(w.inWindow(DateTime(2026, 3, 2, 1, 59), 1380), isTrue);
    expect(w.inWindow(DateTime(2026, 3, 2, 2, 1), 1380), isFalse);
    expect(w.inWindow(DateTime(2026, 3, 2, 1), null), isFalse);
  });

  test('a reading exactly at the ceiling is exercise, not a restless night', () {
    final w = BedtimeGuardWatch();
    var fired = 0;
    for (var s = 0; s <= 1500; s += 30) {
      if (w.onTick(DateTime(2026, 3, 1, 23).add(Duration(seconds: s)),
              hr: 105, restingHr: 60, bedtimeMin: 23 * 60) >
          0) {
        fired++;
      }
    }
    expect(fired, 0);
  });

  test('a restored budget and a drifting bedtime keep the two-alert cap', () {
    final w = BedtimeGuardWatch();
    final night = DateTime(2026, 3, 1, 23);
    w.restore(night, 2);
    var fired = 0;
    for (var s = 0; s <= 3600; s += 30) {
      if (w.onTick(DateTime(2026, 3, 1, 23, 25).add(Duration(seconds: s)),
              hr: 80, restingHr: 60, bedtimeMin: 23 * 60 + 5) >
          0) {
        fired++;
      }
    }
    expect(fired, 0);
  });

  test('after a restored level 1 the second alert needs one more hold, not two', () {
    final w = BedtimeGuardWatch();
    w.restore(DateTime(2026, 3, 1, 23), 1);
    final fired = <int>[];
    for (var s = 0; s <= 1200; s += 30) {
      final l = w.onTick(DateTime(2026, 3, 1, 23, 30).add(Duration(seconds: s)),
          hr: 80, restingHr: 60, bedtimeMin: 23 * 60);
      if (l > 0) fired.add(s);
    }
    expect(fired, [600]);
  });

  test('a sparse sensor with null ticks between readings keeps the hold', () {
    final w = BedtimeGuardWatch();
    final fired = <int>[];
    for (var s = 0; s <= 1500; s += 30) {
      final l = w.onTick(DateTime(2026, 3, 1, 23).add(Duration(seconds: s)),
          hr: s % 60 == 0 ? 80 : null, restingHr: 60, bedtimeMin: 23 * 60);
      if (l > 0) fired.add(s);
    }
    expect(fired, [600, 1200]);
  });

  test('an interrupted stretch after the first alert needs one fresh hold', () {
    final w = BedtimeGuardWatch();
    final fired = <int>[];
    for (var s = 0; s <= 2400; s += 30) {
      // raised, then one calm reading at 12 min, then raised again
      final hr = s == 720 ? 62 : 80;
      final l = w.onTick(DateTime(2026, 3, 1, 23).add(Duration(seconds: s)),
          hr: hr, restingHr: 60, bedtimeMin: 23 * 60);
      if (l > 0) fired.add(s);
    }
    expect(fired, [600, 1350]);
  });
}

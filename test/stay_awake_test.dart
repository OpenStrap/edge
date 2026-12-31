import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/stay_awake.dart';

void main() {
  final t0 = DateTime(2026, 3, 1, 14);
  DateTime at(int s) => t0.add(Duration(seconds: s));

  // Calibrates at 75 bpm over the first 10 minutes.
  StayAwakeWatch calibrated({int? rest}) {
    final w = StayAwakeWatch(armedAt: t0, restingHr: rest);
    for (var s = 0; s <= 600; s++) {
      w.onTick(at(s), 75);
    }
    return w;
  }

  // Seconds (from the 601 s mark) where a level fired, with the level.
  List<(int, int)> feed(StayAwakeWatch w, int from, int to, int hr) => [
        for (var s = from; s <= to; s++)
          if (w.onTick(at(s), hr) case final l when l > 0) (s, l)
      ];

  test('calibrates to the median of the first ten minutes', () {
    expect(calibrated().awakeHr, 75);
  });

  test('a sustained drop climbs the ladder one step every two minutes', () {
    final w = calibrated();
    final fired = feed(w, 601, 1200, 62);
    expect(fired.map((e) => e.$2).toList(), [1, 2, 3]);
    expect(fired[1].$1 - fired[0].$1, 120);
    expect(fired[2].$1 - fired[1].$1, 120);
  });

  test('a short dip does not fire', () {
    final w = calibrated();
    expect(feed(w, 601, 660, 62), isEmpty);
    expect(feed(w, 661, 800, 76), isEmpty);
  });

  test('recovering for 90 s starts the ladder over', () {
    final w = calibrated();
    expect(feed(w, 601, 720, 62).map((e) => e.$2), [1]);
    feed(w, 721, 830, 76);
    expect(feed(w, 831, 1000, 62).map((e) => e.$2), [1]);
  });

  test('with a resting heart rate the drop must land near resting', () {
    final w = calibrated(rest: 50);
    // 62 is 12 over resting: inside the margin.
    expect(feed(w, 601, 720, 62).map((e) => e.$2), [1]);
    final far = calibrated(rest: 40);
    // 62 is 22 over resting: still a normal quiet heart rate.
    expect(feed(far, 601, 900, 62), isEmpty);
  });

  test('nothing fires while calibrating or without readings', () {
    final w = StayAwakeWatch(armedAt: t0);
    expect(feed(w, 0, 500, 60), isEmpty);
    expect(w.onTick(at(700), null), 0);
  });

  test('a gap in the readings breaks the hold', () {
    final w = calibrated();
    feed(w, 601, 660, 62);
    w.onTick(at(661), null);
    expect(feed(w, 662, 800, 62).first, (752, 1));
  });

  test('a silent stretch with no call at all also breaks the hold', () {
    final w = calibrated();
    feed(w, 601, 620, 62);
    expect(feed(w, 700, 800, 62), [(790, 1)]);
  });

  test('a reading between low and recovered restarts the recovery hold', () {
    final w = calibrated();
    expect(feed(w, 601, 700, 62), [(691, 1)]);
    feed(w, 701, 760, 76);
    feed(w, 761, 761, 70);
    feed(w, 762, 821, 76);
    // not 90 s of recovery in a row, so the ladder keeps its place
    expect(feed(w, 822, 1000, 62).map((e) => e.$2), [2]);
  });

  test('a window with almost no readings restarts instead of using one late sample', () {
    final w = StayAwakeWatch(armedAt: t0);
    expect(w.onTick(at(700), 62), 0);
    expect(w.awakeHr, isNull);
    for (var s = 701; s <= 1300; s++) {
      w.onTick(at(s), 75);
    }
    expect(w.awakeHr, 75);
  });

  test('a buzz the band did not receive is reported, so it is retried',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final app = AppState.forTesting(); // no link: every write fails
    addTearDown(app.dispose);
    for (final level in [1, 2, 3]) {
      expect(await app.debugStayAwakeBuzz(level), isFalse, reason: '$level');
    }
  });
}

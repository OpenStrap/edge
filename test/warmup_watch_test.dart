import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/warmup_watch.dart';

void main() {
  final t0 = DateTime(2026, 3, 1, 9);
  DateTime at(int s) => t0.add(Duration(seconds: s));

  WarmupSpikeWatch watch() => WarmupSpikeWatch(startedAt: t0);

  // One tick per second from [from] to [to] at [hr], like the workout
  // controller. Returns the seconds on which the watch fired.
  List<int> feed(WarmupSpikeWatch w, int from, int to, int? hr,
          {int zone4 = 150, int? rest = 60}) =>
      [
        for (var s = from; s <= to; s++)
          if (w.onTick(at(s), hr: hr, zone4Lower: zone4, restingHr: rest)) s
      ];

  test('rest to zone 4 held 5 s inside the window fires once', () {
    final w = watch();
    feed(w, 0, 59, 70);
    expect(feed(w, 60, 80, 158), [65]);
  });

  test('a dip below zone 4 restarts the hold', () {
    final w = watch();
    feed(w, 0, 59, 70);
    feed(w, 60, 62, 155);
    feed(w, 63, 65, 120);
    expect(feed(w, 66, 80, 155), [71]);
  });

  test('a session that started warm never fires', () {
    final w = watch();
    feed(w, 0, 29, 120);
    expect(feed(w, 30, 100, 160), isEmpty);
  });

  test('a jump after the window is a normal hard effort', () {
    final w = watch();
    feed(w, 0, 199, 70);
    expect(feed(w, 200, 260, 160), isEmpty);
  });

  test('no zone edge or no heart rate judges nothing', () {
    final w = watch();
    expect(w.onTick(at(0), hr: 70, zone4Lower: null), isFalse);
    expect(w.onTick(at(1), hr: null, zone4Lower: 150), isFalse);
    expect(w.onTick(at(2), hr: 0, zone4Lower: 150), isFalse);
  });

  test('without a resting HR, rest means 40 under zone 4', () {
    final w = watch();
    feed(w, 0, 29, 100, rest: null);
    expect(feed(w, 30, 40, 155, rest: null), [35]);
    final warm = watch();
    feed(warm, 0, 29, 125, rest: null);
    expect(feed(warm, 30, 40, 155, rest: null), isEmpty);
  });

  test('a gap in the readings breaks the hold', () {
    final w = watch();
    feed(w, 0, 19, 70);
    feed(w, 20, 22, 155);
    feed(w, 23, 25, null);
    expect(feed(w, 26, 40, 155), [31]);
  });

  test('a silent stretch with no call at all also breaks the hold', () {
    final w = watch();
    feed(w, 0, 19, 70);
    feed(w, 20, 21, 155);
    // paused: nothing fed for 10 s
    expect(feed(w, 30, 45, 155), [35]);
  });

  test('a first reading already in zone 4 is not a start from rest', () {
    final w = watch();
    // manual zone 4 floor of 95 sits under resting 80 + 20
    expect(feed(w, 0, 30, 95, zone4: 95, rest: 80), isEmpty);
  });

  test('a disabled watch (a resumed session) never fires', () {
    final w = WarmupSpikeWatch(startedAt: t0, disabled: true);
    feed(w, 0, 59, 70);
    expect(feed(w, 60, 80, 158), isEmpty);
  });

  test('the window edge is inclusive, and a confirmed watch stays quiet', () {
    final edge = watch();
    feed(edge, 0, 174, 70);
    // held from 175 s, confirmed at exactly 180 s: still inside the window
    expect(feed(edge, 175, 200, 158), [180]);
    final late = watch();
    feed(late, 0, 175, 70);
    // held from 176 s, would confirm at 181 s: outside it
    expect(feed(late, 176, 200, 158), isEmpty);
  });
}

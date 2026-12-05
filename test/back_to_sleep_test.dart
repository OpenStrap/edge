import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/back_to_sleep.dart';

void main() {
  final t0 = DateTime(2026, 3, 1, 6, 30);
  DateTime at(int s) => t0.add(Duration(seconds: s));

  // Feeds [hr] every second between [from] and [to], returns the seconds that
  // asked for a buzz.
  List<int> feed(BackToSleepWatch w, int from, int to, int hr) =>
      [for (var s = from; s <= to; s++) if (w.onTick(at(s), hr)) s];

  test('calm at the baseline for 3 minutes asks for a buzz', () {
    final w = BackToSleepWatch(firedAt: t0);
    feed(w, 0, 19, 52);
    expect(feed(w, 20, 119, 54), isEmpty);
    final buzz = feed(w, 120, 400, 54);
    expect(buzz.first, 300);
  });

  test('a rise above the margin resets the calm count', () {
    final w = BackToSleepWatch(firedAt: t0);
    feed(w, 0, 19, 52);
    feed(w, 120, 250, 54);
    feed(w, 251, 260, 80);
    expect(feed(w, 261, 400, 54), isEmpty);
    expect(feed(w, 401, 450, 54), [441]);
  });

  test('someone up and moving is never buzzed', () {
    final w = BackToSleepWatch(firedAt: t0);
    feed(w, 0, 19, 52);
    expect(feed(w, 20, 1800, 85), isEmpty);
  });

  test('at most three buzzes, and nothing after the window', () {
    final w = BackToSleepWatch(firedAt: t0);
    feed(w, 0, 19, 52);
    expect(feed(w, 20, 1700, 53).length, 3);
    expect(w.done(at(1700)), isTrue);
    final late = BackToSleepWatch(firedAt: t0);
    feed(late, 0, 19, 52);
    expect(feed(late, 1801, 2200, 53), isEmpty);
  });

  test('gaps in the stream judge nothing', () {
    final w = BackToSleepWatch(firedAt: t0);
    expect(w.onTick(at(5), null), isFalse);
    expect(w.onTick(at(6), 0), isFalse);
    // No baseline was ever read, so a later calm stretch has nothing to match.
    expect(feed(w, 30, 600, 53), isEmpty);
  });

  test('a gap in the stream breaks the calm count', () {
    final w = BackToSleepWatch(firedAt: t0);
    feed(w, 0, 19, 52);
    feed(w, 120, 250, 54);
    w.onTick(at(251), null);
    expect(feed(w, 252, 450, 54).first, 432);
  });

  test('a silent stretch with no call at all breaks the calm count', () {
    final w = BackToSleepWatch(firedAt: t0);
    feed(w, 0, 19, 52);
    feed(w, 120, 200, 54);
    // timer stalled for 5 minutes, then one calm reading
    expect(feed(w, 500, 500, 54), isEmpty);
    expect(feed(w, 501, 700, 54).first, 680);
  });
}

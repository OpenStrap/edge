import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/recovery_stall.dart';

void main() {
  final t0 = DateTime(2026, 3, 1, 9);
  DateTime at(int s) => t0.add(Duration(seconds: s));

  RecoveryStallWatch watch({int peak = 180, int? atStop = 175}) =>
      RecoveryStallWatch(stoppedAt: t0, peak: peak, atStop: atStop);

  // Feeds the minute checkpoint, then the final one.
  bool run(RecoveryStallWatch w, int? b, int? c) {
    w.onTick(at(65), b);
    return w.onTick(at(185), c);
  }

  test('barely falls in a minute and still near peak at 3 min fires', () {
    expect(run(watch(), 168, 165), isTrue);
  });

  test('a normal recovery does not fire', () {
    expect(run(watch(), 150, 120), isFalse);
  });

  test('fell in the first minute but climbed back is not a stall', () {
    expect(run(watch(), 150, 160), isFalse);
  });

  test('slow first minute but well under peak at 3 min does not fire', () {
    expect(run(watch(atStop: 140), 135, 120), isFalse);
  });

  test('a missing reading at a checkpoint judges nothing', () {
    expect(run(watch(atStop: null), 168, 165), isFalse);
    expect(run(watch(), null, 165), isFalse);
    final w = watch();
    w.onTick(at(65), 168);
    expect(w.onTick(at(185), null), isFalse);
    expect(w.done, isFalse);
    expect(w.onTick(at(211), 165), isFalse);
    expect(w.done, isTrue);
  });

  test('a late reading never stands in for a missed checkpoint', () {
    final w = watch();
    expect(w.onTick(at(120), 168), isFalse); // between windows
    expect(w.onTick(at(185), 165), isFalse); // no minute reading
    final late = watch();
    late.onTick(at(65), 168);
    expect(late.onTick(at(400), 165), isFalse);
    expect(late.done, isTrue);
  });

  test('an easy session never judged', () {
    expect(run(watch(peak: 110, atStop: 108), 105, 104), isFalse);
  });

  test('fires once and then is done', () {
    final w = watch();
    expect(run(w, 168, 165), isTrue);
    expect(w.done, isTrue);
    expect(w.onTick(at(190), 165), isFalse);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/warmup_watch.dart';

void main() {
  final t0 = DateTime(2026, 3, 1, 9);
  DateTime at(int s) => t0.add(Duration(seconds: s));

  WarmupSpikeWatch watch() => WarmupSpikeWatch(startedAt: t0);

  test('rest to zone 4 held 5 s inside the window fires once', () {
    final w = watch();
    expect(w.onTick(at(0), hr: 70, zone4Lower: 150, restingHr: 60), isFalse);
    expect(w.onTick(at(60), hr: 155, zone4Lower: 150, restingHr: 60), isFalse);
    expect(w.onTick(at(64), hr: 158, zone4Lower: 150, restingHr: 60), isFalse);
    expect(w.onTick(at(65), hr: 158, zone4Lower: 150, restingHr: 60), isTrue);
    expect(w.onTick(at(66), hr: 160, zone4Lower: 150, restingHr: 60), isFalse);
  });

  test('a dip below zone 4 restarts the hold', () {
    final w = watch();
    w.onTick(at(0), hr: 70, zone4Lower: 150, restingHr: 60);
    w.onTick(at(60), hr: 155, zone4Lower: 150, restingHr: 60);
    w.onTick(at(63), hr: 120, zone4Lower: 150, restingHr: 60);
    expect(w.onTick(at(66), hr: 155, zone4Lower: 150, restingHr: 60), isFalse);
    expect(w.onTick(at(71), hr: 155, zone4Lower: 150, restingHr: 60), isTrue);
  });

  test('a session that started warm never fires', () {
    final w = watch();
    expect(w.onTick(at(0), hr: 120, zone4Lower: 150, restingHr: 60), isFalse);
    expect(w.onTick(at(30), hr: 160, zone4Lower: 150, restingHr: 60), isFalse);
    expect(w.onTick(at(40), hr: 160, zone4Lower: 150, restingHr: 60), isFalse);
  });

  test('a jump after the window is a normal hard effort', () {
    final w = watch();
    w.onTick(at(0), hr: 70, zone4Lower: 150, restingHr: 60);
    expect(w.onTick(at(200), hr: 160, zone4Lower: 150, restingHr: 60), isFalse);
    expect(w.onTick(at(210), hr: 160, zone4Lower: 150, restingHr: 60), isFalse);
  });

  test('no zone edge or no heart rate judges nothing', () {
    final w = watch();
    expect(w.onTick(at(0), hr: 70, zone4Lower: null), isFalse);
    expect(w.onTick(at(1), hr: null, zone4Lower: 150), isFalse);
    expect(w.onTick(at(2), hr: 0, zone4Lower: 150), isFalse);
  });

  test('without a resting HR, rest means 40 under zone 4', () {
    final w = watch();
    w.onTick(at(0), hr: 100, zone4Lower: 150);
    w.onTick(at(30), hr: 155, zone4Lower: 150);
    expect(w.onTick(at(36), hr: 155, zone4Lower: 150), isTrue);
    final warm = watch();
    warm.onTick(at(0), hr: 125, zone4Lower: 150);
    warm.onTick(at(30), hr: 155, zone4Lower: 150);
    expect(warm.onTick(at(36), hr: 155, zone4Lower: 150), isFalse);
  });
}

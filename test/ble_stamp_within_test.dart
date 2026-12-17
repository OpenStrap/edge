import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';

void main() {
  final t0 = DateTime.utc(2026, 1, 1, 12);
  const w = Duration(seconds: 60);

  test('recent stamp is within window', () {
    expect(BleEngine.stampWithin(t0, t0.add(const Duration(seconds: 30)), w),
        isTrue);
  });
  test('old or missing stamp is due', () {
    expect(BleEngine.stampWithin(t0, t0.add(const Duration(seconds: 60)), w),
        isFalse);
    expect(BleEngine.stampWithin(null, t0, w), isFalse);
  });
  test('clock stepped back counts as due', () {
    expect(BleEngine.stampWithin(t0, t0.subtract(const Duration(hours: 1)), w),
        isFalse);
  });
}

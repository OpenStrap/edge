import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/substrate.dart';

Substrate _sub(int n, {int hr = 70}) => Substrate(
      tsSec: [for (var i = 0; i < n; i++) 1000 + i * 60],
      hr: List.filled(n, hr),
      rrTsMs: const [],
      rrMs: const [],
      ax: List.filled(n, 0.0),
      ay: List.filled(n, 0.0),
      az: List.filled(n, 0.0),
      spo2Red: const [],
      spo2Ir: const [],
      skinTemp: const [],
      skinContact: const [],
    );

void main() {
  test('workout detection only counts as run with a resting hr', () {
    expect(
        DerivationEngine.workoutDetectionRanForTest(s: _sub(100), rhr: null),
        isFalse);
    expect(DerivationEngine.workoutDetectionRanForTest(s: _sub(10), rhr: 55),
        isFalse);
    expect(
        DerivationEngine.workoutDetectionRanForTest(
            s: _sub(100, hr: 0), rhr: 55),
        isFalse);
    expect(DerivationEngine.workoutDetectionRanForTest(s: _sub(100), rhr: 55),
        isTrue);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/app_state.dart';

void main() {
  test('live gauge prices on the median of prior nights, not the newest', () {
    final nights = <double>[50, 50, 51, 49, 50, 50, 55];
    expect(steadyLiveRhr(nights, 55), 50);
  });
  test('under three prior nights falls back to the newest', () {
    expect(steadyLiveRhr(<double>[50, 55], 55), 55);
  });
}

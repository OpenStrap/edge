import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/battery_forecast.dart';

void main() {
  test('selectKth matches a full sort, median included', () {
    final rng = math.Random(7);
    for (var t = 0; t < 500; t++) {
      final n = 1 + rng.nextInt(90);
      final a = Float64List(n);
      for (var i = 0; i < n; i++) {
        a[i] = (rng.nextInt(40) - 10) / (1 + rng.nextInt(5));
      }
      final sorted = a.toList()..sort();
      final mid = n ~/ 2;
      final hi = BatteryForecaster.selectKth(a, n, mid);
      expect(hi, sorted[mid]);
      if (n.isEven) {
        var lo = double.negativeInfinity;
        for (var i = 0; i < mid; i++) {
          if (a[i] > lo) lo = a[i];
        }
        expect(lo, sorted[mid - 1]);
      }
    }
  });
}

import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/hr_max.dart';

void main() {
  test('smoothedMaxHrAt/MinHrAt match a sort-based median', () {
    final rnd = Random(7);
    for (var n = 0; n < 200; n++) {
      final hr = [for (var i = 0; i < 60; i++) 50 + rnd.nextInt(8)];
      for (final wantMax in [true, false]) {
        final got = wantMax ? smoothedMaxHrAt(hr) : smoothedMinHrAt(hr);
        int? best;
        var bi = 0;
        for (var c = 2; c < hr.length - 2; c++) {
          final m = (hr.sublist(c - 2, c + 3)..sort())[2];
          if (best == null || (wantMax ? m > best : m < best)) {
            best = m;
            bi = c;
          }
        }
        expect(got, (best!, bi));
      }
    }
  });
}

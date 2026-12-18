import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;

// the removed private helpers, kept as the oracle
double? _mean(List<double> xs) {
  if (xs.isEmpty) return null;
  var s = 0.0;
  for (final x in xs) {
    s += x;
  }
  return s / xs.length;
}

double? _stddev(List<double> xs) {
  if (xs.length < 2) return null;
  final m = _mean(xs)!;
  var s = 0.0;
  for (final x in xs) {
    s += (x - m) * (x - m);
  }
  return math.sqrt(s / (xs.length - 1));
}

bool _same(double? a, double? b) =>
    a == null ? b == null : b != null && (a.isNaN ? b.isNaN : a == b);

void main() {
  test('ana.mean/stddev match the old private copies', () {
    final cases = <List<double>>[
      [],
      [1],
      [-2.5],
      [1, 2],
      [double.nan, 1],
      [double.infinity, 1, 2],
      [double.infinity, double.negativeInfinity],
      [-1, -2, -3, -4],
      [1e308, 1e308, -1e308],
      [5e-324, 1e-320, 0],
    ];
    final r = math.Random(7);
    for (var i = 0; i < 400; i++) {
      cases.add([
        for (var j = 0; j < r.nextInt(300); j++)
          (r.nextDouble() - 0.5) * math.pow(10, r.nextInt(8)),
      ]);
    }
    for (final c in cases) {
      expect(_same(ana.mean(c), _mean(c)), isTrue, reason: '$c');
      expect(_same(ana.stddev(c), _stddev(c)), isTrue, reason: '$c');
    }
  });
}

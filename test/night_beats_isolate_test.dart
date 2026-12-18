import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/compute/substrate.dart' show monotonizeBeatAxis;
import 'package:openstrap_edge/data/local_repository_impl.dart'
    show nightBeatsCompute;

void main() {
  // old inline implementation, kept as the oracle
  ({List<double> nn, double cleanFraction}) oracle(
      List<double> ts, List<double> rr) {
    monotonizeBeatAxis(ts);
    final c = ana.correctRr(rr, rrTsMs: ts);
    return (nn: c.nn, cleanFraction: c.cleanFraction);
  }

  void same(List<double> ts, List<double> rr) {
    final a = oracle([...ts], [...rr]);
    final b = nightBeatsCompute([...ts], [...rr]);
    expect(b.nn, a.nn);
    expect(b.cleanFraction.isNaN ? -1 : b.cleanFraction,
        a.cleanFraction.isNaN ? -1 : a.cleanFraction);
  }

  test('edge cases match', () {
    same([], []);
    same([1000], [800]);
    same([1000, 1800], [800, 800]);
    same([1000, 900, 2000], [800, 800, 800]);
    same([1000, 1800, 2600], [800, 5000, 800]);
  });

  test('seeded random matches, and survives an isolate hop', () async {
    final r = math.Random(7);
    for (var k = 0; k < 200; k++) {
      final n = 2 + r.nextInt(300);
      var t = 1e6;
      final ts = <double>[], rr = <double>[];
      for (var i = 0; i < n; i++) {
        final v = 400 + r.nextDouble() * 900 + (r.nextInt(30) == 0 ? 600 : 0);
        t += v + (r.nextInt(50) == 0 ? -2000 : 0);
        ts.add(t);
        rr.add(v);
      }
      same(ts, rr);
    }
    final ts = [for (var i = 0; i < 2000; i++) 1e6 + i * 800.0];
    final rr = [for (var i = 0; i < 2000; i++) 800.0 + (i % 7) * 3];
    final viaIso = await Isolate.run(() => nightBeatsCompute([...ts], [...rr]));
    expect(viaIso.nn, oracle([...ts], [...rr]).nn);
  });
}

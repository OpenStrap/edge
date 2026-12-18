// The 60 s cadence gate in rollingHrvTimeline moved ahead of the O(window)
// ssd loop; this pins it against the old order (gate after the sum).

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';

List<Map<String, num>> _old(List<double> nn, List<double> nnTimes, double? originMs) {
  if (nn.length < 10 || nnTimes.length != nn.length || originMs == null) {
    return const [];
  }
  const winMs = 300000.0;
  final out = <Map<String, num>>[];
  var lo = 0;
  for (var i = 0; i < nn.length; i++) {
    while (nnTimes[i] - nnTimes[lo] > winMs) {
      lo++;
    }
    if (nnTimes[i] - nnTimes[0] < winMs) continue;
    if (i - lo >= 10) {
      var ssd = 0.0;
      var pairs = 0;
      for (var k = lo + 1; k <= i; k++) {
        if (nnTimes[k] - nnTimes[k - 1] > nn[k] + 0.5) continue;
        final diff = nn[k] - nn[k - 1];
        ssd += diff * diff;
        pairs++;
      }
      if (pairs < 10) continue;
      final rmssd = math.sqrt(ssd / pairs);
      final tSec = ((originMs + nnTimes[i]) / 1000).round();
      if (out.isEmpty || tSec - out.last['t']! > 60) {
        out.add({'t': tSec, 'v': (rmssd * 10).round() / 10});
      }
    }
  }
  return out;
}

void main() {
  test('matches the old order on edge cases', () {
    expect(rollingHrvTimeline([], [], 1e12), isEmpty);
    expect(rollingHrvTimeline([800], [800], 1e12), isEmpty);
    expect(rollingHrvTimeline(List.filled(20, 800.0), List.generate(20, (i) => 800.0 * i), null), isEmpty);
    expect(rollingHrvTimeline(List.filled(20, 800.0), [1.0], 1e12), isEmpty);
  });

  test('matches the old order on seeded random inputs, with gaps', () {
    final rnd = math.Random(7);
    for (var n = 0; n < 200; n++) {
      final len = 200 + rnd.nextInt(1500);
      final nn = <double>[];
      final ts = <double>[];
      var t = 0.0;
      for (var i = 0; i < len; i++) {
        final rr = 500 + rnd.nextDouble() * 900;
        t += rr + (rnd.nextInt(40) == 0 ? rnd.nextDouble() * 20000 : 0);
        nn.add(rr);
        ts.add(t);
      }
      final origin = 1.78e12 + rnd.nextInt(100000);
      final a = rollingHrvTimeline(nn, ts, origin);
      final b = _old(nn, ts, origin);
      expect(a.length, b.length);
      for (var i = 0; i < a.length; i++) {
        expect(a[i]['t'], b[i]['t']);
        expect(a[i]['v'], b[i]['v']);
      }
    }
  });
}

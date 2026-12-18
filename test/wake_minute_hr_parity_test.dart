import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/compute/inputs/garmin_inputs.dart'
    show kHrCadenceSec, kOneHzRunGapSec;
import 'package:openstrap_edge/compute/onehz_pipeline.dart';

// The engine's old hand-written copy, kept as the oracle.
({List<int> keys, List<double> hr}) _old(
  List<int> tsSec,
  List<int> hrs,
  String? family,
  int onset,
  int offset,
  int tonight,
) {
  bool asleep(int t) =>
      (offset > onset && t >= onset && t < offset) ||
      (tonight > 0 && t >= tonight);
  double? meanWake(List<double> xs) {
    if (xs.isEmpty) return null;
    var s = 0.0;
    for (final x in xs) {
      s += x;
    }
    return s / xs.length;
  }

  final span = (ana.calibrationFor(kHrCadenceSec, family) ?? 60) ~/ 60;
  final n = math.min(hrs.length, tsSec.length);
  final buckets = <int, List<double>>{};
  for (var i = 0; i < n; i++) {
    if (hrs[i] <= 0) continue;
    final t = tsSec[i];
    if (asleep(t)) continue;
    (buckets[t ~/ 60] ??= []).add(hrs[i].toDouble());
    if (i > 0 && t - tsSec[i - 1] <= kOneHzRunGapSec) continue;
    final next = i + 1 < n ? tsSec[i + 1] : t + 60 * span;
    if (next - t < 60) continue;
    for (var k = 1; k < span && t + 60 * k < next && !asleep(t + 60 * k); k++) {
      (buckets[t ~/ 60 + k] ??= []).add(hrs[i].toDouble());
    }
  }
  final keys = buckets.keys.toList()..sort();
  return (keys: keys, hr: [for (final k in keys) meanWake(buckets[k]!)!]);
}

void _same(List<int> ts, List<int> hr, String? fam, int on, int off, int tn) {
  final a = _old(ts, hr, fam, on, off, tn);
  final b = wakeMinuteHr(ts, hr, fam, on, off, tn);
  expect(b.keys, a.keys);
  expect(b.hr, a.hr); // bit-identical doubles
}

void main() {
  const fams = <String?>[null, 'gen4', 'garmin', 'ultrahuman', 'oura'];

  test('edge cases', () {
    for (final f in fams) {
      _same([], [], f, 0, 0, 0);
      _same([1000], [60], f, 0, 0, 0);
      _same([1000], [0], f, 0, 0, 0);
      _same([1000], [-5], f, 0, 0, 0);
      _same([1000, 1001, 1002], [60, 61], f, 0, 0, 0); // length mismatch
      _same([1000, 1200, 1500], [60, 70, 80], f, 1100, 1300, 0);
      _same([1000, 1200, 1500], [60, 70, 80], f, 1300, 1100, 0); // inverted
      _same([1000, 1200, 1500], [60, 70, 80], f, 1000, 1200, 1500); // edges
      _same([0, 60, 600], [60, 70, 80], f, 0, 0, 0);
    }
  });

  test('seeded random days', () {
    final r = math.Random(42);
    for (var c = 0; c < 400; c++) {
      final n = r.nextInt(300);
      var t = 1700000000 + r.nextInt(86400);
      final ts = <int>[];
      final hr = <int>[];
      for (var i = 0; i < n; i++) {
        t += switch (r.nextInt(4)) { 0 => 1, 1 => 2, 2 => 60, _ => 120 + r.nextInt(900) };
        ts.add(t);
        hr.add(r.nextInt(5) == 0 ? 0 : 40 + r.nextInt(120));
      }
      if (r.nextInt(6) == 0 && hr.isNotEmpty) hr.removeLast();
      final lo = ts.isEmpty ? 0 : ts.first;
      final on = lo + r.nextInt(8000);
      final off = on + r.nextInt(12000) - 2000;
      final tn = r.nextBool() ? 0 : lo + r.nextInt(20000);
      _same(ts, hr, fams[r.nextInt(fams.length)], on, off, tn);
    }
  });
}

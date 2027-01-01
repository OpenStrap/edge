import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/compute/strain_duration.dart';

const bounds = <double>[80, 90, 110, 130, 160];

Map<String, dynamic>? snapshot(List<double> hr, ana.Sex sex) =>
    strainBasis(observed: hr, restingHr: 50, maxHr: 200, quietHrr: .2,
        sex: sex, lower: bounds, asOf: 100, settled: true);

StrainBasis basis(List<double> hr, ana.Sex sex, {double? floor}) {
  final raw = jsonDecode(jsonEncode(snapshot(hr, sex)));
  final net = ana.netTrimpAboveQuiet(hr, restingHr: 50, maxHr: 200,
      quietHrr: .2, sex: sex)!.net;
  return StrainBasis.read(raw, net, floor ?? ana.strainFromNetTrimp(net))!;
}

void main() {
  test('first crossing matches the full production curve including living debt', () {
    for (final sex in [ana.Sex.female, ana.Sex.male]) {
      for (final hr in [
        <double>[60, 65, 70, 150],
        <double>[105, 109, 110, 180],
        List<double>.filled(180, 55),
      ]) {
        final b = basis(hr, sex);
        for (final goal in [0.0, 1.0, 4.5, 12.0, 21.0]) {
          final rows = b.options(goal, 120);
          expect(rows.map((r) => r.bpm), [100, 120, 145]);
          for (final r in rows) {
            final curve = ana.strainCurveFromSeries(
              [...hr, ...List<double>.filled(120, r.bpm.toDouble())],
              restingHr: 50, maxHr: 200, quietHrr: .2, sex: sex,
            )!;
            final first = curve.indexWhere((v) => v >= goal, hr.length - 1);
            expect(r.minutes, first < 0 ? null : first - hr.length + 1);
          }
        }
      }
    }
  });

  test('session floor counts once and never becomes additional HR load', () {
    final hr = <double>[80];
    final b = basis(hr, ana.Sex.male, floor: 10);
    expect(b.options(10, 0).every((r) => r.minutes == 0), isTrue);
    expect(b.options(11, 0).every((r) => r.minutes == null), isTrue);
    final plain = basis(hr, ana.Sex.male);
    expect(b.options(11, 600), plain.options(11, 600));
  });

  test('reject missing samples, stale aggregates and invalid goals', () {
    expect(snapshot([], ana.Sex.male), isNull);
    final raw = snapshot([80], ana.Sex.male);
    expect(StrainBasis.read(raw, null, 0), isNull);
    expect(StrainBasis.read(raw, 40, 0), isNull);
    final b = basis([80], ana.Sex.male);
    expect(b.options(double.nan, 10), isEmpty);
    expect(b.options(22, 10), isEmpty);
  });

  test('no added load is distinct from running out of time', () {
    final raw = strainBasis(observed: [80], restingHr: 50, maxHr: 200,
        quietHrr: .2, sex: ana.Sex.male, lower: [50, 60, 70, 110, 150],
        asOf: 100, settled: false);
    final b = StrainBasis.read(raw, 0, 0)!;
    expect(b.settled, isFalse);
    final rows = b.options(21, 1);
    expect(rows.first.canRise, isFalse);
    expect(rows.last.canRise, isTrue);
    expect(rows.every((r) => r.minutes == null), isTrue);
  });
}

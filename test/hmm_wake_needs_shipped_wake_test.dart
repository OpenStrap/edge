import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';

// 2 h night, still wrist. Minutes 0-60: HR 55 with good RMSSD (the baseline).
// Minutes 60-100: HR 80 and flat RR (a still sleeper with a raised heart rate).
// Minutes 100-120: back to HR 55.
Map<String, dynamic> _night(List<String> shipped) {
  const t = 1577923200, n = 7200;
  bool high(int i) => i >= 3600 && i < 6000;
  return DayBundleInput(
    date: '2020-01-02',
    dayTsSec: const [], dayHr: const [], dayRrTsMs: const [], dayRrMs: const [],
    sleepTsSec: [for (var i = 0; i < n; i++) t + i],
    sleepHr: [for (var i = 0; i < n; i++) high(i) ? 80 : 55],
    sleepRrTsMs: [for (var i = 0; i < n; i++) (t + i) * 1000.0],
    sleepRrMs: [
      for (var i = 0; i < n; i++)
        high(i) ? 750 + 3 * math.sin(i * 0.8) : 1090 + 60 * math.sin(i * 0.8)
    ],
    sleepSkinTemp: const [],
    sleepEnmo: List.filled(n, 0.005),
    sleepJson: {
      'tst_sec': n, 'nrem_sec': n, 'light_sec': n, 'deep_sec': 0, 'rem_sec': 0,
      'wake_sec': 0, 'waso_sec': 0, 'efficiency_pct': 100.0,
    },
    hypnoStages: shipped,
    sleepOnsetSec: t,
    sleepOffsetSec: t + n,
    profile: const {'age_years': 35, 'weight_kg': 75, 'height_cm': 178, 'sex': 'male'},
    dayConfidence: 1,
    dayFlags: const [],
    useHmmStages: true,
  ).toJson();
}

int _wake(Map<String, dynamic> out) {
  final acc = ((out['sleep'] as Map)['accounting'] as Map)['value'] as Map;
  return (acc['wake_sec'] as num).toInt();
}

void main() {
  test('HMM wake is dropped where the shipped stager saw sleep', () {
    final out = deriveDayBundle(_night(List.filled(7200, 'light')));
    expect(_wake(out), 0);
  });

  test('HMM wake survives where the shipped stager also said wake', () {
    final shipped = [
      for (var i = 0; i < 7200; i++) i >= 3600 && i < 6000 ? 'wake' : 'light'
    ];
    expect(_wake(deriveDayBundle(_night(shipped))), greaterThan(0));
  });
}

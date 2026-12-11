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

/// Wake seconds of the stored hypnogram, split at second [lo]..[hi] of the
/// night: (inside, outside).
(int, int) _wakeSplit(Map<String, dynamic> out, int lo, int hi) {
  const t = 1577923200;
  var inside = 0, outside = 0;
  for (final seg in ((out['series'] as Map)['hypnogram'] as List).cast<Map>()) {
    if (seg['stage'] != 'wake') continue;
    final a = (seg['start'] as int) - t, b = (seg['end'] as int) - t;
    final inA = a < lo ? lo : a, inB = b > hi ? hi : b;
    final in_ = inB > inA ? inB - inA : 0;
    inside += in_;
    outside += (b - a) - in_;
  }
  return (inside, outside);
}

void main() {
  test('HMM wake is dropped where the shipped stager saw sleep', () {
    final out = deriveDayBundle(_night(List.filled(7200, 'light')));
    expect((out['sleep'] as Map)['stager_source'], 'hmm', reason: 'the decoder ran');
    expect(_wake(out), 0);
    // the dropped wake is counted on its own, apart from epochs the decoder
    // could not read at all
    final sleep = out['sleep'] as Map;
    expect(sleep['staging_wake_clamped_sec'], greaterThan(0));
  });

  test('HMM wake survives only inside the interval the shipped stager also called wake', () {
    // the high-HR, flat-RR block runs 3600..6000 s and the decoder reads all of
    // it as wake; the shipped stager only agrees for the first 600 s of it
    final shipped = [
      for (var i = 0; i < 7200; i++) i >= 3600 && i < 4200 ? 'wake' : 'light'
    ];
    final out = deriveDayBundle(_night(shipped));
    expect((out['sleep'] as Map)['stager_source'], 'hmm', reason: 'the decoder ran');
    final (inside, outside) = _wakeSplit(out, 3600, 4200);
    expect(inside, greaterThan(0), reason: 'wake both stagers agree on is kept');
    expect(outside, 0, reason: 'the decoder alone cannot add wake after 4200 s');
  });
}

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _t0 = 1577923200, _n = 6 * 3600;

final _labels = [
  for (var i = 0; i < _n; i++)
    i < 600 || (i >= 9000 && i < 9400)
        ? 'wake'
        : i >= 15000 && i < 15100
            ? 'unobserved'
            : 'light'
];

/// A made-up six hours: calm breathing beats first, a wandering heart late in
/// each later cycle.
Map<String, dynamic> _night(
    {bool v2 = true, bool hmm = false, bool beats = true, String? source}) {
  final rnd = math.Random(3);
  final rr = <double>[], rrTs = <double>[];
  final hr = List<int>.filled(_n, 60);
  var t = 0.0, drift = 0.0;
  while (t < _n - 2) {
    final m = t ~/ 60;
    final busy = m > 90 && m % 90 >= 60;
    drift = .97 * drift + (rnd.nextDouble() - .5) * (busy ? 14 : .6);
    final v = (busy ? 900 : 1080) +
        drift * 3 +
        math.sin(2 * math.pi * .22 * t) * (busy ? 8 : 35);
    t += v / 1000;
    rr.add(v);
    rrTs.add((_t0 + t) * 1000);
    hr[t.toInt()] = (60000 / v).round();
  }
  final asleep = _labels.where((l) => l == 'light').length;
  return DayBundleInput(
          date: '2020-01-02',
          dayTsSec: const [],
          dayHr: const [],
          dayRrTsMs: const [],
          dayRrMs: const [],
          sleepTsSec: [for (var i = 0; i < _n; i++) _t0 + i],
          sleepHr: hr,
          sleepRrTsMs: beats ? rrTs : const [],
          sleepRrMs: beats ? rr : const [],
          sleepSkinTemp: const [],
          sleepEnmo: List.filled(_n, .01),
          sleepAccel: [
            for (final g in [.2, .1, .97]) List.filled(_n, g)
          ],
          sleepJson: {
            'tst_sec': asleep,
            'nrem_sec': asleep,
            'light_sec': asleep,
            'deep_sec': 0,
            'rem_sec': 0,
            'wake_sec': 1000,
            'waso_sec': 400,
            'in_bed_sec': _n,
            'unobserved_sec': 100,
            'efficiency_pct': 100.0 * asleep / (_n - 100),
            'sustained_awakenings': 1,
            'longest_sleep_run_sec': 8400,
          },
          hypnoStages: _labels,
          sleepOnsetSec: _t0,
          sleepOffsetSec: _t0 + _n,
          profile: const {
            'age_years': 35,
            'weight_kg': 75,
            'height_cm': 178,
            'sex': 'male'
          },
          dayConfidence: 1,
          dayFlags: const [],
          sleepSource: source ?? 'auto',
          useHmmStages: hmm,
          useStagesV2: v2)
      .toJson();
}

Map _sleep(Map<String, dynamic> input) => deriveDayBundle(input)['sleep'] as Map;
Map _acc(Map sleep) => (sleep['accounting'] as Map)['value'] as Map;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('off, the night is stored exactly as before', () {
    final off = _night(v2: false);
    expect(off.containsKey('use_stages_v2'), isFalse);
    final stored = jsonEncode(_sleep(off));
    expect(stored.contains('staging_method'), isFalse);
    expect(stored.contains('stager_source'), isFalse);
  });

  test('on, only the split inside sleep changes', () {
    final off = _acc(_sleep(_night(v2: false)));
    final sleep = _sleep(_night());
    final on = _acc(sleep);
    expect(sleep['staging_method'], 'v2');
    expect(sleep['staging_effective_method'], 'v2');
    expect(sleep['stager_source'], 'v2');
    for (final k in const [
      'tst_sec', 'waso_sec', 'wake_sec', 'in_bed_sec', 'unobserved_sec',
      'efficiency_pct',
    ]) {
      expect(on[k], off[k], reason: k);
    }
    expect(on['rem_sec'], greaterThan(0));
    expect(on['light_sec'] + on['deep_sec'] + on['rem_sec'], on['tst_sec']);
  });

  test('a night with too few beats keeps its stages and says so', () {
    final sleep = _sleep(_night(beats: false));
    expect(sleep['staging_method'], 'v2');
    expect(sleep['staging_effective_method'], 'cardio');
    expect(sleep['staging_fallback'], 'v2_unavailable');
    expect(_acc(sleep), _acc(_sleep(_night(v2: false, beats: false))));
  });

  test("a device's own stages are left alone", () {
    expect(_sleep(_night(source: 'vendor_staged')).containsKey('staging_method'),
        isFalse);
  });

  test('with both switches set the newer one is used', () {
    expect(_sleep(_night(hmm: true))['staging_effective_method'], 'v2');
  });

  test('turning one sleep switch on turns the other off', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    expect(app.sleepStagesV2Enabled, isFalse);
    expect(await app.setSleepHmmStages(true), isTrue);
    expect(await app.setSleepStagesV2(true), isTrue);
    expect(app.sleepHmmStagesEnabled, isFalse);
    expect(prefs.getBool(kSleepHmmStagesPref), isFalse);
    expect(prefs.getBool(kSleepStagesV2Pref), isTrue);
    expect(await app.setSleepHmmStages(true), isTrue);
    expect(app.sleepStagesV2Enabled, isFalse);
    expect(prefs.getBool(kSleepStagesV2Pref), isFalse);
  });
}

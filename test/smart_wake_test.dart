// Smart Wake Window's light-sleep proxy — pure, no DB, no BLE. Builds fake
// SmartWakeSample windows directly rather than going through decoded_onehz
// rows, since the heuristic itself (state/smart_wake.dart) takes samples, not
// rows — the DB read is a separate, thin, untested-here mapping
// (LocalDb.onehzHrAccelBetween + SmartWakeSample.fromRow).

import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/state/smart_wake.dart';

List<SmartWakeSample> _still(double hr, int n) =>
    List.generate(n, (_) => SmartWakeSample(hr, 0, 0, 1.0)); // resting, 1g

List<SmartWakeSample> _moving(double hr, int n) =>
    List.generate(n, (i) => SmartWakeSample(hr, 0.5, 0.4, 1.0));

void main() {
  group('likelyLightSleep', () {
    test('too-short baseline → false, never guesses', () {
      expect(
          likelyLightSleep(
              baseline: _still(55, 5), recent: _still(65, 60)),
          isFalse);
    });

    test('too-short recent window → false, never guesses', () {
      expect(
          likelyLightSleep(
              baseline: _still(55, 90), recent: _still(65, 5)),
          isFalse);
    });

    test('HR elevated above baseline with no big movement → light sleep '
        'likely (true)', () {
      final baseline = _still(52, 90); // deep-sleep-ish resting HR
      final recent = _still(58, 60); // +6 bpm, still, no movement
      expect(likelyLightSleep(baseline: baseline, recent: recent), isTrue);
    });

    test('HR flat against baseline (no arousal) → false', () {
      final baseline = _still(52, 90);
      final recent = _still(53, 60); // +1 bpm — under the default threshold
      expect(likelyLightSleep(baseline: baseline, recent: recent), isFalse);
    });

    test('HR elevated BUT with wake-level movement → false (moving, not '
        'lightening sleep)', () {
      final baseline = _still(52, 90);
      final recent = _moving(60, 60); // +8 bpm but actually moving
      expect(likelyLightSleep(baseline: baseline, recent: recent), isFalse);
    });

    test('HR below baseline (deeper, not lighter) → false', () {
      final baseline = _still(60, 90);
      final recent = _still(54, 60);
      expect(likelyLightSleep(baseline: baseline, recent: recent), isFalse);
    });
  });

  test('percentileHrFromCounts matches percentileHr, invalid HR included', () {
    for (final hrs in <List<double>>[
      [for (var i = 0; i < 400; i++) 45.0 + (i * 7) % 31],
      [for (var i = 0; i < 40; i++) i.isEven ? 0.0 : 52.0], // 20 valid
      [for (var i = 0; i < 30; i++) 50.0 + i, 0, 30, 200, 255],
      const [],
    ]) {
      final n = <double, int>{};
      for (final h in hrs) {
        n[h] = (n[h] ?? 0) + 1;
      }
      final counts = [for (final h in n.keys.toList()..sort()) (hr: h, n: n[h]!)];
      final samples = [for (final h in hrs) SmartWakeSample(h, 0, 0, 1)];
      for (final p in [0.10, 0.5, 0.99]) {
        expect(percentileHrFromCounts(counts, p), percentileHr(samples, p));
      }
    }
  });

  test('smartWakeRuledOut only stops what likelyLightSleep would refuse', () {
    final now = DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000);
    final baseline = _still(52, 90);
    for (final n in [0, 29, 30, 60, 200]) {
      for (final hr in [50.0, 55.9, 56.0, 60.0]) {
        final recent = _still(hr, n);
        final out = smartWakeRuledOut(
            recent: recent, baselineHr: 52, arousalBpm: 4, now: now);
        expect(out, n < 30 || hr < 56, reason: '$n samples at $hr');
        if (out) {
          expect(
              likelyLightSleep(
                  baseline: baseline,
                  recent: recent,
                  baselineHrOverride: 52,
                  now: now),
              isFalse);
        }
      }
    }
    expect(
        smartWakeRuledOut(
            recent: _still(50, 60), baselineHr: null, arousalBpm: 4, now: now),
        isFalse);
  });
}

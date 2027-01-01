// A sleeping heart in the low 40s: breathing sits near half the beat rate, so
// the beats alone read as jitter and the night had no HRV. The wrist's motion
// has to reach the RMSSD gate, across the isolate's JSON seam, for the night
// to publish (OS-03755Y, OS-F3C4WZ).
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';

const _onset = 1796100000, _dur = 6 * 3600;

DayBundleInput _night({required bool motion}) {
  final r = math.Random(1);
  double gauss() =>
      math.sqrt(-2 * math.log(1 - r.nextDouble())) *
      math.cos(2 * math.pi * r.nextDouble());
  final phase = List<double>.filled(_dur + 10, 0);
  var rate = 18.5;
  for (var s = 1; s < phase.length; s++) {
    rate += (18.5 - rate) * 0.02 + gauss() * 0.35;
    phase[s] = phase[s - 1] + 2 * math.pi * rate / 60;
  }
  final rr = <double>[], ts = <double>[];
  var t = 0.0, slow = 0.0;
  while (true) {
    final i = t.floor();
    final p = phase[i] + (phase[i + 1] - phase[i]) * (t - i);
    slow = slow * 0.8 + gauss() * 30;
    final v = 1430 + 90 * math.sin(p) + gauss() * 25 + slow;
    t += v / 1000;
    if (t >= _dur) break;
    rr.add(v);
    ts.add((_onset + t) * 1000);
  }
  final sec = [for (var s = 0; s < _dur; s++) _onset + s];
  final hr = List.filled(_dur, 42);
  return DayBundleInput(
    date: '2026-12-01',
    dayTsSec: sec,
    dayHr: hr,
    sleepTsSec: sec,
    sleepHr: hr,
    sleepRrTsMs: ts,
    sleepRrMs: rr,
    sleepSkinTemp: const [],
    sleepAccel: motion
        ? [
            [for (final _ in sec) 0.1 + gauss() * 0.001],
            [
              for (var s = 0; s < _dur; s++)
                0.2 + 0.004 * math.sin(phase[s]) + gauss() * 0.001
            ],
            [for (final _ in sec) 0.97 + gauss() * 0.001],
          ]
        : const [],
    sleepJson: const {'tst_sec': _dur, 'in_bed_sec': _dur, 'confidence': 0.6},
    hypnoStages: List.filled(_dur, 'light'),
    sleepOnsetSec: _onset,
    sleepOffsetSec: _onset + _dur,
    profile: const {},
    deviceFamily: 'gen4',
  );
}

Map _hrv(DayBundleInput d) =>
    (deriveDayBundle(d.toJson())['clinical']
        as Map)['rmssd_sleep_session'] as Map;

void main() {
  test('a low-HR night is refused on beats alone', () {
    expect(_hrv(_night(motion: false))['note'], startsWith('rmssd_refused:'));
  });

  test('the same night publishes when the wrist shows the breathing', () {
    final m = _hrv(_night(motion: true));
    expect(m['value'], inInclusiveRange(115, 150), reason: '${m['note']}');
    expect(m['confidence'], 0.3);
  });
}

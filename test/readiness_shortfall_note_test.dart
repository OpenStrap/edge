// readinessInputShortfallNote translates the composite's `need_inputs:`
// refusal (at least one input usable, but too few of them / too little
// combined weight — readiness_composite.dart) into a genuine, human reason
// instead of the raw machine note.
//
// Before this existed, readiness_detail.dart's absence card had no translator
// for this convention (only `need_baseline:` was handled), so it fell through
// to rendering the raw note verbatim — a string like
// "need_inputs:have=1,need=2,weight=0.4,need_weight=0.5 — renormalising this
// few would hand the whole score to one input. Refused: temp:
// unsettled_skin_temp:settled=0.666717,need=0.8." shown directly to the user.
// Reported live: 15 nights worn, HRV crossed the 14-night baseline floor but
// RHR (11 nights) and breathing rate (13 nights) had not yet, and skin temp's
// settled fraction (66.7%) was short of the 80% floor — readiness correctly
// refused to score, but the screen could not say why in words.
//
// Deliberately names no input: the per-input "X of Y nights" rows this
// sentence sits above already say which one, by name, with its own count
// (readiness_detail.dart's absence card) — this is only the overall answer,
// so a user report that it said the same thing twice on one screen doesn't
// happen again.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';

Map<String, dynamic> _diag({
  int hrv = readinessCompositeMinBaseline,
  int rhr = readinessCompositeMinBaseline,
  int resp = readinessCompositeMinBaseline,
  int temp = readinessCompositeMinBaseline,
  double? tempSettledFrac,
  String note = 'need_inputs:have=1,need=2,weight=0.4,need_weight=0.5',
}) =>
    {
      'hrv': {'value': true, 'baseline_n': hrv},
      'rhr': {'value': true, 'baseline_n': rhr},
      'resp': {'value': true, 'baseline_n': resp},
      'temp': {
        'value': true,
        'baseline_n': temp,
        'settled_frac': tempSettledFrac,
      },
      'note': note,
    };

void main() {
  test('null diag: null, same as every other unrecognised case', () {
    expect(readinessInputShortfallNote(null), isNull);
  });

  test('everything clears its floor: nothing to explain', () {
    expect(
      readinessInputShortfallNote(_diag(tempSettledFrac: 0.95)),
      isNull,
    );
  });

  test('counts the second-closest input, not the slowest one', () {
    // Two inputs past 14 nights is enough to score, so the slowest one is
    // never the bottleneck: HRV 10, RHR 12, resp 5 scores in 4 nights.
    final note = readinessInputShortfallNote(
      _diag(hrv: 10, rhr: 12, resp: 5, temp: 0, tempSettledFrac: 0.95),
    );
    expect(note, 'Needs 4 more nights before readiness can score.');
  });

  test('an input not measured today is not counted', () {
    final diag =
        _diag(hrv: 10, rhr: 12, resp: 0, temp: 0, tempSettledFrac: 0.95);
    (diag['resp'] as Map)['value'] = false;
    expect(readinessInputShortfallNote(diag),
        'Needs 4 more nights before readiness can score.');
  });

  test('resting HR and skin temperature are enough to score (OS-03755Y)', () {
    // 18 nights worn, HRV refused most nights. The old count skipped skin
    // temperature: 9 more nights on the 29th, no reason at all on the 30th.
    // Both inputs reached 14 nights on the 31st.
    final d29 = _diag(hrv: 5, rhr: 18, resp: 2, temp: 12, tempSettledFrac: 1);
    (d29['resp'] as Map)['value'] = false;
    expect(readinessInputShortfallNote(d29),
        'Needs 2 more nights before readiness can score.');

    final d30 = _diag(hrv: 6, rhr: 19, resp: 2, temp: 13, tempSettledFrac: 1);
    (d30['hrv'] as Map)['value'] = false;
    (d30['resp'] as Map)['value'] = false;
    expect(readinessInputShortfallNote(d30),
        'Needs 1 more night before readiness can score.');
  });

  test('breathing rate and skin temperature alone are never enough', () {
    final diag = _diag(resp: 5, temp: 5, tempSettledFrac: 1);
    (diag['hrv'] as Map)['value'] = false;
    (diag['rhr'] as Map)['value'] = false;
    expect(readinessInputShortfallNote(diag), isNull);
  });

  test('a need_baseline note is left to needMessageFromNote', () {
    expect(
      readinessInputShortfallNote(_diag(
          hrv: 12, rhr: 12, resp: 0, note: 'need_baseline:have=12,need=14')),
      isNull,
    );
  });

  test('a z-cap withhold gets no night count', () {
    expect(
      readinessInputShortfallNote(_diag(
          hrv: 30,
          rhr: 30,
          resp: 6,
          tempSettledFrac: 0.9,
          note: 'unstable_baseline:z=9.100,cap=6.0')),
      isNull,
    );
  });

  test('singular night is grammatically correct', () {
    final note = readinessInputShortfallNote(_diag(rhr: 13, resp: 13));
    expect(note, 'Needs 1 more night before readiness can score.');
  });

  test(
      'a baseline shortfall takes precedence over an ALSO-unsettled temp — '
      'no compound sentence, the night count alone is the overall answer',
      () {
    final note = readinessInputShortfallNote(
      _diag(rhr: 11, resp: 11, tempSettledFrac: 0.666717),
    );
    expect(note, 'Needs 3 more nights before readiness can score.');
  });

  test(
      'temp unsettled with every OTHER input already past 14 nights: a '
      'generic quality message, with NO night count (the settled-fraction '
      'gate is a quality threshold, not an elapsed-time one — promising a '
      'day count here would be the exact fabrication this function exists '
      'to avoid)', () {
    final note =
        readinessInputShortfallNote(_diag(tempSettledFrac: 0.666717));
    expect(note, 'Needs more consistently measured nights before readiness '
        'can score.');
    expect(note, isNot(matches(RegExp(r'\d'))),
        reason: 'no fabricated day-count ETA');
  });

  test('a settled-enough temp is not mentioned at all', () {
    expect(
      readinessInputShortfallNote(
          _diag(rhr: 11, resp: 11, temp: 11, tempSettledFrac: 0.95)),
      'Needs 3 more nights before readiness can score.',
    );
  });

  test('a missing baseline_n is treated as zero history, not a crash', () {
    final diag = {
      'hrv': <String, dynamic>{'value': true},
      'rhr': <String, dynamic>{'value': true},
      'resp': {'value': true, 'baseline_n': readinessCompositeMinBaseline},
      'temp': {'value': true, 'baseline_n': readinessCompositeMinBaseline},
      'note': 'need_inputs:have=1,need=2,weight=0.2,need_weight=0.5',
    };
    expect(
      readinessInputShortfallNote(diag),
      'Needs $readinessCompositeMinBaseline more nights before readiness '
      'can score.',
    );
  });

  test(
      'metricName swaps the noun for Home\'s "Recovery" ring without '
      'touching the number — same diagnostic, same count, only the label '
      'differs between the ring and the Readiness detail screen', () {
    final diag = _diag(rhr: 11, resp: 11);
    expect(
      readinessInputShortfallNote(diag),
      'Needs 3 more nights before readiness can score.',
      reason: 'default stays "readiness", matching the detail screen',
    );
    expect(
      readinessInputShortfallNote(diag, metricName: 'recovery'),
      'Needs 3 more nights before recovery can score.',
    );
  });

  test('metricName also swaps the noun in the temp-only, no-count case', () {
    expect(
      readinessInputShortfallNote(
        _diag(tempSettledFrac: 0.666717),
        metricName: 'recovery',
      ),
      'Needs more consistently measured nights before recovery can score.',
    );
  });
}

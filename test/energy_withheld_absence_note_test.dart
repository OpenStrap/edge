// A day billed past the 5x-basal ceiling (motion artifact on a wrist HR) has
// every energy anchor and still no energy. Its absent note must say so rather
// than fall through to the unknown-cause marker.

import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/models/metric.dart' show whyFromNote;
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/substrate.dart';

const int _t0 = 1786699980;

Substrate _artifactDay() {
  const n = 1440 * 60;
  return Substrate(
    tsSec: [for (var i = 0; i < n; i++) _t0 + i],
    hr: List<int>.filled(n, 180),
    rrTsMs: const [],
    rrMs: const [],
    ax: [for (var i = 0; i < n; i++) 0.01 * ((i % 7) - 3)],
    ay: [for (var i = 0; i < n; i++) 0.01 * ((i % 5) - 2)],
    az: List<double>.filled(n, 1.0),
    spo2Red: List<int>.filled(n, 0),
    spo2Ir: List<int>.filled(n, 0),
    skinTemp: List<int>.filled(n, 0),
    skinContact: List<int>.filled(n, 0),
    deviceFamily: 'gen4',
  );
}

void main() {
  test('absent notes render a reason on screen', () {
    expect(whyFromNote(needInputNote('resting_hr_range')), isNotNull);
    expect(whyFromNote(kEnergyCeilingNote), kEnergyCeilingNote);
  });

  test('5x-basal refusal names its reason instead of unknown_cause', () {
    final sub = _artifactDay();
    final scalars = <String, dynamic>{};
    final bundle = <String, dynamic>{};
    DerivationEngine.applyDayActivity(
      bundle: bundle,
      scalars: scalars,
      daySub: sub,
      profile: const Profile(
          ageYears: 34, sex: 'm', weightKg: 75, heightCm: 178),
      sleepOnsetSec: 0,
      sleepOffsetSec: 0,
      dayStartSec: sub.tsSec.first,
      dayCalendarEndSec: sub.tsSec.last + 1,
      dataNowSec: sub.tsSec.last + 1,
      restingHr: 55,
      quietHrrHistory: List.filled(7, 0.20),
    );
    final notes = (bundle['absent_notes'] as Map).cast<String, dynamic>();
    expect(scalars['calories_total'], isNull);
    expect(notes['calories'], kEnergyCeilingNote);
    expect(notes['calories_total'], kEnergyCeilingNote);
  });

  test('a resting HR at or above the ceiling is named, not blamed on noise', () {
    final sub = _artifactDay();
    final scalars = <String, dynamic>{};
    final bundle = <String, dynamic>{};
    DerivationEngine.applyDayActivity(
      bundle: bundle,
      scalars: scalars,
      daySub: sub,
      profile: const Profile(
          ageYears: 34, sex: 'm', weightKg: 75, heightCm: 178),
      sleepOnsetSec: 0,
      sleepOffsetSec: 0,
      dayStartSec: sub.tsSec.first,
      dayCalendarEndSec: sub.tsSec.last + 1,
      dataNowSec: sub.tsSec.last + 1,
      restingHr: 250,
      quietHrrHistory: List.filled(7, 0.20),
    );
    final notes = (bundle['absent_notes'] as Map).cast<String, dynamic>();
    expect(scalars['calories_total'], isNull);
    expect(notes['calories'], needInputNote('resting_hr_range'));
  });

  test('a resting HR of zero is named too', () {
    final sub = _artifactDay();
    final scalars = <String, dynamic>{};
    final bundle = <String, dynamic>{};
    DerivationEngine.applyDayActivity(
      bundle: bundle,
      scalars: scalars,
      daySub: sub,
      profile: const Profile(
          ageYears: 34, sex: 'm', weightKg: 75, heightCm: 178),
      sleepOnsetSec: 0,
      sleepOffsetSec: 0,
      dayStartSec: sub.tsSec.first,
      dayCalendarEndSec: sub.tsSec.last + 1,
      dataNowSec: sub.tsSec.last + 1,
      restingHr: 0,
      quietHrrHistory: List.filled(7, 0.20),
    );
    final notes = (bundle['absent_notes'] as Map).cast<String, dynamic>();
    expect(notes['calories'], needInputNote('resting_hr_range'));
  });

  test('a non-finite resting HR is named too', () {
    final sub = _artifactDay();
    final scalars = <String, dynamic>{};
    final bundle = <String, dynamic>{};
    DerivationEngine.applyDayActivity(
      bundle: bundle,
      scalars: scalars,
      daySub: sub,
      profile: const Profile(
          ageYears: 34, sex: 'm', weightKg: 75, heightCm: 178),
      sleepOnsetSec: 0,
      sleepOffsetSec: 0,
      dayStartSec: sub.tsSec.first,
      dayCalendarEndSec: sub.tsSec.last + 1,
      dataNowSec: sub.tsSec.last + 1,
      restingHr: double.nan,
      quietHrrHistory: List.filled(7, 0.20),
    );
    final notes = (bundle['absent_notes'] as Map).cast<String, dynamic>();
    expect(notes['calories'], needInputNote('resting_hr_range'));
  });

  test('the 1 Hz pipeline names it too', () {
    final sub = _artifactDay();
    final out = deriveDayBundle(DayBundleInput(
      date: '2026-08-15',
      dayTsSec: sub.tsSec,
      dayHr: sub.hr,
      sleepTsSec: const [],
      sleepHr: const [],
      sleepRrTsMs: const [],
      sleepRrMs: const [],
      sleepSkinTemp: const [],
      sleepJson: const {},
      hypnoStages: const [],
      sleepOnsetSec: 0,
      sleepOffsetSec: 0,
      profile: {
        'age': 34,
        'sex': 'm',
        'weight_kg': 75,
        'height_cm': 178,
        'resting_hr': 55,
      },
      deviceFamily: 'gen4',
      quietHrrHistory: List.filled(7, 0.20),
    ).toJson());
    final notes = (out['absent_notes'] as Map).cast<String, dynamic>();
    expect(notes['calories'], kEnergyCeilingNote);
    expect(notes['calories_total'], kEnergyCeilingNote);
  });

  for (final rhr in [0, 250]) {
    test('the 1 Hz pipeline names resting hr $rhr', () {
      final sub = _artifactDay();
      final out = deriveDayBundle(DayBundleInput(
        date: '2026-08-15',
        dayTsSec: sub.tsSec,
        dayHr: sub.hr,
        sleepTsSec: const [],
        sleepHr: const [],
        sleepRrTsMs: const [],
        sleepRrMs: const [],
        sleepSkinTemp: const [],
        sleepJson: const {},
        hypnoStages: const [],
        sleepOnsetSec: 0,
        sleepOffsetSec: 0,
        profile: {
          'age': 34,
          'sex': 'm',
          'weight_kg': 75,
          'height_cm': 178,
          'resting_hr': rhr,
        },
        deviceFamily: 'gen4',
        quietHrrHistory: List.filled(7, 0.20),
      ).toJson());
      final notes = (out['absent_notes'] as Map).cast<String, dynamic>();
      expect(notes['calories'], needInputNote('resting_hr_range'));
    });
  }
}

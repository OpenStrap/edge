// Italian checks the generic locale tests cannot make: built-in activity
// names, counts that agree with their noun, and wording a reviewer flagged.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';

void main() {
  final it = lookupAppLocalizations(const Locale('it'));

  test('italian has every english string', () {
    Map<String, dynamic> arb(String code) =>
        jsonDecode(File('lib/l10n/app_$code.arb').readAsStringSync())
            as Map<String, dynamic>;
    final italian = arb('it');
    final missing = [
      for (final k in arb('en').keys)
        if (!k.startsWith('@') && !italian.containsKey(k)) k,
    ];
    expect(missing, isEmpty);
  });

  test('built-in activities and groups are named in italian, custom ones '
      'pass through', () {
    expect(it.activityCatalogueName('krunning', 'Running'), 'Corsa');
    expect(it.activityCatalogueName('koutdoor', 'Outdoor'), 'All’aperto');
    expect(it.activityCatalogueName('ksoccer', 'Soccer'), 'Calcio');
    expect(it.activityCatalogueName('custom', 'Il mio sport'), 'Il mio sport');
    // Every built-in name has its own Italian branch.
    final untranslated = [
      for (final g in activityLibrary) ...[
        if (catalogueName(it, g.name) == g.name &&
            !_sameInItalian.contains(g.name))
          g.name,
        for (final a in g.items)
          if (catalogueName(it, a.name) == a.name &&
              !_sameInItalian.contains(a.name))
            a.name,
      ],
    ];
    expect(untranslated, isEmpty);
  });

  test('every exercise is named in italian and found by its italian name', () {
    const fallback = '\u0000';
    for (final exercise in exerciseLibrary) {
      final arbKey = 'k${exercise.key.replaceAll(RegExp('[^A-Za-z0-9_]'), '')}';
      // A missing select branch would fall back to the English label.
      expect(
        it.exerciseCatalogueName(arbKey, fallback),
        isNot(fallback),
        reason: exercise.key,
      );
      final italian = exercise.labelFor('it');
      // Named in Italian, not left in English, unless Italian gyms use the
      // English name too.
      if (!_sameExerciseNameInItalian.contains(exercise.key)) {
        expect(italian, isNot(exercise.label), reason: exercise.key);
      }
      expect(exercise.matches(italian, 'it'), isTrue, reason: exercise.key);
      expect(
        exercise.matches(exercise.label, 'it'),
        isTrue,
        reason: exercise.key,
      );
      expect(exercise.labelFor('en'), exercise.label);
    }
    expect(exerciseByKey('bench_press')?.labelFor('it'), 'Panca piana');
    // A wger exercise: Italian comes from the ARB, not from wger.
    expect(
      exerciseByKey(
        'wger:0ecfec6f-5d0f-4e8a-8d37-f6203a8923b8',
      )?.labelFor('it'),
      'Pulley basso',
    );
    expect(exerciseByKey('bench_press')?.labelFor('ru'), 'Жим лёжа');
    // Italian names use ’; a search typed with ' still finds them.
    expect(
      exerciseByKey(
        'wger:b5726562-82ed-451a-89d8-8c8b13c5019a',
      )?.labelFor('it'),
      'Abduzioni dell’anca alla macchina',
    );
    expect(
      exerciseByKey(
        'wger:b5726562-82ed-451a-89d8-8c8b13c5019a',
      )?.matches("dell'anca", 'it'),
      isTrue,
    );
    expect(searchFold('all’hack'), "all'hack");
  });

  test('counts agree with their noun', () {
    expect(it.supplementNeedNights(1), 'Serve ancora 1 notte');
    expect(it.supplementNeedNights(3), 'Servono altre 3 notti');
    expect(it.supplementNeedDays(1), 'Serve ancora 1 giorno di utilizzo');
    expect(it.supplementNeedDays(2), 'Servono altri 2 giorni di utilizzo');
    expect(it.nutritionPartialFootnote(1), startsWith('1 parziale, escluso '));
    expect(it.nutritionPartialFootnote(2), startsWith('2 parziali, esclusi '));
    expect(it.nutritionLoggedNoEnergy(1), startsWith('1 registrato '));
    expect(it.supplementLapsExport('1'), '1 giro');
    expect(it.supplementLapsExport('4'), '4 giri');
  });

  test('the ghost-race buzz is about who leads, not a command', () {
    expect(it.ghostBuzzLabel, 'Vibra quando cambia chi è in vantaggio');
  });
}

/// Activity names that are the same word in Italian.
const _sameInItalian = {
  'Rucking', 'Powerlifting', 'Calisthenics', 'Kettlebell', 'CrossFit', 'HIIT',
  'Circuit training', 'Cricket', 'Tennis', 'Badminton', 'Squash', 'Padel',
  'Hockey', 'Baseball', 'Rugby', 'Golf', 'Bowling', 'Sprint', 'Kayak', 'Surf',
  'Snowboard', 'Skateboard', 'Yoga', 'Pilates', 'Stretching', 'Sauna',
  'Cardio', 'Trail running', 'Mountain bike', 'Nordic walking',
  'Stand up paddle', 'Tai chi',
  // No built-in branch in any locale yet; it falls back to the English name.
  'Pickleball',
};

/// Exercises whose Italian name is the English one, as used in Italian gyms.
const _sameExerciseNameInItalian = {
  'burpee',
  'hollow_hold',
  'l_sit',
  'front_lever',
  'back_lever',
  'planche',
  'calf_raise',
  'crunch',
  'dragon_flag',
  'front_squat',
  'hip_thrust',
  'leg_press',
  'mountain_climber',
  'muscle_up',
  'pistol_squat',
  'plank',
  'russian_twist',
  'shrimp_squat',
  'sit_up',
  'step_up',
  'superman',
  'v_up',
  'wger:99449eae-0eae-44ab-a57f-fc094bbdda13', // Butterfly
  'wger:91c47c8b-6290-4885-8921-df9aa7958c00', // Landmine press
  'wger:9ccd53e0-8392-4e61-91aa-e4e5f4ea339c', // Pullover
};

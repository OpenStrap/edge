// Auto Wake copy must exist in every catalogue with matching placeholders and
// real translations, so a phone in another locale never falls back to English
// on the Alarm screen.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';

const _autoWakeKeys = [
  'autoWakeTitle',
  'autoWakeOffSub',
  'autoWakeSummary',
  'autoWakeEmergencyLabel',
  'autoWakeEmergencyHint',
  'autoWakeChooseTime',
  'autoWakeChooseDays',
  'autoWakeMaxSleepLabel',
  'autoWakeHoursOnly',
  'autoWakeHoursMinutes',
  'autoWakeSleepNeed',
  'autoWakeSleepNeedEstimate',
  'autoWakeSafetyNote',
  'autoWakeCompleteHint',
  'autoWakeEmergencyNote',
  'autoWakeEmergencyPending',
  'autoWakePlannedAsleep',
  'autoWakePlannedWindow',
  'autoWakeGuaranteedBy',
  'autoWakeCollisionTitle',
  'autoWakeCollisionBody',
  'autoWakeCollisionBodyPending',
  'autoWakeSmartWindowRequired',
];

Map<String, dynamic> _arb(String code) =>
    jsonDecode(File('lib/l10n/app_$code.arb').readAsStringSync())
        as Map<String, dynamic>;

Set<String> _placeholders(String value) =>
    RegExp(r'\{(\w+)\}').allMatches(value).map((m) => m[1]!).toSet();

void main() {
  final en = _arb('en');

  test('every locale has each Auto Wake key with english placeholders', () {
    final codes = [
      for (final f in Directory('lib/l10n').listSync())
        if (RegExp(r'app_(\w+)\.arb$').firstMatch(f.path) case final m?)
          if (m[1] != 'en') m[1]!,
    ]..sort();
    expect(
      codes,
      containsAll(['de', 'es', 'fr', 'hi', 'it', 'ru', 'th', 'zh']),
    );

    final problems = <String>[];
    for (final code in codes) {
      final arb = _arb(code);
      for (final key in _autoWakeKeys) {
        final value = arb[key];
        if (value is! String || value.isEmpty) {
          problems.add('$code:$key missing');
          continue;
        }
        final want = _placeholders(en[key] as String);
        final got = _placeholders(value);
        if (want.length != got.length || !want.containsAll(got)) {
          problems.add('$code:$key placeholders $got, expected $want');
        }
      }
    }
    expect(problems, isEmpty);
  });

  test('no locale falls back to English for the Auto Wake sentences', () {
    for (final code in ['es', 'fr', 'hi', 'it', 'pt', 'ru', 'th', 'zh']) {
      final arb = _arb(code);
      for (final key in [
        'autoWakeOffSub',
        'autoWakeSummary',
        'autoWakeSafetyNote',
        'autoWakeCollisionBody',
        'autoWakeCollisionBodyPending',
      ]) {
        expect(arb[key], isNot(en[key]), reason: '$code:$key');
      }
    }
  });

  test('generated getters speak each locale with the placeholders filled', () {
    final enL = lookupAppLocalizations(const Locale('en'));
    final enSafety = enL.autoWakeSafetyNote;
    for (final locale in AppLocalizations.supportedLocales) {
      final code = locale.languageCode;
      final l = lookupAppLocalizations(locale);
      expect(
        l.autoWakeSummary('Weekdays', '10 h', '10:00'),
        contains('10 h'),
        reason: code,
      );
      expect(l.autoWakeHoursMinutes(8, 15), contains('8'), reason: code);
      expect(l.autoWakeHoursOnly(8), contains('8'), reason: code);
      expect(l.autoWakePlannedAsleep('22:00'), contains('22:00'), reason: code);
      expect(
        l.autoWakeCollisionBody('07:30', '10:00', '07:30'),
        contains('10:00'),
        reason: code,
      );
      expect(
        l.autoWakeCollisionBodyPending('07:30', '10:00', '07:30'),
        contains('10:00'),
        reason: code,
      );
      if (code != 'en' && code != 'de') {
        expect(l.autoWakeSafetyNote, isNot(enSafety), reason: code);
        expect(
          l.autoWakeCompleteHint,
          isNot(enL.autoWakeCompleteHint),
          reason: code,
        );
      }
    }
  });
}

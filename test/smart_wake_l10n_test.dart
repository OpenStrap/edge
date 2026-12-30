// Smart Wake's editor/card copy is small but load-bearing: the window chips,
// the one-time explanation and the interval note under the armed alarm. A
// locale missing one of these keys falls back to English on an otherwise
// translated alarm screen; a wrong placeholder set makes ARB generation drop
// the message instead. Both are checked across every catalogue on disk.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';

const _smartWakeKeys = [
  'alarmSmartWakeTitle',
  'alarmSmartWakeOnceOnly',
  'alarmSmartWakeSheetHint',
  'alarmSmartWakeSheetOffHint',
  'alarmSmartWakeRange',
  'alarmSmartWakeWindowNote',
  'alarmSmartWakeRangeOnly',
];

Map<String, dynamic> _arb(String code) =>
    jsonDecode(File('lib/l10n/app_$code.arb').readAsStringSync())
        as Map<String, dynamic>;

Set<String> _placeholders(String value) =>
    RegExp(r'\{(\w+)\}').allMatches(value).map((m) => m[1]!).toSet();

void main() {
  final en = _arb('en');

  test('every locale has each smart wake key with english placeholders', () {
    final codes = [
      for (final f in Directory('lib/l10n').listSync())
        if (RegExp(r'app_(\w+)\.arb$').firstMatch(f.path) case final m?)
          if (m[1] != 'en') m[1]!,
    ]..sort();
    expect(codes, containsAll(['de', 'es', 'fr', 'hi', 'it', 'ru', 'th', 'zh']));

    final problems = <String>[];
    for (final code in codes) {
      final arb = _arb(code);
      for (final key in _smartWakeKeys) {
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

  test('no locale falls back to the english smart wake sentence', () {
    // de/en may keep the English brand name; every other locale speaks its own
    // word for the feature (the same name the shipped alarm tag uses).
    final enTitle = en['alarmSmartWakeTitle'] as String;
    for (final code in ['es', 'fr', 'hi', 'it', 'pt', 'ru', 'th', 'zh']) {
      final arb = _arb(code);
      expect(arb['alarmSmartWakeTitle'], isNot(enTitle), reason: code);
      expect(arb['alarmSmartWakeOnceOnly'], isNot(en['alarmSmartWakeOnceOnly']),
          reason: code);
      expect(arb['alarmSmartWakeWindowNote'],
          isNot(en['alarmSmartWakeWindowNote']),
          reason: code);
    }
  });

  test('the generated getters speak each locale, not english', () {
    // The ARB files can be localized while the generated lookup still hands
    // back the English sentence (a stale gen-l10n, or a key the generator
    // dropped). Read through the same getters the UI calls.
    final enL = lookupAppLocalizations(const Locale('en'));
    final enTitle = enL.alarmSmartWakeTitle;
    final enNote = enL.alarmSmartWakeWindowNote('06:00 – 06:30');
    for (final locale in AppLocalizations.supportedLocales) {
      final code = locale.languageCode;
      if (code == 'en' || code == 'de') continue;
      final l = lookupAppLocalizations(locale);
      expect(l.alarmSmartWakeTitle, isNot(enTitle), reason: code);
      expect(l.alarmSmartWakeWindowNote('06:00 – 06:30'), isNot(enNote),
          reason: code);
      expect(l.alarmSmartWakeOnceOnly, isNot(enL.alarmSmartWakeOnceOnly),
          reason: code);
      expect(l.alarmSmartWakeRangeOnly('06:00 – 06:30'),
          contains('06:00 – 06:30'), reason: code);
    }
  });

  test('the smart wake note formats its interval in every locale', () {
    // The range pattern is placeholder-only and identical everywhere; the
    // sentence around it is localized. This catches a locale that lost
    // {range} or fell back to English for the whole note.
    for (final locale in AppLocalizations.supportedLocales) {
      final l = lookupAppLocalizations(locale);
      expect(l.alarmSmartWakeRange('06:00', '06:30'), '06:00 – 06:30',
          reason: '${locale.languageCode} range');
      expect(l.alarmSmartWakeWindowNote('06:00 – 06:30'),
          contains('06:00 – 06:30'),
          reason: '${locale.languageCode} note keeps the interval');
    }
  });
}

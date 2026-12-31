// Reasons, bands and field names that reached translated screens in English.
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/manual_session.dart';
import 'package:openstrap_edge/import/import_container.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';
import 'package:openstrap_edge/ui2/screens/log_workout.dart';

void main() {
  final de = lookupAppLocalizations(const Locale('de'));

  test('every window refusal is translated', () {
    for (final e in ManualWindowError.values) {
      expect(windowMessage(e, de), isNot(e.message), reason: e.name);
      expect(windowMessage(e, null), e.message);
    }
  });

  test('refusals without a code, bands and field names are translated', () {
    const gone = ActivityReviewException('This suggestion is no longer available.');
    expect(reviewMessage(gone, de), isNot(gone.message));
    for (final s in ['better than usual', 'among your best', 'Resting HR']) {
      expect(localizedText(de, s), isNot(s), reason: s);
    }
  });

  test('what intervals.icu and Hue failures ask for is translated', () {
    for (final s in [
      'intervals.icu rejected that athlete id or API key.',
      'intervals.icu did not answer. Try again in a moment.',
      'intervals.icu no longer accepts the sign-in. Reconnect in Settings.',
      'Sign-in was cancelled.',
      'Sign-in timed out. Try again.',
      'Could not open the browser.',
      'Press the round link button on the bridge, then try again.',
      'Could not reach the Hue bridge. Are you on the same Wi-Fi?',
      'Hue link expired. Link the bridge again.',
      'All lights',
    ]) {
      // Still the sentence the integration throws, or the lookup never hits.
      expect(
          Directory('lib/integrations')
              .listSync()
              .whereType<File>()
              .any((f) => f.readAsStringSync().contains("'$s'")),
          isTrue,
          reason: s);
      for (final loc in AppLocalizations.supportedLocales) {
        if (loc.languageCode == 'en') continue;
        expect(localizedText(lookupAppLocalizations(loc), s), isNot(s),
            reason: '$loc: $s');
      }
    }
    expect(
        localizedText(
            de,
            'Could not reach the bridge at 192.0.2.5. Check the address and '
            'that you are on the same Wi-Fi.'),
        allOf(startsWith('Die Bridge'), contains('192.0.2.5')));
    // The ones that carry a status code or the server's own words.
    for (final (s, kept) in [
      ('intervals.icu wellness push failed (500).', '500'),
      ('intervals.icu upload failed (429).', '429'),
      ('intervals.icu sign-in failed (502).', '502'),
      ('intervals.icu error 503.', '503'),
      ('Sign-in failed: invalid_scope', 'invalid_scope'),
      ('The bridge refused to link: internal error', 'internal error'),
      ('Hue bridge error: internal error', 'internal error'),
    ]) {
      for (final loc in AppLocalizations.supportedLocales) {
        if (loc.languageCode == 'en') continue;
        expect(localizedText(lookupAppLocalizations(loc), s),
            allOf(isNot(s), contains(kept)),
            reason: '$loc: $s');
      }
    }
  });

  test('a named import failure is said in every language', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final l = lookupAppLocalizations(locale);
      for (final fault in ImportFault.values) {
        final e = ImportFormatException(
            'english', fault, fault == ImportFault.badDates ? 3 : 'hrSample');
        final said = importErrorText(e, l);
        if (locale.languageCode == 'en') {
          expect(said, 'english');
          continue;
        }
        final why = '$locale ${fault.name}';
        expect(said, isNot('english'), reason: why);
        if (fault == ImportFault.badDates) {
          expect(said, contains('3'), reason: why);
        }
        if (fault == ImportFault.corruptBackup ||
            fault == ImportFault.notWhoop) {
          expect(said, contains('hrSample'), reason: why);
        }
      }
      expect(
          importErrorText(
              const ImportFormatException('x', ImportFault.notWhoop), l),
          isNot(contains('none')));
    }
  });
}

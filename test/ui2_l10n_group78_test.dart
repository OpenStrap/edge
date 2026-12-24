import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/health/health_import_state.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/ui2/pairing/pair_outcome_text.dart';

void main() {
  final en = lookupAppLocalizations(const Locale('en'));
  final de = lookupAppLocalizations(const Locale('de'));

  test('pairing failures are translated, and English is unchanged', () {
    for (final s in [
      'That sensor disconnected before it could be set up. Nothing was saved.',
      'The phone’s keychain is locked. Unlock the phone and try again.',
      'That device answered, but it is not a COROS. Nothing was saved.',
      'Could not connect: boom',
    ]) {
      expect(pairErrorText(en, s), s);
      expect(pairErrorText(de, s), isNot(s));
    }
    expect(
        pairErrorText(
            de,
            'That device answered, but it does not expose the COROS data this '
            'needs (missing 00002a37). Nothing was saved.'),
        de.pairErrMissingData('COROS'));
    expect(pairErrorText(de, 'something else'), 'something else');
  });

  test('the sensor fallback name and the import button are translated', () {
    expect(localizedText(de, 'Unrecognised sensor'),
        de.devicesUnrecognisedSensor);
    expect(importLabel(null, de), isNot(importLabel(null)));
  });
}

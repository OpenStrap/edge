import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';

void main() {
  test('workout stat labels and values are not left in English', () {
    final l = lookupAppLocalizations(const Locale('de'));
    for (final s in [
      'Pace',
      'Elevation',
      'Volume',
      'Sets',
      '24 bpm in 60 s',
      '7 of 10',
      'Send to intervals.icu',
    ]) {
      expect(localizedText(l, s), isNot(s));
    }
  });
}

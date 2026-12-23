import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';

// gen-l10n does not expand `#` inside a plural, so a `#` would print literally.
void main() {
  for (final loc in AppLocalizations.supportedLocales) {
    test('${loc.languageCode}: plural strings print the number', () async {
      final l = await AppLocalizations.delegate.load(Locale(loc.languageCode));
      for (final n in [0, 1, 2, 5, 21]) {
        final next = l.streakNextIn('Fire', n);
        final a11y = l.streakLockedNextA11y('Fire', 3, 30, n);
        expect(next.contains('#'), isFalse, reason: next);
        expect(a11y.contains('#'), isFalse, reason: a11y);
        expect(next.contains('$n'), isTrue, reason: '$loc $n -> $next');
        final count = l.streakDaysCount(n);
        expect(count.contains('#'), isFalse, reason: count);
        expect(count.contains('$n'), isTrue, reason: '$loc $n -> $count');
      }
      expect(l.streakDaysUnit(2).isNotEmpty, isTrue);
      expect(l.streakUnit(2).isNotEmpty, isTrue);
      expect(l.streakTierPhoenix.isNotEmpty, isTrue);
    });
  }
}

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/l10n/presentation_text.dart';
import 'package:openstrap_edge/stress/session_effect.dart';

void main() {
  final de = lookupAppLocalizations(const Locale('de'));

  test('recovery, coach and breathing sentences are not left in English', () {
    for (final s in [
      'Needs 4 more nights before recovery can score.',
      'Needs more consistently measured nights before readiness can score.',
      'Today\'s recovery looked too extreme to trust against your own '
          'history, so it was held back rather than shown.',
    ]) {
      expect(presentationText(de, s), isNot(s));
    }
    expect(localizedText(de, 'Thinking…'), isNot('Thinking…'));
    const none = BreathingEffect(pairs: 0, p: null, direction: 0);
    expect(breathingEffectLine(none, de), isNot(breathingEffectLine(none)));
  });
}

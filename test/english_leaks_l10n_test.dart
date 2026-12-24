// Reasons, bands and field names that reached translated screens in English.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/manual_session.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';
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
}

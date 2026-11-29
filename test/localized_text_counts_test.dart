import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/models/metric.dart';

void main() {
  test('count-bearing missing-input reason is translated, not left english', () {
    final l = lookupAppLocalizations(const Locale('de'));
    final why = whyFromNote('need_input:name=hr_samples,have=3,need=10')!;
    expect(why, contains('There were 3'));
    final out = localizedText(l, why);
    expect(out, isNot(why));
    expect(out, isNot(contains('There were')));
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/decimal_text.dart';
import 'package:openstrap_edge/state/locale_controller.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show formatBytes;
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('storage sizes and wearable counts follow the app language', () {
    SharedPreferences.setMockInitialValues({});
    final controller = LocaleController.seed('de')..useForPresentation();
    addTearDown(controller.dispose);
    final de = lookupAppLocalizations(const Locale('de'));

    expect(formatBytes(1536), '1,5 KB');
    expect(formatCell(de, 'steps', 8412).$1, '8.412');
  });

  test('a typed dot group is refused only where a dot groups', () {
    SharedPreferences.setMockInitialValues({});
    for (final code in ['de', 'es', 'it', 'pt']) {
      final controller = LocaleController.seed(code)..useForPresentation();
      addTearDown(controller.dispose);
      expect(parseTypedNumber('1.200'), isNull, reason: code);
      expect(parseTypedNumber('2.000'), isNull, reason: code);
      expect(parseTypedNumber('78.4'), 78.4, reason: code);
      expect(parseTypedNumber('0.125'), 0.125, reason: code);
    }
    final en = LocaleController.seed('en')..useForPresentation();
    addTearDown(en.dispose);
    expect(parseTypedNumber('1.200'), 1.2);
  });
}

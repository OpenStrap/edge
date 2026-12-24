import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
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
}

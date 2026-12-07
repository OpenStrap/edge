import 'package:flutter_test/flutter_test.dart';
import 'dart:ui' show Locale;
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('met strain row names the range; no range falls back to the plain title',
      () async {
    final l = await AppLocalizations.delegate.load(const Locale('en'));
    expect(strainMetTitle(l, {'value': 11.4, 'low': 10.2, 'high': 12.6}),
        'Strain target met (10.2–12.6)');
    expect(strainMetTitle(l, {'value': 11.4}), 'Strain target met');
    expect(strainMetTitle(null, {'value': 11.4, 'low': 10.2}),
        'Strain target met');
  });

  test('every locale carries the range key with both placeholders', () async {
    for (final loc in AppLocalizations.supportedLocales) {
      final l = await AppLocalizations.delegate.load(loc);
      final s = l.homeStrainTargetMetRange('LOW', 'HIGH');
      expect(s, contains('LOW'), reason: '$loc');
      expect(s, contains('HIGH'), reason: '$loc');
    }
  });
}

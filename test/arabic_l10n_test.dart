import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/locale_controller.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Arabic covers all English messages and preserves ICU arguments', () {
    Map<String, dynamic> arb(String code) =>
        jsonDecode(File('lib/l10n/app_$code.arb').readAsStringSync())
            as Map<String, dynamic>;
    final en = arb('en');
    final ar = arb('ar');
    final keys = en.keys.where((key) => !key.startsWith('@')).toSet();
    expect(ar['@@locale'], 'ar');
    expect(ar.keys.where((key) => !key.startsWith('@')).toSet(), keys);
    for (final key in keys) {
      expect(ar[key], isA<String>(), reason: key);
      expect(ar[key], isNotEmpty, reason: key);
      final metadata = en['@$key'] as Map<String, dynamic>?;
      final arguments = metadata?['placeholders'] as Map<String, dynamic>?;
      for (final argument in arguments?.keys ?? <String>[]) {
        expect(
          RegExp(
            '\\{${RegExp.escape(argument)}(?:\\}|,)',
          ).hasMatch(ar[key] as String),
          isTrue,
          reason: '$key must preserve $argument',
        );
      }
    }
  });

  test('Arabic plural, select, activity and exercise catalogues render cleanly', () {
    final ar = lookupAppLocalizations(const Locale('ar'));
    expect(ar.localeName, 'ar');
    expect(ar.homeRingRecovery, 'التعافي');
    expect(ar.homeRingStrain, 'الإجهاد');
    expect(ar.workoutTrainingLoad, 'حمل التدريب');
    expect(ar.activityCatalogueName('krunning', 'Running'), isNot('Running'));
    expect(ar.activityCatalogueName('custom', 'My sport'), 'My sport');
    final bench = exerciseByKey('bench_press')!;
    expect(bench.labelFor('ar'), isNot(bench.label));
    for (final n in [0, 1, 2, 5, 14]) {
      expect(ar.calmBreathingMinutesSemantic(n), contains('$n'));
      expect(ar.investigateDroppedThin(n), contains('$n'));
    }
  });

  testWidgets('Arabic is reachable in the picker, persists, and uses RTL', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(360, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = LocaleController.seed('en');
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<LocaleController>.value(
        value: controller,
        child: AnimatedBuilder(
          animation: controller,
          builder: (context, child) => MaterialApp(
            theme: buildTheme(Brightness.dark),
            locale: controller.locale,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const MoreSettingsView(section: SettingsSection.app),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('English').first);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('العربية'));
    await tester.tap(find.text('العربية'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(controller.locale, const Locale('ar'));
    expect(find.text('اللغة'), findsOneWidget);
    final ctx = tester.element(find.text('اللغة'));
    expect(Directionality.of(ctx), TextDirection.rtl);
    expect((await LocaleController.bootstrap()).code, 'ar');
  });
}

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

  test('Thai covers the English messages and preserves ICU arguments', () {
    Map<String, dynamic> arb(String code) =>
        jsonDecode(File('lib/l10n/app_$code.arb').readAsStringSync())
            as Map<String, dynamic>;
    final en = arb('en');
    final th = arb('th');
    final keys = en.keys.where((key) => !key.startsWith('@')).toSet();
    expect(th['@@locale'], 'th');
    expect(th.keys.where((key) => !key.startsWith('@')).toSet(), keys);
    for (final key in keys) {
      expect(th[key], isA<String>(), reason: key);
      expect(th[key], isNotEmpty, reason: key);
      final metadata = en['@$key'] as Map<String, dynamic>?;
      final arguments = metadata?['placeholders'] as Map<String, dynamic>?;
      for (final argument in arguments?.keys ?? <String>[]) {
        expect(
          RegExp(
            '\\{${RegExp.escape(argument)}(?:\\}|,)',
          ).hasMatch(th[key] as String),
          isTrue,
          reason: '$key must preserve $argument',
        );
      }
    }
  });

  test('Thai reasons for a viewed day do not say tonight or today', () {
    final th = lookupAppLocalizations(const Locale('th'));
    for (final s in [
      th.whySkinTempNotRecorded,
      th.whyEnergyAboveCeiling,
      th.whyHrvTooNoisy,
      th.beatsBeatsGoneTitle,
    ]) {
      expect(s, isNot(contains('คืนนี้')));
      expect(s, isNot(contains('วันนี้')));
    }
  });

  test('Thai plural and select messages render numbers and dynamic names', () {
    final th = lookupAppLocalizations(const Locale('th'));
    expect(th.localeName, 'th');
    for (final n in [0, 1, 2, 14]) {
      expect(th.dataFilesShared(n), 'แชร์แล้ว $n ไฟล์');
    }
    expect(th.calmBreathingMinutesSemantic(5), '5 นาที');
    expect(
      th.investigateDroppedThin(2),
      'ไม่นับ 2 คืนเพราะมีชั่วโมงที่สังเกตได้น้อยเกินไป',
    );
    expect(th.activityExerciseCategory('Abs'), 'หน้าท้อง');
    expect(th.activityCatalogueName('krunning', 'Running'), 'วิ่ง');
    expect(th.activityCatalogueName('custom', 'My sport'), 'My sport');
    expect(th.activityExerciseCategory('Custom'), 'Custom');
    expect(th.activityExerciseEquipment('Pullupbar', 'Pull-up bar'), 'บาร์โหน');
    expect(
      th.activityExerciseEquipment('custom', 'My equipment'),
      'My equipment',
    );
    expect(
      th.notifRecoveryReadySleptBody(80, 7, 30),
      'Recovery 80 นอน 7 ชม. 30 นาที',
    );
  });

  test('Thai keeps exercise names in English', () {
    // Thai gyms use the English names: "Barbell row", not a transliteration.
    for (final exercise in exerciseLibrary) {
      expect(exercise.labelFor('th'), exercise.label, reason: exercise.key);
    }
  });

  test('Thai keeps metric and equipment names in English', () {
    final th = lookupAppLocalizations(const Locale('th'));
    expect(th.homeRingRecovery, 'Recovery');
    expect(th.homeRingStrain, 'Strain');
    expect(th.activityZonesTitle, 'HR Zone');
    expect(th.activityZonesNameAerobic, 'Aerobic');
    expect(th.activityZonesNameThreshold, 'Threshold');
    expect(th.activitySummaryRoutePace, 'Pace');
    expect(th.activityExerciseEquipment('Barbell', 'x'), 'Barbell');
    final arb =
        jsonDecode(File('lib/l10n/app_th.arb').readAsStringSync())
            as Map<String, dynamic>;
    // The Thai words these names used to be translated to. "ความหนัก" is fine
    // for effort in general, just not for Strain.
    final old = RegExp('การฟื้นตัว|โซน|เพซ|บาร์เบล|ดัมเบล');
    // "Overreaching": training past what the body recovers from.
    const ordinary = {'workoutFormOverreaching'};
    final wrong = [
      for (final MapEntry(:key, :value) in arb.entries)
        if (!key.startsWith('@') && value is String && !ordinary.contains(key))
          if (old.hasMatch(value)) '$key: $value',
    ];
    expect(wrong, isEmpty);
  });

  test('Thai pairing help asks for pairing mode, off the wrist', () {
    final th = lookupAppLocalizations(const Locale('th'));
    expect(th.pairingIdleTitle, contains('โหมดจับคู่'));
    expect(th.pairingIdleBody, startsWith('ถอดสายรัดออกจากข้อมือ'));
    expect(th.pairingIdleBody, contains('แตะด้านบน'));
    expect(th.pairingIdleBody, contains('ไฟสีน้ำเงินกะพริบ'));
    expect(th.pairingFailedAdviceBody, contains(th.pairingTryAgain));
  });

  test('Thai spells each term one way', () {
    final arb =
        jsonDecode(File('lib/l10n/app_th.arb').readAsStringSync())
            as Map<String, dynamic>;
    // Not used -> used everywhere else in the catalogue.
    const variants = {
      'เซนเซอร์': 'เซ็นเซอร์',
      'ซิงก์': 'ซิงค์',
      'แคลอรี่': 'แคลอรี',
      'บลูทูธ': 'Bluetooth',
      'รีสตาร์ท': 'รีสตาร์ต',
    };
    final wrong = [
      for (final MapEntry(:key, :value) in arb.entries)
        if (!key.startsWith('@') && value is String)
          for (final variant in variants.entries)
            if (value.contains(variant.key))
              '$key: ${variant.key}, use ${variant.value}',
    ];
    expect(wrong, isEmpty);
  });

  testWidgets('Thai is reachable in the picker and persists after selection', (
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
            // Language moved from Profile into App settings.
            home: const MoreSettingsView(section: SettingsSection.app),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('English').first);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('ไทย'));
    await tester.tap(find.text('ไทย'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(controller.locale, const Locale('th'));
    expect(find.text('ภาษา'), findsOneWidget);
    expect((await LocaleController.bootstrap()).code, 'th');
  });
}

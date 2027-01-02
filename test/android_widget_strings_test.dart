// The Android widgets put labels from res/values*/widget_strings.xml beside text
// Dart already translated, so a language the app offers and the resources lack
// draws a card in two languages.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';

void main() {
  const res = 'android/app/src/main/res';

  Map<String, String> strings(String dir) => {
        for (final m in RegExp(r'<string name="(\w+)">([^<]*)</string>')
            .allMatches(File('$res/$dir/widget_strings.xml').readAsStringSync()))
          m.group(1)!: m.group(2)!,
      };
  List<String> args(String s) =>
      RegExp(r'%(\d\$d|%)').allMatches(s).map((m) => m.group(0)!).toList()..sort();

  test('every app language has every widget string', () {
    final en = strings('values');
    expect(en, contains('widget_nodata_title'));
    for (final l in AppLocalizations.supportedLocales) {
      if (l.languageCode == 'en') continue;
      final t = strings('values-${l.languageCode}');
      expect(t.keys.toSet(), en.keys.toSet(), reason: l.languageCode);
      for (final k in en.keys) {
        expect(args(t[k]!), args(en[k]!), reason: '${l.languageCode} $k');
      }
    }
  });

  test('the widgets choose from the languages the app offers', () {
    final kt = File('android/app/src/main/kotlin/wtf/openstrap/openstrap_edge/'
            'StrapWidgets.kt')
        .readAsStringSync();
    final list = RegExp(r'LANGUAGES = listOf\(([^)]*)\)').firstMatch(kt)!.group(1)!;
    expect(RegExp(r'"(\w+)"').allMatches(list).map((m) => m.group(1)).toSet(),
        AppLocalizations.supportedLocales.map((l) => l.languageCode).toSet());
  });

  test('widget layouts carry no literal text', () {
    for (final f in Directory('$res/layout').listSync().whereType<File>()) {
      expect(RegExp(r'android:text="(?!@string/)[^"]').hasMatch(f.readAsStringSync()),
          isFalse, reason: f.path);
    }
  });

  test('the sync foreground notification takes its text from the resources', () {
    final kt = File('android/app/src/main/kotlin/wtf/openstrap/openstrap_edge/'
            'EdgeTrackingService.kt')
        .readAsStringSync();
    expect(kt, contains('R.string.tracking_notification_text'));
    expect(kt, contains('R.string.tracking_channel_description'));
    expect(RegExp(r'(setContentText\(|description = )"').hasMatch(kt), isFalse);
    // The channel follows a language change on the next start, like the text.
    expect(kt.split('fun onStartCommand').last.split('buildNotification()').first,
        contains('createChannel()'));
    expect(strings('values'), contains('tracking_notification_text'));
    expect(strings('values'), contains('tracking_channel_description'));
  });
}

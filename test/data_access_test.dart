import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/notify/data_access_alert.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

const _day = 86400;
const _now = 1798800000;

void main() {
  group('the warning', () {
    String? key(int left) =>
        dataAccessWarning(untilSec: _now + left, nowSec: _now)?.dedupeKey;

    test('comes under a week and again under a day, never outside', () {
      expect(dataAccessWarning(untilSec: null, nowSec: _now), isNull);
      expect(key(7 * _day), isNull);
      expect(key(7 * _day - 1), endsWith(':7'));
      expect(key(_day), endsWith(':7'));
      expect(key(_day - 1), endsWith(':1'));
      expect(key(1), endsWith(':1'));
      expect(key(0), isNull);
      expect(key(-5), isNull);
    });

    test('has one key per certificate, and a new one after a renewal', () {
      final until = _now + 6 * _day;
      String at(int now, int end) =>
          dataAccessWarning(untilSec: end, nowSec: now)!.dedupeKey;
      expect(at(_now, until), at(_now + 2 * _day, until));
      expect(at(_now, until), isNot(at(_now + 45 * _day, until + 45 * _day)));
    });

    test('is translated in every language', () {
      for (final locale in AppLocalizations.supportedLocales) {
        if (locale.languageCode == 'en') continue;
        final l = lookupAppLocalizations(locale);
        for (final t in [
          kDataAccessTitle,
          kDataAccessWeekBody,
          kDataAccessDayBody,
        ]) {
          expect(localizedNotificationText(l, t), isNot(t),
              reason: '$locale: $t');
        }
      }
    });

    test('reads the same as the English strings', () {
      final en = lookupAppLocalizations(const Locale('en'));
      expect(en.notifDataAccessTitle, kDataAccessTitle);
      expect(en.notifDataAccessWeekBody, kDataAccessWeekBody);
      expect(en.notifDataAccessDayBody, kDataAccessDayBody);
    });
  });

  group('the row on the band page', () {
    Future<void> show(WidgetTester t, {bool locked = false, Duration? left}) {
      t.view.physicalSize = const Size(411, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      return t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: DeviceDetailView(HealthSource(
          name: 'Band',
          kind: 'WHOOP 5.0',
          tier: null,
          icon: LucideIcons.watch,
          connected: true,
          isBand: true,
          family: 'gen5',
          dataLocked: locked,
          dataAccessUntil: left == null ? null : DateTime.now().add(left),
        )),
      ));
    }

    testWidgets('shows whole days left', (t) async {
      await show(t, left: const Duration(days: 12, hours: 5));
      expect(find.text('Data access'), findsOneWidget);
      expect(find.text('12 days'), findsOneWidget);
    });

    testWidgets('shows the last day', (t) async {
      await show(t, left: const Duration(hours: 5));
      expect(find.text('Under a day'), findsOneWidget);
    });

    testWidgets('shows a lock', (t) async {
      await show(t, locked: true);
      expect(find.text('Locked'), findsOneWidget);
    });

    testWidgets('is absent when the band has not said', (t) async {
      await show(t);
      expect(find.text('Data access'), findsNothing);
    });
  });
}

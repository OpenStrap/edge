import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gestures/device_action.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/guides/help_entry.dart';
import 'package:openstrap_edge/ui2/guides/help_screen.dart';
import 'package:openstrap_edge/ui2/profile/gestures.dart';
import 'package:openstrap_edge/ui2/profile/report_issue.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget host(Widget child) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: child,
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final (name, screen) in <(String, Widget)>[
    ('Settings', const MoreSettingsView(section: SettingsSection.privacy)),
    ('Help', const HelpScreen()),
    (
      'Double-tap',
      const BandGesturesView(
        chosen: DeviceAction.none,
        supported: {DeviceAction.none},
      ),
    ),
  ]) {
    // Each real placement must open the existing full form, not a custom branch.
    testWidgets('$name footer opens the existing Report an issue form', (
      t,
    ) async {
      await t.binding.setSurfaceSize(const Size(411, 891));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(host(screen));
      await t.pumpAndSettle();
      final link = find.text('Something went wrong?');
      await t.scrollUntilVisible(
        link,
        250,
        scrollable: find.byType(Scrollable).last,
      );
      expect(link.hitTestable(), findsOneWidget);
      await t.tap(link);
      await t.pumpAndSettle();
      expect(find.byType(ReportIssueScreen), findsOneWidget);
      expect(find.text('Report an issue'), findsOneWidget);
      expect(find.text("What it's about"), findsOneWidget);
      expect(find.text('Title'), findsOneWidget);
      expect(find.text('What happened'), findsOneWidget);
      expect(find.text('Contact (optional)'), findsOneWidget);
      expect(find.byType(TextField), findsNWidgets(3));
      expect(
        t
            .widgetList<TextField>(find.byType(TextField))
            .every((field) => field.controller!.text.isEmpty),
        isTrue,
      );
      await t.tap(find.bySemanticsLabel('Back'));
      await t.pumpAndSettle();
      expect(link.hitTestable(), findsOneWidget);
    });
  }
  testWidgets('the help link still opens Help', (t) async {
    await t.pumpWidget(host(const Scaffold(body: HelpReportFooter())));
    expect(find.text('Looking for something?'), findsOneWidget);
    await t.tap(find.text('Looking for something?'));
    await t.pumpAndSettle();
    expect(find.byType(HelpScreen), findsOneWidget);
    expect(find.byType(ReportIssueScreen), findsNothing);
  });
}

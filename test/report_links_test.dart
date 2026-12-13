// why: each shipped placement must open the contextual form with its own origin.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gestures/device_action.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/support/issue_report.dart';
import 'package:openstrap_edge/ui2/guides/help_entry.dart';
import 'package:openstrap_edge/ui2/guides/help_screen.dart';
import 'package:openstrap_edge/ui2/profile/gestures.dart';
import 'package:openstrap_edge/ui2/profile/report_issue.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets('shipped Settings, Guides and Double-tap footers preserve origin', (t) async {
    await t.binding.setSurfaceSize(const Size(411, 891));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final screens = <(Widget, String)>[
      (const MoreSettingsView(section: SettingsSection.privacy), 'Settings'),
      (const HelpScreen(guides: []), 'Help'),
      (const BandGesturesView(chosen: DeviceAction.none, supported: {DeviceAction.none}), 'Double-tap'),
    ];
    for (final (screen, origin) in screens) {
      await t.pumpWidget(MaterialApp(
        key: UniqueKey(), theme: buildTheme(Brightness.dark),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales, home: screen));
      await t.pumpAndSettle();
      final link = find.text('Something went wrong?');
      await t.scrollUntilVisible(link, 250, scrollable: find.byType(Scrollable).last);
      await t.tap(link);
      await t.pumpAndSettle();
      expect(find.byType(ReportIssueScreen), findsOneWidget);
      expect(find.text('From $origin'), findsOneWidget);
      expect(t.widget<ReportIssueScreen>(find.byType(ReportIssueScreen)).originCategory, ReportCategory.other);
    }
  });
  testWidgets('footer carries an explicit category', (t) async {
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const Scaffold(body: HelpReportFooter(origin: 'Connection', category: ReportCategory.pairing))));
    await t.tap(find.text('Something went wrong?'));
    await t.pumpAndSettle();
    final report = t.widget<ReportIssueScreen>(find.byType(ReportIssueScreen));
    expect(report.origin, 'Connection');
    expect(report.originCategory, ReportCategory.pairing);
  });
}

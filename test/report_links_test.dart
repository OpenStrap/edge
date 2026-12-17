import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/ui2/guides/guide.dart';
import 'package:openstrap_edge/ui2/guides/guide_catalogue.dart';
import 'package:openstrap_edge/ui2/guides/guide_target.dart';
import 'package:openstrap_edge/gestures/device_action.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/guides/help_screen.dart';
import 'package:openstrap_edge/ui2/profile/gestures.dart';
import 'package:openstrap_edge/ui2/profile/report_issue.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:openstrap_edge/ui2/onboarding/pairing.dart';
import 'package:openstrap_edge/ui2/pairing/pair_help.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/guide_text.dart';

class Pushes extends NavigatorObserver {
  int count = 0;
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => count++;
}

Guide guide(String id, BandGeneration band) => Guide(
  id: id,
  title: fnText((_) => id),
  start: GuideStart.today,
  variants: [
    GuideVariant(
      devices: {band},
      steps: [
        GuideStep(
          id: 'only',
          target: GuideTarget.label(fnText((_) => id)),
          anchor: GuideTarget.label(fnText((_) => id)),
          action: GuideAction.tap,
          caption: fnText((_) => id),
        ),
      ],
    ),
  ],
);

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
  // CLAIM pairing-report: an unpaired wearer can report a pairing failure.
  // catches: removing the report footer from TroubleConnectingCard.
  testWidgets(
    'pairing report opens without a paired band and selects Pairing',
    (t) async {
      await t.pumpWidget(
        host(
          const Scaffold(
            body: SingleChildScrollView(
              child: TroubleConnectingCard(entries: []),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final link = find.text('Something went wrong?');
      expect(link, findsOneWidget);
      await t.ensureVisible(link);
      await t.tap(link);
      await t.pumpAndSettle();
      expect(find.byType(ReportIssueScreen), findsOneWidget);
      expect(
        find.bySemanticsLabel(
          RegExp(r'Pairing.*selected', caseSensitive: false),
        ),
        findsOneWidget,
      );
    },
  );

  // CLAIM pairing-report-generic: a pairing that fails without reset steps
  // (the iOS accessory picker, an unknown model) still offers the report.
  // catches: the generic failure screen dropping the Trouble connecting card.
  for (final phase in [
    PairPhase.notFound,
    PairPhase.bondRefused,
    PairPhase.failed,
  ]) {
    testWidgets('generic ${phase.name} screen reports with Pairing selected', (
      t,
    ) async {
      await t.binding.setSurfaceSize(const Size(411, 891));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        host(PairingView(phase: phase, detail: 'GATT 133', onPair: () {})),
      );
      await t.pumpAndSettle();
      final link = find.text('Something went wrong?');
      await t.scrollUntilVisible(link, 250);
      await t.ensureVisible(link);
      await t.pumpAndSettle();
      await t.tap(link);
      await t.pumpAndSettle();
      expect(find.byType(ReportIssueScreen), findsOneWidget);
      expect(
        find.bySemanticsLabel(
          RegExp(r'Pairing.*selected', caseSensitive: false),
        ),
        findsOneWidget,
      );
    });
  }

  testWidgets('the generic screen offers no report before pairing fails', (
    t,
  ) async {
    // Tall enough that the lazy list builds the whole screen.
    await t.binding.setSurfaceSize(const Size(411, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    for (final phase in [
      PairPhase.idle,
      PairPhase.scanning,
      PairPhase.bluetoothBlocked,
      PairPhase.cancelled,
    ]) {
      await t.pumpWidget(host(PairingView(phase: phase, onPair: () {})));
      await t.pump();
      expect(
        find.byKey(const ValueKey('trouble-connecting')),
        findsNothing,
        reason: phase.name,
      );
    }
  });

  testWidgets('the help link still opens Help', (t) async {
    final app = AppState.forTesting();
    await t.binding.setSurfaceSize(const Size(411, 1500));
    addTearDown(() => t.binding.setSurfaceSize(null));
    addTearDown(app.dispose);
    await t.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: app,
        child: host(const MoreSettingsView(section: SettingsSection.privacy)),
      ),
    );
    await t.pumpAndSettle();
    await t.scrollUntilVisible(
      find.text('Looking for something?'),
      250,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('Looking for something?'), findsOneWidget);
    await t.tap(find.text('Looking for something?'));
    await t.pumpAndSettle();
    expect(find.byType(HelpScreen), findsOneWidget);
    expect(find.byType(ReportIssueScreen), findsNothing);
  });

  // why: both new full-catalogue entries must carry the paired generation into Help.
  // catches: constructing HelpScreen without the current paired generation.
  testWidgets('Settings and Double-tap Help links preserve each paired band', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(411, 891));
    try {
      for (final (generation, expected) in [
        ('gen4', BandGeneration.whoop4),
        ('gen5', BandGeneration.whoop5),
      ]) {
        for (final screen in <Widget>[
          const MoreSettingsView(section: SettingsSection.privacy),
          const BandGesturesView(
            chosen: DeviceAction.none,
            supported: {DeviceAction.none},
          ),
        ]) {
          final app = AppState.forTesting()
            ..paired = PairedDevice('remote', 'SN', generation: generation);
          await t.pumpWidget(
            ChangeNotifierProvider<AppState>.value(
              value: app,
              child: host(screen),
            ),
          );
          await t.pumpAndSettle();
          final help = find.text('Looking for something?');
          await t.scrollUntilVisible(
            help,
            250,
            scrollable: find.byType(Scrollable).last,
          );
          await t.tap(help);
          await t.pumpAndSettle();
          expect(t.widget<HelpScreen>(find.byType(HelpScreen)).band, expected);
          expect(find.byType(ReportIssueScreen), findsNothing);
          await t.pumpWidget(const SizedBox());
          app.dispose();
        }
      }
    } finally {
      await t.binding.setSurfaceSize(null);
    }
  });

  // why: expanding topics must retain the current catalogue/band and route.
  // catches: pushing another unfiltered HelpScreen from inside Help.
  testWidgets('Help footer expands topics in place without losing its band', (
    t,
  ) async {
    final pushes = Pushes();
    await t.binding.setSurfaceSize(const Size(411, 1500));
    try {
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          navigatorObservers: [pushes],
          home: HelpScreen(
            band: BandGeneration.whoop4,
            topic: GuideTopic.activity,
            guides: [
              GuideEntry(
                GuideTopic.activity,
                guide('four', BandGeneration.whoop4),
              ),
              GuideEntry(
                GuideTopic.sleep,
                guide('sleep-four', BandGeneration.whoop4),
              ),
              GuideEntry(
                GuideTopic.sleep,
                guide('five', BandGeneration.whoop5),
              ),
            ],
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byKey(HelpScreen.guideRowKey('four')), findsOneWidget);
      expect(find.byKey(HelpScreen.guideRowKey('sleep-four')), findsNothing);
      expect(pushes.count, 1);
      await t.tap(find.text('Looking for something?'));
      await t.pumpAndSettle();
      expect(pushes.count, 1);
      expect(find.byKey(HelpScreen.guideRowKey('sleep-four')), findsOneWidget);
      expect(find.byKey(HelpScreen.guideRowKey('four')), findsOneWidget);
      expect(find.byKey(HelpScreen.guideRowKey('five')), findsNothing);
      expect(find.text('Looking for something?'), findsNothing);
      expect(find.text('Something went wrong?'), findsOneWidget);
    } finally {
      await t.pumpWidget(const SizedBox());
      await t.binding.setSurfaceSize(null);
    }
  });
}

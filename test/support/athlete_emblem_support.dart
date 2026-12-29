import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/athlete_type.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/athlete/athlete_emblem.dart';
import 'package:openstrap_edge/ui2/theme.dart';

/// Full readings of [t], or only two of its axes when [partial].
AthleteResult athleteResult(AthleteType t, {bool partial = false}) =>
    AthleteResult({
      AthleteAxis.engine: AxisReading(50, 45, high: t.engine),
      AthleteAxis.rebound: AxisReading(20, 18, high: t.rebound),
      if (!partial)
        AthleteAxis.durability: AxisReading(3, 5, high: t.durability),
    });

Future<void> pumpAthlete(WidgetTester t, Widget home,
    {bool reducedMotion = false,
    Size screen = const Size(400, 1200),
    double textScale = 1}) async {
  t.view.physicalSize = screen * 3;
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    builder: (c, child) => MediaQuery(
        data: MediaQuery.of(c).copyWith(
            disableAnimations: reducedMotion,
            textScaler: TextScaler.linear(textScale)),
        child: child!),
    home: home,
  ));
}

/// Files, the unpacking isolate and image making all need real time, so pump
/// between short real waits until [done].
Future<void> pumpUntil(WidgetTester t, bool Function() done) async {
  for (var i = 0; i < 400 && !done(); i++) {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)));
    await t.pump();
  }
  expect(done(), isTrue, reason: 'never became ready');
}

/// Whether the emblem on screen has something to paint yet.
bool emblemDrawn(WidgetTester t) => t
    .widgetList<CustomPaint>(find.descendant(
        of: find.byType(AthleteEmblem), matching: find.byType(CustomPaint)))
    .any((p) => p.painter != null);

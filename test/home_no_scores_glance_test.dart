// No-scores mode, the rest of Today: no "Today's plan" (a strain target is a
// score), and At a glance shows Steps, Active energy, Respiratory rate, SpO2
// (only when a device measured it) and Skin temperature. The Heart rate tile
// is dropped: it would repeat the Resting HR ring above it. Off, unchanged.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

Metric _m(num v) => Metric(value: v, confidence: .8, tier: MetricTier.high);

HomeData _data({Metric? resp, Metric? spo2, Map<String, dynamic>? skin}) =>
    HomeData(
      dayId: '2026-11-20',
      readiness: _m(70),
      rhr: _m(54),
      hrv: _m(60),
      sleepMin: _m(450),
      sleepNeedMin: _m(480),
      strain: _m(8),
      strainTarget: const {'value': 10, 'low': 8, 'high': 12},
      steps: _m(8000),
      calories: _m(400),
      resp: resp ?? _m(14.2),
      spo2: spo2 ?? Metric.empty,
      skinTemp: skin,
    );

Future<void> _pump(WidgetTester t, HomeData d, {bool noScores = true}) async {
  SharedPreferences.setMockInitialValues({'ui.vitals_only': noScores});
  await Prefs.reload();
  t.view.physicalSize = const Size(390 * 3, 4000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: HomeScreen(data: d, hour: 9)),
  ));
  await t.pump();
}

void main() {
  testWidgets('no-scores glance tiles', (t) async {
    await _pump(t, _data(spo2: _m(97), skin: {'value': .4}));
    for (final label in [
      'Steps',
      'Active energy',
      'Respiratory rate',
      'Blood oxygen',
      'Skin temperature',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('14.2'), findsOneWidget);
    expect(find.text('Heart rate'), findsNothing);
  });

  testWidgets("no plan in no-scores, the plan when off", (t) async {
    await _pump(t, _data());
    expect(find.text("Today's plan"), findsNothing);
    await _pump(t, _data(), noScores: false);
    expect(find.text("Today's plan"), findsOneWidget);
  });

  testWidgets('no SpO2 series, no tile and not listed missing', (t) async {
    await _pump(t, _data(skin: {'value': .4}));
    expect(find.text('Blood oxygen'), findsNothing);
    expect(find.textContaining('oxygen'), findsNothing);
  });

  testWidgets('absent resp and skin temp go to the missing card', (t) async {
    await _pump(t, _data(resp: Metric.empty));
    expect(find.text("Some of today's data is missing"), findsOneWidget);
  });

  testWidgets('mode off is unchanged', (t) async {
    await _pump(t, _data(spo2: _m(97), skin: {'value': .4}), noScores: false);
    expect(find.text('Heart rate'), findsOneWidget);
    expect(find.text('Respiratory rate'), findsNothing);
    expect(find.text('Blood oxygen'), findsNothing);
  });

  // No resting HR, HRV or sleep: the fallback card was about the recovery
  // score ("Recovery is not scored today"), which Vitals only does not show.
  testWidgets('no overnight vitals is said as vitals, not recovery',
      (t) async {
    final none = HomeData(
        dayId: '2026-11-20', steps: _m(8000), calories: _m(400));
    await _pump(t, none);
    expect(find.text('No overnight vitals yet'), findsOneWidget);
    expect(find.text('Recovery is not scored today'), findsNothing);
    await _pump(t, none, noScores: false);
    expect(find.text('No overnight vitals yet'), findsNothing);
    expect(find.text('Recovery is not scored today'), findsOneWidget);
  });
}

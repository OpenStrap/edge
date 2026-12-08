// Vitals only on Today: the sleep ring reads the night against your average
// time asleep (the nights before it), never a sleep need. Under 14 nights
// there is no average: the reading on the dashed ring, counting the nights.
// The "short" row under the rings follows the same average. Off, the ring and
// row keep the need.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Metric _m(num v) => Metric(value: v, confidence: .8, tier: MetricTier.high);

HomeData _data({num sleep = 450, double? avg = 480, int nights = 20}) =>
    HomeData(
      rhr: _m(54),
      hrv: _m(60),
      sleepMin: _m(sleep),
      sleepNeedMin: _m(500),
      sleepAvgMin: avg,
      sleepAvgNights: nights,
      baselines: {
        'resting_hr': {'baseline': 54, 'spread': 2, 'n_valid': 20},
        'hrv': {'baseline': 60, 'spread': 6, 'n_valid': 20},
      },
    );

Future<void> _pump(WidgetTester t, HomeData d, {bool noScores = true}) async {
  t.view.physicalSize = const Size(390 * 3, 1600 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
        body: SingleChildScrollView(
            child: RingTrio(d: d, noScores: noScores))),
  ));
  await t.pump();
}

void main() {
  testWidgets('the sleep ring is the night against your average', (t) async {
    await _pump(t, _data());
    // The caption takes the widest wording that fits: at phone width, the
    // compact one.
    expect(find.text('94% of 8h avg'), findsOneWidget);
    expect(find.textContaining('8h 20m'), findsNothing); // the need
  });

  testWidgets('under 14 nights it counts them, no average invented',
      (t) async {
    await _pump(t, _data(avg: null, nights: 5));
    expect(find.textContaining('5 of 14 nights'), findsOneWidget);
    expect(find.textContaining('avg'), findsNothing);
    expect(find.textContaining('8h 20m'), findsNothing);
  });

  testWidgets('a night well under your average says so, against it',
      (t) async {
    await _pump(t, _data(sleep: 360)); // 75% of 8h
    expect(find.text('Shorter than your average'), findsOneWidget);
    expect(find.textContaining('2h 00m under your 8h 00m average'),
        findsOneWidget);
    expect(find.text('Sleep is short of need'), findsNothing);
  });

  testWidgets('with no average there is nothing to be short of', (t) async {
    await _pump(t, _data(sleep: 360, avg: null, nights: 5));
    expect(find.text('Shorter than your average'), findsNothing);
    expect(find.text('Sleep is short of need'), findsNothing);
  });

  testWidgets('off: the ring and row keep the need', (t) async {
    await _pump(t, _data(sleep: 360), noScores: false);
    expect(find.textContaining('avg'), findsNothing);
    expect(find.text('Shorter than your average'), findsNothing);
    expect(find.text('Sleep is short of need'), findsOneWidget);
  });

  test('pressingRings ranks no score in Vitals only', () {
    final d = HomeData(
      sleepMin: _m(450),
      sleepAvgMin: 480,
      readiness: _m(20),
      strain: _m(18),
      strainTarget: const {'low': 8, 'high': 12},
    );
    expect(pressingRings(d, noScores: true), isEmpty);
    expect(pressingRings(d), contains(HomeRingKind.recovery));
  });

  test('sleepAverageMin abstains under the minimum, else the mean', () {
    expect(sleepAverageMin(const [], minNights: 14), isNull);
    expect(sleepAverageMin(List.filled(13, 400), minNights: 14), isNull);
    expect(sleepAverageMin([for (var i = 0; i < 14; i++) 400.0 + i * 2],
        minNights: 14), 413);
  });
}

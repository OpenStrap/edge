// No-scores mode on Today: Resting HR · HRV · Sleep in place of
// Recovery · Strain · Sleep. Each new ring is a gauge of today against your
// own usual range, never a score; under 14 nights it calibrates, and with no
// value it is the usual gap row. Off, the card is exactly as before.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Metric _m(num v) => Metric(value: v, confidence: .8, tier: MetricTier.high);

HomeData _data({
  num? rhr = 54,
  Metric? hrv,
  int nights = 20,
  num? readiness,
  Map<String, dynamic>? update,
}) =>
    HomeData(
      rhr: rhr == null ? Metric.empty : _m(rhr),
      hrv: hrv ?? _m(60),
      sleepMin: _m(450),
      sleepNeedMin: _m(480),
      strain: _m(12),
      readiness: readiness == null ? Metric.empty : _m(readiness),
      readinessUpdate: update,
      baselines: {
        'resting_hr': {'baseline': 54, 'spread': 2, 'n_valid': nights},
        'hrv': {'baseline': 60, 'spread': 6, 'n_valid': nights},
      },
    );

Future<void> _pump(WidgetTester t, HomeData d,
    {bool noScores = true, double scale = 1}) async {
  t.view.physicalSize = const Size(390 * 3, 1600 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: MediaQuery(
      data: MediaQueryData(textScaler: TextScaler.linear(scale)),
      child: Scaffold(
          body: SingleChildScrollView(
              child: RingTrio(d: d, noScores: noScores))),
    ),
  ));
  await t.pump();
}

final _gauges =
    find.byWidgetPredicate((w) => w is CustomPaint && w.painter is BaselineGauge);

BaselineGauge _gauge(WidgetTester t, int i) =>
    t.widgetList<CustomPaint>(_gauges).elementAt(i).painter! as BaselineGauge;

void main() {
  testWidgets('no-scores shows Resting HR, HRV, Sleep', (t) async {
    await _pump(t, _data());
    expect(find.text('RESTING HR'), findsOneWidget);
    expect(find.text('HRV'), findsOneWidget);
    expect(find.text('SLEEP'), findsOneWidget);
    expect(find.text('RECOVERY'), findsNothing);
    expect(find.text('STRAIN'), findsNothing);
    expect(find.text('Normal for you'), findsNWidgets(2));
    expect(_gauges, findsNWidgets(2));
  });

  // Baselines 54 ± 1.253×2 bpm and 60 ± 1.253×6 ms: the same band the
  // Health tab's usual range draws (UsualRange.fromBaseline).
  testWidgets('each gauge carries its usual range limits', (t) async {
    await _pump(t, _data());
    expect(_gauge(t, 0).range, ('51', '57'));
    expect(_gauge(t, 1).range, ('52', '68'));
  });

  testWidgets('far below usual resting HR is one-sided and says so',
      (t) async {
    await _pump(t, _data(rhr: 48));
    expect(find.text('Below usual'), findsOneWidget);
    expect(_gauge(t, 0).twoSided, isFalse);
    expect(_gauge(t, 0).z, lessThan(-2));
    expect(_gauge(t, 1).twoSided, isTrue);
  });

  testWidgets('under 14 nights shows the number while it calibrates',
      (t) async {
    await _pump(t, _data(nights: 6));
    expect(find.text('54 bpm'), findsOneWidget);
    expect(find.text('60 ms'), findsOneWidget);
    expect(find.textContaining('6 of 14 nights'), findsNWidgets(2));
    expect(_gauges, findsNothing);
  });

  testWidgets('readings use the same type as the Sleep number', (t) async {
    for (final nights in [6, 20]) {
      await _pump(t, _data(nights: nights));
      final sleep = t.widget<Text>(find.text('7h 30m')).style!;
      for (final v in ['54 bpm', '60 ms']) {
        final s = t.widget<Text>(find.text(v)).style!;
        expect(s.fontSize, sleep.fontSize, reason: '$v at $nights nights');
        expect(s.fontWeight, sleep.fontWeight, reason: '$v at $nights nights');
        expect(s.color, sleep.color, reason: '$v at $nights nights');
      }
    }
  });

  testWidgets('no HRV shows the gap row', (t) async {
    await _pump(t, _data(hrv: const Metric(note: 'some reason')));
    expect(find.byKey(const ValueKey('home-note:gap:hrv')), findsOneWidget);
  });

  testWidgets('no-scores never shows recovery why or update rows', (t) async {
    await _pump(
        t,
        _data(readiness: 20, update: {
          'at': DateTime(2026, 11, 20, 8, 12).millisecondsSinceEpoch,
          'from': 2,
          'to': 20,
        }));
    expect(find.byKey(const ValueKey('home-why:recovery')), findsNothing);
    expect(find.byKey(const ValueKey('home-update-note')), findsNothing);
  });

  testWidgets('big text draws the gauge in rows', (t) async {
    await _pump(t, _data(), scale: 2);
    expect(_gauges, findsNWidgets(2));
  });

  testWidgets('default is unchanged', (t) async {
    await _pump(t, _data(readiness: 70), noScores: false);
    expect(find.text('RECOVERY'), findsOneWidget);
    expect(find.text('STRAIN'), findsOneWidget);
    expect(_gauges, findsNothing);
  });
}

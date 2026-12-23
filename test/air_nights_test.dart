// Nights after bad-air days against nights after clean ones: which night a
// day's air is paired with, what counts as a bad-air day, when there are too
// few nights to say anything, and the screen's states. No network and no
// database: the air reply and the stored nights are handed in.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/air_nights.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/integrations/weather.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/screens/air_nights.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Day [i] of the period, counted from 2026-12-01.
String _day(int i) => dayLabelOf(DateTime(2026, 12, 1 + i));

final _now = DateTime(2026, 12, 24, 9);

/// An hourly reply with [hours] readings of one value on each day.
Map _reply(Map<String, num?> byDay, {int hours = 24}) => {
      'hourly': {
        'time': [
          for (final d in byDay.keys)
            for (var h = 0; h < hours; h++)
              '${d}T${h.toString().padLeft(2, '0')}:00',
        ],
        'pm2_5': [
          for (final v in byDay.values)
            for (var h = 0; h < hours; h++) v,
        ],
      },
    };

/// [bad] days at 80 ug/m3, then [clean] days at 10.
Map<String, double> _air(int bad, int clean) => {
      for (var i = 0; i < bad + clean; i++) _day(i): i < bad ? 80 : 10,
    };

/// The wake-day value for each day of [_air]: [afterBad], then [afterClean].
Map<String, double> _nights(
        int bad, int clean, double afterBad, double afterClean) =>
    {
      for (var i = 0; i < bad + clean; i++)
        _day(i + 1): i < bad ? afterBad : afterClean,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('daily mean', () {
    test('is the mean of the hours, per calendar day', () {
      final r = {
        'hourly': {
          'time': [
            for (var h = 0; h < 24; h++)
              '2026-12-01T${h.toString().padLeft(2, '0')}:00',
          ],
          'pm2_5': [for (var h = 0; h < 24; h++) h < 12 ? 10 : 50],
        },
      };
      expect(dailyPm25(r, today: '2026-12-24'), {'2026-12-01': 30.0});
    });

    test('needs 18 hours, and never counts a missing hour as zero', () {
      expect(dailyPm25(_reply({_day(0): 40}, hours: 17), today: '2026-12-24'),
          isEmpty);
      expect(dailyPm25(_reply({_day(0): 40}, hours: 18), today: '2026-12-24'),
          {_day(0): 40.0});
      expect(dailyPm25(_reply({_day(0): null}), today: '2026-12-24'), isEmpty);
      expect(dailyPm25(const {}, today: '2026-12-24'), isEmpty);
    });

    test('today is not over, so it is left out', () {
      final r = _reply({'2026-12-23': 12, '2026-12-24': 90});
      expect(dailyPm25(r, today: '2026-12-24').keys, ['2026-12-23']);
    });
  });

  group('compareAirNights', () {
    AirNights compare(Map<String, double> pm25, Map<String, double> rhr,
            {Set<String> imported = const {}}) =>
        compareAirNights(
            pm25: pm25, rhr: rhr, hrv: const {}, imported: imported);

    test('a day is paired with the NEXT wake day', () {
      final a = compare(_air(5, 5), _nights(5, 5, 60, 50));
      expect(a.rhr,
          (badNights: 5, cleanNights: 5, badMean: 60.0, cleanMean: 50.0));
      expect((a.days, a.badDays), (10, 5));
    });

    test('across a month end', () {
      final a = compare({'2026-10-31': 80}, {'2026-11-01': 60});
      expect(a.rhr.badNights, 1);
    });

    test('bad air is above 35.4, not at it', () {
      final a = compare({_day(0): 35.4, _day(1): 35.5}, const {});
      expect(a.badDays, 1);
    });

    test('five nights on each side, or no means at all', () {
      final four = compare(_air(4, 9), _nights(4, 9, 60, 50)).rhr;
      expect(four,
          (badNights: 4, cleanNights: 9, badMean: null, cleanMean: null));
      final noClean = compare(_air(9, 4), _nights(9, 4, 60, 50)).rhr;
      expect(noClean.badMean, isNull);
      expect(noClean.cleanMean, isNull);
    });

    test('a missing night is skipped, not counted as zero', () {
      final nights = _nights(6, 5, 60, 50)..remove(_day(1));
      final a = compare(_air(6, 5), nights).rhr;
      expect(a, (badNights: 5, cleanNights: 5, badMean: 60.0, cleanMean: 50.0));
    });

    test('an imported night is left out', () {
      final nights = _nights(6, 5, 60, 50)..[_day(1)] = 200;
      final a = compare(_air(6, 5), nights, imported: {_day(1)}).rhr;
      expect(a, (badNights: 5, cleanNights: 5, badMean: 60.0, cleanMean: 50.0));
    });
  });

  test('the request covers the 92 past days the service keeps', () {
    final u = pm25Uri(28.6, 77.2);
    expect(u.host, 'air-quality-api.open-meteo.com');
    expect(u.queryParameters['past_days'], '92');
    expect(u.queryParameters['hourly'], 'pm2_5');
    expect(u.queryParameters['timezone'], 'auto');
  });

  group('the screen', () {
    setUp(() =>
        SharedPreferences.setMockInitialValues({'integration_weather_on': true}));

    Future<AirNights?> load(Future<Map> Function() fetch, int bad, int clean) =>
        loadAirNights(
          fetch: fetch,
          nights: (key, _) async => key == 'rhr'
              ? _nights(bad, clean, 58.2, 55.1)
              : _nights(bad, clean, 40, 46.5),
          imported: () async => const {},
          now: _now,
        );

    Future<void> pump(WidgetTester t, Future<AirNights?> Function() load) =>
        t.pumpWidget(MaterialApp(
          theme: buildTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AirNightsScreen(load: load),
        ));

    testWidgets('loads, then shows both means, the difference and the counts',
        (t) async {
      final gate = Completer<Map>();
      await pump(t, () => load(() => gate.future, 6, 8));
      await t.pump(const Duration(seconds: 1));
      expect(find.bySemanticsLabel('Loading'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);

      gate.complete(_reply(_air(6, 8)));
      await t.pumpAndSettle();
      expect(find.bySemanticsLabel('Loading'), findsNothing);
      expect(find.text('58.2 bpm'), findsOneWidget);
      expect(find.text('55.1 bpm'), findsOneWidget);
      expect(find.text('+3.1 bpm'), findsOneWidget);
      expect(find.text('−6.5 ms'), findsOneWidget);
      expect(find.text('Nights after bad-air days: 6. After clean days: 8.'),
          findsNWidgets(2));
      expect(find.textContaining('trips are not accounted for'), findsOneWidget);
    });

    testWidgets('too few nights says what it found and shows no means',
        (t) async {
      await pump(t, () => load(() async => _reply(_air(3, 9)), 3, 9));
      await t.pumpAndSettle();
      expect(find.text('Not enough nights to compare yet'), findsOneWidget);
      expect(find.textContaining('Bad-air days: 3.'), findsOneWidget);
      expect(find.textContaining('Each needs 5.'), findsOneWidget);
      expect(find.textContaining('bpm'), findsNothing);
    });

    testWidgets('a failed request can be retried', (t) async {
      var calls = 0;
      await pump(
          t,
          () => load(() async {
                if (calls++ == 0) throw StateError('offline');
                return _reply(_air(6, 8));
              }, 6, 8));
      await t.pumpAndSettle();
      expect(find.text('Could not compare your nights'), findsOneWidget);
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(calls, 2);
      expect(find.text('58.2 bpm'), findsOneWidget);
    });

    testWidgets('a reply with no readings is an error, not clean air',
        (t) async {
      await pump(t, () => load(() async => const {}, 6, 8));
      await t.pumpAndSettle();
      expect(find.text('Could not compare your nights'), findsOneWidget);
    });

    testWidgets('switched off: says so and asks for nothing', (t) async {
      SharedPreferences.setMockInitialValues({});
      var asked = false;
      await pump(
          t,
          () => load(() async {
                asked = true;
                return _reply(_air(6, 8));
              }, 6, 8));
      await t.pumpAndSettle();
      expect(find.text('Weather and air is off'), findsOneWidget);
      expect(asked, isFalse);
    });

    testWidgets('the Health card follows the weather switch', (t) async {
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: AirNightsEntryCard()),
      ));
      await t.pumpAndSettle();
      expect(find.text('Air and your nights'), findsOneWidget);
      await setWeatherEnabled(false);
      await t.pumpAndSettle();
      expect(find.text('Air and your nights'), findsNothing);
    });
  });
}

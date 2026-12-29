// Nights after bad-air days against nights after clean ones: which night a
// day's air is paired with, what counts as a bad-air day, when there are too
// few nights to say anything, and the screen's states. No network and no
// database: the air reply and the stored nights are handed in.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/compute/air_nights.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/integrations/weather.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/screens/air_nights.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// Day [i] of the period, counted from 2026-12-01.
String _day(int i) => dayLabelOf(DateTime(2026, 12, 1 + i));

final _now = DateTime(2026, 12, 24, 9);

/// Unix seconds of local hour [h] on [day], as the service stamps them.
int _at(String day, int h) {
  final d = DateTime.parse(day);
  return DateTime(d.year, d.month, d.day, h).millisecondsSinceEpoch ~/ 1000;
}

/// An hourly reply with [hours] readings of one value on each day.
Map _reply(Map<String, num?> byDay, {int hours = 24}) => {
      'hourly': {
        'time': [
          for (final d in byDay.keys)
            for (var h = 0; h < hours; h++) _at(d, h),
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

class _RefusingStore extends InMemorySharedPreferencesStore {
  _RefusingStore() : super.empty();
  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('daily mean', () {
    test('is the mean of the hours, per calendar day', () {
      final r = {
        'hourly': {
          'time': [for (var h = 0; h < 24; h++) _at('2026-12-01', h)],
          'pm2_5': [for (var h = 0; h < 24; h++) h < 12 ? 10 : 50],
        },
      };
      expect(dailyPm25(r, today: '2026-12-24'), {'2026-12-01': 30.0});
    });

    // The service gives one UTC offset for all 92 days, wrong on the far side
    // of a clock change. Only the phone's own zone may pick the day.
    test('the hour before local midnight and the one after are two days', () {
      final r = {
        'utc_offset_seconds': 50400,
        'hourly': {
          'time': [
            for (var h = 6; h < 24; h++) _at('2026-12-01', h),
            for (var h = 0; h < 18; h++) _at('2026-12-02', h),
          ],
          'pm2_5': [for (var i = 0; i < 36; i++) i < 18 ? 10 : 50],
        },
      };
      expect(dailyPm25(r, today: '2026-12-24'),
          {'2026-12-01': 10.0, '2026-12-02': 50.0});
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
    expect(u.queryParameters['timeformat'], 'unixtime');
  });

  group('pm25History', () {
    late List<Uri> asked;
    late MockClient client;
    setUp(() {
      asked = [];
      client = MockClient((req) async {
        asked.add(req.url);
        return http.Response(jsonEncode({'hourly': {}}), 200);
      });
    });

    test('on: one request with the location it was given', () async {
      SharedPreferences.setMockInitialValues({'integration_weather_on': true});
      final r = await pm25History(
          client: client, where: () async => (lat: 28.6, lon: 77.2));
      expect(r, isNotNull);
      expect(asked, hasLength(1));
      expect(asked.single.queryParameters['latitude'], '28.6');
    });

    test('never chosen: on', () async {
      SharedPreferences.setMockInitialValues({});
      expect(await weatherEnabled(), isTrue);
    });

    test('off: no location read and no request', () async {
      SharedPreferences.setMockInitialValues({'integration_weather_on': false});
      var located = false;
      final r = await pm25History(
          client: client,
          where: () async {
            located = true;
            return (lat: 28.6, lon: 77.2);
          });
      expect(r, isNull);
      expect(located, isFalse);
      expect(asked, isEmpty);
    });

    test('switched off during the location read: nothing is sent', () async {
      SharedPreferences.setMockInitialValues({'integration_weather_on': true});
      final r = await pm25History(
          client: client,
          where: () async {
            await setWeatherEnabled(false);
            return (lat: 28.6, lon: 77.2);
          });
      expect(r, isNull);
      expect(asked, isEmpty);
    });

    test('a refused off says so, and is off until the app closes', () async {
      SharedPreferences.setMockInitialValues({});
      await SharedPreferences.getInstance();
      SharedPreferencesStorePlatform.instance = _RefusingStore();
      expect(await setWeatherEnabled(false), isFalse);
      expect(weatherSwitch.value, isFalse);
      expect(await weatherEnabled(), isFalse);
    });

    test('no location is an error, and sends nothing', () async {
      SharedPreferences.setMockInitialValues({'integration_weather_on': true});
      await expectLater(pm25History(client: client, where: () async => null),
          throwsStateError);
      expect(asked, isEmpty);
    });
  });

  group('the screen', () {
    setUp(() =>
        SharedPreferences.setMockInitialValues({'integration_weather_on': true}));

    Future<AirNights?> load(Future<Map?> Function() fetch, int bad, int clean) =>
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

    testWidgets('switched off: says so', (t) async {
      await pump(t, () => load(() async => null, 6, 8));
      await t.pumpAndSettle();
      expect(find.text('Weather and air is off'), findsOneWidget);
    });

    testWidgets('numbers use the decimal mark of the language', (t) async {
      t.platformDispatcher.localesTestValue = const [Locale('de')];
      addTearDown(t.platformDispatcher.clearLocalesTestValue);
      await pump(t, () => load(() async => _reply(_air(6, 8)), 6, 8));
      await t.pumpAndSettle();
      expect(find.text('58,2 bpm'), findsOneWidget);
      expect(find.text('+3,1 bpm'), findsOneWidget);
      expect(find.textContaining('35,4'), findsOneWidget);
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

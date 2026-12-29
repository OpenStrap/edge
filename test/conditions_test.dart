// Heat, altitude and air on a finished workout: a line of context, never a number
// that changes. These hold the thresholds, the weather parsing, the rule that
// nothing leaves the phone unless the weather integration is already on, and
// that the summary draws the note only when there is something to say.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/gps/route_models.dart';
import 'package:openstrap_edge/integrations/weather.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/conditions.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

RoutePoint _pt(int i, {double? alt, double lat = 46.123, double lng = 8.456}) =>
    RoutePoint(seq: i, tsMs: 1000 * i, lat: lat, lng: lng, alt: alt);

WorkoutRoute _route(List<RoutePoint> pts) => WorkoutRoute(
      sessionId: 's1',
      points: pts,
      hr: const [],
      distanceMeters: 0,
      movingSec: 0,
      splitsKm: const [],
      splitsMi: const [],
    );

Map _reply(Map<String, num?> byHour) => {
      'hourly': {
        'time': byHour.keys.toList(),
        'apparent_temperature': byHour.values.toList(),
      },
    };

class _RouteRepo extends LocalRepository {
  _RouteRepo(this.route, {this.fail = false});
  final WorkoutRoute? route;
  final bool fail;
  @override
  Future<WorkoutRoute?> getWorkoutRoute(String id) async {
    if (fail) throw StateError('database is locked');
    return route;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('altitude', () {
    test('the median of the route, with too few points not a reading', () {
      expect(medianAltitudeM([for (var i = 0; i < 9; i++) _pt(i, alt: 2000)]),
          isNull);
      final pts = [
        for (var i = 0; i < 11; i++) _pt(i, alt: [10, 1900, 1800, 1850, 1700,
            1750, 1820, 1810, 1830, 1790, 5000][i].toDouble()),
        _pt(99), // no altitude: ignored, not a zero
      ];
      expect(medianAltitudeM(pts), 1810); // sorted middle of the eleven
    });

    test('an even count averages the two middle readings', () {
      // Five at 1490 and five at 1500 sit at 1495, under the 1500 m note line,
      // not at 1500 (the upper middle value).
      final even = [
        for (var i = 0; i < 10; i++) _pt(i, alt: i < 5 ? 1490.0 : 1500.0),
      ];
      expect(medianAltitudeM(even), 1495);
      expect(
          conditionFlags(
              (altitudeM: medianAltitudeM(even), feelsLikeC: null, aqi: null))
          .high, isFalse);
    });
  });

  group('thresholds', () {
    test('heat from 28 °C feels-like, altitude from 1500 m', () {
      ({bool hot, bool high, bool poorAir}) f(double? a, double? t) =>
          conditionFlags((altitudeM: a, feelsLikeC: t, aqi: null));
      expect(f(null, null), (hot: false, high: false, poorAir: false));
      expect(f(1499.9, 27.9), (hot: false, high: false, poorAir: false));
      expect(f(1500, 28), (hot: true, high: true, poorAir: false));
      expect(f(null, 35), (hot: true, high: false, poorAir: false));
    });

    test('poor air from AQI 101, and a missing reading is not clean or poor',
        () {
      bool poor(double? aqi) =>
          conditionFlags((altitudeM: null, feelsLikeC: null, aqi: aqi)).poorAir;
      expect(poor(100), isFalse);
      expect(poor(101), isTrue);
      expect(poor(156), isTrue);
      expect(poor(null), isFalse);
    });
  });

  group('feels-like from the weather service', () {
    final when = DateTime.utc(2026, 7, 14, 17, 40);

    test('picks the UTC hour of the workout', () {
      final r = _reply({
        '2026-07-14T16:00': 29.0,
        '2026-07-14T17:00': 31.4,
        '2026-07-14T18:00': 32.0,
      });
      expect(feelsLikeFrom(r, when), 31.4);
      // The same instant, written as a local time in another zone.
      expect(feelsLikeFrom(r, when.toLocal()), 31.4);
    });

    test('an hour with no reading is null, never a zero', () {
      expect(feelsLikeFrom(_reply({'2026-07-14T17:00': null}), when), isNull);
      expect(feelsLikeFrom(_reply({'2026-07-14T09:00': 20}), when), isNull);
      expect(feelsLikeFrom(const {}, when), isNull);
    });

    test('asks for the right days and survives every failure', () async {
      final now = DateTime.utc(2026, 7, 15, 9);
      late Uri asked;
      final ok = MockClient((req) async {
        asked = req.url;
        return http.Response(
            jsonEncode(_reply({'2026-07-14T17:00': 30.5})), 200);
      });
      expect(await feelsLikeAt(when, 46.1, 8.5, client: ok, now: now), 30.5);
      expect(asked.queryParameters['past_days'], '1'); // yesterday + today
      expect(asked.queryParameters['timezone'], 'GMT');
      expect(asked.queryParameters['latitude'], '46.1');

      // 30 hours ago crosses two UTC days, so it needs two past days.
      expect(
          await feelsLikeAt(when, 46.1, 8.5,
              client: ok, now: when.add(const Duration(hours: 30))),
          30.5);
      expect(asked.queryParameters['past_days'], '2');

      final bad = MockClient((_) async => http.Response('no', 500));
      expect(await feelsLikeAt(when, 46.1, 8.5, client: bad, now: now), isNull);
      final boom = MockClient((_) async => throw http.ClientException('offline'));
      expect(await feelsLikeAt(when, 46.1, 8.5, client: boom, now: now), isNull);

      // Too old for the service, and in the future: no request at all.
      var calls = 0;
      final counted = MockClient((_) async {
        calls++;
        return http.Response('{}', 200);
      });
      expect(
          await feelsLikeAt(DateTime.utc(2026, 1, 1), 1, 1,
              client: counted, now: now),
          isNull);
      expect(
          await feelsLikeAt(DateTime.utc(2026, 8, 1), 1, 1,
              client: counted, now: now),
          isNull);
      expect(calls, 0);
    });
  });

  group('air quality from the weather service', () {
    final when = DateTime.utc(2026, 7, 14, 17, 40);
    final now = DateTime.utc(2026, 7, 15, 9);

    test('one request, for the workout\'s UTC hour', () async {
      final asked = <Uri>[];
      final client = MockClient((req) async {
        asked.add(req.url);
        return http.Response(
            jsonEncode({
              'hourly': {
                'time': ['2026-07-14T16:00', '2026-07-14T17:00'],
                'us_aqi': [90, 156],
              },
            }),
            200);
      });
      expect(await aqiAt(when, 46.1, 8.5, client: client, now: now), 156);
      expect(asked, hasLength(1));
      expect(asked.single.host, 'air-quality-api.open-meteo.com');
      expect(asked.single.queryParameters['hourly'], 'us_aqi');
      expect(asked.single.queryParameters['past_days'], '1');
      expect(asked.single.queryParameters['timezone'], 'GMT');
    });

    test('no reading for the hour, or a failure, is null', () async {
      final gap = MockClient((_) async => http.Response(
          jsonEncode({
            'hourly': {
              'time': ['2026-07-14T17:00'],
              'us_aqi': [null],
            },
          }),
          200));
      expect(await aqiAt(when, 46.1, 8.5, client: gap, now: now), isNull);
      final bad = MockClient((_) async => http.Response('no', 500));
      expect(await aqiAt(when, 46.1, 8.5, client: bad, now: now), isNull);
    });
  });

  group('workoutConditions', () {
    final start = DateTime.utc(2026, 7, 14, 17, 40);
    final route = _route([for (var i = 0; i < 12; i++) _pt(i, alt: 1850)]);

    test('no route (an indoor session) has no conditions and asks nothing',
        () async {
      var asked = false;
      final c = await workoutConditions(null, start,
          weatherOn: () async => true,
          feelsLike: (_, _, _) async {
            asked = true;
            return 40;
          },
          airQuality: (_, _, _) async {
            asked = true;
            return 156;
          });
      expect(c, kNoConditions);
      expect(asked, isFalse);
    });

    test('with the weather integration off nothing leaves the phone', () async {
      var asked = false;
      final c = await workoutConditions(route, start,
          weatherOn: () async => false,
          feelsLike: (_, _, _) async {
            asked = true;
            return 40;
          },
          airQuality: (_, _, _) async {
            asked = true;
            return 156;
          });
      expect(asked, isFalse);
      expect(c.feelsLikeC, isNull);
      expect(c.aqi, isNull);
      expect(c.altitudeM, 1850); // altitude is already on the phone
    });

    test('with it on, only the rounded start point and the hour go out',
        () async {
      DateTime? at;
      double? lat, lon;
      final air = <(DateTime, double, double)>[];
      final c = await workoutConditions(route, start,
          weatherOn: () async => true,
          feelsLike: (w, a, o) async {
            at = w;
            lat = a;
            lon = o;
            return 31.0;
          },
          airQuality: (w, a, o) async {
            air.add((w, a, o));
            return 156;
          });
      expect((at, lat, lon), (start, 46.1, 8.5)); // ~11 km, not the doorstep
      expect(air, [(start, 46.1, 8.5)]); // the same, once
      expect(c, (altitudeM: 1850.0, feelsLikeC: 31.0, aqi: 156.0));
    });
  });

  group('the note on the summary', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });
    setUp(() => SharedPreferences.setMockInitialValues({}));

    Future<void> pumpNote(WidgetTester t, LocalRepository repo,
        {String? sessionId = 's1', Locale? locale}) async {
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      app.repo = repo;
      final r = ActivityResult(allActivities.first,
          start: DateTime.utc(2026, 7, 14, 17, 40),
          duration: const Duration(minutes: 45),
          sessionId: sessionId);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChangeNotifierProvider<AppState>.value(
            value: app, child: Scaffold(body: ConditionsNote(r))),
      ));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump();
    }

    final high = _route([for (var i = 0; i < 12; i++) _pt(i, alt: 1850)]);
    final low = _route([for (var i = 0; i < 12; i++) _pt(i, alt: 120)]);

    testWidgets('a high route says so', (t) async {
      await pumpNote(t, _RouteRepo(high));
      expect(find.textContaining('thinner air'), findsOneWidget);
      expect(find.textContaining('1,850'), findsOneWidget);
    });

    testWidgets('heat, altitude and air share one note; clean air adds nothing',
        (t) async {
      Future<void> pumpAir(double aqi) async {
        final app = AppState.forTesting()..repo = _RouteRepo(high);
        addTearDown(app.dispose);
        await t.pumpWidget(MaterialApp(
          key: ValueKey(aqi),
          theme: buildTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ChangeNotifierProvider<AppState>.value(
              value: app,
              child: Scaffold(
                  body: ConditionsNote(
                      ActivityResult(allActivities.first,
                          start: DateTime.utc(2026, 7, 14, 17, 40),
                          duration: const Duration(minutes: 45),
                          sessionId: 's1'),
                      read: (_, _) async =>
                          (altitudeM: 1850.0, feelsLikeC: 31.0, aqi: aqi)))),
        ));
        await t.pumpAndSettle();
      }

      await pumpAir(156);
      expect(find.byType(Text), findsOneWidget);
      expect(find.textContaining('Hot out'), findsOneWidget);
      expect(find.textContaining('thinner air'), findsOneWidget);
      expect(find.textContaining('Air quality was poor (AQI 156).'),
          findsOneWidget);
      await pumpAir(100);
      expect(find.textContaining('thinner air'), findsOneWidget);
      expect(find.textContaining('Air quality'), findsNothing);
    });

    testWidgets('and says it in the user\'s language', (t) async {
      await pumpNote(t, _RouteRepo(high), locale: const Locale('ru'));
      expect(find.textContaining('разреженный воздух'), findsOneWidget);
    });

    testWidgets('a draft saved later gets its note once it has a session id',
        (t) async {
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      app.repo = _RouteRepo(high);
      Widget host(String? id) => MaterialApp(
            theme: buildTheme(Brightness.light),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ChangeNotifierProvider<AppState>.value(
                value: app,
                child: Scaffold(
                    body: ConditionsNote(ActivityResult(allActivities.first,
                        start: DateTime.utc(2026, 7, 14, 17, 40),
                        duration: const Duration(minutes: 45),
                        sessionId: id)))),
          );
      Future<void> settle() async {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await t.pump();
      }

      await t.pumpWidget(host(null)); // the draft: nothing yet
      await settle();
      expect(find.byType(Text), findsNothing);
      await t.pumpWidget(host('s1')); // same state, now saved
      await settle();
      expect(find.textContaining('thinner air'), findsOneWidget);
    });

    testWidgets('a low route, no session id, no route, or a failed read: nothing',
        (t) async {
      for (final repo in [
        _RouteRepo(low),
        _RouteRepo(null),
        _RouteRepo(high, fail: true),
      ]) {
        await pumpNote(t, repo);
        expect(find.byType(Text), findsNothing);
      }
      await pumpNote(t, _RouteRepo(high), sessionId: null);
      expect(find.byType(Text), findsNothing);
    });
  });
}

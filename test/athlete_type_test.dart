// Athlete type: three axes, each high, low or unknown; a name only with all
// three; and the screen and Health card that show it.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/athlete_type.dart';
import 'package:openstrap_edge/compute/vo2max_standing_read.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/athlete_type.dart';
import 'package:openstrap_edge/ui2/screens/health_screen.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A whole minute, so the minute slots line up with the session.
const _now = 1800000000;

// The table's average for a man of 20 is 54.4.
const _man20 = <String, dynamic>{'age': 20, 'sex': 'm'};

AthleteReadings _r({double? vo2 = 60, double? hrr = 25, double? drift = 2,
        int hrrCount = 3, int driftCount = 3, AthleteType? previous}) =>
    AthleteReadings(
      vo2max: vo2,
      hrrBpm: hrr,
      hrrCount: hrr == null ? 0 : hrrCount,
      driftPct: drift,
      driftCount: drift == null ? 0 : driftCount,
      previous: previous,
    );

/// A session whose heart rate is 140 for the first [split] minutes, then
/// [later]. Minutes in [missing] have no point in the stored curve.
Map<String, dynamic> _run(int daysAgo,
    {String type = 'running',
    int minutes = 40,
    int split = 25,
    int later = 154,
    Set<int> missing = const {},
    Map<String, dynamic> extra = const {}}) {
  final start = _now - daysAgo * 86400;
  return {
    'type': type,
    'start_ts': start,
    'end_ts': start + minutes * 60,
    'trace_json': jsonEncode({
      'hr': [
        for (var i = 0; i < minutes; i++)
          if (!missing.contains(i))
            {'t': start + i * 60, 'v': i < split ? 140 : later},
      ],
    }),
    ...extra,
  };
}

void main() {
  group('type', () {
    test('every combination has its own name', () {
      const names = {
        (true, true, true): 'Gladiator',
        (true, true, false): 'Raider',
        (true, false, true): 'Knight',
        (true, false, false): 'Berserker',
        (false, true, true): 'Ranger',
        (false, true, false): 'Ninja',
        (false, false, true): 'Guardian',
        (false, false, false): 'Adventurer',
      };
      names.forEach((k, name) {
        final r = athleteTypeOf(
            _r(vo2: k.$1 ? 60 : 40, hrr: k.$2 ? 25 : 10, drift: k.$3 ? 2 : 9),
            _man20);
        expect(r.type?.label, name);
      });
    });

    test('on the line: engine and rebound are high, durability is not', () {
      final r = athleteTypeOf(_r(vo2: 54.4, hrr: 18, drift: 5), _man20);
      expect(r.axes[AthleteAxis.engine]!.high, isTrue);
      expect(r.axes[AthleteAxis.rebound]!.high, isTrue);
      expect(r.axes[AthleteAxis.durability]!.high, isFalse);
      final under = athleteTypeOf(_r(vo2: 54.3, hrr: 17.9, drift: 4.9), _man20);
      expect(under.axes[AthleteAxis.engine]!.high, isFalse);
      expect(under.axes[AthleteAxis.rebound]!.high, isFalse);
      expect(under.axes[AthleteAxis.durability]!.high, isTrue);
    });

    test('one unknown axis means no type and no closest change', () {
      for (final (r, axis) in [
        (_r(vo2: null), AthleteAxis.engine),
        (_r(hrr: null), AthleteAxis.rebound),
        (_r(drift: null), AthleteAxis.durability),
      ]) {
        final out = athleteTypeOf(r, _man20);
        expect(out.axes.containsKey(axis), isFalse);
        expect(out.measured, 2);
        expect(out.type, isNull);
        expect(out.closest, isNull);
      }
    });

    test('two readings are not enough for rebound or durability', () {
      final r = athleteTypeOf(_r(hrrCount: 2, driftCount: 2), _man20);
      expect(r.axes.keys, [AthleteAxis.engine]);
    });

    test('no age or sex leaves the engine unknown', () {
      for (final p in [
        <String, dynamic>{},
        {'age': 20},
        {'sex': 'm'},
      ]) {
        final r = athleteTypeOf(_r(), p);
        expect(r.axes.containsKey(AthleteAxis.engine), isFalse);
      }
    });

    test('the closest change is the smallest share of its threshold', () {
      expect(athleteTypeOf(_r(hrr: 18.5), _man20).closest, AthleteAxis.rebound);
      expect(athleteTypeOf(_r(vo2: 54), _man20).closest, AthleteAxis.engine);
      expect(athleteTypeOf(_r(drift: 5.1), _man20).closest,
          AthleteAxis.durability);
    });

    test('the average comes back out of the fitness age table', () {
      expect(vo2maxAverageFor(_man20), closeTo(54.4, 1e-6));
      expect(vo2maxAverageFor(const {'age': 80, 'sex': 'f'}),
          closeTo(28.3, 1e-6));
      expect(vo2maxAverageFor(const {'age': 80}), isNull);
    });
  });

  group('margin', () {
    test('with no previous side the plain line decides', () {
      expect(resolveAbove(null, 18, 18, 1), isTrue);
      expect(resolveAbove(null, 17.9, 18, 1), isFalse);
    });

    test('a side is kept inside the margin and lost past it', () {
      expect(resolveAbove(true, 17.5, 18, 1), isTrue);
      expect(resolveAbove(true, 17, 18, 1), isTrue);
      expect(resolveAbove(true, 16.9, 18, 1), isFalse);
      expect(resolveAbove(false, 18.5, 18, 1), isFalse);
      expect(resolveAbove(false, 19, 18, 1), isFalse);
      expect(resolveAbove(false, 19.1, 18, 1), isTrue);
    });

    test('every axis holds its side, durability the other way round', () {
      AthleteType? type(AthleteType was, double vo2, double hrr, double drift) =>
          athleteTypeOf(
                  _r(vo2: vo2, hrr: hrr, drift: drift, previous: was), _man20)
              .type;
      // Just past all three lines, from both ends.
      expect(type(AthleteType.gladiator, 53.6, 17.2, 5.4), AthleteType.gladiator);
      expect(type(AthleteType.adventurer, 55.2, 18.8, 4.6), AthleteType.adventurer);
      // Clearly past them.
      expect(type(AthleteType.gladiator, 53.2, 16.8, 5.6), AthleteType.adventurer);
      expect(type(AthleteType.adventurer, 55.6, 19.2, 4.4), AthleteType.gladiator);
    });

    test('the stored sides read back as the same type, junk as none', () {
      for (final t in AthleteType.values) {
        expect(AthleteType.fromSides(t.sides), t);
      }
      expect(AthleteType.fromSides(null), isNull);
      expect(AthleteType.fromSides('HH'), isNull);
    });
  });

  group('readings', () {
    AthleteReadings read(List<Map<String, dynamic>> rows) =>
        readAthleteReadings(rows, nowSec: _now);

    test('nothing stored reads as nothing', () {
      final r = read(const []);
      expect(r.vo2max, isNull);
      expect(r.hrrBpm, isNull);
      expect(r.driftPct, isNull);
    });

    test('medians and counts', () {
      final r = read([
        for (final (i, v) in [30.0, 12.0, 20.0].indexed)
          {
            'type': 'yoga',
            'start_ts': _now - (i + 1) * 86400,
            'hrr_bpm': v,
            'vo2max_estimate': v + 20,
          },
      ]);
      expect(r.hrrBpm, 20);
      expect(r.hrrCount, 3);
      expect(r.vo2max, 40);
    });

    test('drift is read from the stored curve', () {
      // After the 10 minute warm-up: 15 min at 140, 15 min at 154.
      final r = read([_run(1)]);
      expect(r.driftPct, closeTo(10, 1e-6));
      expect(r.driftCount, 1);
    });

    test('a hole in the curve stays a hole', () {
      // 7 of the first 15 minutes are gone: too thin to compare halves.
      final r = read([
        _run(1, missing: {12, 13, 14, 15, 16, 17, 18}),
      ]);
      expect(r.driftCount, 0);
    });

    test('games, short, unreadable and unfinished sessions give no drift', () {
      final r = read([
        _run(1, type: 'tennis'),
        _run(2, type: 'rucking'),
        _run(3, minutes: 29, split: 15),
        _run(4, extra: {'trace_json': '{broken'}),
        _run(5, extra: {'trace_json': null}),
        _run(6, extra: {'end_ts': null}),
      ]);
      expect(r.driftCount, 0);
      expect(r.driftPct, isNull);
    });

    test('private and older than 90 days stay out', () {
      final r = read([
        _run(1, extra: {'private': 1, 'hrr_bpm': 20.0}),
        _run(91, extra: {'hrr_bpm': 20.0}),
      ]);
      expect(r.driftCount, 0);
      expect(r.hrrCount, 0);
    });

    test('a loaded walk counts for rebound but not for the engine', () {
      final r = read([
        for (var i = 1; i <= 3; i++)
          _run(i,
              type: 'rucking',
              extra: {'hrr_bpm': 20.0, 'vo2max_estimate': 40.0}),
      ]);
      expect(r.hrrCount, 3);
      expect(r.vo2max, isNull);
    });
  });

  group('screens', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.reload();
    });

    Future<void> pump(WidgetTester t, Widget home) async {
      t.view.physicalSize = const Size(800 * 3, 4000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: home,
      ));
      await t.pumpAndSettle();
    }

    testWidgets('a full type shows its name, line, sides and closest change',
        (t) async {
      await pump(t,
          AthleteTypeScreen(data: athleteTypeOf(_r(hrr: 18.5), _man20)));
      expect(find.text('Gladiator'), findsOneWidget);
      expect(
          find.text('High power, fast regen, strong endurance.'),
          findsOneWidget);
      for (final axis in ['Power', 'Regen', 'Endurance']) {
        expect(find.text(axis), findsOneWidget);
      }
      expect(find.text('High'), findsNWidgets(3));
      expect(find.text('Low'), findsNothing);
      expect(find.text('18.5'), findsNothing);
      expect(find.text('Closest change: Regen'), findsOneWidget);
      expect(
          find.text('Estimated from your last 90 days of data. '
              'Adapts as you train.'),
          findsOneWidget);
      expect(find.textContaining('estimates'), findsNothing);
    });

    testWidgets('a low axis says Low', (t) async {
      await pump(
          t, AthleteTypeScreen(data: athleteTypeOf(_r(drift: 9), _man20)));
      expect(find.text('Raider'), findsOneWidget);
      expect(find.text('High'), findsNWidgets(2));
      expect(find.text('Low'), findsOneWidget);
    });

    testWidgets('a missing axis: no name, and what it needs', (t) async {
      await pump(t,
          AthleteTypeScreen(data: athleteTypeOf(_r(hrr: null), _man20)));
      expect(find.text('No type yet'), findsOneWidget);
      expect(find.textContaining('2 of 3 measured'), findsOneWidget);
      expect(find.text('Needs 3 workouts with heart rate after they end'),
          findsOneWidget);
      expect(find.text('High'), findsNWidgets(2));
      expect(find.textContaining('Closest change'), findsNothing);
    });

    testWidgets('nothing measured: all three say so', (t) async {
      await pump(t, const AthleteTypeScreen(data: AthleteResult({})));
      expect(find.textContaining('0 of 3 measured'), findsOneWidget);
      expect(find.textContaining('Needs '), findsNWidgets(3));
    });

    testWidgets('a failed read is an error with a retry, not an empty state',
        (t) async {
      // No repository above the screen, so its read fails.
      await pump(t, const AthleteTypeScreen());
      expect(find.text('This could not be read'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('No type yet'), findsNothing);
    });

    testWidgets('the Health card: name, partial count, unread, Vitals only',
        (t) async {
      Widget health(AthleteReadings? a) => Scaffold(
          body: HealthScreen(
              key: UniqueKey(), data: HealthData(profile: _man20, athlete: a)));
      await pump(t, health(_r()));
      expect(find.text('Athlete type'), findsOneWidget);
      expect(find.text('Gladiator'), findsOneWidget);

      await pump(t, health(_r(drift: null)));
      expect(find.text('2 of 3 measured'), findsOneWidget);

      await pump(t, health(null));
      expect(find.text('Athlete type'), findsNothing);

      VitalsOnlyMode.instance.set(true);
      addTearDown(() => VitalsOnlyMode.instance.set(false));
      await pump(t, health(_r()));
      expect(find.text('Athlete type'), findsNothing);
    });
  });
}

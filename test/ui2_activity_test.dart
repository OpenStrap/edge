// The activity experience: catalogue, archetypes, strength maths, and the
// screens that render them.
//
// Three things this file is actually protecting:
//
//   1. Every activity has a published MET — bar the one catch-all row that
//      names no activity for one to apply to — and every archetype has a
//      screen, so the "different visual centre of gravity" claim is
//      checkable, not a design-doc assertion.
//   2. Volume never counts a bodyweight set as zero kilos. That single null
//      is why `load_kg` is nullable in the schema.
//   3. No screen renders a bare em-dash. Absence is a StatusCard, and the
//      widget tests sweep for the dash directly.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show SetRow;
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/gps/gps_source.dart';
import 'package:openstrap_edge/gps/route_math.dart' show haversineMeters;
import 'package:openstrap_edge/gps/route_models.dart'
    show RoutePoint, RouteVertex, GpsSample;
import 'package:openstrap_edge/gps/route_tracker.dart' show RouteTracker;
import 'package:openstrap_edge/ui2/activity/live_map.dart';
import 'package:openstrap_edge/ui2/activity/tiles.dart'
    show kLiveMapDefault, liveMapOn, setLiveMapOn;
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/day_strain.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/activity/picker.dart';
import 'package:openstrap_edge/ui2/activity/poster.dart';
import 'package:openstrap_edge/ui2/activity/setup.dart';
import 'package:openstrap_edge/ui2/activity/share.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/activity/zones.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../tool/wger_weightlifting_selection.dart';

// ── deterministic fixtures ─────────────────────────────────────────────────

final _start = DateTime(2026, 5, 20, 7, 15);

Activity _first(Arch a) =>
    allActivities.firstWhere((x) => archOf(x) == a);

List<double> _series(int n, double base, double amp) =>
    [for (var i = 0; i < n; i++) base + (i * 37 % 23) - (i % 5) * amp];

final _sets = <LoggedSet>[
  LoggedSet('bench_press', 8,
      loadKg: 80, rpe: 7, at: _start.add(const Duration(minutes: 3))),
  LoggedSet('bench_press', 7,
      loadKg: 82.5, rpe: 8, at: _start.add(const Duration(minutes: 6))),
  LoggedSet('triceps_pushdown', 12,
      loadKg: 30, rpe: 7, at: _start.add(const Duration(minutes: 12))),
  LoggedSet('pull_up', 9, rpe: 8, at: _start.add(const Duration(minutes: 18))),
];

/// A fully-populated result for [arch] — every archetype's own data present,
/// so each archetype renders its defining object rather than nine StatusCards.
ActivityResult _result(Arch arch) {
  final a = _first(arch);
  return ActivityResult(
    a,
    start: _start,
    duration: const Duration(minutes: 45, seconds: 28),
    avgHr: 148,
    maxHr: 176,
    calories: 612,
    strain: 12.4,
    hr: _series(120, 150, 3),
    zoneMinutes: const [4, 9, 17, 11, 4],
    route: arch == Arch.route || arch == Arch.journey
        ? [for (var i = 0; i < 60; i++) Offset(.1 + i / 75, .5 + (i % 9) / 30)]
        : const [],
    routePace: arch == Arch.route
        ? [for (var i = 0; i < 60; i++) (i % 10) / 10]
        : null,
    distanceKm: arch == Arch.route || arch == Arch.journey ? 8.72 : null,
    elevationM: arch == Arch.journey ? _series(80, 900, 12) : const [],
    gainM: arch == Arch.journey ? 642 : null,
    lossM: arch == Arch.journey ? 618 : null,
    splits: arch == Arch.route
        ? const [
            KmSplit(1, 308, avgHr: 152),
            KmSplit(1, 307, avgHr: 156),
            KmSplit(1, 312, avgHr: 162),
            KmSplit(1, 298, avgHr: 176),
          ]
        : const [],
    strength: arch == Arch.strength ? StrengthLog(_sets) : StrengthLog.empty,
    lapSecs: arch == Arch.laps ? const [38, 40, 41, 43, 45, 52] : const [],
    poolLengthM: arch == Arch.laps ? 25 : null,
    stroke: arch == Arch.laps ? 'Free' : null,
    rounds: arch == Arch.interval
        ? const [
            IntervalRound(45, 30, avgHr: 154),
            IntervalRound(45, 30, avgHr: 161),
            IntervalRound(45, 30, avgHr: 168),
            IntervalRound(45, 30, avgHr: 172),
          ]
        : const [],
    poses: arch == Arch.flow
        ? const ['Mountain', 'Plank', 'Warrior II']
        : const [],
    breathsPerMin: arch == Arch.flow ? 6.2 : null,
    gameScore: arch == Arch.match ? const [(6, 4), (4, 6)] : const [],
  );
}

/// A strength session finishes from its pause, and asks once.
Future<void> _finishStrength(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel('Pause'));
  await tester.pump();
  await tester.tap(find.widgetWithText(BigButton, 'Finish session'));
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  await tester.tap(find.widgetWithText(BigButton, 'Finish session').last);
}

Widget _frame(Widget child, Brightness b, double scale) => MediaQuery(
      data: MediaQueryData(textScaler: TextScaler.linear(scale)),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(b),
        home: child,
      ),
    );

Future<void> _loadType() async {
  final files = Directory('assets/fonts/Manrope')
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.ttf'));
  for (final family in const ['Manrope', '.SF Pro Text']) {
    final loader = FontLoader(family);
    for (final f in files) {
      loader.addFont(f
          .readAsBytes()
          .then((b) => ByteData.sublistView(Uint8List.fromList(b))));
    }
    await loader.load();
  }
}

/// Enough repo for [DayStrainData.load]: the persisted strain curve and the
/// day's wear, which is all that screen reads.
class _StrainRepo extends LocalRepository {
  final List<Map<String, Object?>> curve;
  _StrainRepo(this.curve);
  int dayReads = 0;

  @override
  Future<List<String>> availableDays() async {
    dayReads++;
    return const ['2026-05-19', '2026-05-20'];
  }

  @override
  Future<Map<String, dynamic>> getDayStrain(String date) async => {
        'curve': curve,
        'strain': 12.4,
        'zones': const {},
        'hr': const {'max': 168},
        'max_hr_used': 190,
      };

  @override
  Future<Map<String, dynamic>> getDayWear(String date) async =>
      const {'worn_min': 600, 'coverage_pct': 42};
}


void main() {
  // ── the catalogue ────────────────────────────────────────────────────────
  group('catalogue', () {
    test('eight groups, ~70 activities, no duplicate names', () {
      expect(activityLibrary.length, 8);
      expect(allActivities.length, greaterThanOrEqualTo(65));
      final names = allActivities.map((a) => a.name).toSet();
      expect(names.length, allActivities.length,
          reason: 'a duplicate name would collide in activityByName');
      for (final g in activityLibrary) {
        expect(g.items, isNotEmpty, reason: '${g.name} is empty');
      }
    });

    test('every activity carries a physiologically plausible MET, or none',
        () {
      for (final a in allActivities) {
        final met = a.met;
        if (met == null) continue;
        expect(met, greaterThanOrEqualTo(1.0), reason: a.name);
        expect(met, lessThanOrEqualTo(25.0), reason: a.name);
      }
      // A null MET is not a gap to be filled later — it is the catch-all row
      // saying it was told nothing, or a named sport the compendium has no
      // row for. Pinned by name, or the exception quietly becomes a habit.
      final unpriced = allActivities.where((a) => a.met == null).toList();
      expect(unpriced.map((a) => a.name),
          ['Nordic walking', 'Padel', 'Pickleball', 'General workout']);
    });

    test('nordic walking is a GPS distance walk with no invented MET', () {
      final a = activityByName('nordic_walking')!;
      expect(a.name, 'Nordic walking');
      expect(a.gps, isTrue);
      expect(a.met, isNull);
    });

    test('padel, skateboarding and push-ups resolve by their stored keys', () {
      final padel = activityByName('padel')!;
      expect(padel.met, isNull, reason: 'no compendium row for padel');
      expect(archOf(padel), Arch.match);
      final skate = activityByName('skateboarding')!;
      expect(skate.met, 5.0, reason: 'compendium 15580');
      expect(skate.track, Track.duration);
      expect(skate.gait, isFalse, reason: 'pushing off is not walking');
      expect(exerciseByKey('push_up')?.label, 'Push-up');
    });

    test('Intimacy is a normal entry with a privacy default', () {
      final it = allActivities.firstWhere((a) => a.name == 'Intimacy');
      expect(it.met, 5.8);
      expect(it.private, isTrue);
      // Not special-cased anywhere: it resolves through the same lookup.
      expect(activityByName('intimacy')?.name, 'Intimacy');
    });

    test('Bowling cites a compendium row, General workout cites none', () {
      // 15092 "bowling, indoor, bowling alley", not 15090's bare 3.0 — and it
      // stays out of `_sports`, so a bowling night reports as a session
      // rather than as a match's worth of effort. `Arch.match` opens a
      // two-sided scorer, and bowling has no opponent to score against.
      final bowling = activityByName('bowling')!;
      expect(bowling.met, 3.8);
      expect(archOf(bowling), Arch.basic);
      // Rowing has no pool and no GPS: a heart-rate session, never laps.
      expect(archOf(activityByName('Rowing')!), Arch.basic);
      expect(archOf(activityByName('Swimming')!), Arch.laps);
      // The catch-all names no activity, so no MET can be honest for it, so
      // no calorie estimate is offered up front. 02060 "health club exercise,
      // general" was the near miss and it prices a gym session — which is not
      // what this row means.
      final general = activityByName('general_workout')!;
      expect(general.met, isNull);
      expect(general.kcal(80, 45), isNull,
          reason: 'a weight is not enough to price an unnamed session');
      expect(general.track, Track.duration);
    });

    test('quick start entries all exist in the library', () {
      for (final q in quickStart) {
        expect(activityByName(q.typeKey)?.name, q.name);
      }
    });

    test('activityByName tolerates display names and unknown types', () {
      expect(activityByName('Weight training')?.track, Track.sets);
      expect(activityByName('weight_training')?.track, Track.sets);
      expect(activityByName('underwater basket weaving'), isNull);
      expect(activityByName(null), isNull);
    });

    test('the offline strength catalogue keeps old keys and wger provenance',
        () {
      expect(coreExerciseCount, 20);
      expect(calisthenicsExerciseCount, 52);
      expect(wgerExerciseCount, wgerWeightliftingSelection.length);
      expect(
          {for (final e in exerciseLibrary.where((e) => e.fromWger))
            e.sourceId: e.label},
          wgerWeightliftingSelection,
          reason: 'only explicitly reviewed lifting additions may ship');
      expect(
          exerciseLibrary,
          hasLength(coreExerciseCount +
              calisthenicsExerciseCount +
              wgerExerciseCount));
      expect(exerciseLibrary.map((e) => e.key).toSet(),
          hasLength(exerciseLibrary.length),
          reason: 'a duplicate key would merge two exercises in history');
      expect(exerciseByKey('bench_press')?.label, 'Bench press',
          reason: 'existing set-history keys must remain stable');

      final arnold = exerciseLibrary
          .firstWhere((e) => e.label == 'Arnold Shoulder Press');
      expect(arnold.fromWger, isTrue);
      expect(arnold.matches('Schwarzenegger', 'en'), isTrue,
          reason: 'search includes upstream aliases');
      expect(arnold.labelFor('de'), 'Arnold Press');
      expect(arnold.sourceId, isNotEmpty);
      expect(arnold.sourceUrl,
          'https://wger.de/api/v2/exerciseinfo/?uuid=${arnold.sourceId}');
      expect(arnold.sourceCredits.map((credit) => credit.author),
          containsAll({'trzr23', 'wgerjhn'}),
          reason: 'base data and translated labels have separate authors');
      const allowedLicenses = {
        'CC-BY-SA 3':
            'https://creativecommons.org/licenses/by-sa/3.0/deed.en',
        'CC-BY-SA 4':
            'https://creativecommons.org/licenses/by-sa/4.0/deed.en',
        'CC0': 'http://creativecommons.org/publicdomain/zero/1.0/',
      };
      expect(
          exerciseLibrary
              .where((e) => e.fromWger)
              .every((e) =>
                  e.sourceCredits.isNotEmpty &&
                  e.sourceCredits.every((credit) =>
                      allowedLicenses[credit.licenseName] ==
                      credit.licenseUrl)),
          isTrue);
    });

    test('the core lifts are named and searchable in the shipped languages',
        () {
      for (final (i, e) in exerciseLibrary
          .take(coreExerciseCount + calisthenicsExerciseCount)
          .indexed) {
        // Thai keeps the English names; the calisthenics lifts have none in
        // hi or zh yet.
        for (final code in [
          ...['de', 'es', 'fr', 'it', 'pt'],
          if (i < coreExerciseCount) ...['hi', 'zh'],
        ]) {
          expect(e.localizedLabels[code], isNotEmpty,
              reason: '${e.key} has no $code name');
        }
      }
      final bench = exerciseByKey('bench_press')!;
      expect(bench.labelFor('de'), 'Bankdrücken');
      expect(bench.matches('Bankdrücken', 'de'), isTrue);
      expect(bench.matches('soulevé', 'fr'), isFalse);
      expect(exerciseByKey('deadlift')!.matches('soulevé', 'fr'), isTrue);
      expect(bench.labelFor('pt'), 'Supino reto');
      expect(bench.matches('supino', 'pt'), isTrue);
      // Accents are optional when searching.
      expect(exerciseByKey('hanging_leg_raise')!.matches('elevacao', 'pt'),
          isTrue);
      expect(exerciseByKey('deadlift')!.matches('souleve', 'fr'), isTrue);
      expect(searchFold('Elevação Pélvica'), 'elevacao pelvica');
      // The same accents typed as separate combining marks.
      expect(searchFold('Eleva\u0063\u0327a\u0303o'), 'elevacao');
      expect(bench.labelFor('zh'), '卧推');
      // Russian ё is usually typed as е.
      expect(bench.matches('жим лежа', 'ru'), isTrue);
    });

    test('calisthenics lifts are bodyweight, searchable and off the short list',
        () {
      final calisthenics = exerciseLibrary
          .skip(coreExerciseCount)
          .take(calisthenicsExerciseCount)
          .toList();
      expect(
          calisthenics.map((e) => e.key),
          containsAll([
            'handstand_push_up',
            'pike_push_up',
            'chin_up',
            'muscle_up',
            'inverted_row',
            'pistol_squat',
            'toes_to_bar',
            'lunge',
            'glute_bridge',
            'calf_raise',
            'sit_up',
            'superman',
          ]));
      for (final e in calisthenics) {
        expect(e.bodyweight, isTrue,
            reason: '${e.key} starts at bodyweight, not the last kilos');
        expect(e.fromWger, isFalse);
        expect(e.labelFor('ru'), matches(RegExp('[А-Яа-яЁё]')),
            reason: '${e.key} has no Russian name');
      }
      final shortList = exerciseLibrary.take(coreExerciseCount);
      expect(shortList, contains(exerciseByKey('dip')),
          reason: 'dips are an everyday lift, next to push-ups and pull-ups');
      expect(shortList, isNot(contains(exerciseByKey('muscle_up'))),
          reason: 'the short list stays the everyday lifts');

      final dip = exerciseByKey('dip')!;
      expect(dip.bodyweight, isTrue);
      expect(dip.matches('dips', 'en'), isTrue);
      expect(dip.equipment, ['Parallel bars'],
          reason: 'a dip needs bars, as a pull-up does');
      expect(dip.labelFor('it'), 'Dip alle parallele');
      expect(exerciseByKey('handstand_push_up')!.matches('HSPU', 'en'), isTrue);
      expect(exerciseByKey('muscle_up')!.step, exerciseByKey('pull_up')!.step,
          reason: 'muscle-ups are loaded with a belt like pull-ups');
      expect(
          exerciseByKey('inverted_row')!.matches('australian', 'en'), isTrue);
      expect(exerciseByKey('chin_up')!.labelFor('ru'),
          'Подтягивания обратным хватом');
      expect(
          exerciseByKey('pistol_squat')!.matches('one-leg squat', 'en'), isTrue);
      expect(exerciseByKey('push_up')!.matches('dips', 'en'), isFalse,
          reason: 'aliases must not pull other lifts into a dips search');
    });

    test('a search finds a lift with or without its hyphen or space', () {
      Set<String> found(String q, [String code = 'en']) => {
            for (final e in exerciseLibrary)
              if (e.matches(q, code)) e.key,
          };
      for (final q in ['pullup', 'pull up', 'pull-up', 'Pull-Ups', 'pullups']) {
        expect(found(q), contains('pull_up'), reason: q);
      }
      expect(found('pushup'), found('push-up'));
      expect(found('chinup'), contains('chin_up'));
      expect(found('muscleup'), {'muscle_up'});
      expect(found('stepup', 'it'), contains('step_up'));
      expect(found('one arm pushup'), {'one_arm_push_up'});
      for (final q in ['singlearm', 'single-arm', '(single-arm)']) {
        expect(searchHit('Bent Over Rows (Single Arm)', q), isTrue, reason: q);
      }
      // Joined words must not make new ones.
      expect(searchHit('and ips', 'dip'), isFalse);
      expect(searchHit('Cable core', 'ecore'), isFalse);
      expect(found('-'), isNot(isEmpty)); // a plain match, not everything
      expect(found('zzz'), isEmpty);
    });

    test('the lifting catalogue excludes other workouts and mobility drills', () {
      final labels = exerciseLibrary.map((e) => e.label).toSet();
      for (final excluded in [
        'Walking', 'Cycling', 'Zone 2 Running', 'Treadmill Cardio',
        'Cool-Down Swim', 'Guided or free meditation', '90/90 Breathing',
        'Cobra Stretch', 'Yoga exercise: Cow-cat',
      ]) {
        expect(labels, isNot(contains(excluded)), reason: excluded);
      }
      expect(exerciseLibrary.any((e) => e.category == 'Cardio'), isFalse);
      expect(labels, containsAll([
        'Bench press', 'Back squat', 'Deadlift', 'Arnold Shoulder Press',
        'Dumbbell Romanian Deadlift', 'Leg Extension', 'Cable Curls',
        'Barbell Lunges Walking',
      ]));
    });

    test('kcal is MET × 3.5 × kg / 200 × min, and null without a weight', () {
      final run = activityByName('running')!;
      // 9.8 × 3.5 × 70 / 200 × 30 = 360.15
      expect(run.kcal(70, 30), 360);
      expect(run.kcal(null, 30), isNull);
      expect(run.kcal(0, 30), isNull,
          reason: 'a zero weight is a missing weight, not a weightless user');
    });
  });

  // ── archetypes ───────────────────────────────────────────────────────────
  group('archetypes', () {
    test('every activity maps to an archetype', () {
      for (final a in allActivities) {
        expect(Arch.values, contains(archOf(a)), reason: a.name);
      }
    });

    test('all nine archetypes are reachable from the catalogue', () {
      final seen = allActivities.map(archOf).toSet();
      expect(seen, hasLength(Arch.values.length),
          reason: 'unreachable: '
              '${Arch.values.where((x) => !seen.contains(x)).toList()}');
    });

    test('named exceptions beat the tracking mode', () {
      // Hiking is tracked by distance but is about the climb.
      expect(archOf(activityByName('hiking')!), Arch.journey);
      // Swimming is tracked by distance but is about the lap.
      expect(archOf(activityByName('swimming')!), Arch.laps);
      expect(archOf(activityByName('tennis')!), Arch.match);
      expect(archOf(activityByName('running')!), Arch.route);
      expect(archOf(activityByName('yoga')!), Arch.flow);
      expect(archOf(activityByName('hiit')!), Arch.interval);
      expect(archOf(activityByName('weight_training')!), Arch.strength);
      expect(archOf(activityByName('golf')!), Arch.basic);
    });

    test('every gps activity has a summary that shows the route', () {
      // golf used to record a route into a basic summary with no map and no
      // gpx export, so the track was stored but never visible.
      for (final a in allActivities.where((a) => a.gps)) {
        expect(archOf(a), anyOf(Arch.route, Arch.journey), reason: a.name);
      }
    });

    test('every archetype has a live screen', () {
      for (final arch in Arch.values) {
        expect(liveFor(_first(arch)), isA<Widget>());
      }
    });

    test('other workout types keep their own live screens', () {
      expect(liveFor(activityByName('weight_training')!), isA<LiveStrength>());
      expect(liveFor(activityByName('running')!), isA<LiveMeasured>());
      expect(liveFor(activityByName('cycling')!), isA<LiveMeasured>());
      expect(liveFor(activityByName('swimming')!), isA<LiveSwim>());
      expect(liveFor(activityByName('yoga')!), isA<LiveFlow>());
      expect(liveFor(activityByName('hiit')!), isA<LiveInterval>());
    });

    test('there is no power archetype, and the machines that claimed it are '
        'heart-rate sessions', () {
      expect([for (final a in Arch.values) a.name], isNot(contains('power')));
      for (final key in const [
        'indoor_bike',
        'treadmill',
        'elliptical',
        'stair_climber',
      ]) {
        expect(archOf(activityByName(key)!), Arch.basic,
            reason: '$key has no power meter and no indoor distance');
      }
    });

    test('hard minutes are Z4 + Z5, and absent without a zone split', () {
      final r = _result(Arch.match);
      expect(r.hardMinutes, closeTo(15, .001)); // 11 + 4
      expect(
          ActivityResult(_first(Arch.match),
                  start: _start, duration: const Duration(minutes: 20))
              .hardMinutes,
          isNull,
          reason: 'nobody counted is not zero hard minutes');
    });
  });

  // ── strength maths ───────────────────────────────────────────────────────
  group('strength', () {
    test('volume excludes unloaded sets and says so', () {
      const log = StrengthLog([]);
      expect(log.volumeKg, isNull);

      final full = StrengthLog(_sets);
      // 80×8 + 82.5×7 + 30×12 = 640 + 577.5 + 360 = 1577.5; the pull-up is out.
      expect(full.volumeKg, closeTo(1577.5, .001));
      expect(full.hasUnloadedSets, isTrue);
      expect(full.setCount, 4);
      expect(full.repCount, 36);
      expect(full.exercises,
          ['bench_press', 'triceps_pushdown', 'pull_up']);
    });

    test('the share card converts strength volume to the reader\'s units, '
        'never a bare kg number under imperial', () {
      final r = ActivityResult(_first(Arch.strength),
          start: _start,
          duration: const Duration(minutes: 40),
          strength: StrengthLog(_sets));
      final u = UnitsController.seed(UnitSystem.imperial);
      final volumeLb = u.weightValue(StrengthLog(_sets).volumeKg!).round();

      final stat = shareStats(r, u).firstWhere((s) => s.$1 == 'Volume');
      expect(stat.$2, '${grouped(volumeLb)} lb');

      final hero = shareHero(r, u);
      expect(hero.$2, 'lb');
      expect(hero.$1, grouped(volumeLb));
    });

    test('an imported session without a route keeps its distance', () {
      ActivityResult run({double? distanceKm}) =>
          ActivityResult(_first(Arch.route),
              start: _start,
              duration: const Duration(minutes: 30),
              distanceKm: distanceKm,
              enteredKm: 5);
      expect(sessionStats(run(), UnitsController.seed(UnitSystem.metric)),
          contains(('Distance', '5.00 km')));
      // A measured one is the hero, so it is not listed twice.
      expect(sessionStats(run(distanceKm: 5.02), null).map((s) => s.$1),
          isNot(contains('Distance')));
    });

    test('a climb follows the unit setting: feet next to miles, never a '
        'bare m that reads as miles', () {
      final r = ActivityResult(_first(Arch.journey),
          start: _start,
          duration: const Duration(hours: 1),
          distanceKm: 5.02,
          gainM: 120);
      final imperial = UnitsController.seed(UnitSystem.imperial);
      final metric = UnitsController.seed(UnitSystem.metric);

      expect(sessionStats(r, imperial), contains(('Elevation', '+394 ft')));
      expect(sessionStats(r, metric), contains(('Elevation', '+120 m')));
      expect(shareStats(r, imperial).firstWhere((s) => s.$1 == 'Elevation').$2,
          '+394 ft');
      expect(shareHero(r, imperial).$3, '+394 ft elevation');
      expect(shareHero(r, metric).$3, '+120 m elevation');
    });

    test('a bodyweight-only session has no volume, not zero volume', () {
      final log = StrengthLog([
        LoggedSet('pull_up', 8, at: _start),
        LoggedSet('plank', 1, at: _start),
      ]);
      expect(log.volumeKg, isNull,
          reason: 'zero would claim a real session did no work');
      expect(log.setCount, 2);
    });

    test('top set is the heaviest, ties broken by reps', () {
      expect(StrengthLog(_sets).topSet?.loadKg, 82.5);
      final tie = StrengthLog([
        LoggedSet('bench_press', 5, loadKg: 100, at: _start),
        LoggedSet('bench_press', 6, loadKg: 100, at: _start),
      ]);
      expect(tie.topSet?.reps, 6);
    });

    test('Epley 1RM, and null without a load', () {
      final s = LoggedSet('bench_press', 6, loadKg: 100, at: _start);
      expect(oneRepMax(s), closeTo(120, .001)); // 100 × (1 + 6/30)
      expect(oneRepMax(LoggedSet('pull_up', 6, at: _start)), isNull);
      expect(oneRepMax(LoggedSet('pull_up', 5, loadKg: 20, at: _start)), isNull,
          reason: 'the belt is not the whole load, and the body is not known');
      expect(oneRepMax(null), isNull);
      expect(oneRepMax(LoggedSet('leg_press', 30, loadKg: 100, at: _start)),
          isNull,
          reason: 'the equation does not hold for a set of thirty');
    });

  });

  // ── the live feed ────────────────────────────────────────────────────────
  group('live feed', () {
    test('the session average comes from the curve, not the last sample', () {
      // The bug this replaces: `avgHr: feed.hr` — whatever the strap happened
      // to be reading when the user pressed stop, labelled "Avg HR".
      const f = LiveFeed(hr: 190, hrCurve: [120, 130, 140]);
      expect(f.avgHr, 130);
      expect(const LiveFeed(hr: 190).avgHr, isNull,
          reason: 'no curve means no average — not the instant');
    });

    test('lap count is derived from lap seconds, so they cannot disagree',
        () {
      final r = ActivityResult(_first(Arch.laps),
          start: _start,
          duration: const Duration(minutes: 10),
          lapSecs: const [40, 80]);
      expect(r.lapCount, 2);
    });

    test('an unfinished session survives being killed', () async {
      SharedPreferences.setMockInitialValues(const {});
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);

      final d = LiveDraft.begin(activityByName('swimming')!, weightKg: 72.4);
      d.put('lap_at', const [30, 65]);
      d.setPaused(true);

      // The process dies. Everything in memory goes with it.
      LiveDraft.debugForget();

      final back = LiveDraft.current;
      expect(back, isNotNull, reason: 'the workout is still running');
      expect(back!.activityKey, 'swimming');
      expect(back.weightKg, 72.4);
      expect(back.data['lap_at'], const [30, 65]);
      expect(back.pausedAt, isNotNull, reason: 'it was paused, and still is');

      LiveDraft.clear();
      LiveDraft.debugForget();
      expect(LiveDraft.current, isNull);
    });
  });

  // ── the supporting stats ─────────────────────────────────────────────────
  group('sessionStats prints what the hero does not', () {
    List<String> namesOf(ActivityResult r) =>
        [for (final s in sessionStats(r, null)) s.$1];

    test('the hero\'s own number is not printed again underneath it', () {
      // A yoga/HIIT/indoor session's hero IS the clock, at 48 pt, and the
      // first ringed row under it read 'TIME 45:12'. The poster already
      // subtracts its hero from its grid; the screen it is generated from did
      // not.
      expect(namesOf(_result(Arch.basic)), isNot(contains('Time')));
      expect(namesOf(_result(Arch.flow)), isNot(contains('Time')));
      // A run's hero is its distance, so the clock is the run's alone.
      expect(namesOf(_result(Arch.route)), contains('Time'));
      // …and a run with no distance falls back to the clock, which then goes.
      final noGps = ActivityResult(_first(Arch.route),
          start: _start, duration: const Duration(minutes: 30), avgHr: 130);
      expect(namesOf(noGps), isNot(contains('Time')));
    });

    test('an empty lift prints no sets and no reps', () {
      final empty = ActivityResult(_first(Arch.strength),
          start: _start, duration: const Duration(minutes: 20), avgHr: 96);
      // 'SETS 0' and 'REPS 0' used to sit directly under 'No sets logged',
      // while the share card for the same session printed neither.
      expect(namesOf(empty), isNot(contains('Sets')));
      expect(namesOf(empty), isNot(contains('Reps')));
      expect(namesOf(_result(Arch.strength)), contains('Reps'));
    });

    test('the measured peak is on the screen, not only on the history row',
        () {
      expect(namesOf(_result(Arch.basic)), contains('Max HR'));
      final noPeak = ActivityResult(_first(Arch.basic),
          start: _start, duration: const Duration(minutes: 20));
      expect(namesOf(noPeak), isNot(contains('Max HR')),
          reason: 'absent is dropped, never dashed');
    });

    // TS-09 — the rating is a SELF-REPORT and has to read as one.
    test('a rating is shown as the user\'s own, and never invented', () {
      final rated = ActivityResult(_first(Arch.strength),
          start: _start,
          duration: const Duration(minutes: 40),
          sessionId: 's1',
          rpe: 8,
          strength: StrengthLog(_sets));
      expect(namesOf(rated), contains('Your rating'),
          reason: 'named for who said it, not for the instrument');
      expect(namesOf(rated), isNot(contains('RPE')));
      expect(
          [for (final s in sessionStats(rated, null)) s.$2], contains('8 of 10'));

      // Unrated is DROPPED, not zeroed and not defaulted to the set picker's 7.
      final unrated = rated.copyWith();
      expect(unrated.rpe, 8, reason: 'copyWith must not lose it');
      final never = ActivityResult(_first(Arch.strength),
          start: _start,
          duration: const Duration(minutes: 40),
          sessionId: 's1',
          strength: StrengthLog(_sets));
      expect(namesOf(never), isNot(contains('Your rating')));

      // And a feeling is not one of the things the session MEASURED, so it is
      // not offered to the share card.
      expect([for (final s in shareStats(rated)) s.$1],
          isNot(contains('Your rating')));
    });
  });

  // ── steps ────────────────────────────────────────────────────────────────
  // The strap's 100 Hz pedometer over-counts arm work by up to +199.5%
  // (OXWALK_VALIDATION), so `kGaitStepTypeKeys` stops it counting anything but
  // locomotion on foot. `Activity.gait` is that same law in the catalogue —
  // pinned to the set by gait_step_types_test — and it gates the screens too,
  // so a count banked under one type cannot follow a corrected session onto a
  // rowing machine.
  group('steps are shown only where the strap was allowed to count', () {
    ActivityResult session(String name, {int? steps}) => ActivityResult(
          activityByName(name)!,
          start: _start,
          duration: const Duration(minutes: 52),
          avgHr: 131,
          steps: steps,
        );

    List<String> screenNames(ActivityResult r) =>
        [for (final s in sessionStats(r, null)) s.$1];
    List<String> cardNames(ActivityResult r) =>
        [for (final s in shareStats(r)) s.$1];

    test('a walk that counted them prints them, on the screen and the card',
        () {
      final walk = session('Walking', steps: 8412);
      expect(screenNames(walk), contains('Steps'));
      expect(cardNames(walk), contains('Steps'));
      // Grouped, and bare on both: the label already says what they are.
      expect([for (final s in shareStats(walk)) s.$2], contains('8,412'));
      expect(
          [for (final s in sessionStats(walk, null)) s.$2], contains('8,412'));
    });

    test('a walk with nothing measured is dropped, never zeroed', () {
      // Issue #183: the raw stream is routinely absent during a perfectly good
      // walk, and '0 STEPS' beside a real distance is a fabricated measurement.
      final unmeasured = session('Walking');
      expect(screenNames(unmeasured), isNot(contains('Steps')));
      expect(cardNames(unmeasured), isNot(contains('Steps')));
    });

    test('a rowing session never shows a count, even carrying one', () {
      final rowing = session('Rowing', steps: 4000);
      expect(rowing.activity.gait, isFalse,
          reason: 'stale test, not stale code');
      expect(rowing.stepsCounted, isNull);
      expect(screenNames(rowing), isNot(contains('Steps')));
      expect(cardNames(rowing), isNot(contains('Steps')));
    });

    test('enrichment does not lose the count', () {
      // Every stored session reaches the summary through copyWith — the route,
      // the trace and the rating are all folded in that way. A field left off
      // that list goes blank the moment the session is opened from history.
      expect(session('Running', steps: 5120).copyWith().stepsCounted, 5120);
    });
  });

  group('the weight carried on a ruck', () {
    ActivityResult session(String name, {double? loadKg, double? bodyKg}) =>
        ActivityResult(
          activityByName(name)!,
          start: _start,
          duration: const Duration(minutes: 52),
          loadKg: loadKg,
          bodyKg: bodyKg,
        );

    test('rucking is a route activity priced as backpacking', () {
      final ruck = activityByName('rucking')!;
      expect(loadCarried, contains(ruck.name));
      expect(archOf(ruck), Arch.route);
      expect(ruck.gps, isTrue);
      expect(ruck.met, 7.0);
    });

    test('a pack nobody entered is absent, and so is one stepped back to zero',
        () {
      expect(session('Rucking').carriedKg, isNull);
      expect(session('Rucking', bodyKg: 82).loadSharePct, isNull);
      expect(session('Rucking', loadKg: 0, bodyKg: 82).carriedKg, isNull);
      expect(session('Rucking', loadKg: 0, bodyKg: 82).loadSharePct, isNull);
    });

    test('the share needs both weights: there is no default body weight', () {
      expect(session('Rucking', loadKg: 16.4).carriedKg, 16.4);
      expect(session('Rucking', loadKg: 16.4).loadSharePct, isNull);
      expect(session('Rucking', loadKg: 16.4, bodyKg: 0).loadSharePct, isNull);
      expect(session('Rucking', loadKg: 16.4, bodyKg: 82).loadSharePct, 20);
    });

    test('a session retyped to a run stops showing the pack it still stores',
        () {
      final run = session('Running', loadKg: 16.4, bodyKg: 82);
      expect(run.carriedKg, isNull);
      expect(run.loadSharePct, isNull);
    });

    test('enrichment does not lose it', () {
      final opened = session('Rucking', loadKg: 16.4, bodyKg: 82).copyWith();
      expect(opened.carriedKg, 16.4);
      expect(opened.loadSharePct, 20);
    });

    test('it reads in the user\'s unit, and a 5 lb press lands on 5 lb', () {
      final lb = UnitsController.seed(UnitSystem.imperial);
      final kg = UnitsController.seed(UnitSystem.metric);
      expect(carriedWeightText(16, kg), '16 kg');
      expect(carriedWeightText(lb.weightToKg('35')!, lb), '35 lb');
      expect(carriedWeightText(stepStrengthLoad(0, 2.5, lb), lb), '5 lb');
      expect(carriedWeightText(stepStrengthLoad(0, 2.5, kg), null), '2.5 kg');
    });

    testWidgets('setup asks a ruck for its pack weight, and nobody else',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      await tester.pumpWidget(_frame(
          ActivitySetup(activityByName('rucking')!, weightKg: 82),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('Pack weight'), findsOneWidget);
      // Nothing is pre-filled: a weight is the user's to give.
      expect(find.text('—'), findsOneWidget);
      await tester.tap(find.byIcon(LucideIcons.plus));
      await tester.pump();
      await tester.tap(find.byIcon(LucideIcons.plus));
      await tester.pump();
      expect(find.text('5 kg'), findsOneWidget);
      await tester.tap(find.byIcon(LucideIcons.minus));
      await tester.pump();
      await tester.tap(find.byIcon(LucideIcons.minus));
      await tester.pump();
      expect(find.text('—'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(_frame(
          ActivitySetup(activityByName('hiking')!, weightKg: 82),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('Pack weight'), findsNothing);
    });

    test('a treadmill ruck is a ruck with no route', () {
      final belt = activityByName('treadmill_ruck')!;
      expect(loadCarried, contains(belt.name));
      expect(distanceEntered, contains(belt.name));
      expect(belt.gps, isFalse);
      expect(archOf(belt), Arch.basic);
      // Outdoors the route measures the distance; nobody types it.
      expect(distanceEntered, isNot(contains('Rucking')));
    });

    test('a typed distance is its own figure, never the measured one', () {
      ActivityResult belt({double? enteredKm}) => ActivityResult(
            activityByName('treadmill_ruck')!,
            start: _start,
            duration: const Duration(minutes: 52),
            enteredKm: enteredKm,
          );
      expect(belt().machineKm, isNull);
      expect(belt(enteredKm: 0).machineKm, isNull, reason: 'cleared');
      expect(belt(enteredKm: 4.83).machineKm, 4.83);
      expect(belt(enteredKm: 4.83).copyWith().machineKm, 4.83);
      // It never becomes the route distance, so it drives no pace, no hero
      // and no share-card stat that says "measured".
      expect(belt(enteredKm: 4.83).distanceKm, isNull);
      expect(belt(enteredKm: 4.83).paceSecPerKm, isNull);
      // A session retyped to a run stops showing what it still stores.
      expect(
          ActivityResult(activityByName('running')!,
                  start: _start,
                  duration: const Duration(minutes: 52),
                  enteredKm: 4.83)
              .machineKm,
          isNull);
    });

    test('the distance field takes a distance, an empty field, and no more',
        () {
      final mi = UnitsController.seed(UnitSystem.imperial);
      final km = UnitsController.seed(UnitSystem.metric);
      expect(parseEnteredDistance('5', km), 5000);
      expect(parseEnteredDistance('5', null), 5000);
      expect(parseEnteredDistance('3', mi), closeTo(4828.03, 0.01));
      expect(parseEnteredDistance(' 3.1 ', mi), closeTo(4988.97, 0.01));
      expect(parseEnteredDistance('', mi), 0, reason: 'empty clears it');
      expect(parseEnteredDistance('abc', km), isNull);
      expect(parseEnteredDistance('0', km), isNull);
      expect(parseEnteredDistance('-2', km), isNull);
      expect(parseEnteredDistance('201', km), isNull, reason: 'a typo');
    });

    testWidgets('a treadmill ruck offers its distance; pace appears with it',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2600 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      ActivityResult belt({String? id, double? enteredKm}) => ActivityResult(
            activityByName('treadmill_ruck')!,
            start: _start,
            duration: const Duration(minutes: 50),
            sessionId: id,
            enteredKm: enteredKm,
          );

      await tester.pumpWidget(
          _frame(ActivitySummary(belt(id: 'b1')), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      expect(find.text('Distance'), findsOneWidget);
      expect(find.text('Tap to add what the treadmill showed'),
          findsOneWidget);
      // Nothing typed: no distance, and no pace worked out from nothing.
      expect(find.text('Pace'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(_frame(
          ActivitySummary(belt(id: 'b2', enteredKm: 5)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('5.00 km'), findsOneWidget);
      expect(find.text('Pace'), findsOneWidget);
      expect(find.text('10:00 /km'), findsOneWidget);

      // Text that is not a distance is refused where it was typed, and the
      // dialog stays open for another go.
      await tester.pumpWidget(
          _frame(ActivitySummary(belt(id: 'b3')), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tap to add what the treadmill showed'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'abc');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Invalid number'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      // An outdoor ruck has a route for that; nothing to type.
      await tester.pumpWidget(_frame(
          ActivitySummary(ActivityResult(activityByName('rucking')!,
              start: _start,
              duration: const Duration(minutes: 50),
              sessionId: 'r1')),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('Tap to add what the treadmill showed'),
          findsNothing);
    });

    testWidgets('a ruck started on the dash keeps the last weight remembered',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);
      SharedPreferences.setMockInitialValues(
          const {'workout.load_carried_last': '5.0'});
      await Prefs.reload();
      addTearDown(() async {
        SharedPreferences.setMockInitialValues(const {});
        await Prefs.reload();
      });

      await tester.pumpWidget(_frame(
          ActivitySetup(activityByName('rucking')!,
              weightKg: 82, host: ActivityHost(onStart: (_) async => true)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('5 kg'), findsOneWidget);
      await tester.tap(find.byIcon(LucideIcons.minus));
      await tester.pump();
      await tester.tap(find.byIcon(LucideIcons.minus));
      await tester.pump();
      expect(find.text('—'), findsOneWidget);

      await tester.tap(find.text('Start'));
      await tester.pump();
      await tester.pump();
      // This ruck has no pack, and the next one still opens on 5 kg.
      expect(LiveDraft.current, isNotNull);
      expect(LiveDraft.current!.data.containsKey('load_kg'), isFalse);
      expect(Prefs.getString(Prefs.loadCarriedLast, ''), '5.0');
    });

    testWidgets('a finished ruck shows the pack and its share of body weight',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2600 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      ActivityResult ruck({String? id, double? loadKg}) => ActivityResult(
            activityByName('rucking')!,
            start: _start,
            duration: const Duration(minutes: 52),
            sessionId: id,
            loadKg: loadKg,
            bodyKg: 82,
          );

      await tester.pumpWidget(_frame(
          ActivitySummary(ruck(id: 'w1', loadKg: 16.4)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('Pack weight'), findsOneWidget);
      expect(find.text('16.4 kg'), findsOneWidget);
      expect(find.text('20% of your body weight'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // A press whose save fails (no database here) leaves the number as it
      // was and hands the stepper back, not dimmed and deaf.
      AnimatedOpacity stepper() => tester.widget<AnimatedOpacity>(find
          .ancestor(
              of: find.text('Pack weight'),
              matching: find.byType(AnimatedOpacity))
          .first);
      expect(stepper().opacity, 1);
      await tester.tap(find.byIcon(LucideIcons.plus));
      await tester.pumpAndSettle();
      expect(find.text('16.4 kg'), findsOneWidget);
      expect(stepper().opacity, 1);
      expect(tester.takeException(), isNull);

      // Never entered: the row still offers it, and claims no share.
      await tester.pumpWidget(_frame(
          ActivitySummary(ruck(id: 'w2')), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      expect(find.text('Pack weight'), findsOneWidget);
      expect(find.textContaining('of your body weight'), findsNothing);

      // No row to write to (a draft, a failed save): nothing to edit.
      await tester.pumpWidget(_frame(
          ActivitySummary(ruck(loadKg: 16.4)), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      expect(find.text('Pack weight'), findsNothing);
    });
  });

  // ── formatting ───────────────────────────────────────────────────────────
  // ── the daily-load axis ──────────────────────────────────────────────────
  group('daily load is bucketed by date, not by position', () {
    // Noon local on `d`, which is what `getChart` emits.
    Map<String, Object?> pt(DateTime d, double v) => {
          't': DateTime(d.year, d.month, d.day, 12).millisecondsSinceEpoch ~/
              1000,
          'v': v,
        };

    final end = DateTime(2026, 5, 20); // a Wednesday

    test('a day that derived nothing is a hole, not a shift', () {
      // Three days derived: today, two days ago, and six days ago. The old
      // code took the last seven POINTS and labelled them M…S regardless.
      final out = lastSevenDays([
        pt(end.subtract(const Duration(days: 6)), 10),
        pt(end.subtract(const Duration(days: 2)), 40),
        pt(end, 55),
      ], end);
      expect(out, [10, null, null, null, 40, null, 55]);
      expect(out.length, 7, reason: 'seven days, always — labels depend on it');
    });

    test('points outside the window and junk rows are dropped', () {
      final out = lastSevenDays([
        pt(end.subtract(const Duration(days: 7)), 99),
        pt(end.add(const Duration(days: 1)), 99),
        {'t': 'nonsense', 'v': 5},
        'not a row',
        pt(end, 12),
      ], end);
      expect(out, [null, null, null, null, null, null, 12]);
      expect(lastSevenDays(null, end), List<double?>.filled(7, null));
    });
  });

  // TS-11 / TS-12 — the two crossday reads the Workout screen renders. Both
  // are gates before they are cards: the conjunction is the analytics' verdict
  // and never re-derived here, and a per-type row without its sample size is
  // dropped rather than printed.
  group('the crossday reads the workout screen renders', () {
    Map<String, dynamic> withOverreach({
      required bool both,
      double ratio = 1.6,
    }) =>
        {
          'overreaching': {
            'value': {
              'load_ratio': ratio,
              'nights_elevated': 4,
              'nights_considered': 5,
              'both_point_same_way': both,
            },
          },
        };

    test('TS-12 renders only on the conjunction the analytics decided', () {
      final on = overreachFrom(withOverreach(both: true));
      expect(on, isNotNull);
      expect(on!.ratio, 1.6);
      expect(on.nightsElevated, 4);
      expect(on.nightsConsidered, 5);

      // A high ratio with `both_point_same_way: false` is the case that must
      // stay silent — the screen may not re-derive the verdict from the ratio.
      expect(overreachFrom(withOverreach(both: false, ratio: 2.4)), isNull);
      // Absent metric (no load history), and a stale artifact.
      expect(overreachFrom({'overreaching': {'note': 'need_baseline:'}}), isNull);
      expect(overreachFrom({'stale': 'algo_version'}), isNull);
      expect(overreachFrom(const {}), isNull);
    });

    test('TS-11 keeps n on every row and drops the ones without it', () {
      final rows = morningEffectsFrom({
        'session_cost': {
          'rhr': {
            'value': [
              {
                'session_type': 'Football',
                'n': 14,
                'median_delta': 5.2,
                'exceeds_mdc': true,
              },
              // No n — a median without its sample size is the one shape this
              // item exists to prevent.
              {'session_type': 'Yoga', 'median_delta': 0.4},
            ],
          },
          'rmssd': {
            'value': [
              {
                'session_type': 'Running',
                'n': 22,
                'median_delta': -3.1,
                'exceeds_mdc': false,
              },
            ],
          },
        },
      });
      expect(rows.length, 2);
      // Biggest sample first.
      expect(rows.first.type, 'Running');
      expect(rows.first.metric, 'rmssd');
      expect(rows.first.n, 22);
      expect(rows.first.exceedsMdc, isFalse);
      expect(rows.last.type, 'Football');
      expect(rows.last.n, 14);
      expect(rows.last.exceedsMdc, isTrue);

      expect(morningEffectsFrom(const {}), isEmpty);
      expect(morningEffectsFrom({'session_cost': {'rhr': {'note': 'x'}}}),
          isEmpty);
    });
  });

  group('the day-strain trace is a picture of a day', () {
    final day = DateTime(2026, 5, 20);
    int at(int h, int m) =>
        DateTime(day.year, day.month, day.day, h, m).millisecondsSinceEpoch ~/
            1000;

    test('a gap in wear stays a gap, and the day comes off the curve', () async {
      final d = await DayStrainData.load(_StrainRepo([
        {'t': at(7, 0), 'v': 1.0},
        {'t': at(7, 1), 'v': 1.2},
        // three hours the band recorded nothing at all
        {'t': at(10, 1), 'v': 5.0},
      ]));
      // `getDayStrain` serves the last SETTLED bundle while today is still
      // deriving, so the day is read off the timestamps rather than off the
      // label we asked for — a screen headed "Today" over yesterday's trace is
      // the whole reason for it.
      expect(d.day, day);
      expect(d.curve.length, 1440, reason: 'one slot per minute of that day');
      expect(d.curve[7 * 60], 1.0);
      expect(d.curve[7 * 60 + 1], 1.2);
      expect(d.curve[10 * 60 + 1], 5.0);
      // Dropping the timestamps and keeping the values would close the gap up
      // and draw three hours of climb nobody measured.
      expect(d.curve.sublist(7 * 60 + 2, 10 * 60 + 1).every((v) => v == null),
          isTrue);
      expect(d.wornMin, 600);
      expect(d.coveragePct, 42);
    });

    test('a step reuses the known days instead of re-reading them', () async {
      final r = _StrainRepo(const []);
      final first = await DayStrainData.load(r);
      expect(first.days, ['2026-05-19', '2026-05-20']);
      final next =
          await DayStrainData.load(r, forDay: '2026-05-19', days: first.days);
      expect(next.days, first.days);
      expect(r.dayReads, 1);
    });

    test('no curve is no day and no chart', () async {
      final d = await DayStrainData.load(_StrainRepo(const []));
      expect(d.day, isNull);
      expect(d.hasCurve, isFalse);
    });
  });

  group('formatting', () {
    test('clock rolls into hours, grouped separates thousands', () {
      expect(clock(59), '00:59');
      expect(clock(605), '10:05');
      expect(clock(3725), '1:02:05');
      expect(grouped(6842), '6,842');
      expect(grouped(999), '999');
      // `pace()` (the metric-only formatter that used to live in summary.dart)
      // is gone — UnitsController.formatPace is the one pace formatter now.
      expect(UnitsController.formatPace(308), '5:08');
    });
  });

  // ── the screens ──────────────────────────────────────────────────────────
  group('screens', () {
    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _loadType();
    });

    testWidgets('day strain leads with the curve, and explains an empty day',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      final day = DateTime(2026, 5, 20);
      final curve = List<double?>.filled(1440, null);
      for (var m = 7 * 60; m < 19 * 60; m++) {
        curve[m] = (m - 7 * 60) / 60 * 1.4;
      }
      await tester.pumpWidget(_frame(
          DayStrainDetail(
            data: DayStrainData(
              day: day,
              curve: curve,
              strain: 16.8,
              zoneMin: const [212, 96, 41, 18, 4],
              maxHrUsed: 190,
              peakHr: 171,
              wornMin: 743,
              // Under the floor, so the "not comparable to a full day" card is
              // the one being exercised here.
              coveragePct: 51,
            ),
          ),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('—'), findsNothing);
      // The assumed ceiling is PRINTED, not laundered into the score.
      expect(find.textContaining('190 bpm'), findsOneWidget);
      expect(find.textContaining('51%'), findsOneWidget);

      // iOS reaches 3.1x. The inline metrics row and the five-swatch zone key
      // are the two things on this screen that can overflow there.
      await tester.pumpWidget(_frame(
          DayStrainDetail(
            data: DayStrainData(
              day: day,
              curve: curve,
              strain: 16.8,
              zoneMin: const [212, 96, 41, 18, 4],
              maxHrUsed: 190,
              peakHr: 171,
              wornMin: 743,
              coveragePct: 51,
            ),
          ),
          Brightness.dark,
          3.1));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(_frame(
          const DayStrainDetail(data: DayStrainData()),
          Brightness.dark,
          1.0));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('—'), findsNothing);
      expect(find.byType(StatusCard), findsWidgets,
          reason: 'a day with no trace has to say why, not draw a flat line');
    });

    // THE MEASURED whoop-4 CASE: a day derived at v70 with 89 % wear and a
    // scored night (RHR 56.8) and no strain at all. The screen printed "it
    // needs a resting heart rate from a scored night and a day the band was on
    // your wrist" — both of which it had — and offered "Wear the band through
    // the day", which the user had already done.
    testWidgets('day strain states only a cause it was handed', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      var n = 0;
      Future<void> show(DayStrainData d) async {
        // A fresh key each time — the state reads `widget.data` in initState
        // only, so re-pumping into the same slot would show the previous case.
        await tester.pumpWidget(_frame(
            DayStrainDetail(key: ValueKey(n++), data: d),
            Brightness.light,
            1.0));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('—'), findsNothing);
      }

      await show(const DayStrainData(wornMin: 1274, coveragePct: 89));
      expect(find.textContaining('scored night'), findsNothing,
          reason: 'the night WAS scored — a cause nobody gave this screen');
      expect(find.textContaining('Wear your device through the day'), findsNothing,
          reason: 'an action that cannot change the outcome is worse than none');
      expect(find.textContaining('There is no strain for this day'), findsOneWidget);

      // The same absence WITH the pipeline's reason attached renders that
      // reason, and still offers nothing to tap — no button can fix it.
      await show(const DayStrainData(
          wornMin: 1274,
          coveragePct: 89,
          note: 'unknown_device_family:id=none'));
      expect(find.textContaining('which strap'), findsOneWidget);
      expect(find.textContaining('There is no strain for this day'), findsNothing);

      // A day the band genuinely never saw is the ONE state where "wear the
      // band" is an instruction rather than an insult, so it survives there.
      await show(const DayStrainData());
      expect(find.textContaining('Wear your device through the day'),
          findsOneWidget);

      // MEASURED on whoop-4, 6 of 17 days: `backfillStrainScale` rescales the
      // headline and drops the curve it cannot rescale, so the day has a strain
      // and no trace. The card claimed "this day produced no strain" over a
      // stored 10.8.
      await show(const DayStrainData(strain: 10.8, wornMin: 1274));
      expect(find.textContaining('produced no strain'), findsNothing);
      expect(find.textContaining('10.8'), findsOneWidget);
    });

    // The Zones screen offered "Add your age in Profile" on all three real
    // databases. The age was set on all three, so following it did nothing.
    testWidgets('zones never sends you after data it already has',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1600 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      var n = 0;
      Future<void> show(ZonesData d) async {
        await tester.pumpWidget(_frame(
            ZonesDetail(key: ValueKey(n++), data: d), Brightness.light, 1.0));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('—'), findsNothing);
      }

      await show(const ZonesData(age: 30));
      expect(find.textContaining('Add your age'), findsNothing);
      expect(find.textContaining('Without your age'), findsNothing);
      // Nor the claim that the (absent) zones below came off the age.
      expect(find.textContaining('zones below come off your age'), findsNothing);

      await show(const ZonesData(age: 30, note: 'need_input:name=wake_hr'));
      expect(find.textContaining('No waking heart rate'), findsOneWidget);

      // Age genuinely missing — now the button is a real promise.
      await show(const ZonesData());
      expect(find.textContaining('Add your age in Profile'), findsOneWidget);

      // The ceiling card had the same defect: it blamed a missing hard session
      // on all three real databases, where the ceiling had actually refused for
      // an unstamped strap. No hard session fixes that, so no button either.
      await show(const ZonesData(
          age: 30,
          source: 'tanaka',
          ceilingNote: 'unknown_device_family:id=none'));
      expect(find.textContaining('HELD'), findsNothing);
      expect(find.textContaining('Wear your device for your normal hard sessions'),
          findsNothing);
      expect(find.textContaining('which strap'), findsWidgets);

      // Sessions store the activity key; the ceiling names the activity.
      await show(const ZonesData(
          age: 30, ceilingBpm: 187, ceilingSession: 'trail_running'));
      expect(find.textContaining('trail running'), findsOneWidget);
      expect(find.textContaining('trail_running'), findsNothing);
    });

    for (final arch in Arch.values) {
      testWidgets('${arch.name} summary renders and never shows a bare dash',
          (tester) async {
        tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(_frame(
            ActivitySummary(_result(arch), weightKg: 72.4),
            Brightness.light,
            1.0));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('—'), findsNothing);
      });

      testWidgets('${arch.name} summary survives a session that measured '
          'nothing', (tester) async {
        tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        // No heart rate, no distance, no sets — the absent case, which is what
        // a strap-less first session actually looks like.
        await tester.pumpWidget(_frame(
            ActivitySummary(ActivityResult(_first(arch),
                start: _start, duration: const Duration(minutes: 20))),
            Brightness.dark,
            1.0));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('—'), findsNothing);
        // Flow is the one archetype whose defining object is not a
        // measurement — the breath ring is a pacer and the elapsed time is
        // real — so it has nothing to apologise for. Every other archetype
        // must explain what is missing.
        if (arch != Arch.flow) {
          expect(find.byType(StatusCard), findsWidgets,
              reason: 'absence must be explained, not blank');
        }
      });
    }

    testWidgets('imperial: a hike reads its climb in feet under its miles',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_frame(
          ChangeNotifierProvider<UnitsController>.value(
              value: UnitsController.seed(UnitSystem.imperial),
              child: ActivitySummary(ActivityResult(_first(Arch.journey),
                  start: _start,
                  duration: const Duration(hours: 1),
                  distanceKm: 5.02,
                  gainM: 120,
                  lossM: 30,
                  elevationM: const [100, 160, 220, 190])),
          ),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('+394 ft climbed'), findsOneWidget);
      expect(find.textContaining('m climbed'), findsNothing);
      expect(find.text('+394 ft'), findsWidgets);
      expect(find.text('−98 ft'), findsOneWidget);
      expect(find.text('722 ft'), findsOneWidget);
    });

    testWidgets('gain and loss stay when the route has no whole profile',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_frame(
          ActivitySummary(ActivityResult(_first(Arch.journey),
              start: _start,
              duration: const Duration(hours: 1),
              distanceKm: 5.02,
              gainM: 120,
              lossM: 30)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('−30 m'), findsOneWidget);
      expect(find.text('No elevation profile'), findsNothing);
    });

    // ── MT-08 · heat and cold ────────────────────────────────────────────
    //
    // The card is built AROUND its no-signal state. Cold water closes the
    // wrist's vessels, which is exactly what the sensor reads through, so "no
    // pulse" is the expected content of a plunge and not a fault to offer a
    // Check-band button for.
    testWidgets('a cold plunge with no pulse says why, and offers no fix',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      final plunge = activityByName('Cold plunge')!;
      await tester.pumpWidget(_frame(
          ActivitySummary(ActivityResult(plunge,
              start: _start, duration: const Duration(minutes: 3))),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('—'), findsNothing);
      expect(find.textContaining('vessels the sensor reads through'),
          findsOneWidget);
      expect(find.text('Check band connection'), findsNothing,
          reason: 'there is no connection to check — the blood moved');
      // Nothing that reads as a target, a dose or a score.
      for (final banned in const [
        'thermal load',
        'adaptation',
        'next time',
        'longer'
      ]) {
        expect(find.textContaining(banned), findsNothing, reason: banned);
      }
      // And it is not the yoga tile: no poses, no breaths.
      expect(find.textContaining('poses'), findsNothing);
    });

    testWidgets('a sauna that WAS read draws the trace and names the gaps',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      // Twelve minutes, four of them lost — the ordinary partial case.
      final hr = <double?>[
        for (var i = 0; i < 12; i++) i >= 4 && i < 8 ? null : 95.0 + i,
      ];
      await tester.pumpWidget(_frame(
          ActivitySummary(ActivityResult(activityByName('Sauna')!,
              start: _start,
              duration: const Duration(minutes: 12),
              avgHr: 99,
              hr: hr)),
          Brightness.dark,
          1.0));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.textContaining('8 of 12 minutes'), findsOneWidget,
          reason: 'the coverage is stated, not averaged away');
    });

    // ── TS-09 · session RPE ──────────────────────────────────────────────
    testWidgets('the rating is asked once, pre-selects nothing, and retires',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues(const {});
      await Prefs.ensureLoaded();

      final saved = _result(Arch.strength).copyWith(sessionId: 'sess-1');

      // Not at finish → never asked. Opening an old session is not the moment.
      await tester.pumpWidget(
          _frame(ActivitySummary(saved, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      expect(find.text('How hard did that feel?'), findsNothing);

      // Written, and just finished → asked.
      await tester.pumpWidget(_frame(
          ActivitySummary(saved, weightKg: 72.4, justFinished: true),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('How hard did that feel?'), findsOneWidget);
      // Ten choices, and NOT ONE of them is lit: the answer is the tap. The
      // set-level picker's default of 7 is the garbage-data mechanism this
      // field exists to avoid.
      for (var v = 1; v <= 10; v++) {
        expect(find.text('$v'), findsWidgets, reason: 'choice $v');
      }

      // Skipping counts, and the count is what retires the prompt.
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(find.text('How hard did that feel?'), findsNothing);
      expect(Prefs.getInt('workout.rpe_skips', 0), 1);

      // iOS reaches 3.1x effective. Five choices across a row is the shape on
      // this card that can overflow there, and an overflow fails the build.
      SharedPreferences.setMockInitialValues(const {});
      await Prefs.ensureLoaded();
      await tester.pumpWidget(_frame(
          ActivitySummary(saved, weightKg: 72.4, justFinished: true),
          Brightness.light,
          3.1));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Three passes and it stops asking rather than escalating.
      SharedPreferences.setMockInitialValues(const {'workout.rpe_skips': 3});
      await Prefs.ensureLoaded();
      await tester.pumpWidget(_frame(
          ActivitySummary(saved, weightKg: 72.4, justFinished: true),
          Brightness.dark,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('How hard did that feel?'), findsNothing);
    });

    testWidgets('a session that never reached the database is not asked',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues(const {});
      await Prefs.ensureLoaded();

      // No `sessionId` — the write threw, so there is nowhere to put a rating.
      await tester.pumpWidget(_frame(
          ActivitySummary(_result(Arch.strength),
              weightKg: 72.4, justFinished: true),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('How hard did that feel?'), findsNothing);
    });

    testWidgets('a match shows heart rate, not a court map', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_frame(
          ActivitySummary(_result(Arch.match), weightKg: 72.4),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      expect(find.text('Heart rate'), findsOneWidget);
      expect(find.text('bpm'), findsWidgets);
      expect(find.textContaining('in zones 4 and 5'), findsOneWidget);
      expect(find.textContaining('COURT'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('every chart in a summary states its unit', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2600 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      for (final (arch, unit) in const [
        (Arch.route, 'km'),
        (Arch.journey, 'm'),
        (Arch.laps, 'Lap 1'),
        (Arch.interval, 'seconds'),
        // No `strength` row. A lift has no chart in its overview: the muscle
        // map that used to be there was a lookup table painted on a body, not
        // a measurement, and it is the one archetype whose defining object is
        // the log itself.
        (Arch.basic, 'bpm'),
      ]) {
        await tester.pumpWidget(_frame(
            ActivitySummary(_result(arch), weightKg: 72.4),
            Brightness.light,
            1.0));
        await tester.pumpAndSettle();
        expect(find.text(unit), findsWidgets, reason: '${arch.name} chart');
        // Five labelled rows, each with its own minutes.
        expect(find.textContaining('Zone 1'), findsWidgets,
            reason: '${arch.name} zones');
        expect(find.textContaining(' min'), findsWidgets);
        // The edges are drawn off a GUESSED ceiling, so the card that draws
        // them says so in words.
        expect(find.text(zonesWhyFootnote()), findsOneWidget,
            reason: '${arch.name} zones must admit the ceiling is estimated');
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('intervals added to a run surface its rounds on the summary',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2600 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      // A run (Arch.route) that opted into intervals: rounds are present on the
      // result. They used to be computed but never shown, because the summary
      // gated its rounds sections on Arch.interval.
      final run = ActivityResult(
        activityByName('Running')!,
        start: _start,
        duration: const Duration(minutes: 30),
        avgHr: 150,
        distanceKm: 6.2,
        splits: const [
          KmSplit(1, 300, avgHr: 150),
          KmSplit(1, 305, avgHr: 158),
        ],
        rounds: const [
          IntervalRound(45, 30, avgHr: 150),
          IntervalRound(45, 30, avgHr: 162),
          IntervalRound(45, 30, avgHr: 170),
        ],
      );
      expect(archOf(run.activity), Arch.route);

      await tester.pumpWidget(
          _frame(ActivitySummary(run, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();

      // A route session still has its Splits tab; the rounds table lives there
      // alongside the splits.
      await tester.tap(find.text('Splits'));
      await tester.pumpAndSettle();
      // The per-round table rendered: the third round's unique avg HR is shown.
      expect(find.text('170'), findsOneWidget);
      expect(find.text('162'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('MET calories always carry estimated confidence and the band',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      for (final w in const [null, 72.4]) {
        await tester.pumpWidget(_frame(
            ActivitySummary(_result(Arch.basic), weightKg: w),
            Brightness.light,
            1.0));
        await tester.pumpAndSettle();
        // No error bar is quoted, because nothing computes one. The "±15%"
        // this screen used to print had no estimator behind it, and the
        // Workout tab says so in as many words two taps away.
        expect(find.textContaining('±'), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('finishing hands the session to the app, with its sets',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final activity = activityByName('weight_training')!;
      LiveDraft.begin(activity, weightKg: 72.4);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);

      ActivityResult? handed;
      await tester.pumpWidget(_frame(
          liveFor(activity,
              weightKg: 72.4,
              host: ActivityHost(onFinish: (draft) async {
                handed = draft;
                return draft;
              })),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      await _finishStrength(tester);
      await tester.pumpAndSettle();

      expect(handed, isNotNull, reason: 'the app has to be told, or the '
          'session exists only on this screen');
      expect(handed!.strength.setCount, 1);
      expect(handed!.strength.sets.first.loadKg, 40);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a swim counts the same laps live and on the summary',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      ActivityResult? handed;
      await tester.pumpWidget(_frame(
          liveFor(activityByName('swimming')!,
              weightKg: 72.4,
              host: ActivityHost(onFinish: (draft) async {
                handed = draft;
                return draft;
              })),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      await tester.tap(find.text('LAP'));
      await tester.pump();
      await tester.tap(find.text('LAP'));
      await tester.pump();

      // Live: two taps, two laps, two pool lengths.
      expect(find.text('2 laps · Free'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Finish session'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();

      // And the summary agrees. `lapSecs` used to hold the GAPS between taps,
      // so it was one shorter than the swim: 50 m live, 25 m on the summary.
      expect(handed!.lapCount, 2);
      expect(handed!.swimMetres, 50);
      expect(handed!.lapSecs.length, 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets('stepping back in a flow does not delete the poses already '
        'done', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      ActivityResult? handed;
      await tester.pumpWidget(_frame(
          liveFor(activityByName('yoga')!,
              weightKg: 72.4,
              host: ActivityHost(onFinish: (draft) async {
                handed = draft;
                return draft;
              })),
          Brightness.light,
          1.0));
      // pump, not pumpAndSettle: the breath ring is a pacer and never stops.
      await tester.pump();

      // Four poses in, then back two to hold one again. The record used to be
      // `sublist(0, pose + 1)` off the LIVE index, so this reported two.
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text('Next pose'));
        await tester.pump();
      }
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.text('Previous pose'));
        await tester.pump();
      }
      await tester.tap(find.bySemanticsLabel('Finish session'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Finish'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(handed!.poses.length, 4,
          reason: 'four poses were done, whatever the pointer sits on');
      expect(tester.takeException(), isNull);
    });

    testWidgets('the share card keeps its ratio on a narrow screen',
        (tester) async {
      // A 320 pt viewport (SE, an iPad Slide Over pane, a split-screen pane)
      // left 288 pt inside the sheet's padding, which squeezed the card's
      // WIDTH while its height stayed fixed — so 'Post' exported 864×900, the
      // 0.96:1 near-square Instagram crops. `toImage` reads the boundary, so
      // the boundary is what has to keep the authored size.
      tester.view.physicalSize = const Size(320 * 3, 900 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_frame(
          ShareSheet(_result(Arch.route)), Brightness.dark, 1.0));
      await tester.pumpAndSettle();

      final card = tester.renderObject<RenderBox>(find.byType(PosterCard));
      expect(card.size.width, kPosterW);
      expect(card.size.height, kPosterW, reason: 'Post is 1:1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a trailing partial split is not priced as a whole kilometre',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      // 5.4 km at a steady 6:00/km. `route_math` emits the last 0.4 km as its
      // own split, 144 s long — which this table printed as a 2:24 pace and
      // then used as the reference every real kilometre was drawn against.
      final r = ActivityResult(_first(Arch.route),
          start: _start,
          duration: const Duration(minutes: 32, seconds: 24),
          distanceKm: 5.4,
          splits: const [
            KmSplit(1, 360),
            KmSplit(1, 360),
            KmSplit(1, 360),
            KmSplit(1, 360),
            KmSplit(1, 360),
            KmSplit(.4, 144),
          ]);
      await tester.pumpWidget(
          _frame(ActivitySummary(r, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Splits'));
      await tester.pumpAndSettle();

      expect(find.text('2:24'), findsNothing,
          reason: '144 s over 0.4 km is 6:00/km, not 2:24');
      expect(find.text('6:00'), findsNWidgets(6));
      // …and the row says what it actually is rather than calling itself km 6.
      expect(find.text('0.4'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a miles reader gets the splits cut at each mile',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      final r = ActivityResult(_first(Arch.route),
          start: _start,
          duration: const Duration(minutes: 20),
          distanceKm: 3.3,
          splits: const [KmSplit(1, 360), KmSplit(1, 360), KmSplit(1, 360)],
          splitsMi: const [KmSplit(1, 579), KmSplit(1, 581)]);
      await tester.pumpWidget(_frame(
          ChangeNotifierProvider<UnitsController>.value(
              value: UnitsController.seed(UnitSystem.imperial),
              child: ActivitySummary(r, weightKg: 72.4)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Splits'));
      await tester.pumpAndSettle();

      expect(find.text('MI'), findsOneWidget);
      expect(find.text('9:39'), findsOneWidget);
      expect(find.text('9:41'), findsOneWidget);
      expect(find.text('6:00'), findsNothing);
      expect(find.textContaining('per kilometre'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a minimised session keeps the sets that were typed into it',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('weight_training')!;
      // What the setup screen does once the app accepts the session.
      LiveDraft.begin(a, weightKg: 72.4);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);
      LiveDraft.current!.put('exercise_index', 0);

      await tester.pumpWidget(
          _frame(liveFor(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      expect(find.text('40 × 8'), findsWidgets);

      // Minimise: the route is gone and every widget with it. The set was
      // held in `_LiveStrengthState` and died here — silently, while
      // `activeWorkout` stayed open and refused every later workout.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();

      await tester.pumpWidget(
          _frame(liveFor(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      expect(find.text('40 × 8'), findsWidgets,
          reason: 'a typed set is the one thing nothing can recompute');
      expect(find.textContaining('320 kg · '), findsOneWidget,
          reason: 'volume, restored');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a lift can be chosen, replaced, and changed without retagging sets',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);
      SharedPreferences.setMockInitialValues(const {});
      await Prefs.ensureLoaded();

      final a = activityByName('weight_training')!;
      LiveDraft.begin(a, weightKg: 72.4);
      await tester.pumpWidget(
          _frame(liveFor(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();

      expect(find.text('Choose exercise'), findsWidgets);
      expect(find.text('Bench press'), findsNothing,
          reason: 'a real session must not invent a first lift');
      await tester.tap(find.widgetWithText(BigButton, 'Choose exercise'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Incline DB press'));
      await tester.pumpAndSettle();
      expect(LiveDraft.current!.data['exercise_plan'], ['incline_db_press']);

      // The choice is part of the draft even before a set exists, so a
      // minimise/restore cycle cannot lose an empty exercise slot.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(
          _frame(liveFor(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      expect(find.text('Incline DB press'), findsOneWidget);

      // No set belongs to this slot yet, so changing it replaces the slot.
      await tester.tap(find.text('Incline DB press'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Back squat'));
      await tester.pumpAndSettle();
      expect(LiveDraft.current!.data['exercise_plan'], ['back_squat']);

      // Once a set exists, changing exercises switches/adds instead of
      // relabelling what the user already logged.
      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      await tester.tap(find.text('Back squat'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Bench press'));
      await tester.pumpAndSettle();
      expect(LiveDraft.current!.data['exercise_plan'],
          ['back_squat', 'bench_press']);
      final saved = LiveDraft.current!.data['sets']! as List<Object?>;
      expect((saved.single as Map)['k'], 'back_squat');
      expect(tester.takeException(), isNull);
    });

    testWidgets('the exercise picker searches the offline catalogue and exposes '
        'per-entry credits', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('weight_training')!;
      LiveDraft.begin(a, weightKg: 72.4);
      await tester.pumpWidget(
          _frame(liveFor(a, weightKg: 72.4), Brightness.light, 3.1));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(BigButton, 'Choose exercise'));
      await tester.pumpAndSettle();

      expect(find.text('Cardio'), findsNothing);
      for (final query in ['Treadmill Cardio', '90/90 Breathing', 'Cobra Stretch']) {
        await tester.enterText(find.byType(TextField), query);
        await tester.pumpAndSettle();
        expect(find.text('No exercises match that'), findsOneWidget);
      }
      await tester.enterText(find.byType(TextField), 'Arnold Shoulder Press');
      await tester.pumpAndSettle();
      expect(find.text('Arnold Shoulder Press'), findsNWidgets(2),
          reason: 'the search field and its offline result both show the name');
      expect(
          find.bySemanticsLabel(
              'View source and credits for Arnold Shoulder Press'),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('searching keeps the highlighted category', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('weight_training')!;
      LiveDraft.begin(a, weightKg: 72.4);
      await tester.pumpWidget(
          _frame(liveFor(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(BigButton, 'Choose exercise'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Abs'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Abs'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'raise');
      await tester.pumpAndSettle();
      expect(find.text('Hanging leg raise'), findsOneWidget);
      expect(find.text('Front Raises'), findsNothing,
          reason: 'a shoulders lift is not in the Abs filter');
    });

    testWidgets('search matches the translated category and equipment it shows',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('weight_training')!;
      LiveDraft.begin(a, weightKg: 72.4);
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('de'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildTheme(Brightness.light),
        home: liveFor(a, weightKg: 72.4),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(BigButton, 'Übung auswählen'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'Rücken');
      await tester.pumpAndSettle();
      expect(find.text('Langhantelrudern'), findsOneWidget,
          reason: 'the chip says Rücken, so typing it finds Back lifts');
      expect(find.text('Rücken · Langhantel'), findsWidgets);

      await tester.enterText(find.byType(TextField), 'Kurzhantel');
      await tester.pumpAndSettle();
      expect(find.text('Schrägbankdrücken mit Kurzhanteln'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('an interval phase is exactly its length, and a minimise '
        'keeps the banked rounds', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('crossfit')!;
      LiveDraft.begin(a, workSec: 2, restSec: 1, rounds: 4);
      await tester.pumpWidget(
          _frame(liveFor(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pump();
      // 2 s work + 1 s rest = one round in 3 ticks, not 5.
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect((LiveDraft.current!.data['interval'] as Map)['work'], isFalse,
          reason: 'work flips to rest on the 2nd tick, not before');
      for (var i = 0; i < 1; i++) {
        await tester.pump(const Duration(seconds: 1));
      }

      // Minimise: the screen goes away, the draft stays.
      await tester.pumpWidget(const SizedBox());
      ActivityResult? handed;
      await tester.pumpWidget(_frame(
          liveFor(a,
              weightKg: 72.4,
              host: ActivityHost(onFinish: (draft) async {
                handed = draft;
                return draft;
              })),
          Brightness.light,
          1.0));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Finish session'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();

      expect(handed!.rounds.length, 1);
      expect(handed!.rounds.first.workSec, 2);
    });

    testWidgets('a run finished during a rest keeps that round',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('running')!;
      LiveDraft.begin(a, workSec: 2, restSec: 30, rounds: 1);
      ActivityResult? handed;
      await tester.pumpWidget(_frame(
          liveFor(a,
              weightKg: 72.4,
              host: ActivityHost(onFinish: (draft) async {
                handed = draft;
                return draft;
              })),
          Brightness.light,
          1.0));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.bySemanticsLabel('Finish session'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();

      expect(handed!.rounds.single.workSec, 2);
      expect(handed!.rounds.single.restSec, lessThan(30));
    });

    testWidgets('a run whose recorder never got a fix finishes with no '
        'distance, not 0 km', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      ActivityResult? handed;
      await tester.pumpWidget(_frame(
          liveFor(activityByName('running')!,
              weightKg: 72.4,
              host: ActivityHost(
                  feed: () => const LiveFeed(distanceKm: 0, gpsActive: true),
                  onFinish: (draft) async {
                    handed = draft;
                    return draft;
                  })),
          Brightness.light,
          1.0));
      await tester.pump();
      expect(find.textContaining('0.00'), findsNothing);
      await tester.tap(find.bySemanticsLabel('Finish session'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();

      expect(handed!.distanceKm, isNull);
    });

    testWidgets('a failed save keeps the draft until a retry lands',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('weight_training')!;
      var calls = 0;
      LiveDraft.begin(a, weightKg: 72.4);
      await tester.pumpWidget(_frame(
          liveFor(a,
              weightKg: 72.4,
              host: ActivityHost(onFinish: (d) async {
                if (calls++ == 0) throw StateError('db locked');
                return d;
              })),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      await _finishStrength(tester);
      await tester.pumpAndSettle();

      expect(LiveDraft.current, isNotNull,
          reason: 'the session is not in the database; the draft is all '
              'there is');
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(LiveDraft.current, isNull,
          reason: 'a retry that lands clears the draft');
    });

    testWidgets('a session ended elsewhere finishes the screen', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);
      final a = activityByName('weight_training')!;
      var finished = 0;
      LiveDraft.begin(a, weightKg: 72.4);
      await tester.pumpWidget(_frame(
          liveFor(a,
              host: ActivityHost(onFinish: (draft) async {
                finished++;
                return draft;
              })),
          Brightness.light,
          1.0));
      await tester.pump(const Duration(seconds: 1));
      expect(finished, 0);
      LiveDraft.clear(); // what a lock-screen or band stop leaves behind
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(finished, 1);
      expect(find.byType(ActivitySummary), findsOneWidget);
    });

    testWidgets('private off on setup wins over a private-by-default activity',
        (tester) async {
      ActivityResult? handed;
      await tester.pumpWidget(_frame(
          liveFor(activityByName('intimacy')!,
              private: false,
              host: ActivityHost(onFinish: (draft) async {
                handed = draft;
                return draft;
              })),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Finish session'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();
      expect(handed!.private, isFalse);
    });

    testWidgets('a flow nobody stepped through records no poses; a sauna gets '
        'no pose screen', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      expect(liveFor(activityByName('sauna')!), isA<LiveMeasured>());
      expect(liveFor(activityByName('cold_plunge')!), isA<LiveMeasured>());

      ActivityResult? handed;
      await tester.pumpWidget(_frame(
          liveFor(activityByName('meditation')!,
              host: ActivityHost(onFinish: (draft) async {
                handed = draft;
                return draft;
              })),
          Brightness.light,
          1.0));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Finish session'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Finish'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(handed!.poses, isEmpty);
    });

    testWidgets('a set logged without touching RPE stores no RPE',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('weight_training')!;
      LiveDraft.begin(a, weightKg: 72.4);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);
      ActivityResult? handed;
      await tester.pumpWidget(_frame(
          liveFor(a,
              weightKg: 72.4,
              host: ActivityHost(onFinish: (draft) async {
                handed = draft;
                return draft;
              })),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      await _finishStrength(tester);
      await tester.pumpAndSettle();
      expect(handed!.strength.sets.first.rpe, isNull);
    });

    // B7: the app keeps no session under a minute with nothing typed in it.
    // The finish says so instead of drawing a summary of a deleted row.
    Future<void> finishShort(
      WidgetTester tester, {
      String? storedId,
      bool dropped = false,
    }) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _frame(
          Scaffold(
            body: Builder(
              builder: (c) => TextButton(
                onPressed: () => Navigator.of(c).push(
                  MaterialPageRoute<void>(
                    builder: (_) => liveFor(
                      activityByName('volleyball')!,
                      host: ActivityHost(
                        onFinish: (d) async =>
                            d.copyWith(sessionId: storedId, dropped: dropped),
                      ),
                    ),
                  ),
                ),
                child: const Text('Start'),
              ),
            ),
          ),
          Brightness.light,
          1.0,
        ),
      );
      await tester.tap(find.text('Start'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Finish session'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();
    }

    testWidgets('a short session the app did not keep gets a notice, not a '
        'summary', (tester) async {
      await finishShort(tester, dropped: true);
      expect(find.text('Too short to save'), findsOneWidget);
      expect(find.byType(ActivitySummary), findsNothing);
      expect(find.text('Start'), findsOneWidget, reason: 'back where it began');
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('a short session the app kept still gets its summary', (
      tester,
    ) async {
      await finishShort(tester, storedId: 'kept');
      expect(find.text('Too short to save'), findsNothing);
      expect(find.byType(ActivitySummary), findsOneWidget);
    });

    testWidgets(
        'interval work/rest/rounds are configurable, not the old 45/30/8',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('crossfit')!;
      expect(archOf(a), Arch.interval);

      // The setup screen defaults to the old values, but they are typed in,
      // not baked into the live screen — bumping work to 50 s here has to
      // reach the countdown, the subtitle AND the progress bar.
      LiveDraft.begin(a, workSec: 50, restSec: 20, rounds: 4);

      await tester.pumpWidget(
          _frame(liveFor(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();

      expect(find.textContaining('50 S WORK'), findsOneWidget);
      expect(find.textContaining('20 S REST'), findsOneWidget);
      expect(find.text('00:50'), findsOneWidget,
          reason: 'the countdown starts from the chosen work length');
      expect(tester.takeException(), isNull);
    });

    testWidgets('an interval draft with no chosen config falls back to 45/30/8',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('crossfit')!;
      LiveDraft.begin(a); // a draft written before this feature existed

      await tester.pumpWidget(
          _frame(liveFor(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();

      expect(find.textContaining('45 S WORK'), findsOneWidget);
      expect(find.textContaining('30 S REST'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'the interval setup screen lets you change work, rest and rounds',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final a = activityByName('crossfit')!;
      await tester.pumpWidget(
          _frame(ActivitySetup(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();

      expect(find.text('45s'), findsOneWidget);
      expect(find.text('30s'), findsOneWidget);
      expect(find.text('8'), findsOneWidget);

      // Bump work up twice (5 s per tap) — the first '+' on the screen is
      // the work stepper's (crossfit has no GPS row ahead of it).
      await tester.tap(find.byIcon(LucideIcons.plus).first);
      await tester.pump();
      await tester.tap(find.byIcon(LucideIcons.plus).first);
      await tester.pump();
      expect(find.text('55s'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a non-interval activity gets no interval steppers',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_frame(
          ActivitySetup(activityByName('running')!, weightKg: 72.4),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      expect(find.text('Rounds'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'a chosen interval survives starting with no host — not just a '
        'draft the host would have opened',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      // ActivityHost.none (the default): `start` stays null, so the block
      // that writes the choice into LiveDraft never runs. Without passing
      // the config straight to `liveFor` too, this is exactly the path
      // that silently fell back to 45/30/8.
      final a = activityByName('crossfit')!;
      await tester.pumpWidget(
          _frame(ActivitySetup(a, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(LucideIcons.plus).first); // work + 5
      await tester.pump();
      await tester.tap(find.text('Start'));
      await tester.pumpAndSettle();

      expect(find.textContaining('50 S WORK'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a collapsed group builds none of its rows', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
          _frame(const ActivityPicker(weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();

      // AnimatedCrossFade builds both of its children whatever it is showing,
      // so every group's rows used to exist while every group was shut.
      expect(find.byType(ActivityRow), findsNothing);

      await tester.tap(find.text(activityLibrary.first.name));
      await tester.pumpAndSettle();
      expect(find.byType(ActivityRow).evaluate().length,
          activityLibrary.first.items.length,
          reason: 'the open group, and only the open group');
    });

    testWidgets('the quick row shows the most-used activities, most-used first',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      // `_frame` carries no localizations, so the English fallbacks are what
      // these headings assert.
      final mostUsed = [
        activityByName('running')!,
        activityByName('weight_training')!,
      ];
      await tester.pumpWidget(_frame(
          ActivityPicker(weightKg: 72.4, mostUsed: mostUsed),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      expect(find.text('MOST DONE'), findsOneWidget);
      expect(find.text('QUICK START'), findsNothing);
      final running = tester.getTopLeft(find.text('Running').first);
      final weights = tester.getTopLeft(find.text('Weight training').first);
      expect(running.dx < weights.dx, isTrue,
          reason: 'the row is left to right, most-used first');
      expect(tester.takeException(), isNull);
    });

    testWidgets('with no history the row falls back to QUICK START',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
          _frame(const ActivityPicker(weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();

      expect(find.text('QUICK START'), findsOneWidget);
      expect(find.text('MOST DONE'), findsNothing);
      // The heading alone proves nothing — the fallback row must actually
      // show the quick-start tiles, not render empty under the heading.
      expect(find.text('Running'), findsOneWidget,
          reason: 'quickStart[0] is Running; its tile must be on screen');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a live split leaves the draft\'s paused seconds out',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues(const {});
      await Prefs.ensureLoaded();
      addTearDown(LiveDraft.clear);

      final t0 = DateTime.utc(2026, 1, 1, 7).millisecondsSinceEpoch;
      final perDeg = haversineMeters(1, 0, 0, 0);
      // 1.1 km north at 10 m/s, standing 60 s after the 500 m mark.
      RoutePoint fix(int i, double m, int sec) => RoutePoint(
          seq: i, tsMs: t0 + sec * 1000, lat: m / perDeg, lng: 0);
      final pts = [
        for (var i = 0; i < 6; i++) fix(i, i * 100.0, i * 10),
        for (var i = 6; i < 12; i++) fix(i, 500, i * 10),
        for (var i = 12; i < 18; i++) fix(i, 600.0 + (i - 12) * 100, i * 10),
      ];
      LiveDraft.begin(activityByName('running')!, weightKg: 72.4)
          .data['pauses'] = [
        [t0 + 50000, t0 + 110000]
      ];

      await tester.pumpWidget(_frame(
          LiveMeasured(activityByName('running')!,
              feed: () => LiveFeed(
                  points: pts,
                  route: [for (final q in pts) Offset(0, q.lat)],
                  gpsActive: true)),
          Brightness.light,
          1.0));
      await tester.pump();

      // 160 s on the raw clock, 100 s once the pause is out.
      expect(find.text('1 km · 01:40'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a location denial is named on the live screen',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      var fixed = 0;
      await tester.pumpWidget(_frame(
          LiveMeasured(activityByName('running')!,
              feed: () => LiveFeed(
                    hr: 132,
                    bandConnected: true,
                    routeIssue: GpsPermissionStatus.deniedForever,
                    onFixRoute: () => fixed++,
                  )),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      // The old screen drew no pill, no map and no sentence.
      expect(find.text('No route: location not allowed'), findsOneWidget);
      await tester.tap(find.text('Open Settings'));
      await tester.pump();
      expect(fixed, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('no route and no heart rate means no splits and no tiles',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_frame(
          LiveMeasured(activityByName('running')!,
              feed: () => const LiveFeed(bandConnected: true)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('Splits'), findsNothing);
      expect(find.textContaining('avg bpm'), findsNothing);
      expect(find.textContaining('this split'), findsNothing);
      expect(find.text('Route so far'), findsNothing);
    });

    testWidgets('a recorded run shows avg HR, split pace and the splits',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2600 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      // A fix every 10 s going north: km 1 at 5 m/s (200 s), km 2 at 4 m/s
      // (250 s), then 300 m at 2.5 m/s (the split in progress, 6:40 per km).
      // Whole-workout pace would read 4:08, and the splits differ by 50 s.
      final m = haversineMeters(1, 0, 0, 0);
      final pts = <RoutePoint>[];
      var meters = 0.0, t = 0;
      void leg(double each, int n) {
        for (var i = 0; i < n; i++) {
          pts.add(RoutePoint(seq: pts.length, tsMs: t, lat: meters / m, lng: 0));
          meters += each;
          t += 10000;
        }
      }

      leg(50, 20);
      leg(40, 25);
      leg(25, 12);
      pts.add(RoutePoint(seq: pts.length, tsMs: t, lat: meters / m, lng: 0));
      await tester.pumpWidget(_frame(
          LiveMeasured(activityByName('running')!,
              feed: () => LiveFeed(
                    // Current HR 150; the curve averages 110.
                    hr: 150,
                    bandConnected: true,
                    gpsActive: true,
                    hrCurve: const [100, 110, 120],
                    distanceKm: 2.3,
                    points: pts,
                    route: [
                      for (final p in pts) Offset(0.5, p.lat * m / 2300)
                    ],
                  )),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('Route so far'), findsOneWidget);
      expect(find.text('Splits'), findsOneWidget);
      // The value sits in the same tile as the label, and is the curve's mean,
      // not the current 150.
      Finder tile(String label, String value) => find.descendant(
          of: find.ancestor(of: find.text(label), matching: find.byType(Column))
              .first,
          matching: find.text(value));
      expect(tile('avg bpm since start', '110'), findsOneWidget);
      expect(tile('avg bpm since start', '150'), findsNothing);
      // Current-split pace, not the whole workout's.
      expect(find.text('6:40'), findsOneWidget);
      expect(find.text('4:08'), findsNothing);
      expect(find.text('1 km · 03:20'), findsOneWidget);
      expect(find.text('2 km · 04:10 · +00:50'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test('RouteMap repaints when only live or the gaps change', () {
      const pts = [Offset(0, 0), Offset(1, 1)];
      final base = RouteMap(pts);
      expect(base.shouldRepaint(RouteMap(pts)), isFalse);
      expect(base.shouldRepaint(RouteMap(pts, live: true)), isTrue);
      expect(base.shouldRepaint(RouteMap(pts, gaps: const [false, true])), isTrue);
    });

    test('the live route comes from the recorder: route, points, position',
        () async {
      expect(routeFeedOf(null).points, isEmpty);
      expect(routeFeedOf(null).route, isEmpty);
      expect(routeFeedOf(null).position, isNull);
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(sink: (_) async {}, batchSize: 100);
      t.start(ctrl.stream);
      for (var i = 0; i < 3; i++) {
        ctrl.add(GpsSample(lat: 0, lng: i * 20 / 111319.49, tsMs: i * 1000));
      }
      await pumpEventQueue();
      final f = routeFeedOf(t);
      expect(f.points, hasLength(3));
      expect(f.route, hasLength(3));
      expect(f.position, isNotNull);
      // No new fix: same lists. A new fix: rebuilt.
      expect(routeFeedOf(t).route, same(f.route));
      expect(routeFeedOf(t).gaps, same(f.gaps));
      ctrl.add(GpsSample(lat: 0, lng: 60 / 111319.49, tsMs: 3000));
      await pumpEventQueue();
      expect(routeFeedOf(t).route, hasLength(4));
      expect(routeFeedOf(t).gaps, hasLength(4));
      await t.stop();
      await ctrl.close();
    });

    test('a route over the antimeridian keeps its shape', () async {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(sink: (_) async {}, batchSize: 100);
      t.start(ctrl.stream);
      // Due east in equal steps, over the line after the second fix.
      const lngs = [179.9997, 179.9999, -179.9999, -179.9997];
      for (var i = 0; i < lngs.length; i++) {
        ctrl.add(GpsSample(lat: 0, lng: lngs[i], tsMs: i * 5000));
      }
      await pumpEventQueue();
      final xs = [for (final o in routeFeedOf(t).route) o.dx];
      expect(xs, hasLength(4));
      for (var i = 0; i < 4; i++) {
        expect(xs[i], closeTo(i / 3, .001));
      }
      await t.stop();
      await ctrl.close();
    });

    group('live map', () {
      final m = haversineMeters(1, 0, 0, 0);
      final pts = [
        for (var i = 0; i <= 50; i++)
          RoutePoint(seq: i, tsMs: i * 10000, lat: 51 + i * 50 / m, lng: 0),
      ];
      final verts = [
        for (final p in pts) RouteVertex(LatLng(p.lat, p.lng), 2),
      ];
      LiveFeed feed({List<RouteVertex>? v, bool gps = true}) => LiveFeed(
            hr: 150,
            bandConnected: true,
            gpsActive: gps,
            distanceKm: 2.5,
            points: pts,
            vertices: v ?? verts,
            position: LatLng(pts.last.lat, 0),
            route: [for (final p in pts) Offset(0.5, (p.lat - 51) * m / 2500)],
          );

      Future<void> pump(WidgetTester t, LiveFeed f) async {
        t.view.physicalSize = const Size(390 * 3, 2600 * 3);
        t.view.devicePixelRatio = 3;
        addTearDown(t.view.reset);
        await t.pumpWidget(_frame(
            LiveMeasured(activityByName('running')!, feed: () => f),
            Brightness.light,
            1.0));
        await t.pump();
        await t.pump(const Duration(milliseconds: 300));
      }

      testWidgets('on by default: a map with both credits, and a failed tile '
          'fetch is not an error', (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        await pump(t, feed());
        expect(find.byType(LiveRouteMap), findsOneWidget);
        expect(find.text('© OpenStreetMap · CARTO'), findsOneWidget);
        expect(t.takeException(), isNull);
      });

      testWidgets('off in settings: the painted route, no map', (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        Prefs.setBool('workout.live_map', false);
        addTearDown(() => Prefs.setBool('workout.live_map', true));
        await pump(t, feed());
        expect(find.byType(LiveRouteMap), findsNothing);
        expect(find.text('Route so far'), findsOneWidget);
      });

      testWidgets('no path, no map and no placeholder', (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        await pump(t, const LiveFeed(bandConnected: true, gpsActive: true));
        expect(find.byType(LiveRouteMap), findsNothing);
        expect(find.text('Route so far'), findsNothing);
      });

      testWidgets('fewer than two real fixes keeps the painted route, not a '
          'blank map', (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        final bad = [verts.first, RouteVertex(LatLng(double.nan, 0), 2)];
        await pump(t, feed(v: bad));
        expect(find.byType(LiveRouteMap), findsNothing);
        expect(find.text('Route so far'), findsOneWidget);
        expect(hasMappableRoute(bad), isFalse);
        expect(hasMappableRoute(verts), isTrue);
        expect(t.takeException(), isNull);
      });

      testWidgets('route card keeps its height when the map arrives', (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        final bad = [verts.first, RouteVertex(LatLng(double.nan, 0), 2)];
        Future<double> h(LiveFeed f) async {
          await pump(t, f);
          return t.getSize(find.byType(ChartFrame).last).height;
        }
        expect(await h(feed(v: bad)), await h(feed()));
      });

      testWidgets('route card height follows the map, not just gps', (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        Future<double> h(LiveFeed f) async {
          await pump(t, f);
          expect(find.byType(LiveRouteMap), findsOneWidget);
          return t.getSize(find.byType(ChartFrame).last).height;
        }
        expect(await h(feed(gps: false)), await h(feed()));
      });

      testWidgets('a route over the antimeridian builds and fits without error',
          (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        final over = [
          for (var i = 0; i < 6; i++)
            RouteVertex(
                LatLng(-17.0, i < 3 ? 179.9 + i * 0.03 : -179.99 + (i - 3) * 0.03),
                2),
        ];
        await pump(t, feed(v: over));
        expect(find.byType(LiveRouteMap), findsOneWidget);
        expect(t.takeException(), isNull);
        final cam = MapCamera.of(t.element(find.byType(TileLayer)));
        expect(cam.zoom, greaterThan(8));
        expect(cam.center.longitude.abs(), greaterThan(179));
      });

      test('a route over the antimeridian is unrolled, any other is left alone',
          () {
        final over = [
          const LatLng(-17.0, 179.9),
          const LatLng(-17.0, -179.9),
          const LatLng(-17.0, -179.8),
        ];
        final w = unrollDateline(over);
        final lngs = over.map(w).map((p) => p.longitude).toList();
        expect(lngs, [179.9, 180.1, 180.2]);
        final local = [const LatLng(51.5, -0.12), const LatLng(51.6, 0.1)];
        expect(local.map(unrollDateline(local)).toList(), local);
      });

      testWidgets('settings Live map row shows the state and fires the toggle',
          (t) async {
        t.view.physicalSize = const Size(390 * 3, 2400 * 3);
        t.view.devicePixelRatio = 3;
        addTearDown(t.view.reset);
        var taps = 0;
        Widget row(bool on) => MaterialApp(
            home: MoreSettingsView(
                version: '1', liveMap: on, onToggleLiveMap: () => taps++));
        await t.pumpWidget(row(false));
        expect(
            t.widget<SetRow>(find.widgetWithText(SetRow, 'Live map')).toggle,
            isFalse);
        await t.tap(find.text('Live map'));
        expect(taps, 1);
        await t.pumpWidget(row(true));
        expect(
            t.widget<SetRow>(find.widgetWithText(SetRow, 'Live map')).toggle,
            isTrue);
      });

      testWidgets('the map takes two-finger gestures only, so a swipe scrolls',
          (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        await pump(t, feed());
        final o = t.widget<FlutterMap>(find.byType(FlutterMap)).options;
        expect(o.interactionOptions.flags & InteractiveFlag.drag, 0);
      });

      test('the live map pref: acked write, and the default is one constant',
          () async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        addTearDown(() => Prefs.setBool('workout.live_map', true));
        expect(liveMapOn, kLiveMapDefault);
        expect(await setLiveMapOn(!kLiveMapDefault), isTrue);
        expect(liveMapOn, !kLiveMapDefault);
      });

      testWidgets('a map laid out at zero size is fitted once it has room',
          (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        final big = ValueNotifier(false);
        await t.pumpWidget(_frame(
            ValueListenableBuilder<bool>(
              valueListenable: big,
              builder: (_, b, _) => SizedBox(
                width: b ? 300 : 0,
                height: b ? 300 : 0,
                child: LiveRouteMap(vertices: verts),
              ),
            ),
            Brightness.light,
            1.0));
        await t.pump();
        await t.pump();
        big.value = true;
        await t.pump();
        await t.pump();
        final c = MapController.of(t.element(find.descendant(of: find.byType(FlutterMap), matching: find.byType(TileLayer)).first));
        expect(c.camera.zoom, isNot(15));
        expect(t.takeException(), isNull);
      });

      testWidgets('a route past the dateline and a one-spot route build',
          (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        final over = [
          for (final x in [179.999, 180.01, -179.99])
            RouteVertex(LatLng(0, x), 2),
        ];
        final spot = [RouteVertex(LatLng(1, 1), 2), RouteVertex(LatLng(1, 1), 2)];
        for (final v in [over, spot]) {
          await t.pumpWidget(_frame(
              SizedBox(width: 300, height: 300, child: LiveRouteMap(vertices: v)),
              Brightness.light,
              1.0));
          await t.pump();
          await t.pump();
          expect(t.takeException(), isNull);
        }
      });

      testWidgets('a rebuild with no new fix keeps the same line layer',
          (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        PolylineLayer layer() => t.widget(find.byType(PolylineLayer));
        Future<void> show(List<RouteVertex> v) => t.pumpWidget(_frame(
            SizedBox(width: 300, height: 300, child: LiveRouteMap(vertices: v)),
            Brightness.light,
            1.0));
        await show(verts);
        FlutterMap map() => t.widget(find.byType(FlutterMap));
        final first = layer();
        final firstMap = map();
        await show(verts);
        expect(layer(), same(first));
        expect(map(), same(firstMap));
        await show([...verts]);
        expect(layer(), isNot(same(first)));
        expect(map(), isNot(same(firstMap)));
      });

      testWidgets('a theme flip keeps the map building', (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        await pump(t, feed());
        final before = t.widget<TileLayer>(find.byType(TileLayer)).tileProvider;
        await t.pumpWidget(_frame(
            LiveMeasured(activityByName('running')!, feed: () => feed()),
            Brightness.dark,
            1.0));
        await t.pump();
        await t.pump(const Duration(milliseconds: 300));
        expect(find.byType(LiveRouteMap), findsOneWidget);
        expect(t.widget<TileLayer>(find.byType(TileLayer)).tileProvider,
            isNot(same(before)));
        expect(t.takeException(), isNull);
      });

      testWidgets('a NaN fix is dropped, not handed to the tile layer',
          (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs.ensureLoaded();
        final bad = [
          ...verts,
          RouteVertex(LatLng(double.nan, 0), 2),
        ];
        await pump(t, feed(v: bad));
        expect(find.byType(LiveRouteMap), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    });

    test('the live feed carries a recording gap as it happens', () async {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(
          sink: (_) async {}, batchSize: 100, rejectStreakLimit: 2);
      t.start(ctrl.stream);
      ctrl.add(GpsSample(lat: 0, lng: 0, tsMs: 0));
      ctrl.add(GpsSample(lat: 0, lng: 20 / 111319.49, tsMs: 1000));
      // Two fixes ~5 km away a second apart agree with each other, not the
      // anchor, so the second is taken as a fresh start.
      ctrl.add(GpsSample(lat: 0, lng: 5000 / 111319.49, tsMs: 2000));
      ctrl.add(GpsSample(lat: 0, lng: 5020 / 111319.49, tsMs: 3000));
      await pumpEventQueue();
      final f = routeFeedOf(t);
      expect(f.gaps, hasLength(f.points.length));
      expect(f.gaps, contains(true));
      await t.stop();
      await ctrl.close();
    });

    for (final live in [false, true]) {
      testWidgets(
          live
              ? 'a fresh fix paints the end pin red on the live dot'
              : 'a stalled fix dims the pin and still draws the live dot',
          (tester) async {
        tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(_frame(
            LiveMeasured(activityByName('running')!,
                feed: () => LiveFeed(
                      bandConnected: true,
                      gpsActive: true,
                      route: const [Offset(0, 0), Offset(1, 1)],
                      distanceKm: 0.1,
                      position: live ? const LatLng(0, 0) : null,
                    )),
            Brightness.light,
            1.0));
        await tester.pumpAndSettle();
        final painters = [
          for (final c
              in tester.widgetList<CustomPaint>(find.byType(CustomPaint)))
            if (c.painter is RouteMap) c.painter as RouteMap
        ];
        expect(painters, isNotEmpty);
        final p = P.of(tester.element(find.byType(LiveMeasured)));
        expect(painters.every((r) => r.live), isTrue);
        expect(painters.every((r) => r.pinEnd == (live ? p.on(C.red) : p.ink3)),
            isTrue);
      });
    }

    testWidgets('imperial: splits and the pace tile read in miles',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2600 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final m = haversineMeters(1, 0, 0, 0);
      // 2000 m at 5 m/s, a fix every 10 s: one whole mile and a bit.
      final pts = [
        for (var i = 0; i <= 40; i++)
          RoutePoint(seq: i, tsMs: i * 10000, lat: i * 50 / m, lng: 0)
      ];
      await tester.pumpWidget(_frame(
          ChangeNotifierProvider<UnitsController>.value(
              value: UnitsController.seed(UnitSystem.imperial),
              child: LiveMeasured(activityByName('running')!,
                  feed: () => LiveFeed(
                        bandConnected: true,
                        gpsActive: true,
                        distanceKm: 2.0,
                        points: pts,
                        route: [
                          for (final p in pts) Offset(0.5, p.lat * m / 2000)
                        ],
                      ))),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.textContaining('1 mi · '), findsOneWidget);
      expect(find.textContaining('/mi'), findsWidgets);
      expect(find.textContaining('1 km'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('metres walked while paused stay out of the headline pace',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2600 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);
      final a = activityByName('running')!;
      final start = DateTime.now().subtract(const Duration(minutes: 20));
      final t0 = start.millisecondsSinceEpoch;
      // 2 km in 12 min, then 500 m walked in an 8 min pause.
      final m = haversineMeters(1, 0, 0, 0);
      final pts = [
        for (var i = 0; i <= 72; i++)
          RoutePoint(
              seq: i, tsMs: t0 + i * 10000, lat: i * 2000 / 72 / m, lng: 0),
        for (var i = 1; i <= 47; i++)
          RoutePoint(
              seq: 72 + i,
              tsMs: t0 + 720000 + i * 10000,
              lat: (2000 + i * 500 / 47) / m,
              lng: 0),
      ];
      LiveDraft.begin(a, startedAt: start).pausedAt =
          start.add(const Duration(minutes: 12));
      await tester.pumpWidget(_frame(
          LiveMeasured(a,
              feed: () => LiveFeed(
                    bandConnected: true,
                    gpsActive: true,
                    distanceKm: 2.5,
                    points: pts,
                  )),
          Brightness.light,
          1.0));
      await tester.pump();
      expect(find.textContaining('2.50', findRichText: true), findsWidgets);
      expect(find.textContaining('6:00', findRichText: true), findsWidgets);
      expect(find.textContaining('4:48', findRichText: true), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the gap before the tiles exists only with tiles',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      Future<int> gaps(List<double?> curve) async {
        await tester.pumpWidget(_frame(
            LiveMeasured(activityByName('running')!,
                feed: () => LiveFeed(bandConnected: true, hrCurve: curve)),
            Brightness.light,
            1.0));
        await tester.pumpAndSettle();
        return find
            .byWidgetPredicate((w) => w is SizedBox && w.height == S.x4)
            .evaluate()
            .length;
      }

      final without = await gaps(const []);
      final withTiles = await gaps(const [100, 110]);
      expect(withTiles, without + 1);
    });

    testWidgets('an absent heart rate says which absence it is',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      Future<void> pumpWith(bool connected) async {
        await tester.pumpWidget(_frame(
            LiveMeasured(activityByName('running')!,
                feed: () => LiveFeed(bandConnected: connected)),
            Brightness.light,
            1.0));
        await tester.pumpAndSettle();
      }

      await pumpWith(false);
      expect(find.textContaining('not connected'), findsOneWidget);
      await pumpWith(true);
      expect(find.textContaining('finger-width'), findsOneWidget,
          reason: 'a fit instruction only makes sense for a band that is there');
    });

    testWidgets('a draftless strength screen chooses nothing and still follows '
        'the band', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);
      LiveDraft.clear();

      var hr = 96;
      await tester.pumpWidget(_frame(
          LiveStrength(activityByName('weight_training')!,
              feed: () => LiveFeed(hr: hr, bandConnected: true)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('Choose exercise'), findsWidgets);
      expect(find.text('Bench press'), findsNothing,
          reason: 'no draft is not evidence that this was a bench press');
      expect(find.text('96'), findsOneWidget);

      // The body is built once and left alone by the 1 Hz tick — but the heart
      // rate on it is measured, so it must not freeze with the rest.
      hr = 141;
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('141'), findsOneWidget);
    });

    testWidgets('the rest countdown ticks without rebuilding the shell',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final activity = activityByName('weight_training')!;
      LiveDraft.begin(activity);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);

      await tester.pumpWidget(_frame(
          LiveStrength(activity),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      expect(find.text('1:30'), findsOneWidget);

      // The countdown used to be a field behind setState, so every one of the
      // ninety ticks rebuilt this state — and with it a whole new LiveShell,
      // header and transport and all. The widget instance is the tell: only
      // _LiveStrengthState.build makes a new one.
      final shell = tester.widget<LiveShell>(find.byType(LiveShell));
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('1:29'), findsOneWidget,
          reason: 'the ring still counts down');
      expect(identical(tester.widget<LiveShell>(find.byType(LiveShell)), shell),
          isTrue,
          reason: 'the shell must not be rebuilt for a number inside the body');
    });

    testWidgets('a first push-up set is bodyweight, not the carried-over load',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final activity = activityByName('weight_training')!;
      LiveDraft.begin(activity);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);

      var sets = <LoggedSet>[];
      await tester.pumpWidget(_frame(
          LiveStrength(activity, onSets: (s) => sets = s),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      expect(sets.single.loadKg, 40, reason: 'bench keeps its stepper load');
      // The rest timer owns the footer until it is skipped.
      await tester.tap(find.text('Skip rest'));
      await tester.pump();

      await tester.tap(find.bySemanticsLabel('Add exercise'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Push-up'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      expect(sets.last.exerciseKey, 'push_up');
      expect(sets.last.loadKg, isNull,
          reason: 'no history for push-ups must not invent a 40 kg load');
      expect(StrengthLog(sets).volumeKg, 40 * 8);
    });

    testWidgets('the strength screen fits a small phone at every text size',
        (tester) async {
      tester.view.physicalSize = const Size(360 * 3, 640 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);
      final now = DateTime.now();
      final history = {
        for (final k in ['bench_press', 'clean'])
          k: SetHistory(
              previous: LoggedSet(k, 12, loadKg: 102.5, at: now),
              best: LoggedSet(k, 10, loadKg: 112.5, at: now)),
      };
      for (final scale in [1.0, 1.3, 2.0, 3.1]) {
        for (final plan in [
          <String>[],
          ['bench_press', 'clean'],
        ]) {
          LiveDraft.begin(activityByName('weight_training')!);
          LiveDraft.current!.put('exercise_plan', plan);
          await tester.pumpWidget(_frame(
              LiveStrength(activityByName('weight_training')!,
                  key: UniqueKey(),
                  private: true,
                  history: history,
                  feed: () => const LiveFeed(
                      hr: 142,
                      zone: 3,
                      zoneMinutes: [1, 2, 3, 0, 0],
                      warmupNudge: true,
                      bandConnected: true)),
              Brightness.dark,
              scale));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: '$scale $plan');
          if (plan.isEmpty) continue;
          for (var i = 0; i < 2; i++) {
            await tester.tap(find.textContaining('Log set'));
            await tester.pump();
            expect(tester.takeException(), isNull, reason: 'resting at $scale');
            await tester.tap(find.text('Skip rest'));
            await tester.pump();
          }
          await tester.tap(find.bySemanticsLabel('Pause'));
          await tester.pump();
          expect(tester.takeException(), isNull, reason: 'paused at $scale');
        }
      }
    });

    testWidgets('the app hears of an exercise when it joins the session',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);
      final a = activityByName('weight_training')!;
      LiveDraft.begin(a);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);
      final told = <List<String>>[];
      await tester.pumpWidget(
          _frame(LiveStrength(a, onPlan: told.add), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Add exercise'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Push-up'));
      await tester.pumpAndSettle();
      expect(told, [
        ['bench_press'],
        ['bench_press', 'push_up'],
      ]);
    });

    testWidgets('holding a step keeps stepping until the finger lifts',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);
      final a = activityByName('weight_training')!;
      LiveDraft.begin(a);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);
      await tester.pumpWidget(_frame(LiveStrength(a), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      final finger = await tester
          .startGesture(tester.getCenter(find.bySemanticsLabel('REPS up')));
      await tester.pump(const Duration(milliseconds: 600));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }
      await finger.up();
      await tester.pumpAndSettle();
      // One step as the hold starts, then one per tick.
      expect(find.text('13'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('13'), findsOneWidget);
    });

    test('a stored 0 kg on a bodyweight lift is a bodyweight set', () {
      double? load(String key, num? kg) => strengthLogFrom([
            {'exercise_key': key, 'reps': 5, 'load_kg': kg}
          ]).sets.single.loadKg;
      expect(load('pull_up', 0), isNull);
      expect(load('pull_up', 20), 20);
      expect(load('bench_press', 0), 0);
      expect(load('bench_press', null), isNull);
    });

    testWidgets('weight on a bodyweight lift is added to the body, from zero',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);
      final activity = activityByName('weight_training')!;
      LiveDraft.begin(activity);
      LiveDraft.current!
          .put('exercise_plan', ['pull_up', 'hanging_leg_raise', 'bench_press']);

      var sets = <LoggedSet>[];
      await tester.pumpWidget(_frame(
          LiveStrength(activity, onSets: (s) => sets = s),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      Future<void> press(String label) async {
        await tester.tap(find.bySemanticsLabel(label));
        await tester.pump();
      }

      Future<void> log() async {
        await tester.tap(find.textContaining('Log set'));
        await tester.pump();
        await tester.tap(find.text('Skip rest'));
        await tester.pump();
      }

      // The first plus is the first step, on screen.
      expect(find.text('BW'), findsOneWidget);
      await press('WEIGHT up');
      expect(find.text('+2.5'), findsOneWidget);
      await press('WEIGHT up');
      await log();
      expect(sets.last.loadKg, 5);
      expect(find.text('+5 × 8'), findsWidgets);

      // Down to nothing is bodyweight again, not a 0 kg load.
      await press('WEIGHT down');
      await press('WEIGHT down');
      expect(find.text('BW'), findsOneWidget);
      await log();
      expect(sets.last.loadKg, isNull);

      // Nor is a typed zero.
      await tester.tap(find.text('BW'));
      await tester.pumpAndSettle();
      await press('0');
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.text('BW'), findsOneWidget);

      // Editing a bodyweight set starts from nothing too.
      await tester.tap(find.text('8 reps').last);
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('WEIGHT up').last);
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(sets.last.loadKg, 2.5);

      // A lift with no step of its own still moves, and inherits nothing.
      await press('Next exercise');
      expect(find.text('BW'), findsOneWidget);
      await press('WEIGHT up');
      await press('WEIGHT up');
      await log();
      expect(sets.last.exerciseKey, 'hanging_leg_raise');
      expect(sets.last.loadKg, 5);

      // The bar keeps its own load.
      await press('Next exercise');
      expect(find.text('40'), findsOneWidget);
      await log();
      expect(sets.last.exerciseKey, 'bench_press');
      expect(sets.last.loadKg, 40);
    });

    testWidgets('a weighted pull-up as top set shows what was added and no 1RM',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 4000 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_frame(
          ActivitySummary(ActivityResult(activityByName('weight_training')!,
              start: _start,
              duration: const Duration(minutes: 30),
              strength: StrengthLog(
                  [LoggedSet('pull_up', 5, loadKg: 20, at: _start)]))),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('+20 kg × 5'), findsOneWidget);
      expect(find.textContaining('1RM'), findsNothing);

      await tester.tap(find.text('Splits'));
      await tester.pumpAndSettle();
      expect(find.text('+20 kg × 5'), findsOneWidget);
      expect(find.text('20 kg × 5'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('custom weight and reps entry updates set values',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final activity = activityByName('weight_training')!;
      LiveDraft.begin(activity);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);

      var sets = <LoggedSet>[];
      await tester.pumpWidget(_frame(
          LiveStrength(activity, onSets: (s) => sets = s),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      await tester.tap(find.text('40'));
      await tester.pumpAndSettle();

      for (final k in ['4', '7', '.', '5']) {
        await tester.tap(find.bySemanticsLabel(k));
        await tester.pump();
      }
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      expect(sets.single.loadKg, 47.5);
    });

    testWidgets('editing a logged set during rest updates the set and draft',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final activity = activityByName('weight_training')!;
      LiveDraft.begin(activity);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);

      var sets = <LoggedSet>[];
      await tester.pumpWidget(_frame(
          LiveStrength(activity, onSets: (s) => sets = s),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      expect(sets.length, 1);
      expect(sets.single.loadKg, 40.0);
      expect(sets.single.reps, 8);

      await tester.tap(find.text('40 × 8'));
      await tester.pumpAndSettle();
      // The sheet has the same pad as the screen under it.
      await tester.tap(find.bySemanticsLabel('WEIGHT up').last);
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('REPS up').last);
      await tester.pump();

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(sets.single.loadKg, 42.5);
      expect(sets.single.reps, 9);

      // A deleted set takes its rest with it.
      await tester.tap(find.text('42.5 × 9'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(BigButton, 'Delete'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(sets, isEmpty);
      expect(find.text('Skip rest'), findsNothing);
    });

    testWidgets('editing a set in ActivitySummary updates strength log',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      final initialSets = [
        LoggedSet('bench_press', 8, loadKg: 50.0, at: DateTime.now()),
      ];
      final r = _result(Arch.strength).copyWith(
        strength: StrengthLog(initialSets),
      );

      await tester.pumpWidget(_frame(
        ActivitySummary(r, weightKg: 75.0),
        Brightness.light,
        1.0,
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Splits'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('50 kg × 8'));
      await tester.pumpAndSettle();

      final textFields = find.byType(TextField);
      await tester.enterText(textFields.first, '57.5');
      await tester.enterText(textFields.last, '9');
      await tester.tap(find.text('8').last);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('57.5 kg × 9'), findsOneWidget);
      expect(find.text('RPE 8'), findsOneWidget);
    });

    testWidgets('a session that failed to save says so and can retry',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      var attempts = 0;
      final r = _result(Arch.route);
      await tester.pumpWidget(_frame(
          ActivitySummary(r, weightKg: 72.4, onRetrySave: () async {
            attempts++;
            if (attempts == 1) throw StateError('disk');
            return r;
          }),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      // The summary used to be identical to a successful one.
      expect(find.text('This session is not saved yet'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text('This session is not saved yet'), findsOneWidget,
          reason: 'a retry that threw has not saved anything either');

      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text('This session is not saved yet'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a retry that lands as a drop says too short, not a summary',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2200 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      var attempts = 0;
      final r = _result(Arch.route);
      await tester.pumpWidget(_frame(
          ActivitySummary(r, weightKg: 72.4, onRetrySave: () async {
            attempts++;
            if (attempts == 1) throw StateError('disk');
            return r.copyWith(dropped: true);
          }),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('This session is not saved yet'), findsOneWidget);

      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text('This session is not saved yet'), findsOneWidget,
          reason: 'the first retry threw');

      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      // The notice, not a summary of a session that is not stored. (The test
      // frame has no route under the summary, so the pop has nowhere to go.)
      expect(find.text('Too short to save'), findsOneWidget);
    });

    testWidgets('the picker lists every activity and searches by name',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
          _frame(const ActivityPicker(weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();

      expect(find.text('Search ${allActivities.length} activities'),
          findsOneWidget);
      await tester.enterText(find.byType(TextField), 'kayak');
      await tester.pumpAndSettle();
      expect(find.text('Kayaking'), findsOneWidget);
      expect(find.text('Running'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('setup offers no goal it cannot honour', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      // The GOAL picker is gone. Nothing carried a goal or a target into the
      // session — no LiveDraft field, no live screen, no alert — so the only
      // thing it did was make the calorie line quote '45 min', a duration the
      // user had not chosen and could not see anywhere else on the screen.
      await tester.pumpWidget(_frame(
          ActivitySetup(activityByName('running')!, weightKg: 72.4),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.text('GOAL'), findsNothing);
      expect(find.text('Distance'), findsNothing);
      expect(find.text('Calories'), findsNothing);
      // The estimate is a RATE, on the picker's own thirty-minute basis.
      expect(find.textContaining('per 30 min'), findsOneWidget);
      expect(find.textContaining('for 45 min'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the unpriced activity offers no number it cannot source',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      final general = activityByName('general_workout')!;

      // THE PICKER ROW. Every other row ends in "N kcal / 30 min", or in its
      // MET when there is no body weight. This one has neither to end in, and
      // the point is that it ends in nothing rather than in a placeholder.
      await tester.pumpWidget(
          _frame(const ActivityPicker(weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'general');
      await tester.pumpAndSettle();
      expect(find.text(general.name), findsOneWidget);
      expect(find.textContaining('kcal / 30 min'), findsNothing);
      expect(find.textContaining('MET'), findsNothing,
          reason: 'a MET this row does not have must not be printed as one');

      // THE SETUP SCREEN. A weight IS set here, so "Calories need your
      // weight" would be a lie about which input is missing.
      await tester.pumpWidget(
          _frame(ActivitySetup(general, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      expect(find.textContaining('per 30 min'), findsNothing);
      expect(find.textContaining('Calories need your weight'), findsNothing);
      expect(find.textContaining('No estimate up front'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the unpriced session explains only a missing figure',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      final general = activityByName('general_workout')!;
      final base = _result(Arch.basic);

      // WITH calories: the heart-rate estimator ran, so there IS a figure —
      // and the basis line must not attribute any of it to a MET.
      await tester.pumpWidget(_frame(
          ActivitySummary(
              ActivityResult(general,
                  start: base.start,
                  duration: base.duration,
                  avgHr: 131,
                  maxHr: 158,
                  calories: 402,
                  hr: base.hr,
                  zoneMinutes: base.zoneMinutes),
              weightKg: 72.4),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.textContaining('MET,'), findsNothing);
      expect(find.textContaining('MET and your weight'), findsNothing);
      // A figure needs no method note under it.
      expect(find.textContaining('Estimated from your'), findsNothing);

      // The same session with no weight set: the figure is there, so nothing
      // says it needs one.
      await tester.pumpWidget(_frame(
          ActivitySummary(ActivityResult(general,
              start: base.start, duration: base.duration, calories: 402)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.textContaining('402'), findsWidgets);
      expect(find.textContaining('Calories need your weight'), findsNothing);

      // WITHOUT calories: the missing-anchors explanation is the one that
      // applies, and it is about heart rate, not about a MET either.
      await tester.pumpWidget(_frame(
          ActivitySummary(
              ActivityResult(general,
                  start: base.start,
                  duration: base.duration,
                  avgHr: 131,
                  maxHr: 158,
                  hr: base.hr,
                  zoneMinutes: base.zoneMinutes),
              weightKg: 72.4),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.textContaining('No calorie figure for this session'),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('padel has no MET but was named, and no copy says otherwise',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      final padel = activityByName('padel')!;
      final base = _result(Arch.match);
      await tester.pumpWidget(
          _frame(ActivitySetup(padel, weightKg: 72.4), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      expect(find.textContaining('No estimate up front'), findsOneWidget);
      expect(find.textContaining('names no activity'), findsNothing);

      await tester.pumpWidget(_frame(
          ActivitySummary(
              ActivityResult(padel,
                  start: base.start,
                  duration: base.duration,
                  avgHr: 131,
                  maxHr: 158,
                  calories: 402,
                  hr: base.hr,
                  zoneMinutes: base.zoneMinutes),
              weightKg: 72.4),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
      expect(find.textContaining('Estimated from your'), findsNothing);
      expect(find.textContaining('named no activity'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the strength logger accumulates volume, sets and reps',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final activity = activityByName('weight_training')!;
      LiveDraft.begin(activity, weightKg: 72.4);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);

      await tester.pumpWidget(_frame(
          liveFor(activity, weightKg: 72.4),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      // Default entry is 40 kg × 8 = 320 kg of volume for one set.
      await tester.tap(find.textContaining('Log set'));
      await tester.pump();

      expect(find.textContaining('320 kg · '), findsOneWidget);
      expect(find.text('40 × 8'), findsWidgets);
      expect(find.text('1:30'), findsOneWidget);
      expect(find.text('Skip rest'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'imperial: the stepper shows lb, steps by a clean 5 lb plate, and '
        'volume totals in lb — never kg', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      addTearDown(LiveDraft.clear);

      final activity = activityByName('weight_training')!;
      LiveDraft.begin(activity, weightKg: 72.4);
      LiveDraft.current!.put('exercise_plan', ['bench_press']);

      await tester.pumpWidget(_frame(
          ChangeNotifierProvider<UnitsController>.value(
              value: UnitsController.seed(UnitSystem.imperial),
              child: liveFor(activity, weightKg: 72.4)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();

      // Default entry is 40 kg, shown as its lb rounding — never "40 kg".
      expect(find.text('88'), findsOneWidget);
      expect(find.text('kg'), findsNothing);
      expect(find.text('lb'), findsWidgets);

      // One tap steps a clean 5 lb (not a raw 2.5 kg → 5.5 lb conversion).
      await tester.tap(find.bySemanticsLabel('WEIGHT up'));
      await tester.pump();
      expect(find.text('93'), findsOneWidget);

      await tester.tap(find.textContaining('Log set'));
      await tester.pump();
      expect(find.text('93 × 8'), findsWidgets);
      // Volume = 93 lb × 8 reps, shown in lb.
      final u = UnitsController.seed(UnitSystem.imperial);
      final loggedKg = u.weightToKg('93')!;
      expect(find.textContaining(
              '${u.weightValue(loggedKg * 8).round()} lb · '),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('share asks one question and prints the rest', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1600 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
          _frame(ShareSheet(_result(Arch.strength)), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      // One card and one question. The style list and the stat picker are
      // gone: a lift never had a texture to choose, and asking which of your
      // own measurements to leave off a card with room for all of them was
      // the screen asking the user to do its job.
      expect(find.text('CHOOSE A STYLE'), findsNothing);
      expect(find.text('INCLUDE'), findsNothing);
      expect(find.text('Minimal'), findsNothing);
      expect(find.text('Muscle map'), findsNothing);
      expect(find.text('Add a photo'), findsOneWidget);
      // A lift has no distance, so no card of it can carry one.
      expect(find.text('DISTANCE'), findsNothing);

      await tester.pumpWidget(
          _frame(ShareSheet(_result(Arch.route)), Brightness.light, 1.0));
      await tester.pumpAndSettle();
      // A run's hero IS its distance, so the grid does not repeat it — the
      // pace it also measured is what proves the stats are being printed.
      expect(find.text('PACE'), findsOneWidget);
      expect(find.text('DISTANCE'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('strength load stepper limits', () {
    final lb = UnitsController.seed(UnitSystem.imperial);
    final kgU = UnitsController.seed(UnitSystem.metric);

    test('metric steps and clamps at 0 and 500', () {
      expect(stepStrengthLoad(60, 2.5, kgU), 62.5);
      expect(stepStrengthLoad(499, 2.5, kgU), 500);
      expect(stepStrengthLoad(500, 2.5, kgU), 500);
      expect(stepStrengthLoad(1, -2.5, kgU), 0);
    });

    test('imperial 5 lb presses do not drift', () {
      var kg = lb.weightToKg('135')!;
      for (var i = 0; i < 20; i++) {
        kg = stepStrengthLoad(kg, lb.loadStepKg(2.5), lb);
      }
      expect(double.parse(lb.weightValue(kg).toStringAsFixed(2)), 235.0);
      for (var i = 0; i < 20; i++) {
        kg = stepStrengthLoad(kg, -lb.loadStepKg(2.5), lb);
      }
      expect(double.parse(lb.weightValue(kg).toStringAsFixed(2)), 135.0);
    });

    test('imperial cap is 1100 lb, matching the editor', () {
      final top = lb.weightToKg('1100')!;
      expect(strengthLoadInRange(top, lb), isTrue);
      expect(strengthLoadInRange(lb.weightToKg('1101')!, lb), isFalse);
      expect(stepStrengthLoad(top, lb.loadStepKg(2.5), lb), top);
      expect(strengthLoadInRange(500.1, kgU), isFalse);
      expect(strengthLoadInRange(-1, kgU), isFalse);
    });
  });

  testWidgets("setup's heart-rate row: a paired band is 'not connected', no band is no live heart rate",
      (tester) async {
    tester.view.physicalSize = const Size(390 * 3, 1400 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    addTearDown(LiveDraft.clear);
    Future<void> show(bool paired) async {
      await tester.pumpWidget(_frame(
          ActivitySetup(activityByName('running')!,
              key: ValueKey(paired),
              weightKg: 72.4,
              host: ActivityHost(bandPaired: paired)),
          Brightness.light,
          1.0));
      await tester.pumpAndSettle();
    }

    await show(true);
    expect(find.text('No band connected'), findsOneWidget);
    expect(find.text('No live heart rate'), findsNothing);
    await show(false);
    expect(find.text('No live heart rate'), findsOneWidget);
    expect(find.text('No band connected'), findsNothing);
  });
}

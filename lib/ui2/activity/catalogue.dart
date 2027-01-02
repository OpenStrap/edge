// The activity vocabulary — ~70 things a person actually does, in eight
// groups, each carrying a published MET value except the one row that names
// no activity at all.
//
// Why MET and not a made-up "intensity": a calorie figure has to come from
// somewhere, and "somewhere" is Ainsworth et al., Compendium of Physical
// Activities (2011 update, Med Sci Sports Exerc 43(8):1575-81). The arithmetic
// is one line — kcal = MET × 3.5 × kg / 200 × minutes — and it needs body
// weight, which the app may not have. So [Activity.kcal] returns null rather
// than a number, and the screens say so. A fabricated calorie count is worse
// than no calorie count, because it looks the same as a measured one.
//
// The app's stored workout vocabulary is the free-form `sessions.type` TEXT
// column, so this table needs no schema of its own: [byName] maps a stored
// type back to its entry, and an unknown type simply falls through to null.

import 'package:flutter/widgets.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../theme.dart';

part 'wger_exercises.g.dart';

/// How a session is tracked — which decides which live screen it opens, and
/// therefore which parameters the user is asked for.
enum Track {
  /// Strength — reps, load, rest. Entered, never measured.
  sets,

  /// Running, cycling, swimming, rowing — distance and pace.
  distance,

  /// Sports and classes — anything simply timed.
  duration,

  /// HIIT, circuits, tabata — work/rest rounds.
  interval,

  /// Yoga, stretching, breathwork — time, breath, stillness.
  stillness,
}

class Activity {
  final String name;
  final IconData icon;
  final Color color;
  final Track track;

  /// Metabolic equivalent of task — the honest basis for a calorie estimate.
  /// Compendium of Physical Activities, Ainsworth et al.
  ///
  /// NULL for a row the compendium cannot price. 'General workout' means the
  /// user did not say what they did, and the compendium prices named
  /// activities; 'Padel' is named but has no compendium row at all. Every number that could go here
  /// would be a stand-in — which is the 'Custom activity' mistake below,
  /// whose MET of 4.0 was invented. So [kcal] returns null, the picker and
  /// the setup screen show no estimate, and the session still gets a REAL
  /// calorie figure afterwards: the post-session estimator in
  /// `compute/manual_session.dart` works from heart rate and never reads a
  /// MET. The guess is what is missing, not the calories.
  final double? met;

  /// Whether a route is worth recording. GPS activities get the map.
  final bool gps;

  /// Defaults the session's privacy toggle on. Not a different kind of
  /// activity — a different default, which the user can flip either way.
  final bool private;

  /// Locomotion on foot, so the strap's 100 Hz pedometer may count its steps.
  ///
  /// NOT the same question as [gps] — cycling records a route and takes no
  /// steps; a treadmill takes steps and records nothing. Default false: an
  /// activity is only gait when someone has said so, because the failure is
  /// silent and expensive. Wrist step error is UNBOUNDED ABOVE on rhythmic arm
  /// work (OxWalk: +199.5% worst case at the wrist against +5.3% at the hip),
  /// so rowing or boxing admitted here would bank hundreds of steps nobody
  /// took. `kGaitStepTypeKeys` is derived from this flag and pinned to it in
  /// both directions by test/gait_step_types_test.dart.
  final bool gait;

  const Activity(this.name, this.icon, this.color, this.track, this.met,
      {this.gps = false, this.private = false, this.gait = false});

  /// kcal = MET × 3.5 × kg / 200 × minutes.
  ///
  /// Null when body weight is unknown, and null when the activity carries no
  /// MET. There is no default for either: both numbers would be
  /// indistinguishable from a real one on screen.
  int? kcal(double? kg, int minutes) => kg == null || kg <= 0 || met == null
      ? null
      : (met! * 3.5 * kg / 200 * minutes).round();

  /// The stored `sessions.type` for this activity.
  String get typeKey => name.toLowerCase().replaceAll(' ', '_');

  /// Localized display only; stored names and keys remain unchanged.
  String displayName(BuildContext c) => localizedName(AppLocalizations.of(c));

  String localizedName(AppLocalizations? l) => catalogueName(l, name);
}

/// Activities whose point is the weight carried. The setup screen asks for it
/// and the session keeps it (`sessions.load_kg`), because it changes from one
/// outing to the next and nothing can measure it.
const loadCarried = {'Rucking', 'Treadmill ruck'};

/// Whether a session keeps the body weight it was done at
/// (`sessions.body_kg`): a ruck for its share of body weight, a strength
/// session for the lifts in [wholeBodyLifts], and only when it has one.
bool keepsBodyWeight(Activity a) =>
    loadCarried.contains(a.name) || a.track == Track.sets;

/// Activities done on a machine that shows its own distance. Nothing in this
/// app can measure it, so the summary takes what the machine said, typed by
/// the user, and keeps it apart from any measured distance
/// (`sessions.entered_distance_m`).
const distanceEntered = {'Treadmill ruck'};

class ActGroup {
  final String name;
  final IconData icon;
  final List<Activity> items;
  const ActGroup(this.name, this.icon, this.items);

  String displayName(BuildContext c) => localizedName(AppLocalizations.of(c));

  String localizedName(AppLocalizations? l) => catalogueName(l, name);
}

String catalogueName(AppLocalizations? l, String name) =>
    l?.activityCatalogueName(
      'k${name.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '')}',
      name,
    ) ??
    name;

const activityLibrary = <ActGroup>[
  ActGroup('Cardio', LucideIcons.heartPulse, [
    Activity('Running', LucideIcons.footprints, C.green, Track.distance, 9.8,
        gps: true, gait: true),
    Activity(
        'Trail running', LucideIcons.mountain, C.green, Track.distance, 10.5,
        gps: true, gait: true),
    Activity('Walking', LucideIcons.footprints, C.teal, Track.distance, 3.5,
        gps: true, gait: true),
    // No MET: no compendium row is confirmable from this repo, and a number
    // borrowed from plain walking would be a stand-in. HR-based estimate applies.
    // No gait flag: poles change the arm swing the step counter relies on.
    Activity('Nordic walking', LucideIcons.footprints, C.teal, Track.distance,
        null,
        gps: true),
    Activity('Hiking', LucideIcons.mountainSnow, C.green, Track.distance, 6.0,
        gps: true, gait: true),
    // Compendium 17010, backpacking. One flat rate, so it reads the same for
    // a light pack and a heavy one: the pack weight is stored on the session
    // ([loadCarried]) and is not yet part of any estimate.
    Activity('Rucking', LucideIcons.backpack, C.green, Track.distance, 7.0,
        gps: true, gait: true),
    Activity('Cycling', LucideIcons.bike, C.blue, Track.distance, 8.0,
        gps: true),
    Activity('Indoor bike', LucideIcons.bike, C.blue, Track.duration, 7.0),
    Activity('Rowing', LucideIcons.sailboat, C.teal, Track.distance, 7.0),
    Activity('Swimming', LucideIcons.waves, C.blue, Track.distance, 8.3),
    Activity('Elliptical', LucideIcons.activity, C.purple, Track.duration, 5.0),
    Activity(
        'Stair climber', LucideIcons.trendingUp, C.orange, Track.duration, 9.0),
    // Tracked by duration, not distance: a treadmill belt reports nothing to
    // this app and a wrist cannot measure indoor distance, so the session is
    // its heart rate and its clock.
    Activity('Treadmill', LucideIcons.footprints, C.green, Track.duration, 8.3, gait: true),
    // The indoor ruck, split off the way Treadmill is from Running: no route,
    // so its distance is what the belt's display said ([distanceEntered]).
    Activity(
        'Treadmill ruck', LucideIcons.backpack, C.green, Track.duration, 7.0,
        gait: true),
    Activity('Jump rope', LucideIcons.circleDashed, C.red, Track.interval, 12.3),
  ]),
  ActGroup('Strength', LucideIcons.dumbbell, [
    Activity('Weight training', LucideIcons.dumbbell, C.purple, Track.sets, 6.0),
    Activity('Powerlifting', LucideIcons.dumbbell, C.purple, Track.sets, 6.0),
    Activity(
        'Bodyweight', LucideIcons.personStanding, C.purple, Track.sets, 4.5),
    Activity(
        'Calisthenics', LucideIcons.personStanding, C.purple, Track.sets, 5.0),
    Activity('Kettlebell', LucideIcons.dumbbell, C.orange, Track.interval, 8.0),
    Activity('CrossFit', LucideIcons.flame, C.red, Track.interval, 9.0),
    Activity('HIIT', LucideIcons.zap, C.red, Track.interval, 10.0),
    Activity(
        'Circuit training', LucideIcons.repeat2, C.orange, Track.interval, 7.5),
    Activity('Functional', LucideIcons.boxes, C.purple, Track.sets, 5.5),
  ]),
  ActGroup('Sports', LucideIcons.trophy, [
    Activity('Football', LucideIcons.volleyball, C.green, Track.duration, 8.0),
    Activity('Soccer', LucideIcons.volleyball, C.green, Track.duration, 8.0),
    Activity('Basketball', LucideIcons.volleyball, C.orange, Track.duration, 8.0),
    Activity('Cricket', LucideIcons.target, C.green, Track.duration, 5.0),
    Activity('Tennis', LucideIcons.volleyball, C.yellow, Track.duration, 7.3),
    Activity('Badminton', LucideIcons.volleyball, C.teal, Track.duration, 5.5),
    Activity(
        'Table tennis', LucideIcons.volleyball, C.blue, Track.duration, 4.0),
    Activity('Squash', LucideIcons.volleyball, C.red, Track.duration, 12.0),
    // No MET: the compendium has no padel row. Tennis doubles and paddleball
    // are different games, and borrowing either would be a stand-in. The
    // post-session estimate still works from heart rate.
    Activity('Padel', LucideIcons.volleyball, C.yellow, Track.duration, null),
    // No MET for the same reason: the 2011 compendium predates pickleball as
    // a listed activity, and paddleball or tennis doubles would be a guess.
    Activity(
        'Pickleball', LucideIcons.volleyball, C.green, Track.duration, null),
    Activity('Volleyball', LucideIcons.volleyball, C.orange, Track.duration, 6.0),
    Activity('Hockey', LucideIcons.target, C.blue, Track.duration, 8.0),
    Activity('Baseball', LucideIcons.target, C.red, Track.duration, 5.0),
    Activity('Rugby', LucideIcons.volleyball, C.green, Track.duration, 8.3),
    Activity('Golf', LucideIcons.flag, C.green, Track.duration, 4.8),
    // Compendium 15092, "bowling, indoor, bowling alley". This row IS the
    // alley — that assumption is the choice being made here, not a fact about
    // what users do — because the alternative is two near-identical rows. The
    // bare 15090 "bowling" is 3.0, and neither number is the measured one.
    Activity('Bowling', LucideIcons.circleDot, C.indigo, Track.duration, 3.8),
    Activity('Boxing', LucideIcons.hand, C.red, Track.interval, 12.8),
    Activity('Martial arts', LucideIcons.hand, C.red, Track.duration, 10.3),
    Activity('Wrestling', LucideIcons.users, C.orange, Track.duration, 6.0),
    Activity('Climbing', LucideIcons.mountain, C.orange, Track.duration, 8.0),
  ]),
  ActGroup('Athletics', LucideIcons.medal, [
    Activity('Sprinting', LucideIcons.zap, C.red, Track.interval, 23.0),
    Activity('Track intervals', LucideIcons.timer, C.red, Track.interval, 11.8),
    Activity(
        'Cross country', LucideIcons.mountain, C.green, Track.distance, 9.0,
        gps: true, gait: true),
    Activity('Hurdles', LucideIcons.zap, C.orange, Track.interval, 10.0),
    Activity('Long jump', LucideIcons.moveUpRight, C.orange, Track.duration, 6.0),
    Activity('Shot put', LucideIcons.circle, C.purple, Track.duration, 4.0),
    Activity('Javelin', LucideIcons.moveUpRight, C.purple, Track.duration, 4.0),
    Activity('Pole vault', LucideIcons.moveUp, C.orange, Track.duration, 6.0),
  ]),
  ActGroup('Outdoor', LucideIcons.trees, [
    Activity('Mountain biking', LucideIcons.bike, C.green, Track.distance, 8.5,
        gps: true),
    Activity('Kayaking', LucideIcons.sailboat, C.blue, Track.distance, 5.0,
        gps: true),
    Activity('Surfing', LucideIcons.waves, C.blue, Track.duration, 5.0),
    Activity('Paddleboard', LucideIcons.sailboat, C.teal, Track.distance, 6.0,
        gps: true),
    Activity('Skiing', LucideIcons.snowflake, C.blue, Track.distance, 7.0,
        gps: true),
    Activity(
        'Snowboarding', LucideIcons.snowflake, C.indigo, Track.distance, 5.3,
        gps: true),
    Activity('Skating', LucideIcons.circleDashed, C.purple, Track.distance, 7.0,
        gps: true),
    // Compendium 15580, "skateboarding, general, moderate effort". Timed, not
    // a route: a park session goes nowhere, and cruising is the longboard rows.
    Activity(
        'Skateboarding', LucideIcons.circleDashed, C.orange, Track.duration, 5.0),
    Activity('Horse riding', LucideIcons.rabbit, C.orange, Track.duration, 5.5),
  ]),
  ActGroup('Mind & body', LucideIcons.leaf, [
    Activity('Yoga', LucideIcons.personStanding, C.teal, Track.stillness, 3.0),
    Activity('Pilates', LucideIcons.personStanding, C.teal, Track.stillness, 3.8),
    Activity(
        'Stretching', LucideIcons.personStanding, C.green, Track.stillness, 2.3),
    Activity(
        'Mobility', LucideIcons.personStanding, C.green, Track.stillness, 3.0),
    Activity('Tai chi', LucideIcons.wind, C.teal, Track.stillness, 3.0),
    Activity('Breathwork', LucideIcons.wind, C.teal, Track.stillness, 1.5),
    Activity('Meditation', LucideIcons.brain, C.purple, Track.stillness, 1.3),
  ]),
  ActGroup('Everyday', LucideIcons.house, [
    Activity('Housework', LucideIcons.house, C.n500, Track.duration, 3.3),
    Activity('Gardening', LucideIcons.sprout, C.green, Track.duration, 3.8),
    Activity('Dog walking', LucideIcons.dog, C.teal, Track.distance, 3.0,
        gps: true, gait: true),
    Activity('Childcare', LucideIcons.baby, C.pink, Track.duration, 3.0),
    Activity('DIY', LucideIcons.hammer, C.orange, Track.duration, 4.5),
    Activity('Shopping', LucideIcons.shoppingBag, C.n500, Track.duration, 2.3),
    Activity('Stairs', LucideIcons.trendingUp, C.orange, Track.duration, 8.0),
  ]),
  ActGroup('Other', LucideIcons.ellipsis, [
    // The catch-all: nothing in the catalogue matched, or hunting for the
    // match was not worth it. NO MET, and that is the whole design of the row
    // — see [Activity.met]. 02060 "health club exercise, general" was the
    // near miss, and it prices a gym session, which is not what this row
    // means. Tracked by duration because the clock and the heart-rate trace
    // are everything the app knows about a workout nobody named.
    Activity('General workout', LucideIcons.activity, C.purple,
        Track.duration, null),
    Activity('Dancing', LucideIcons.music, C.pink, Track.duration, 7.8),
    // A normal entry with a real MET and a privacy default, exactly as Apple
    // Health carries it. Coyness here would be its own kind of judgement.
    Activity('Intimacy', LucideIcons.heart, C.pink, Track.duration, 5.8,
        private: true),
    Activity(
        'Physiotherapy', LucideIcons.stethoscope, C.blue, Track.duration, 3.0),
    Activity('Sauna', LucideIcons.thermometer, C.orange, Track.stillness, 1.5),
    Activity('Cold plunge', LucideIcons.snowflake, C.blue, Track.stillness, 2.0),
    // There is no 'Custom activity' row. It carried a MET of 4.0, which is not
    // in the compendium and could not be — the whole point of a custom entry
    // is that the app does not know what it is — and every session made with
    // it banked a specific-looking calorie figure derived from nothing about
    // what the user did, under one shared type key, with no name field
    // anywhere to say what it had been.
  ]),
];

/// What the app has to say about a calorie figure, in one place because it was
/// said in four and drifted: one site kept quoting a "±15%" error bar that no
/// estimator computes, long after the others dropped it.
const kCalorieWhy =
    'Calories are estimates based on your weight and on the activity, your heart rate, or both.';

/// TS-03 — what every zone chart in the app has to admit about its own edges.
///
/// The five bands are percentages of a ceiling nobody measured on this user:
/// `estimatedMaxHr(age, family)`, Tanaka's age line for the strap that recorded
/// it. At 30 that is 187 and a real ceiling can sit 20 bpm either side of it,
/// so every boundary drawn off it moves with it. Saying that on the chart is a
/// materially different claim from printing five confident bpm ranges, and it
/// is the claim we can actually support.
///
/// One string because two screens draw a full zone chart (the session summary
/// and the day-strain detail) and it has to say the same thing on both. The
/// compact bar on a history row does not carry it — that row taps straight
/// through to the summary, which does.
///
/// Never "fat burning zone", never "aerobic threshold": these are convention
/// edges on a guessed ceiling, not measurements of anything metabolic.
/// NOT "your age and your strap": [estimatedMaxHr] takes `deviceFamily` and
/// DELIBERATELY IGNORES IT (hr_max.dart) — Tanaka is a population regression on
/// age alone, and swapping the strap does not move it by one bpm. The sentence
/// named an input that provably has no effect on the number it describes.
const kZonesWhy = 'Zone edges are percentages of a maximum heart rate '
    'estimated from your age — not one measured on you.';

/// English, non-localized fallback/test seam — see [zonesWhyFootnote] and
/// [zonesWhy] for the localized callers actually used by the UI.
String zonesWhyFootnote([AppLocalizations? l]) => l?.catalogueZonesWhy ?? kZonesWhy;

/// THE sentence a zone chart carries, for the anchors THAT chart was banded on.
///
/// [source] is the set's own stamp (`karvonen` · `observed` · `entered` · `tanaka`) and
/// [maxHr] the ceiling it is 100 % of. One function because the day-strain
/// detail and a session's summary card draw the same bands off the same
/// `trainingZones` set, and only one of them was reading the stamp: the summary
/// hard-coded [kZonesWhy] and so told a user whose zones were banded on a
/// MEASURED ceiling that they came from their age. A card that reports 13
/// minutes above a boundary its own footnote misattributes is unanswerable —
/// there is no number on screen to check it against.
///
/// [kZonesWhy] (via [zonesWhyFootnote]) is the fallback rather than a fourth
/// branch: an unknown stamp and a measured stamp with no ceiling to name are
/// both "we cannot say this was measured on you", which is what the estimate
/// sentence already says. [l] is optional so the non-UI test seam
/// (`hr_ceiling_zones_test.dart`) can call this with the plain English copy.
String zonesWhy(String? source, num? maxHr, [AppLocalizations? l]) => source ==
        'manual'
    // Typed-in bpm edges: no ceiling and no age behind them (the 220 stamped
    // as maxHr is a placeholder), so neither sentence below applies.
    ? l?.activityZonesAnchorManual ??
        'Set by you, not computed — these five thresholds override whatever '
            'your age or a measured ceiling would have given you.'
    : maxHr == null
    ? zonesWhyFootnote(l)
    : switch (source) {
        'karvonen' =>
          l?.dayStrainZoneFootnoteKarvonen(maxHr.round()) ??
              'Zone edges span the gap between your measured resting heart rate '
                  'and the highest we have seen (${maxHr.round()} bpm). Both '
                  'measured on you.',
        'observed' =>
          l?.dayStrainZoneFootnoteObserved(maxHr.round()) ??
              'Zone edges are percentages of the highest heart rate we have seen '
                  '(${maxHr.round()} bpm) — measured, not estimated.',
        'entered' =>
          l?.activityZonesAnchorEntered(maxHr.round()) ??
              'Zone edges are percentages of the maximum heart rate you '
                  'entered (${maxHr.round()} bpm).',
        _ => zonesWhyFootnote(l),
      };

/// The row that means most people never open the catalogue.
const quickStart = <Activity>[
  Activity('Running', LucideIcons.footprints, C.green, Track.distance, 9.8,
      gps: true, gait: true),
  Activity('Weight training', LucideIcons.dumbbell, C.purple, Track.sets, 6.0),
  Activity('Cycling', LucideIcons.bike, C.blue, Track.distance, 8.0, gps: true),
  Activity('Walking', LucideIcons.footprints, C.teal, Track.distance, 3.5,
      gps: true, gait: true),
  Activity('Football', LucideIcons.volleyball, C.green, Track.duration, 8.0),
  Activity('Yoga', LucideIcons.personStanding, C.teal, Track.stillness, 3.0),
];

final List<Activity> allActivities = [
  for (final g in activityLibrary) ...g.items,
];

final Map<String, Activity> _byKey = {
  for (final a in allActivities) a.typeKey: a,
};

/// Resolve a stored `sessions.type` (or a display name) back to its entry.
/// Null for a type this build does not know — the caller renders the row with
/// what it has rather than guessing an icon and a MET.
Activity? activityByName(String? type) =>
    type == null ? null : _byKey[type.toLowerCase().replaceAll(' ', '_')];

// ── EXERCISES ──────────────────────────────────────────────────────────────
// The strength catalogue. The hand-written list keeps the strength_set keys
// already in use; the generated tail is a wger snapshot (see
// tool/update_wger_exercises.dart).

class ExerciseCredit {
  final String licenseName;
  final String licenseUrl;
  final String author;

  const ExerciseCredit(this.licenseName, this.licenseUrl, this.author);
}

/// Lifts that move the whole body, so the load is body weight plus whatever
/// hangs from it. Other bodyweight lifts (push-ups, squats) move a share of it
/// that nobody measured.
const wholeBodyLifts = {
  'pull_up',
  'neutral_grip_pull_up',
  'archer_pull_up',
  'chin_up',
  'muscle_up',
  'dip',
  'straight_bar_dip',
};

/// wger lifts that also move part of the body, where the logged weight is not
/// the load either (on the pull-up machine it is even the help). Their rows do
/// not say so, and the generated file is not for editing.
const _partBodyWgerLifts = {
  'wger:37abbe32-2fab-4818-8355-fffcff2dc3e3', // Weighted push-ups
  'wger:8d333b94-148c-48f8-9154-8b13279500d1', // Weighted Crunch
  'wger:591992cb-48ee-4b39-b790-e05b4a2c11e3', // Weighted Step-ups
  'wger:7f834f07-fa7b-46b6-8ffa-45930b0602db', // Pull Ups on Machine
};

/// Whether [e] moves the body as well as the logged weight.
bool movesBody(ExerciseDef e) =>
    e.bodyweight || _partBodyWgerLifts.contains(e.key);

class ExerciseDef {
  final String key;
  final String label;
  final List<String> primaryMuscles;
  final List<String> secondaryMuscles;
  final String category;
  final List<String> equipment;
  final List<String> aliases;

  /// Upstream translations for wger rows, hand-written for the core lifts;
  /// missing falls back to [label].
  final Map<String, String> localizedLabels;

  /// The plate/dumbbell increment this lift is normally loaded in, kg. A
  /// barbell moves in 2.5, a dumbbell in 2 — a single global step is what
  /// makes every strength app feel like a spreadsheet.
  final double step;

  /// wger rows only. Base data and each translation carry their own credit.
  final String? sourceId;
  final String? sourceUpdatedAt;
  final List<ExerciseCredit> sourceCredits;

  /// Done with the body as the load. With no history to seed from, the set
  /// starts as bodyweight instead of inheriting the last lift's kilos.
  final bool bodyweight;

  /// Held still and logged in seconds instead of reps.
  final bool hold;

  const ExerciseDef(
    this.key,
    this.label,
    this.primaryMuscles, {
    this.secondaryMuscles = const [],
    this.category = '',
    this.equipment = const [],
    this.aliases = const [],
    this.localizedLabels = const {},
    this.step = 2.5,
    this.sourceId,
    this.sourceUpdatedAt,
    this.sourceCredits = const [],
    this.bodyweight = false,
    this.hold = false,
  });

  bool get fromWger => sourceId != null;

  /// The upstream record with its authors and licenses.
  String? get sourceUrl => sourceId == null
      ? null
      : 'https://wger.de/api/v2/exerciseinfo/?uuid=$sourceId';

  /// Russian and Italian name every exercise in their ARB, because wger has
  /// few or unreliable translations for them. Other languages read
  /// [localizedLabels]: wger's labels for wger exercises, and hand-written
  /// ones for the built-in lifts.
  String labelFor(String languageCode) {
    final arb = _arbExerciseLocalizations[languageCode];
    return arb != null
        ? arb.exerciseCatalogueName(
            'k${key.replaceAll(RegExp('[^A-Za-z0-9_]'), '')}',
            label,
          )
        : localizedLabels[languageCode] ?? label;
  }

  bool matches(String query, String languageCode) {
    if (query.trim().isEmpty) return true;
    return <String>{
      labelFor(languageCode),
      label,
      ...localizedLabels.values,
      ...aliases,
      ...primaryMuscles,
      ...secondaryMuscles,
      ...equipment,
      category,
    }.any((v) => searchHit(v, query));
  }
}

const _searchFoldMap = {
  'à': 'a', 'á': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', 'å': 'a', 'ā': 'a',
  'ç': 'c', 'è': 'e', 'é': 'e', 'ê': 'e', 'ë': 'e', 'ē': 'e',
  'ì': 'i', 'í': 'i', 'î': 'i', 'ï': 'i', 'ī': 'i', 'ñ': 'n',
  'ò': 'o', 'ó': 'o', 'ô': 'o', 'õ': 'o', 'ö': 'o', 'ø': 'o', 'ō': 'o',
  'ù': 'u', 'ú': 'u', 'û': 'u', 'ü': 'u', 'ū': 'u', 'ý': 'y', 'ÿ': 'y',
  'ß': 'ss', 'œ': 'oe', 'æ': 'ae',
  // Russian writers mostly type е for ё (both Cyrillic).
  'ё': 'е',
  // Typographic apostrophes, so "dell'anca" finds "dell’anca".
  '\u2019': "'", '\u2018': "'",
};

/// Lowercases [s] and drops Latin accents, so a search typed without them
/// ("elevacao", "souleve") still finds "Elevação" or "Soulevé". Fold both
/// the query and the text it is compared with. Accents typed as a separate
/// combining mark (U+0300 to U+036F, such as "e" followed by U+0301) are
/// dropped too, so
/// decomposed and precomposed text fold the same way.
String searchFold(String s) {
  final lower = s.toLowerCase();
  final out = StringBuffer();
  for (final r in lower.runes) {
    if (r >= 0x300 && r <= 0x36F) continue;
    final ch = String.fromCharCode(r);
    out.write(_searchFoldMap[ch] ?? ch);
  }
  return out.toString();
}

final _searchGap = RegExp(r"[\s\-]+");
final _beforeWord = RegExp(r'^[^\p{L}\p{N}]+', unicode: true);

/// Whether [text] answers a search for [query]. "pullup", "pull up" and
/// "pull-up" are one search: past a plain match, spaces and hyphens don't
/// count, as long as the match starts at a word ("dip" is not in "and ips").
bool searchHit(String text, String query) {
  final t = searchFold(text);
  final q = searchFold(query.trim());
  if (t.contains(q)) return true;
  final joined = q.replaceAll(_searchGap, '').replaceFirst(_beforeWord, '');
  if (joined.isEmpty) return false;
  // "(Single Arm)" starts a word at its S.
  final words = [
    for (final w in t.split(_searchGap)) w.replaceFirst(_beforeWord, ''),
  ];
  return [
    for (var i = 0; i < words.length; i++) words.skip(i).join(),
  ].any((v) => v.startsWith(joined));
}

final _arbExerciseLocalizations = {
  'ar': lookupAppLocalizations(const Locale('ar')),
  'ru': lookupAppLocalizations(const Locale('ru')),
  'it': lookupAppLocalizations(const Locale('it')),
};

const _edgeExerciseLibrary = <ExerciseDef>[
  ExerciseDef(
    'bench_press',
    'Bench press',
    ['chest', 'triceps', 'shoulders'],
    category: 'Chest',
    equipment: ['Barbell', 'Bench'],
    localizedLabels: {
      'de': 'Bankdrücken',
      'es': 'Press de banca',
      'fr': 'Développé couché',
      'it': 'Panca piana',

      'pt': 'Supino reto',
      'hi': 'बेंच प्रेस',
      'zh': '卧推',
    },
  ),
  ExerciseDef(
    'incline_db_press',
    'Incline DB press',
    ['chest', 'shoulders', 'triceps'],
    category: 'Chest',
    equipment: ['Dumbbell', 'Incline bench'],
    aliases: ['incline dumbbell press'],
    step: 2,
    localizedLabels: {
      'de': 'Schrägbankdrücken mit Kurzhanteln',
      'es': 'Press inclinado con mancuernas',
      'fr': 'Développé incliné haltères',
      'it': 'Panca inclinata con manubri',

      'pt': 'Supino inclinado com halteres',
      'hi': 'इनक्लाइन डम्बल प्रेस',
      'zh': '上斜哑铃卧推',
    },
  ),
  ExerciseDef(
    'cable_fly',
    'Cable fly',
    ['chest', 'shoulders'],
    category: 'Chest',
    equipment: ['Cable machine'],
    localizedLabels: {
      'de': 'Fliegende am Kabelzug',
      'es': 'Aperturas en polea',
      'fr': 'Écarté à la poulie',
      'it': 'Croci ai cavi',

      'pt': 'Crucifixo no cabo',
      'hi': 'केबल फ़्लाई',
      'zh': '绳索夹胸',
    },
  ),
  ExerciseDef(
    'push_up',
    'Push-up',
    ['chest', 'triceps', 'shoulders'],
    category: 'Chest',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['push up', 'push-ups', 'press-up'],
    localizedLabels: {
      'de': 'Liegestütz',
      'es': 'Flexión',
      'fr': 'Pompe',
      'it': 'Piegamenti',
      'pt': 'Flexão de braço',
      'hi': 'पुश-अप',
      'zh': '俯卧撑',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'overhead_press',
    'Overhead press',
    ['shoulders', 'triceps', 'core'],
    category: 'Shoulders',
    equipment: ['Barbell'],
    aliases: ['OHP'],
    localizedLabels: {
      'de': 'Schulterdrücken',
      'es': 'Press militar',
      'fr': 'Développé militaire',
      'it': 'Lento avanti',

      'pt': 'Desenvolvimento militar',
      'hi': 'ओवरहेड प्रेस',
      'zh': '过头推举',
    },
  ),
  ExerciseDef(
    'triceps_pushdown',
    'Triceps pushdown',
    ['triceps'],
    category: 'Arms',
    equipment: ['Cable machine'],
    localizedLabels: {
      'de': 'Trizepsdrücken am Kabel',
      'es': 'Extensión de tríceps en polea',
      'fr': 'Extension des triceps à la poulie',
      'it': 'Pushdown per tricipiti ai cavi',

      'pt': 'Tríceps na polia',
      'hi': 'ट्राइसेप्स पुशडाउन',
      'zh': '肱三头肌下压',
    },
  ),
  ExerciseDef(
    'overhead_extension',
    'Overhead extension',
    ['triceps'],
    category: 'Arms',
    aliases: ['overhead triceps extension'],
    localizedLabels: {
      'de': 'Trizepsstrecken über Kopf',
      'es': 'Extensión de tríceps sobre la cabeza',
      'fr': 'Extension des triceps au-dessus de la tête',
      'it': 'Estensioni per tricipiti sopra la testa',

      'pt': 'Tríceps francês',
      'hi': 'ओवरहेड एक्सटेंशन',
      'zh': '过头臂屈伸',
    },
  ),
  ExerciseDef(
    'barbell_row',
    'Barbell row',
    ['back', 'biceps', 'core'],
    category: 'Back',
    equipment: ['Barbell'],
    localizedLabels: {
      'de': 'Langhantelrudern',
      'es': 'Remo con barra',
      'fr': 'Rowing barre',
      'it': 'Rematore con bilanciere',

      'pt': 'Remada curvada com barra',
      'hi': 'बारबेल रो',
      'zh': '杠铃划船',
    },
  ),
  ExerciseDef(
    'lat_pulldown',
    'Lat pulldown',
    ['back', 'biceps'],
    category: 'Back',
    equipment: ['Cable machine'],
    localizedLabels: {
      'de': 'Latziehen',
      'es': 'Jalón al pecho',
      'fr': 'Tirage vertical',
      'it': 'Lat machine',

      'pt': 'Puxada frontal',
      'hi': 'लैट पुलडाउन',
      'zh': '高位下拉',
    },
  ),
  ExerciseDef(
    'pull_up',
    'Pull-up',
    ['back', 'biceps', 'core'],
    category: 'Back',
    equipment: ['Pull-up bar'],
    aliases: ['pull up', 'pull-ups'],
    localizedLabels: {
      'de': 'Klimmzug',
      'es': 'Dominada',
      'fr': 'Traction',
      'it': 'Trazioni alla sbarra',
      'pt': 'Barra fixa',
      'hi': 'पुल-अप',
      'zh': '引体向上',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'barbell_curl',
    'Barbell curl',
    ['biceps'],
    category: 'Arms',
    equipment: ['Barbell'],
    localizedLabels: {
      'de': 'Langhantelcurl',
      'es': 'Curl con barra',
      'fr': 'Curl barre',
      'it': 'Curl con bilanciere',

      'pt': 'Rosca direta com barra',
      'hi': 'बारबेल कर्ल',
      'zh': '杠铃弯举',
    },
  ),
  ExerciseDef(
    'back_squat',
    'Back squat',
    ['legs', 'glutes', 'core'],
    category: 'Legs',
    equipment: ['Barbell'],
    localizedLabels: {
      'de': 'Kniebeuge',
      'es': 'Sentadilla trasera',
      'fr': 'Squat arrière',
      'it': 'Squat con bilanciere',

      'pt': 'Agachamento livre',
      'hi': 'बैक स्क्वाट',
      'zh': '颈后深蹲',
    },
  ),
  ExerciseDef(
    'front_squat',
    'Front squat',
    ['legs', 'glutes', 'core'],
    category: 'Legs',
    equipment: ['Barbell'],
    localizedLabels: {
      'de': 'Frontkniebeuge',
      'es': 'Sentadilla frontal',
      'fr': 'Squat avant',
      'it': 'Front squat',

      'pt': 'Agachamento frontal',
      'hi': 'फ़्रंट स्क्वाट',
      'zh': '颈前深蹲',
    },
  ),
  ExerciseDef(
    'deadlift',
    'Deadlift',
    ['back', 'legs', 'glutes', 'core'],
    category: 'Back',
    equipment: ['Barbell'],
    localizedLabels: {
      'de': 'Kreuzheben',
      'es': 'Peso muerto',
      'fr': 'Soulevé de terre',
      'it': 'Stacco da terra',

      'pt': 'Levantamento terra',
      'hi': 'डेडलिफ़्ट',
      'zh': '硬拉',
    },
  ),
  ExerciseDef(
    'romanian_deadlift',
    'Romanian deadlift',
    ['glutes', 'legs', 'back'],
    category: 'Legs',
    equipment: ['Barbell'],
    aliases: ['RDL'],
    localizedLabels: {
      'de': 'Rumänisches Kreuzheben',
      'es': 'Peso muerto rumano',
      'fr': 'Soulevé de terre roumain',
      'it': 'Stacco rumeno',

      'pt': 'Levantamento terra romeno',
      'hi': 'रोमानियन डेडलिफ़्ट',
      'zh': '罗马尼亚硬拉',
    },
  ),
  ExerciseDef(
    'hip_thrust',
    'Hip thrust',
    ['glutes', 'legs'],
    category: 'Legs',
    localizedLabels: {
      'de': 'Hip Thrust',
      'es': 'Empuje de cadera',
      'fr': 'Hip thrust',
      'it': 'Hip thrust',

      'pt': 'Elevação pélvica',
      'hi': 'हिप थ्रस्ट',
      'zh': '臀推',
    },
  ),
  ExerciseDef(
    'leg_press',
    'Leg press',
    ['legs', 'glutes'],
    category: 'Legs',
    localizedLabels: {
      'de': 'Beinpresse',
      'es': 'Prensa de piernas',
      'fr': 'Presse à cuisses',
      'it': 'Leg press',

      'pt': 'Leg press',
      'hi': 'लेग प्रेस',
      'zh': '腿举',
    },
  ),
  ExerciseDef(
    'plank',
    'Plank',
    ['core'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    step: 0,
    localizedLabels: {
      'de': 'Unterarmstütz',
      'es': 'Plancha',
      'fr': 'Gainage',
      'it': 'Plank',
      'pt': 'Prancha',
      'hi': 'प्लैंक',
      'zh': '平板支撑',
    },
    bodyweight: true,
    hold: true,
  ),
  ExerciseDef(
    'hanging_leg_raise',
    'Hanging leg raise',
    ['core'],
    category: 'Abs',
    equipment: ['Pull-up bar'],
    step: 0,
    localizedLabels: {
      'de': 'Hängendes Beinheben',
      'es': 'Elevación de piernas colgado',
      'fr': 'Relevé de jambes suspendu',
      'it': 'Sollevamento gambe alla sbarra',

      'pt': 'Elevação de pernas na barra',
      'hi': 'हैंगिंग लेग रेज़',
      'zh': '悬垂举腿',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'dip',
    'Dip',
    ['chest', 'triceps', 'shoulders'],
    category: 'Chest',
    equipment: ['Parallel bars'],
    aliases: ['dips', 'parallel bar dip', 'chest dip'],
    localizedLabels: {
      'de': 'Dips am Barren',
      'es': 'Fondos en paralelas',
      'fr': 'Dips aux barres parallèles',
      'it': 'Dip alle parallele',
      'pt': 'Mergulho nas paralelas',
      'hi': 'डिप्स',
      'zh': '双杠臂屈伸',
    },
    bodyweight: true,
  ),
];

// Calisthenics and floor work: bodyweight lifts the wger selection doesn't
// carry, or carries only with a load. Searchable
// and in the full list, but kept out of the picker's short list, which stays
// the everyday lifts.
const _calisthenicsExerciseLibrary = <ExerciseDef>[
  ExerciseDef(
    'handstand_push_up',
    'Handstand push-up',
    ['shoulders', 'triceps'],
    secondaryMuscles: ['core'],
    category: 'Shoulders',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['HSPU', 'handstand push up', 'handstand press-up'],
    localizedLabels: {
      'de': 'Handstand-Liegestütz',
      'es': 'Flexión en pino',
      'fr': 'Pompe en équilibre',
      'it': 'Piegamenti in verticale',
      'pt': 'Flexão em parada de mão',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'pike_push_up',
    'Pike push-up',
    ['shoulders', 'triceps'],
    secondaryMuscles: ['core'],
    category: 'Shoulders',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['pike push up', 'pike press'],
    localizedLabels: {
      'de': 'Pike-Liegestütz',
      'es': 'Flexión pica',
      'fr': 'Pompe pike',
      'it': 'Piegamenti pike',
      'pt': 'Flexão pike',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'diamond_push_up',
    'Diamond push-up',
    ['triceps', 'chest'],
    secondaryMuscles: ['shoulders'],
    category: 'Arms',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['diamond push up', 'triangle push-up', 'close-grip push-up'],
    localizedLabels: {
      'de': 'Diamant-Liegestütz',
      'es': 'Flexión diamante',
      'fr': 'Pompe diamant',
      'it': 'Piegamenti a diamante',
      'pt': 'Flexão diamante',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'decline_push_up',
    'Decline push-up',
    ['chest', 'shoulders', 'triceps'],
    category: 'Chest',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['decline push up', 'feet-elevated push-up'],
    localizedLabels: {
      'de': 'Liegestütz mit erhöhten Füßen',
      'es': 'Flexión declinada',
      'fr': 'Pompe déclinée',
      'it': 'Piegamenti declinati',
      'pt': 'Flexão declinada',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'archer_push_up',
    'Archer push-up',
    ['chest', 'triceps'],
    secondaryMuscles: ['shoulders', 'core'],
    category: 'Chest',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['archer push up'],
    localizedLabels: {
      'de': 'Archer-Liegestütz',
      'es': 'Flexión arquero',
      'fr': 'Pompe archer',
      'it': 'Piegamenti archer',
      'pt': 'Flexão arqueiro',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'pseudo_planche_push_up',
    'Pseudo planche push-up',
    ['shoulders', 'chest', 'triceps'],
    secondaryMuscles: ['core'],
    category: 'Chest',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['pseudo planche push up', 'PPPU'],
    localizedLabels: {
      'de': 'Pseudo-Planche-Liegestütz',
      'es': 'Flexión pseudo plancha',
      'fr': 'Pompe pseudo-planche',
      'it': 'Piegamenti pseudo planche',
      'pt': 'Flexão pseudo prancha',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'bench_dip',
    'Bench dip',
    ['triceps'],
    secondaryMuscles: ['chest', 'shoulders'],
    category: 'Arms',
    equipment: ['Bench'],
    aliases: ['bench dips', 'chair dip'],
    localizedLabels: {
      'de': 'Dips an der Bank',
      'es': 'Fondos en banco',
      'fr': 'Dips sur banc',
      'it': 'Dip su panca',
      'pt': 'Mergulho no banco',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'straight_bar_dip',
    'Straight bar dip',
    ['chest', 'triceps'],
    secondaryMuscles: ['shoulders'],
    category: 'Chest',
    equipment: ['Pull-up bar'],
    aliases: ['straight-bar dip'],
    localizedLabels: {
      'de': 'Dips an der geraden Stange',
      'es': 'Fondos en barra recta',
      'fr': 'Dips à la barre droite',
      'it': 'Dip alla sbarra',
      'pt': 'Mergulho na barra reta',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'chin_up',
    'Chin-up',
    ['back', 'biceps'],
    secondaryMuscles: ['core'],
    category: 'Back',
    equipment: ['Pull-up bar'],
    aliases: ['chin up', 'chin-ups', 'underhand pull-up'],
    localizedLabels: {
      'de': 'Klimmzug im Untergriff',
      'es': 'Dominada supina',
      'fr': 'Traction en supination',
      'it': 'Trazioni presa supina',
      'pt': 'Barra fixa supinada',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'archer_pull_up',
    'Archer pull-up',
    ['back', 'biceps'],
    secondaryMuscles: ['core'],
    category: 'Back',
    equipment: ['Pull-up bar'],
    aliases: ['archer pull up'],
    localizedLabels: {
      'de': 'Archer-Klimmzug',
      'es': 'Dominada arquero',
      'fr': 'Traction archer',
      'it': 'Trazioni archer',
      'pt': 'Barra fixa arqueiro',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'muscle_up',
    'Muscle-up',
    ['back', 'chest', 'triceps'],
    secondaryMuscles: ['biceps', 'shoulders', 'core'],
    category: 'Back',
    equipment: ['Pull-up bar'],
    aliases: ['muscle up', 'bar muscle-up'],
    localizedLabels: {
      'de': 'Muscle-up',
      'es': 'Muscle-up',
      'fr': 'Muscle-up',
      'it': 'Muscle-up',
      'pt': 'Muscle-up',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'inverted_row',
    'Inverted row',
    ['back', 'biceps'],
    secondaryMuscles: ['shoulders', 'core'],
    category: 'Back',
    equipment: ['Pull-up bar'],
    aliases: ['australian pull-up', 'body row', 'bodyweight row'],
    localizedLabels: {
      'de': 'Umgekehrtes Rudern',
      'es': 'Remo invertido',
      'fr': 'Rowing inversé',
      'it': 'Trazioni australiane',
      'pt': 'Remada invertida',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'bodyweight_squat',
    'Bodyweight squat',
    ['legs', 'glutes'],
    secondaryMuscles: ['core'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['air squat'],
    localizedLabels: {
      'de': 'Kniebeuge ohne Gewicht',
      'es': 'Sentadilla sin peso',
      'fr': 'Squat au poids du corps',
      'it': 'Squat a corpo libero',
      'pt': 'Agachamento com peso do corpo',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'jump_squat',
    'Jump squat',
    ['legs', 'glutes'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['squat jump'],
    step: 0,
    localizedLabels: {
      'de': 'Sprungkniebeuge',
      'es': 'Sentadilla con salto',
      'fr': 'Squat sauté',
      'it': 'Squat con salto',
      'pt': 'Agachamento com salto',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'pistol_squat',
    'Pistol squat',
    ['legs', 'glutes'],
    secondaryMuscles: ['core'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['pistol', 'single-leg squat', 'one-leg squat'],
    localizedLabels: {
      'de': 'Pistol Squat',
      'es': 'Sentadilla pistol',
      'fr': 'Squat pistol',
      'it': 'Pistol squat',
      'pt': 'Agachamento pistol',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'shrimp_squat',
    'Shrimp squat',
    ['legs', 'glutes'],
    secondaryMuscles: ['core'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['shrimp'],
    localizedLabels: {
      'de': 'Shrimp Squat',
      'es': 'Sentadilla camarón',
      'fr': 'Squat crevette',
      'it': 'Shrimp squat',
      'pt': 'Agachamento camarão',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'nordic_curl',
    'Nordic hamstring curl',
    ['legs'],
    secondaryMuscles: ['glutes'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['nordic curl', 'natural leg curl'],
    step: 0,
    localizedLabels: {
      'de': 'Nordic Curl',
      'es': 'Curl nórdico',
      'fr': 'Curl nordique',
      'it': 'Nordic curl',
      'pt': 'Flexão nórdica',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'toes_to_bar',
    'Toes-to-bar',
    ['core'],
    secondaryMuscles: ['back'],
    category: 'Abs',
    equipment: ['Pull-up bar'],
    aliases: ['toes to bar', 'T2B'],
    step: 0,
    localizedLabels: {
      'de': 'Toes to Bar',
      'es': 'Pies a la barra',
      'fr': 'Pieds à la barre',
      'it': 'Toes to bar',
      'pt': 'Pés na barra',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'dragon_flag',
    'Dragon flag',
    ['core'],
    secondaryMuscles: ['back'],
    category: 'Abs',
    equipment: ['Bench'],
    step: 0,
    localizedLabels: {
      'de': 'Dragon Flag',
      'es': 'Dragon flag',
      'fr': 'Dragon flag',
      'it': 'Dragon flag',
      'pt': 'Dragon flag',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'v_up',
    'V-up',
    ['core'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['v up', 'jackknife'],
    step: 0,
    localizedLabels: {
      'de': 'V-Up',
      'es': 'Abdominal en V',
      'fr': 'V-up',
      'it': 'V-up',
      'pt': 'Abdominal em V',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'incline_push_up',
    'Incline push-up',
    ['chest', 'triceps'],
    secondaryMuscles: ['shoulders'],
    category: 'Chest',
    equipment: ['Bench'],
    aliases: ['incline push up', 'hands-elevated push-up'],
    step: 0,
    localizedLabels: {
      'de': 'Liegestütz mit erhöhten Händen',
      'es': 'Flexión inclinada',
      'fr': 'Pompe inclinée',
      'it': 'Piegamenti inclinati',
      'pt': 'Flexão inclinada',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'knee_push_up',
    'Knee push-up',
    ['chest', 'triceps'],
    secondaryMuscles: ['shoulders'],
    category: 'Chest',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['knee push up', 'kneeling push-up'],
    step: 0,
    localizedLabels: {
      'de': 'Knie-Liegestütz',
      'es': 'Flexión de rodillas',
      'fr': 'Pompe sur les genoux',
      'it': 'Piegamenti sulle ginocchia',
      'pt': 'Flexão de joelhos',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'wide_push_up',
    'Wide push-up',
    ['chest'],
    secondaryMuscles: ['shoulders', 'triceps'],
    category: 'Chest',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['wide push up', 'wide-grip push-up'],
    localizedLabels: {
      'de': 'Breiter Liegestütz',
      'es': 'Flexión abierta',
      'fr': 'Pompe prise large',
      'it': 'Piegamenti a presa larga',
      'pt': 'Flexão aberta',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'neutral_grip_pull_up',
    'Neutral-grip pull-up',
    ['back', 'biceps'],
    secondaryMuscles: ['core'],
    category: 'Back',
    equipment: ['Pull-up bar'],
    aliases: ['neutral grip pull up', 'hammer-grip pull-up'],
    localizedLabels: {
      'de': 'Klimmzug im Neutralgriff',
      'es': 'Dominada agarre neutro',
      'fr': 'Traction prise neutre',
      'it': 'Trazioni presa neutra',
      'pt': 'Barra fixa pegada neutra',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'superman',
    'Superman',
    ['back', 'glutes'],
    category: 'Back',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['supermans', 'prone back extension'],
    step: 0,
    localizedLabels: {
      'de': 'Superman',
      'es': 'Superman',
      'fr': 'Superman',
      'it': 'Superman',
      'pt': 'Super-homem',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'lunge',
    'Lunge',
    ['legs', 'glutes'],
    secondaryMuscles: ['core'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['lunges', 'forward lunge', 'bodyweight lunge'],
    localizedLabels: {
      'de': 'Ausfallschritt',
      'es': 'Zancada',
      'fr': 'Fente avant',
      'it': 'Affondi',
      'pt': 'Afundo',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'reverse_lunge',
    'Reverse lunge',
    ['legs', 'glutes'],
    secondaryMuscles: ['core'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['reverse lunges', 'backward lunge'],
    localizedLabels: {
      'de': 'Ausfallschritt rückwärts',
      'es': 'Zancada hacia atrás',
      'fr': 'Fente arrière',
      'it': 'Affondi indietro',
      'pt': 'Afundo reverso',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'lateral_lunge',
    'Lateral lunge',
    ['legs', 'glutes'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['side lunge', 'lateral lunges'],
    localizedLabels: {
      'de': 'Seitlicher Ausfallschritt',
      'es': 'Zancada lateral',
      'fr': 'Fente latérale',
      'it': 'Affondi laterali',
      'pt': 'Afundo lateral',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'bulgarian_split_squat',
    'Bulgarian split squat',
    ['legs', 'glutes'],
    secondaryMuscles: ['core'],
    category: 'Legs',
    equipment: ['Bench'],
    aliases: ['bulgarian squat', 'rear-foot-elevated split squat'],
    localizedLabels: {
      'de': 'Bulgarische Kniebeuge',
      'es': 'Sentadilla búlgara',
      'fr': 'Squat bulgare',
      'it': 'Squat bulgaro',
      'pt': 'Agachamento búlgaro',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'step_up',
    'Step-up',
    ['legs', 'glutes'],
    category: 'Legs',
    equipment: ['Bench'],
    aliases: ['step up', 'step-ups', 'box step-up'],
    localizedLabels: {
      'de': 'Aufsteigen auf die Bank',
      'es': 'Subida al banco',
      'fr': 'Montée sur banc',
      'it': 'Step-up',
      'pt': 'Subida no banco',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'glute_bridge',
    'Glute bridge',
    ['glutes'],
    secondaryMuscles: ['legs', 'core'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['bridge', 'hip bridge'],
    localizedLabels: {
      'de': 'Beckenheben',
      'es': 'Puente de glúteos',
      'fr': 'Pont fessier',
      'it': 'Ponte glutei',
      'pt': 'Ponte de glúteos',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'single_leg_glute_bridge',
    'Single-leg glute bridge',
    ['glutes'],
    secondaryMuscles: ['legs', 'core'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['one-leg glute bridge', 'single leg bridge'],
    localizedLabels: {
      'de': 'Einbeiniges Beckenheben',
      'es': 'Puente de glúteos a una pierna',
      'fr': 'Pont fessier sur une jambe',
      'it': 'Ponte glutei a una gamba',
      'pt': 'Ponte de glúteos unilateral',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'calf_raise',
    'Calf raise',
    ['legs'],
    category: 'Calves',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['calf raises', 'standing calf raise', 'heel raise'],
    localizedLabels: {
      'de': 'Wadenheben',
      'es': 'Elevación de talones',
      'fr': 'Extension des mollets',
      'it': 'Calf raise',
      'pt': 'Elevação de panturrilha',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'crunch',
    'Crunch',
    ['core'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['crunches', 'abdominal crunch'],
    step: 0,
    localizedLabels: {
      'de': 'Crunch',
      'es': 'Crunch abdominal',
      'fr': 'Crunch',
      'it': 'Crunch',
      'pt': 'Abdominal curto',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'sit_up',
    'Sit-up',
    ['core'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['sit up', 'situps', 'sit-ups'],
    localizedLabels: {
      'de': 'Sit-up',
      'es': 'Abdominal completo',
      'fr': 'Relevé de buste',
      'it': 'Sit-up',
      'pt': 'Abdominal completo',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'reverse_crunch',
    'Reverse crunch',
    ['core'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['reverse crunches'],
    step: 0,
    localizedLabels: {
      'de': 'Umgekehrter Crunch',
      'es': 'Crunch inverso',
      'fr': 'Crunch inversé',
      'it': 'Crunch inverso',
      'pt': 'Abdominal reverso',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'bicycle_crunch',
    'Bicycle crunch',
    ['core'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['bicycle crunches', 'bicycles'],
    step: 0,
    localizedLabels: {
      'de': 'Fahrrad-Crunch',
      'es': 'Crunch bicicleta',
      'fr': 'Crunch vélo',
      'it': 'Crunch bicicletta',
      'pt': 'Abdominal bicicleta',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'russian_twist',
    'Russian twist',
    ['core'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['russian twists', 'seated twist'],
    localizedLabels: {
      'de': 'Russian Twist',
      'es': 'Giro ruso',
      'fr': 'Rotation russe',
      'it': 'Russian twist',
      'pt': 'Rotação russa',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'lying_leg_raise',
    'Lying leg raise',
    ['core'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['leg raises', 'lying leg raises', 'floor leg raise'],
    step: 0,
    localizedLabels: {
      'de': 'Beinheben im Liegen',
      'es': 'Elevación de piernas tumbado',
      'fr': 'Relevé de jambes au sol',
      'it': 'Sollevamento gambe da terra',
      'pt': 'Elevação de pernas deitado',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'hanging_knee_raise',
    'Hanging knee raise',
    ['core'],
    category: 'Abs',
    equipment: ['Pull-up bar'],
    aliases: ['hanging knee raises', 'knee raise', 'knees to chest'],
    step: 0,
    localizedLabels: {
      'de': 'Hängendes Knieheben',
      'es': 'Elevación de rodillas colgado',
      'fr': 'Relevé de genoux suspendu',
      'it': 'Ginocchia al petto alla sbarra',
      'pt': 'Elevação de joelhos na barra',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'one_arm_push_up',
    'One-arm push-up',
    ['chest', 'triceps'],
    secondaryMuscles: ['shoulders', 'core'],
    category: 'Chest',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['one arm push up', 'single-arm push-up'],
    localizedLabels: {
      'de': 'Einarmiger Liegestütz',
      'es': 'Flexión a una mano',
      'fr': 'Pompe à un bras',
      'it': 'Piegamenti a un braccio',
      'pt': 'Flexão com um braço',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'burpee',
    'Burpee',
    ['legs', 'chest'],
    secondaryMuscles: ['triceps', 'shoulders', 'core'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['burpees'],
    step: 0,
    localizedLabels: {
      'de': 'Burpee',
      'es': 'Burpee',
      'fr': 'Burpee',
      'it': 'Burpee',
      'pt': 'Burpee',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'mountain_climber',
    'Mountain climber',
    ['core'],
    secondaryMuscles: ['shoulders', 'legs'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['mountain climbers'],
    step: 0,
    localizedLabels: {
      'de': 'Bergsteiger',
      'es': 'Escaladores',
      'fr': 'Mountain climber',
      'it': 'Mountain climber',
      'pt': 'Escalador',
    },
    bodyweight: true,
  ),
  ExerciseDef(
    'side_plank',
    'Side plank',
    ['core'],
    secondaryMuscles: ['shoulders', 'glutes'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['side bridge'],
    step: 0,
    localizedLabels: {
      'de': 'Seitstütz',
      'es': 'Plancha lateral',
      'fr': 'Planche latérale',
      'it': 'Plank laterale',
      'pt': 'Prancha lateral',
    },
    bodyweight: true,
    hold: true,
  ),
  ExerciseDef(
    'hollow_hold',
    'Hollow hold',
    ['core'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['hollow body hold'],
    step: 0,
    localizedLabels: {
      'de': 'Hollow Hold',
      'es': 'Hollow hold',
      'fr': 'Hollow hold',
      'it': 'Hollow hold',
      'pt': 'Hollow hold',
    },
    bodyweight: true,
    hold: true,
  ),
  ExerciseDef(
    'l_sit',
    'L-sit',
    ['core'],
    secondaryMuscles: ['shoulders', 'triceps'],
    category: 'Abs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['l sit'],
    step: 0,
    localizedLabels: {
      'de': 'L-Sitz',
      'es': 'L-sit',
      'fr': 'L-sit',
      'it': 'L-sit',
      'pt': 'L-sit',
    },
    bodyweight: true,
    hold: true,
  ),
  ExerciseDef(
    'wall_sit',
    'Wall sit',
    ['legs'],
    secondaryMuscles: ['glutes'],
    category: 'Legs',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['wall squat hold'],
    localizedLabels: {
      'de': 'Wandsitzen',
      'es': 'Sentadilla isométrica en la pared',
      'fr': 'Chaise contre le mur',
      'it': 'Sedia al muro',
      'pt': 'Agachamento isométrico na parede',
    },
    bodyweight: true,
    hold: true,
  ),
  ExerciseDef(
    'dead_hang',
    'Dead hang',
    ['back'],
    secondaryMuscles: ['shoulders'],
    category: 'Back',
    equipment: ['Pull-up bar'],
    aliases: ['bar hang'],
    localizedLabels: {
      'de': 'Aushängen an der Stange',
      'es': 'Suspensión en barra',
      'fr': 'Suspension à la barre',
      'it': 'Sospensione alla sbarra',
      'pt': 'Suspensão na barra',
    },
    bodyweight: true,
    hold: true,
  ),
  ExerciseDef(
    'handstand_hold',
    'Handstand hold',
    ['shoulders'],
    secondaryMuscles: ['triceps', 'core'],
    category: 'Shoulders',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['handstand'],
    step: 0,
    localizedLabels: {
      'de': 'Handstand halten',
      'es': 'Pino mantenido',
      'fr': 'Équilibre sur les mains',
      'it': 'Tenuta in verticale',
      'pt': 'Parada de mãos',
    },
    bodyweight: true,
    hold: true,
  ),
  ExerciseDef(
    'front_lever',
    'Front lever',
    ['back'],
    secondaryMuscles: ['core'],
    category: 'Back',
    equipment: ['Pull-up bar'],
    step: 0,
    localizedLabels: {
      'de': 'Front Lever',
      'es': 'Front lever',
      'fr': 'Front lever',
      'it': 'Front lever',
      'pt': 'Front lever',
    },
    bodyweight: true,
    hold: true,
  ),
  ExerciseDef(
    'back_lever',
    'Back lever',
    ['back'],
    secondaryMuscles: ['shoulders', 'core'],
    category: 'Back',
    equipment: ['Pull-up bar'],
    step: 0,
    localizedLabels: {
      'de': 'Back Lever',
      'es': 'Back lever',
      'fr': 'Back lever',
      'it': 'Back lever',
      'pt': 'Back lever',
    },
    bodyweight: true,
    hold: true,
  ),
  ExerciseDef(
    'planche',
    'Planche',
    ['shoulders'],
    secondaryMuscles: ['chest', 'triceps', 'core'],
    category: 'Shoulders',
    equipment: ['none (bodyweight exercise)'],
    aliases: ['full planche', 'tuck planche'],
    step: 0,
    localizedLabels: {
      'de': 'Planche',
      'es': 'Planche',
      'fr': 'Planche',
      'it': 'Planche',
      'pt': 'Planche',
    },
    bodyweight: true,
    hold: true,
  ),
];

const exerciseLibrary = <ExerciseDef>[
  ..._edgeExerciseLibrary,
  ..._calisthenicsExerciseLibrary,
  ..._wgerExerciseLibrary,
];

final coreExerciseCount = _edgeExerciseLibrary.length;
final calisthenicsExerciseCount = _calisthenicsExerciseLibrary.length;
final wgerExerciseCount = _wgerExerciseLibrary.length;

final Map<String, ExerciseDef> _exercisesByKey = {
  for (final e in exerciseLibrary) e.key: e,
};

ExerciseDef? exerciseByKey(String key) => _exercisesByKey[key];

// ATHLETE TYPE: three measured numbers, each high or low, give one of eight
// names. A plain summary of things training changes, not a talent verdict.
//
//   Engine      the standing VO2max against the average for the person's age
//               and sex (the HUNT 3 table behind the fitness age; it holds
//               means, so "average" and not "median").
//   Rebound     the median one-minute heart rate drop after effort.
//   Durability  the median heart-rate drift over steady workouts.
//
// Pure: the caller passes session rows. A missing axis stays unknown and there
// is no type without all three.
import 'dart:convert';

import 'package:openstrap_analytics/onehz.dart' as ana;

import '../data/series_codec.dart';
import '../data/session_load.dart';
import '../ui2/activity/catalogue.dart' show activityByName;
import 'vo2max_standing_read.dart';

/// Fewest workouts a Rebound or Durability median is read from.
const int kAthleteMinReadings = 3;

/// ESTIMATE. Cole 1999 (NEJM 341:1351-7) found a drop of 12 bpm or less
/// abnormal in a clinical cohort. No single paper gives 18 as the split for
/// healthy people.
const double kReboundHighBpm = 18;

/// ESTIMATE. Under 5% drift is coaching practice for "held", not a paper.
const double kDurabilityDriftPct = 5;

/// How far past its line a reading has to go before an axis changes side, so
/// someone sitting on a line does not change type every few days. JUDGEMENT:
/// none of the three comes from a paper.
const double kEngineMargin = 1; // mL/kg/min
const double kReboundMargin = 1; // bpm
const double kDurabilityMargin = 0.5; // percentage points

/// Whether [value] is on the upper side of [line]. An axis that was already on
/// a side ([wasAbove]) keeps it until the value is more than [margin] past the
/// line. With no previous side the plain line decides.
bool resolveAbove(bool? wasAbove, double value, double line, double margin) =>
    switch (wasAbove) {
      null => value >= line,
      true => value >= line - margin,
      false => value > line + margin,
    };

/// Shortest workout a drift is read from.
const int _minSteadySec = 30 * 60;

/// Activities normally done at one even effort. `hrDriftPct` never sees pace,
/// so intervals or games would read as drift. It still cannot tell a steady run
/// from one that speeds up. Carried-load walks are left out with the games.
const kSteadyActivities = {
  'Running',
  'Trail running',
  'Treadmill',
  'Walking',
  'Nordic walking',
  'Hiking',
  'Cycling',
  'Indoor bike',
  'Rowing',
};

/// The screens call these Power, Regen and Endurance. The code keeps its first
/// names for them, here and in the string keys.
enum AthleteAxis { engine, rebound, durability }

/// The names are proper names, the same in every language.
enum AthleteType {
  gladiator('Gladiator', true, true, true),
  raider('Raider', true, true, false),
  knight('Knight', true, false, true),
  berserker('Berserker', true, false, false),
  ranger('Ranger', false, true, true),
  ninja('Ninja', false, true, false),
  guardian('Guardian', false, false, true),
  adventurer('Adventurer', false, false, false);

  const AthleteType(this.label, this.engine, this.rebound, this.durability);
  final String label;
  final bool engine, rebound, durability;

  /// What is stored: the three sides, so a renamed type keeps its history.
  String get sides =>
      [engine, rebound, durability].map((h) => h ? 'H' : 'L').join();

  /// Null for nothing stored, or for anything that is not three sides.
  static AthleteType? fromSides(String? sides) =>
      values.where((t) => t.sides == sides).firstOrNull;
}

/// What the last 90 days of sessions hold. A value is null with no readings;
/// whether there are enough of them is [athleteTypeOf]'s decision.
class AthleteReadings {
  final double? vo2max, hrrBpm, driftPct;
  final int hrrCount, driftCount;

  /// The type these sides were last resolved to, or null before the first one.
  final AthleteType? previous;
  const AthleteReadings({
    this.vo2max,
    this.hrrBpm,
    this.hrrCount = 0,
    this.driftPct,
    this.driftCount = 0,
    this.previous,
  });
}

/// One known axis: the number, the line it is judged against, the verdict.
class AxisReading {
  final double value, threshold;
  final bool high;
  const AxisReading(this.value, this.threshold, {required this.high});

  /// How far from its line, as a share of it.
  double get distance => (value - threshold).abs() / threshold;
}

class AthleteResult {
  /// Only the axes that are known.
  final Map<AthleteAxis, AxisReading> axes;
  const AthleteResult(this.axes);

  int get measured => axes.length;

  /// Null until all three axes are known.
  AthleteType? get type {
    final e = axes[AthleteAxis.engine];
    final r = axes[AthleteAxis.rebound];
    final d = axes[AthleteAxis.durability];
    if (e == null || r == null || d == null) return null;
    return AthleteType.values.firstWhere((t) =>
        t.engine == e.high && t.rebound == r.high && t.durability == d.high);
  }

  /// The axis nearest its threshold; null without a type.
  AthleteAxis? get closest => type == null
      ? null
      : axes.keys.reduce(
          (a, b) => axes[b]!.distance < axes[a]!.distance ? b : a);
}

AthleteResult athleteTypeOf(AthleteReadings r, Map<String, dynamic> profile) {
  final vo2 = r.vo2max;
  final average = vo2 == null ? null : vo2maxAverageFor(profile);
  final hrr = r.hrrCount >= kAthleteMinReadings ? r.hrrBpm : null;
  final drift = r.driftCount >= kAthleteMinReadings ? r.driftPct : null;
  final was = r.previous;
  return AthleteResult({
    if (vo2 != null && average != null)
      AthleteAxis.engine: AxisReading(vo2, average,
          high: resolveAbove(was?.engine, vo2, average, kEngineMargin)),
    if (hrr != null)
      AthleteAxis.rebound: AxisReading(hrr, kReboundHighBpm,
          high:
              resolveAbove(was?.rebound, hrr, kReboundHighBpm, kReboundMargin)),
    // The one axis that is high when it is UNDER its line.
    if (drift != null)
      AthleteAxis.durability: AxisReading(drift, kDurabilityDriftPct,
          high: !resolveAbove(was == null ? null : !was.durability, drift,
              kDurabilityDriftPct, kDurabilityMargin)),
  });
}

/// [sessions] are stored rows, scores already masked for switched-off sensors
/// (`LocalDb.sessionsInRange`). Private ones stay out, as in every summary.
AthleteReadings readAthleteReadings(
  List<Map<String, dynamic>> sessions, {
  required int nowSec,
  AthleteType? previous,
}) {
  final rows = [
    for (final r in sessions)
      if (r['private'] != 1 &&
          r['start_ts'] is int &&
          (r['start_ts'] as int) <= nowSec &&
          (r['start_ts'] as int) >= nowSec - kVo2maxStandingWindowSec)
        r,
  ];
  final vo2max = readVo2maxStanding([
    for (final r in rows)
      if (!sessionCarriedLoad(r)) r,
  ], nowSec: nowSec);
  final hrr = [
    for (final r in rows)
      if (r['hrr_bpm'] case final num v when v.isFinite) v.toDouble(),
  ];
  final drift = [for (final r in rows) ?_driftOf(r)];
  return AthleteReadings(
    vo2max: vo2max,
    hrrBpm: ana.median(hrr),
    hrrCount: hrr.length,
    driftPct: ana.median(drift),
    driftCount: drift.length,
    previous: previous,
  );
}

/// Drift over one session's stored minute curve, or null. Reads only the trace
/// saved when the session was scored; it never rescores one.
double? _driftOf(Map<String, dynamic> r) {
  final start = r['start_ts'], end = r['end_ts'], json = r['trace_json'];
  if (start is! int || end is! int || end - start < _minSteadySec) return null;
  if (json is! String || sessionCarriedLoad(r)) return null;
  if (!kSteadyActivities.contains(activityByName(r['type'] as String?)?.name)) {
    return null;
  }
  final Object? curve;
  try {
    curve = SeriesCodec.decodeCurve((jsonDecode(json) as Map)['hr']);
  } catch (_) {
    return null; // an unreadable trace is no reading
  }
  if (curve is! List) return null;
  // The curve skips minutes with no heart rate; hrDriftPct wants a slot for
  // every elapsed minute, so a gap has to be put back as one.
  final first = start ~/ 60;
  final minutes = List<double?>.filled((end - 1) ~/ 60 - first + 1, null);
  for (final e in curve) {
    if (e is! Map) continue;
    final t = e['t'], v = e['v'];
    if (t is! num || v is! num) continue;
    final i = t ~/ 60 - first;
    if (i >= 0 && i < minutes.length) minutes[i] = v.toDouble();
  }
  return ana.hrDriftPct(minutes).value?.pct;
}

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

enum AthleteAxis { engine, rebound, durability }

/// The names are proper names, the same in every language.
enum AthleteType {
  diesel('Diesel', true, true, true),
  racer('Racer', true, true, false),
  grinder('Grinder', true, false, true),
  powerhouse('Powerhouse', true, false, false),
  metronome('Metronome', false, true, true),
  sparkplug('Sparkplug', false, true, false),
  steady('Steady', false, false, true),
  starter('Starter', false, false, false);

  const AthleteType(this.label, this.engine, this.rebound, this.durability);
  final String label;
  final bool engine, rebound, durability;
}

/// What the last 90 days of sessions hold. A value is null with no readings;
/// whether there are enough of them is [athleteTypeOf]'s decision.
class AthleteReadings {
  final double? vo2max, hrrBpm, driftPct;
  final int vo2maxCount, hrrCount, driftCount;
  const AthleteReadings({
    this.vo2max,
    this.vo2maxCount = 0,
    this.hrrBpm,
    this.hrrCount = 0,
    this.driftPct,
    this.driftCount = 0,
  });
}

/// One known axis: the number, the line it is judged against, the verdict.
class AxisReading {
  final double value, threshold;
  final int count;
  final bool high;
  const AxisReading(this.value, this.threshold, this.count, this.high);

  /// How far from flipping, as a share of the threshold.
  double get distance => (value - threshold).abs() / threshold;
}

class AthleteResult {
  /// Only the axes that are known.
  final Map<AthleteAxis, AxisReading> axes;

  /// A VO2max exists but the profile has no usable age or sex to judge it by.
  final bool needsProfile;
  const AthleteResult(this.axes, {this.needsProfile = false});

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
  final fitness = vo2 == null ? null : fitnessAgeFor(vo2, profile);
  final hrr = r.hrrCount >= kAthleteMinReadings ? r.hrrBpm : null;
  final drift = r.driftCount >= kAthleteMinReadings ? r.driftPct : null;
  return AthleteResult({
    if (vo2 != null && average != null && fitness != null)
      // A fitness age at or under the real one IS at or above the average.
      AthleteAxis.engine: AxisReading(vo2, average, r.vo2maxCount,
          fitness <= (profile['age'] as num).round()),
    if (hrr != null)
      AthleteAxis.rebound: AxisReading(
          hrr, kReboundHighBpm, r.hrrCount, hrr >= kReboundHighBpm),
    if (drift != null)
      AthleteAxis.durability: AxisReading(drift, kDurabilityDriftPct,
          r.driftCount, drift < kDurabilityDriftPct),
  }, needsProfile: vo2 != null && average == null);
}

/// [sessions] are stored rows, scores already masked for switched-off sensors
/// (`LocalDb.sessionsInRange`). Private ones stay out, as in every summary.
AthleteReadings readAthleteReadings(
  List<Map<String, dynamic>> sessions, {
  required int nowSec,
}) {
  final rows = [
    for (final r in sessions)
      if (r['private'] != 1 &&
          r['start_ts'] is int &&
          (r['start_ts'] as int) <= nowSec &&
          (r['start_ts'] as int) >= nowSec - kVo2maxStandingWindowSec)
        r,
  ];
  final standing = readVo2maxStandingOf([
    for (final r in rows)
      if (!sessionCarriedLoad(r)) r,
  ], nowSec: nowSec);
  final hrr = [
    for (final r in rows)
      if (r['hrr_bpm'] case final num v when v.isFinite) v.toDouble(),
  ];
  final drift = [for (final r in rows) ?_driftOf(r)];
  return AthleteReadings(
    vo2max: standing?.vo2max,
    vo2maxCount: standing?.n ?? 0,
    hrrBpm: ana.median(hrr),
    hrrCount: hrr.length,
    driftPct: ana.median(drift),
    driftCount: drift.length,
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

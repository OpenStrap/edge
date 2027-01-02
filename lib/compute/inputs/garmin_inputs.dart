// Garmin as the day's wearable: its stored rows mapped onto the canonical
// signals at the resolution the watch actually stores them.
//
// What a Garmin gives us, and where it lands:
//   * monitoring HR, one value a minute (`decoded_onehz`, source 'garmin')
//     -> a [Substrate] with that HR only, so the SAME engine computes resting
//     HR, nadir, dip, TRIMP/strain/zones and calories off it. The engine's
//     functions already measure their own cadence (`nocturnalRhr` counts 30
//     samples to a full 30-min window at 60 s).
//   * its own hypnogram (`vendor_sleep_epoch`) -> the night, through the
//     existing `vendor_staged` rung; efficiency/awakenings are ours off it,
//     and our own HR-led window ([sparseHrNight]) sits beside it.
//   * its own numbers (`observation`) -> [kDeviceValueSlot], served beside
//     ours, never read here.
// No accelerometer, no beats, no skin temperature are decoded: every metric
// that needs one is unavailable, with the reason in [kGarminColumn].

import 'package:openstrap_analytics/onehz.dart' as ana;

import '../../data/day_label.dart';
import '../../data/db.dart';
import '../substrate.dart';
import 'canonical.dart';
import 'colmi_inputs.dart';
import 'miband_inputs.dart';
import 'oura_inputs.dart';
import 'pebble_inputs.dart';
import 'ultrahuman_inputs.dart';

const String kGarminFamily = 'garmin';

/// The Amazfit Helio Strap (`helio_strap.dart`). No column of its own: it is
/// served by the declaration-built [sparseColumn].
const String kHelioFamily = 'helio_strap';

/// The Polar Loop / 360 (`polar_loop.dart`). Like the Helio Strap it has no
/// column of its own: the declaration-built [sparseColumn] serves it. Its 24/7
/// heart rate is a run every few minutes, so it is held to the 5-minute
/// method every ring is.
const String kPolarLoopFamily = 'polar_loop';

/// The widest gap, in seconds, between two readings still taken as one 1 Hz
/// run (a strap's seconds laid over a wearable's day): a dropped second or
/// two. A reading further off is a wearable's own and stands for its minutes.
///
/// ponytail: by timing alone, so a wearable reading landing within this many
/// seconds of a strap's last one is read as the strap's and spreads no
/// minutes; a per-second source channel would tell them apart.
const int kOneHzRunGapSec = 3;

/// Seconds between stored HR values, per family — the method tag ours
/// carries (`hr_1min`) and the cadence the substrate is checked against.
/// A family missing here gets no substrate at all (calibrationFor refuses).
const Map<String, int> kHrCadenceSec = {
  kGarminFamily: 60,
  kHelioFamily: 60,
  kPolarLoopFamily: 300,
  kPebbleFamily: 60,
  kMiBandFamily: 60,
  kUltrahumanFamily: 300,
  kColmiFamily: 300,
  kOuraFamily: 300,
};

/// The method family behind every number derived from [family]'s data: the
/// resolution of the HR it rests on. One entry per family, read through
/// calibrationFor, so a family missing here (no validated method yet)
/// abstains. Baselines are kept per method family: switching wearable
/// rebuilds them instead of scoring one resolution against another.
const Map<String, String> kMethodFamily = {
  'gen4': 'hr_1hz',
  'gen5': 'hr_1hz',
  kGarminFamily: 'hr_1min',
  kHelioFamily: 'hr_1min',
  kPolarLoopFamily: 'hr_5min',
  kPebbleFamily: 'hr_1min',
  kMiBandFamily: 'hr_1min',
  kUltrahumanFamily: 'hr_5min',
  kColmiFamily: 'hr_5min',
  kOuraFamily: 'hr_5min',
};

/// The wearable families: every one with a column ([kHrCadenceSec]), never
/// a band. A wearable's skin temperature is baselined against its own
/// family's nights only.
final Set<String> kWearableFamilies = {...kHrCadenceSec.keys};

/// Whether [family] is one of [kWearableFamilies].
bool isWearableFamily(String? family) => kWearableFamilies.contains(family);

/// [kMethodFamily] for [family], or null (unstamped or not validated).
String? methodFamily(String? family) =>
    ana.calibrationFor(kMethodFamily, family);

/// The method tag for a number computed from [family]'s HR.
String? hrMethod(String? family) =>
    switch (ana.calibrationFor(kHrCadenceSec, family)) {
      60 => 'hr_1min',
      300 => 'hr_5min',
      _ => null,
    };

/// A [family] watch's HR rows for [deviceId] over `[from, to]` as a
/// substrate: HR only, absent gravity (0,0,0), no beats. Empty when there are
/// none, or when the rows are not this family's. Shared by every family in
/// [kHrCadenceSec]. [withSkinTemp]: each HR row's own `skin_temp_c` rides
/// beside it in centi-°C (0 = none), for a family that declares
/// [InputSignal.skinTempC] and stores it on its HR rows.
Future<Substrate> sparseHrSubstrate(
  String family,
  String deviceId,
  int from,
  int to, {
  bool withSkinTemp = false,
}) async {
  if (ana.calibrationFor(kHrCadenceSec, family) == null) {
    return Substrate.empty;
  }
  final db = await LocalDb.instance;
  final stored = await db.rawQuery(
    'SELECT rec_ts, hr, skin_temp_c FROM decoded_onehz '
    'WHERE device_id = ? AND device_family = ? AND rec_ts >= ? '
    'AND rec_ts <= ? AND hr > 0 ORDER BY rec_ts',
    [deviceId, family, from, to],
  );
  if (stored.isEmpty) return Substrate.empty;
  final rows = thinToCadence(stored, kHrCadenceSec[family]!,
      // A ring's burst is one reading taken a few times over, seconds apart.
      minRows: family == kOuraFamily ? 2 : _kDenseBucketRows);
  // A device that stores temperature as its own records (the Helio's rounds
  // start on their own seconds) has readings on rows with no HR, which the
  // query above drops. Each such reading joins the HR row of the same
  // minute, so it is kept without adding rows that would change the HR
  // cadence the column is measured at.
  var withTemp = rows;
  if (withSkinTemp) {
    final byMinute = <int, Object?>{
      for (final r in await db.rawQuery(
        'SELECT rec_ts, skin_temp_c FROM decoded_onehz '
        'WHERE device_id = ? AND device_family = ? AND rec_ts >= ? '
        'AND rec_ts <= ? AND skin_temp_c IS NOT NULL ORDER BY rec_ts',
        [deviceId, family, from, to],
      ))
        (r['rec_ts'] as num).toInt() ~/ 60: r['skin_temp_c'],
    };
    withTemp = [
      for (final r in rows)
        r['skin_temp_c'] != null
            ? r
            : {...r, 'skin_temp_c': byMinute[(r['rec_ts'] as num).toInt() ~/ 60]},
    ];
  }
  return constructWearable(
      () => _sparseHrSubstrate(family, deviceId, withTemp, withSkinTemp));
}

/// Rows in one cadence bucket before it counts as a second-by-second run.
const int _kDenseBucketRows = 30;

/// [rows] (by `rec_ts`) with every second-by-second stretch folded to one row
/// per [cadenceSec], its mean HR and temperature at its first second. The day
/// is read at the cadence its method family is baselined at, so a night banked
/// every second must not outweigh the rest of the day. Rows already at the
/// device's own cadence come back untouched.
List<Map<String, Object?>> thinToCadence(
    List<Map<String, Object?>> rows, int cadenceSec,
    {int minRows = _kDenseBucketRows}) {
  int bucket(Map<String, Object?> r) =>
      (r['rec_ts'] as num).toInt() ~/ cadenceSec;
  num mean(Iterable<num> v) => v.reduce((a, b) => a + b) / v.length;
  final out = <Map<String, Object?>>[];
  for (var i = 0; i < rows.length;) {
    var j = i + 1;
    while (j < rows.length && bucket(rows[j]) == bucket(rows[i])) {
      j++;
    }
    final run = rows.sublist(i, j);
    i = j;
    if (run.length < minRows) {
      out.addAll(run);
      continue;
    }
    final temps = [for (final r in run) ?(r['skin_temp_c'] as num?)];
    out.add({
      'rec_ts': run.first['rec_ts'],
      'hr': mean(run.map((r) => r['hr'] as num)).round(),
      'skin_temp_c': temps.isEmpty ? null : mean(temps),
    });
  }
  return out;
}

Substrate _sparseHrSubstrate(String family, String deviceId,
    List<Map<String, Object?>> rows, bool withSkinTemp) {
  final n = rows.length;
  final zeros = List<double>.filled(n, 0);
  final none = List<int>.filled(n, -1);
  return Substrate(
    tsSec: [for (final r in rows) (r['rec_ts'] as num).toInt()],
    hr: [for (final r in rows) (r['hr'] as num).toInt()],
    rrTsMs: const [],
    rrMs: const [],
    ax: zeros,
    ay: zeros,
    az: zeros,
    spo2Red: List<int>.filled(n, 0),
    spo2Ir: List<int>.filled(n, 0),
    skinTemp: withSkinTemp
        ? [
            for (final r in rows)
              switch (r['skin_temp_c']) {
                // Skin on a wrist, arm or chest; anything else is the sensor
                // off the body or its sentinel, read as no reading.
                final num c when c >= 20 && c <= 45 => (c * 100).round(),
                _ => 0,
              },
          ]
        : List<int>.filled(n, 0),
    skinContact: List<int>.filled(n, 0),
    stepCount: none,
    hrValid: none,
    bandSleepState: none,
    deviceFamily: family,
    deviceIds: {deviceId},
  );
}

/// Ascending last-reading seconds of `decoded_onehz` rows matching [where]:
/// one MAX per 15 min (floor buckets, so seconds -1 and 0 stay apart). Most
/// zone offsets are multiples of 900 s so a bucket sits inside one local day;
/// where a historical offset puts a midnight inside a bucket, the earlier
/// day's own last reading is fetched too.
Future<List<int>> bucketMaxTs(String where, List<Object?> args) async {
  final db = await LocalDb.instance;
  final out = <int>[];
  for (final r in await db.rawQuery(
    'SELECT MAX(rec_ts) AS t, MIN(rec_ts) AS m FROM decoded_onehz '
    'WHERE $where GROUP BY (rec_ts - ((rec_ts % 900) + 900) % 900) ORDER BY t',
    args,
  )) {
    final t = (r['t'] as num).toInt(), m = (r['m'] as num).toInt();
    final dm = DateTime.fromMillisecondsSinceEpoch(m * 1000);
    final dt = DateTime.fromMillisecondsSinceEpoch(t * 1000);
    if (dayLabelOf(dm) != dayLabelOf(dt)) {
      final mid = DateTime(dm.year, dm.month, dm.day + 1)
              .millisecondsSinceEpoch ~/
          1000;
      final e = await db.rawQuery(
        'SELECT MAX(rec_ts) AS t FROM decoded_onehz '
        'WHERE $where AND rec_ts >= ? AND rec_ts < ?',
        [...args, m, mid],
      );
      if (e.first['t'] != null) out.add((e.first['t'] as num).toInt());
    }
    out.add(t);
  }
  return out;
}

/// `{local day -> last HR second}` over [deviceId]'s rows: the days this
/// watch alone can put up for derivation.
Future<Map<String, int>> sparseHrRecTsMaxByDay(
  String family,
  String deviceId,
) async {
  final out = <String, int>{};
  var end = -1, last = 0;
  String? day;
  for (final t in await bucketMaxTs(
    'device_id = ? AND device_family = ? AND hr > 0',
    [deviceId, family],
  )) {
    if (t >= end) {
      if (day != null) out[day] = last;
      final dt = DateTime.fromMillisecondsSinceEpoch(t * 1000);
      day = dayLabelOf(dt);
      end = DateTime(dt.year, dt.month, dt.day + 1).millisecondsSinceEpoch ~/ 1000;
    }
    last = t;
  }
  if (day != null) out[day] = last;
  return out;
}

/// A number at [path] inside a stored block, or null — '—' and absent
/// blocks are both null, never 0.
num? at(Map m, List<String> path) {
  Object? v = m;
  for (final k in path) {
    v = v is Map ? v[k] : null;
  }
  return v is num ? v : null;
}

/// Minutes summed across the stored HR zones, or null when no zone set was
/// computed (an empty map means abstained, not a measured zero).
num? zoneMinutes(Map d) {
  final z = d['zones'];
  if (z is! Map) return null;
  final mins = z.values.whereType<num>();
  return mins.isEmpty ? null : mins.fold<num>(0, (a, b) => a + b);
}

/// Garmin's column of the metric x device table (PLAN §3b), as served.
final Map<String, Cell> kGarminColumn = {
  // Ours is the HR-led window off its one-a-minute HR (in bed); the watch's
  // is the night it staged (`vendor_staged`).
  'sleep_window': Cell(
    ours: (d, _) => at(d, ['hr_sleep_window', 'in_bed_min']),
    device: 'in_bed_min',
    reason: Why.noNight,
  ),
  'efficiency_awakenings': Cell(
    ours: (d, _) => scalar(d, 'efficiency'),
    ourMethod: 'device_stages',
    reason: Why.noNight,
  ),
  'sleep_stages': Cell(device: 'deep_min', reason: Why.noStagedNight),
  'naps': const Cell(reason: Why.noMovementData),
  // Off the nights the watch staged, as efficiency is.
  'sleep_debt_need_sri': Cell(
    ours: (_, x) => at(x, ['sleep_debt', 'value', 'debt_hours']),
    ourMethod: 'device_stages',
    reason: Why.needsThreeNights,
  ),
  'resting_hr': Cell(
    ours: (d, _) => scalar(d, 'rhr'),
    device: 'rhr',
    reason: Why.noNightHr,
  ),
  'nadir_dip': Cell(
    ours: (d, _) => scalar(d, 'sleeping_hr_nadir'),
    reason: Why.noNightHr,
  ),
  // Ours needs beat intervals: a strap's, on a night it was worn; the
  // watch's own are not decoded yet, so otherwise the HRV is the watch's.
  'hrv': strapHrvCell(device: 'rmssd', reason: Why.noDeviceHrv),
  'respiratory_rate': strapBeatCell(
    'resp_rate',
    device: 'resp_rate',
    reason: Why.noDeviceResp,
  ),
  'spo2': Cell(device: 'spo2', reason: Why.noDeviceSpo2),
  'stress': strapBeatCell(
    'stress',
    device: 'stress',
    reason: Why.noDeviceStress,
  ),
  'skin_temp': const Cell(reason: Why.skinTempNotDecoded),
  // Ours is the composite, which needs two inputs we measured; from this
  // watch we have resting HR only (its HRV is a device value and never feeds
  // it) until its beat intervals or skin temperature are decoded, so on a
  // watch-only night the composite abstains and the resting-HR part is
  // estimated. On a night a flag-on chest strap supplied beats, the
  // composite is ours.
  'readiness': Cell(
    ours: (d, _) => scalar(d, 'readiness'),
    ourMethod: kStrapReadinessMethod,
    best: MetricClass.estimated,
    estimated: (d, _) => rhrOnlyReadiness(d),
    estimatedMethod: 'rhr_only_partial',
    reason: Why.needsRhrBaseline,
  ),
  'irregular_rhythm': strapBeatCell(
    'irregular_rhythm_flag',
    reason: Why.needsBeats,
  ),
  'steps': wearableStepsCell,
  'strain': Cell(
    ours: (d, _) => scalar(d, 'strain'),
    reason: Why.noWakeHr,
  ),
  'calories': Cell(
    ours: (d, _) => scalar(d, 'calories'),
    reason: Why.noWakeHrOrProfile,
  ),
  // No accelerometer is decoded from this watch, so minutes in an HR zone
  // stand in: a measure of effort, not of movement (a slow walk below zone 1
  // reads as none, a racing heart at rest as some). Labelled estimated.
  // ponytail: off HR zones, not the watch's activity records; move to those
  // once its FIT activity fields are decoded and checked against a real watch.
  'movement': Cell(
    estimated: (d, _) => zoneMinutes(d),
    estimatedMethod: 'hr_1min_zone_minutes',
    reason: Why.noWakeHr,
  ),
  'auto_workouts': Cell(
    ours: (d, _) => (d['workout_suggestions'] as List?)?.length,
    reason: Why.noWakeHr,
  ),
  // The session override: a strap's sessions are ours at 1 Hz on this
  // watch's day ([withStrapSessions]), and its one-a-minute HR has no
  // recovery curve in it, so heart-rate recovery is the strap's alone.
  'workouts_with_strap': strapWorkoutsCell,
  'hrr': strapHrrCell,
  'baselines_load_illness': Cell(
    ours: (d, _) => at(d, ['baselines', 'resting_hr', 'baseline']),
    reason: Why.needsHistory,
  ),
  'circadian': Cell(
    ours: (_, x) => at(x, ['circadian_cosinor', 'value', 'acrophase_hours']),
    reason: Why.needsThreeDaysHr,
  ),
};

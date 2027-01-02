// An Oura ring as the day's wearable: its stored rows mapped onto the
// canonical signals at the resolution the ring actually stores them.
//
// What the ring gives us, and where it lands:
//   * its heart rate (`decoded_onehz.hr`, family 'oura': the night's 5-minute
//     pairs and the daytime bursts, one reading about every 5 minutes) -> the
//     substrate's HR, a 5-minute bucket with beats and no reading filled from
//     its beats, so resting HR, the dip, the HR-led window, readiness and the
//     circadian rhythm are ours at `hr_5min`. Strain and calories rest on the
//     readings alone, and are absent when beats filled most of the waking day.
//   * its beat intervals (`decoded_rr`) -> the substrate's beats, so the
//     night's HRV, respiration and stress are ours off the ring's own beats
//     ([kRrRingMethod]).
//   * its temperature events (`decoded_onehz.skin_temp_c`) -> the
//     substrate's skin temperature (centi-°C), so the nightly skin
//     temperature, its z and its baseline against the ring's own nights are
//     ours.
//   * its own hypnogram (`vendor_sleep_epoch`) -> the night, through the
//     existing `vendor_staged` rung; it reports wake, so efficiency and
//     awakenings are ours off it, and sleep debt, need and regularity follow
//     from its nights.
//   * its stage minutes, RMSSD and SpO2 (`observation`) -> [kDeviceValueSlot],
//     served beside ours, never read here.
// Its steps, motion and raw PPG are banked verbatim in `raw_archive` and not
// decoded, so the rows resting on them are unavailable with [Why.notDecoded].
// None of it has met a real ring (rule R6): the flag stays off by default.

import '../../data/day_label.dart';
import '../../data/db.dart';
import '../substrate.dart';
import 'canonical.dart';
import '../vendor_sleep.dart';
import 'garmin_inputs.dart';
import 'pebble_inputs.dart' show rhrOnlyReadiness;

const String kOuraFamily = 'oura';

/// The method of a value read off the ring's own beat intervals.
const String kRrRingMethod = 'rr_ring';

/// The method tag of our skin temperature off the ring's temperature events.
const String kOuraSkinMethod = 'skin_temp_c_event';

/// [deviceId]'s temperature rows over `[from, to]` (or all of them), oldest
/// first. Readings outside 30-42 °C are not skin on a finger: dropped, as on
/// the other rings.
Future<List<Map<String, Object?>>> _ouraTempRows(
  String deviceId, [
  int? from,
  int? to,
]) async {
  final db = await LocalDb.instance;
  return db.rawQuery(
    'SELECT rec_ts, skin_temp_c FROM decoded_onehz '
    'WHERE device_id = ? AND device_family = ? '
    'AND skin_temp_c >= 30 AND skin_temp_c <= 42 '
    '${from == null ? '' : 'AND rec_ts >= $from AND rec_ts <= $to '}'
    'ORDER BY rec_ts',
    [deviceId, kOuraFamily],
  );
}

/// The fewest plausible beats in a [kHrCadenceSec] bucket that give it a
/// heart rate.
// ponytail: a count, not a coverage or spread test; tighten if a few stray
// beats show up as heart rates on a real ring.
const int _kOuraMinBeats = 5;

/// The ring's day over `[from, to]` as a substrate: its HR readings
/// ([sparseHrSubstrate]), one a [kHrCadenceSec] bucket (a burst's mean, at its
/// first second), each bucket with no reading filled
/// from its own beats (60000 / median interval, at the first beat's second)
/// and marked `hrValid` 0, for [ouraReadHr],
/// with the skin temperature of the reading nearest each (within
/// [kHrCadenceSec], centi-°C, 0 = none) and the beats; with neither, its
/// temperature rows alone ([_ouraTempSubstrate]). Empty when there is nothing.
Future<Substrate> ouraSubstrate(String deviceId, int from, int to) async {
  final sub = await sparseHrSubstrate(kOuraFamily, deviceId, from, to);
  final c = kHrCadenceSec[kOuraFamily]!;
  final db = await LocalDb.instance;
  // A record's `rec_ts` can sit just outside the window while its own beats
  // fall inside it, so widen the record scan by one bucket and then keep only
  // the beats whose timestamp lands in [from, to]. Without the beat-time bound
  // a beat-derived HR can carry a second before `from`; the day slice trims
  // that HR row, but the sleep path reads the substrate directly, so the
  // pre-window beat would otherwise leak into the sleep inputs.
  final beats = await db.rawQuery(
    'SELECT COALESCE(beat_ts_ms, rr_ts_ms) AS t, rr_ms AS rr FROM decoded_rr '
    'WHERE device_id = ? AND device_family = ? AND rec_ts >= ? AND rec_ts <= ? '
    'AND COALESCE(beat_ts_ms, rr_ts_ms) >= ? '
    'AND COALESCE(beat_ts_ms, rr_ts_ms) < ? '
    'ORDER BY t, beat_index',
    [deviceId, kOuraFamily, from - c, to + c, from * 1000, (to + 1) * 1000],
  );
  if (sub.isEmpty && beats.isEmpty) {
    return _ouraTempSubstrate(deviceId, from, to);
  }
  final temps = await _ouraTempRows(deviceId, from - c, to + c);
  final out = await constructWearable(
      () => _ouraSubstrate(deviceId, sub, temps, beats, c));
  return out.isEmpty ? _ouraTempSubstrate(deviceId, from, to) : out;
}

Substrate _ouraSubstrate(
    String deviceId,
    Substrate sub,
    List<Map<String, Object?>> temps,
    List<Map<String, Object?>> beats,
    int c) {
  final rr = [
    for (final b in beats)
      if (plausibleRrOrNull(b['rr'] as num) case final ms?)
        ((b['t'] as num).toDouble(), ms),
  ];
  final hr = {for (var i = 0; i < sub.length; i++) sub.tsSec[i]: sub.hr[i]};
  final read = {for (final t in sub.tsSec) t ~/ c};
  final filled = <int>{};
  final gaps = <int, List<(double, double)>>{};
  for (final b in rr) {
    final bucket = b.$1 ~/ 1000 ~/ c;
    if (!read.contains(bucket)) (gaps[bucket] ??= []).add(b);
  }
  for (final g in gaps.values) {
    if (g.length < _kOuraMinBeats) continue;
    final ms = [for (final b in g) b.$2]..sort();
    final mid = ms.length ~/ 2;
    final median = ms.length.isOdd ? ms[mid] : (ms[mid - 1] + ms[mid]) / 2;
    final t = g.first.$1 ~/ 1000;
    hr[t] = (60000 / median).round();
    filled.add(t);
  }
  final ts = hr.keys.toList()..sort();
  final skin = <int>[];
  var j = 0;
  for (final t in ts) {
    while (j + 1 < temps.length &&
        ((temps[j + 1]['rec_ts'] as num) - t).abs() <=
            ((temps[j]['rec_ts'] as num) - t).abs()) {
      j++;
    }
    final near = j < temps.length &&
        ((temps[j]['rec_ts'] as num) - t).abs() <= c;
    skin.add(near ? ((temps[j]['skin_temp_c'] as num) * 100).round() : 0);
  }
  return _ouraColumns(deviceId, ts, [for (final t in ts) hr[t]!], skin, rr,
      hrValid: [for (final t in ts) filled.contains(t) ? 0 : -1]);
}

/// [s]'s heart rate as the ring read it, 0 where [ouraSubstrate] filled it from
/// beats; null when there is no such fill. On a Gen 3 ring that sends no
/// daytime reading the sparse daytime beats ran far too high, and a day priced
/// on them came to ten times the ring's own calories.
List<int>? ouraReadHr(Substrate s) =>
    s.deviceFamily != kOuraFamily || !s.hrValid.contains(0)
        ? null
        : [for (var i = 0; i < s.length; i++) s.hrValidAt(i) == false ? 0 : s.hr[i]];

/// The ring's channels as a substrate: no gravity, nothing else it lacks.
Substrate _ouraColumns(String deviceId, List<int> ts, List<int> hr,
    List<int> skin, List<(double, double)> rr,
    {List<int>? hrValid}) {
  final n = ts.length;
  final zeros = List<double>.filled(n, 0);
  final none = List<int>.filled(n, -1);
  return Substrate(
    tsSec: ts,
    hr: hr,
    rrTsMs: [for (final b in rr) b.$1],
    rrMs: [for (final b in rr) b.$2],
    ax: zeros,
    ay: zeros,
    az: zeros,
    spo2Red: List<int>.filled(n, 0),
    spo2Ir: List<int>.filled(n, 0),
    skinTemp: skin,
    skinContact: List<int>.filled(n, 0),
    stepCount: none,
    hrValid: hrValid ?? none,
    bandSleepState: none,
    deviceFamily: kOuraFamily,
    deviceIds: {deviceId},
  );
}

/// The ring's temperature rows for [deviceId] over `[from, to]` as a
/// substrate: skin temperature in centi-°C, no HR (0), absent gravity, no
/// beats. Empty when there are none.
Future<Substrate> _ouraTempSubstrate(String deviceId, int from, int to) async {
  final rows = await _ouraTempRows(deviceId, from, to);
  if (rows.isEmpty) return Substrate.empty;
  return constructWearable(() => _ouraTempColumns(deviceId, rows));
}

Substrate _ouraTempColumns(String deviceId, List<Map<String, Object?>> rows) =>
    _ouraColumns(
      deviceId,
      [for (final r in rows) (r['rec_ts'] as num).toInt()],
      List<int>.filled(rows.length, 0),
      [for (final r in rows) ((r['skin_temp_c'] as num) * 100).round()],
      const [],
    );

/// `{local day -> last HR, temperature or beat second}` over [deviceId]'s rows:
/// the days this ring alone can put up for derivation.
Future<Map<String, int>> ouraRecTsMaxByDay(String deviceId) async {
  final out = await sparseHrRecTsMaxByDay(kOuraFamily, deviceId);
  for (final t in await bucketMaxTs(
    'device_id = ? AND device_family = ? '
    'AND skin_temp_c >= 30 AND skin_temp_c <= 42',
    [deviceId, kOuraFamily],
  )) {
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t * 1000));
    if (t > (out[day] ?? 0)) out[day] = t;
  }
  // A day the ring recorded only beats on (no HR reading, no temperature) can
  // still build an HR from those beats ([ouraSubstrate]), so it must be put up
  // for derivation too, by the same rule: [_kOuraMinBeats] plausible beats in
  // one [kHrCadenceSec] bucket, at the beats' own times.
  final c = kHrCadenceSec[kOuraFamily]! * 1000;
  final db = await LocalDb.instance;
  for (final r in await db.rawQuery(
    'SELECT MAX(COALESCE(beat_ts_ms, rr_ts_ms)) / 1000 AS t FROM decoded_rr '
    'WHERE device_id = ? AND device_family = ? AND rr_ms BETWEEN ? AND ? '
    'GROUP BY COALESCE(beat_ts_ms, rr_ts_ms) / ? HAVING COUNT(*) >= ?',
    [
      deviceId, kOuraFamily, kMinPlausibleRrMs, kMaxPlausibleRrMs, c, //
      _kOuraMinBeats,
    ],
  )) {
    final t = (r['t'] as num).toInt();
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t * 1000));
    if (t > (out[day] ?? 0)) out[day] = t;
  }
  return out;
}

/// Our night off the ring's HR alone over `[from, to]`, for a night the
/// ring staged none of: the HR-led window ([hrLedWindow]) as one epoch of
/// sleep, unstaged, after the ring's own night and only where that one is
/// not. Null with no sustained dip.
Future<VendorNight?> ouraNight(String deviceId, int from, int to) async {
  final sub = await sparseHrSubstrate(kOuraFamily, deviceId, from, to);
  if (sub.isEmpty) return null;
  final w = hrLedWindow(sub.tsSec, sub.hr, kHrCadenceSec[kOuraFamily]!);
  if (w == null) return null;
  return VendorNight(
    deviceId: deviceId,
    source: kHrWindowNightSource,
    decodedAtSec: w.offsetSec,
    epochs: [VendorEpoch(w.onsetSec, w.offsetSec, 'light')],
  );
}

/// Oura's column of the metric x device table (PLAN §3b, §8), as served.
final Map<String, Cell> kOuraColumn = {
  // The night the ring staged is served as its own window; only a night it
  // staged none of takes ours, the HR-led window off its 5-minute HR (in bed).
  'sleep_window': Cell(
    ours: (d, _) => d['sleep_source'] == 'vendor_staged'
        ? null
        : at(d, ['hr_sleep_window', 'in_bed_min']),
    device: 'in_bed_min',
    reason: Why.noNight,
  ),
  'efficiency_awakenings': Cell(
    ours: (d, _) => scalar(d, 'efficiency'),
    ourMethod: 'device_stages',
    reason: Why.noNight,
  ),
  // The ring's own stages. Ours beside them needs its motion, whose window
  // and scale are not pinned, so it is not decoded.
  'sleep_stages': Cell(device: 'deep_min', reason: Why.noStagedNight),
  'naps': const Cell(reason: Why.notDecoded),
  'sleep_debt_need_sri': Cell(
    ours: (_, x) => at(x, ['sleep_debt', 'value', 'debt_hours']),
    ourMethod: 'device_stages',
    reason: Why.needsThreeNights,
  ),
  'resting_hr': Cell(
    ours: (d, _) => scalar(d, 'rhr'),
    reason: Why.noNightHr,
  ),
  'nadir_dip': Cell(
    ours: (d, _) => scalar(d, 'sleeping_hr_nadir'),
    reason: Why.noNightHr,
  ),
  // Ours off the ring's own beats (a strap's, where one was worn, owns its
  // minutes: [withStrapSessions]); the ring's own RMSSD beside it.
  'hrv': Cell(
    ours: (d, _) => scalar(d, 'rmssd'),
    ourMethod: kRrRingMethod,
    device: 'rmssd',
    reason: Why.noDeviceHrv,
  ),
  'respiratory_rate': Cell(
    ours: (d, _) => scalar(d, 'resp_rate'),
    ourMethod: kRrRingMethod,
    reason: Why.needsBeats,
  ),
  'spo2': Cell(device: 'spo2', reason: Why.noDeviceSpo2),
  'stress': Cell(
    ours: (d, _) => scalar(d, 'stress'),
    ourMethod: kRrRingMethod,
    reason: Why.needsBeats,
  ),
  'skin_temp': Cell(
    ours: (d, _) => scalar(d, 'skin_temp_z'),
    ourMethod: kOuraSkinMethod,
    provisionalAt: const ['wellness', 'skin_temp', 'provisional'],
    reason: Why.needsThreeNightsTemp,
  ),
  // The composite over what we measure off the ring (resting HR, skin
  // temperature, and its beats' HRV where they cover the night); its
  // temperature gate rests on the provisional ring settle band. Until the
  // inputs have 14 nights of baseline, the resting-HR part is estimated.
  'readiness': Cell(
    ours: (d, _) => scalar(d, 'readiness'),
    provisionalAt: const ['clinical', 'readiness_composite', 'provisional'],
    estimated: (d, _) => rhrOnlyReadiness(d),
    estimatedMethod: 'rhr_only_partial',
    reason: Why.needsRhrBaseline,
  ),
  // PLAN §3b: '-'. Not off the ring's beats; and a strap's beats laid over
  // the ring's night are not told apart from the ring's in the substrate, so
  // not the strap's here either.
  // ponytail: serve a strap's once beats carry their source into the night.
  'irregular_rhythm': const Cell(reason: Why.beatsNotSeparated),
  'steps': phoneStepsCell(Why.notDecoded),
  // Ours off the day's heart rate readings ([ouraReadHr]). The ring's own
  // activity record is not decoded.
  'strain': Cell(
    ours: (d, _) => scalar(d, 'strain'),
    reason: Why.noWakeHr,
  ),
  'calories': Cell(
    ours: (d, _) => scalar(d, 'calories'),
    reason: Why.noWakeHrOrProfile,
  ),
  'movement': const Cell(reason: Why.notDecoded),
  'auto_workouts': const Cell(reason: Why.tooSparseForWorkouts),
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

/// [kOuraColumn] for a night a strap's beats own ([ouraStrapOwnsNight]): the
/// rows read off the night's beats are the strap's, not the ring's.
final Map<String, Cell> kOuraStrapNightColumn = {
  ...kOuraColumn,
  for (final row in const ['hrv', 'respiratory_rate', 'stress'])
    row: Cell(
      ours: kOuraColumn[row]!.ours,
      ourMethod: kRrStrapMethod,
      device: kOuraColumn[row]!.device,
      reason: kOuraColumn[row]!.reason,
    ),
};

/// Whether a flagged-on strap's beats own most of ring [deviceId]'s night in
/// [window] (a stored sleep window: its envelope, or its value), by the rule
/// [withStrapSessions] merges them by: one source per [kBeatSourceBucketMs],
/// the one with most beats in it, ties to the ring.
Future<bool> ouraStrapOwnsNight(String deviceId, Object? window) async =>
    await nightBeatOwner(kOuraFamily, deviceId, window) == 'strap';

/// Whose beats own most of the night in [window]: `'strap'`, the wearable's
/// `'own'`, or null when neither gave any.
Future<String?> nightBeatOwner(
    String family, String deviceId, Object? window) async {
  final ids = LocalDb.sessionSensorSources;
  final v = window is Map && window['value'] is Map ? window['value'] : window;
  if (v is! Map) return null;
  final on = v['onset_ms'], off = v['offset_ms'];
  if (on is! num || off is! num) return null;
  final db = await LocalDb.instance;
  final rows = await db.rawQuery(
    "SELECT CASE WHEN source IN (${ids.map((s) => "'$s'").join(', ')}) "
    "THEN source ELSE '' END AS src, "
    'COALESCE(beat_ts_ms, rr_ts_ms) AS t, rr_ms AS rr FROM decoded_rr '
    'WHERE ((device_id = ? AND device_family = ?) '
    'OR source IN (${ids.map((s) => "'$s'").join(', ')})) '
    'AND rec_ts >= ? AND rec_ts <= ?',
    [deviceId, family, on ~/ 1000 - 60, off ~/ 1000 + 60],
  );
  final beats = [
    for (final r in rows)
      if (plausibleRrOrNull(r['rr'] as num) != null &&
          (r['t'] as num) >= on &&
          (r['t'] as num) <= off)
        ((r['t'] as num) ~/ kBeatSourceBucketMs, r['src']),
  ];
  final owner = ownerBy(beats);
  var strap = 0;
  for (final (g, src) in beats) {
    if (owner[g] == src) strap += src == '' ? -1 : 1;
  }
  return beats.isEmpty ? null : (strap > 0 ? 'strap' : 'own');
}

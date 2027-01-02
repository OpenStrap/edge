// The raw seconds a wearable banked itself (its own acceleration, heart rate
// every second and, where it has them, its own beats), read for the night.
//
// A watch or strap normally hands over a heart rate a minute and its own
// hypnogram. With its detailed recording on it also banks what our stager
// needs, so its night goes through the SAME detector and stager a band's does
// ([calendarDays]) and its beats through the same HRV maths. The rest of its
// day keeps the cadence its method family is baselined at (kHrCadenceSec).
//
// Nothing here has met one of these devices. The acceleration axes are the
// device's own, which is enough: the stager reads angle changes and movement,
// never an absolute orientation.

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../data/db.dart';
import '../substrate.dart';
import '../vendor_sleep.dart';
import 'canonical.dart';
import 'garmin_inputs.dart';
import 'oura_inputs.dart' show kOuraFamily, kRrRingMethod, nightBeatOwner;

/// The wearables that can bank raw seconds of their own.
const Set<String> kRawFamilies = {
  kPolarLoopFamily,
  kHelioFamily,
  kGarminFamily,
};

/// Wearables whose beats arrive in different records than their heart rate, so
/// an HR-only second must leave that second's beats in place: they were banked
/// by a separate event (Oura's green-IBI beats vs its AOHR readings), not by
/// the HR sample, and a whole-second clear would drop a committed batch's beats.
const Set<String> kSeparateBeatFamilies = {kOuraFamily};

/// The night's accel must cover this much, and at least half of those seconds
/// must carry a heart rate: the stager reads both.
const int kRawNightMinSec = 3 * 3600;
const double kRawNightMinHrShare = 0.5;

/// Our own night off [deviceId]'s raw seconds over `[from, to]`, or null when
/// it banked too little of one, or our accel-led detector finds none ending on
/// [to]'s day.
Future<VendorNight?> rawNight(
    String family, String deviceId, int from, int to) async {
  final db = await LocalDb.instance;
  final rows = await db.rawQuery(
    'SELECT rec_ts, hr, ax, ay, az FROM decoded_onehz '
    'WHERE device_id = ? AND device_family = ? AND rec_ts >= ? '
    'AND rec_ts <= ? AND ax IS NOT NULL AND ay IS NOT NULL '
    'AND az IS NOT NULL ORDER BY rec_ts',
    [deviceId, family, from, to],
  );
  if (rows.length < kRawNightMinSec) return null;
  final beats = await deviceBeats(family, deviceId, from, to);
  return prepareWearable(
      () => rawNightFrom(family, deviceId, rows, beats, localDateLabel(to - 1)));
}

/// [deviceId]'s own plausible beats over `[from, to]`, `(end ms, interval ms)`
/// in time order.
Future<List<(double, double)>> deviceBeats(
    String family, String deviceId, int from, int to) async {
  final db = await LocalDb.instance;
  return [
    for (final b in await db.rawQuery(
      'SELECT COALESCE(beat_ts_ms, rr_ts_ms) AS t, rr_ms AS rr FROM decoded_rr '
      'WHERE device_id = ? AND device_family = ? AND rec_ts >= ? '
      'AND rec_ts <= ? ORDER BY t, beat_index',
      [deviceId, family, from, to],
    ))
      if (plausibleRrOrNull(b['rr'] as num) case final ms?)
        ((b['t'] as num).toDouble(), ms),
  ];
}

@visibleForTesting
VendorNight? rawNightFrom(String family, String deviceId,
    List<Map<String, Object?>> rows, List<(double, double)> beats, String day) {
  final n = rows.length;
  final zeros = List<int>.filled(n, 0), none = List<int>.filled(n, -1);
  final sub = Substrate(
    tsSec: [for (final r in rows) (r['rec_ts'] as num).toInt()],
    hr: [for (final r in rows) (r['hr'] as num?)?.toInt() ?? 0],
    rrTsMs: [for (final b in beats) b.$1],
    rrMs: [for (final b in beats) b.$2],
    ax: [for (final r in rows) (r['ax'] as num).toDouble()],
    ay: [for (final r in rows) (r['ay'] as num).toDouble()],
    az: [for (final r in rows) (r['az'] as num).toDouble()],
    spo2Red: zeros,
    spo2Ir: zeros,
    skinTemp: zeros,
    skinContact: zeros,
    stepCount: none,
    hrValid: none,
    bandSleepState: none,
    deviceFamily: family,
    deviceIds: {deviceId},
  );
  for (final d in calendarDays(sub, targetDay: day)) {
    // Accel-led only: the HR-led fallback is what the sparse path already has.
    if (d.date != day || !d.sleep.present || d.sleepSource != 'auto') continue;
    final lo = d.sleepLoIdx, hi = d.sleepHiIdx;
    final s4 = d.sleep.stages4;
    final hrSec = [for (var i = lo; i < hi; i++) if (sub.hr[i] > 0) i].length;
    if (hi - lo < kRawNightMinSec || hrSec < (hi - lo) * kRawNightMinHrShare) {
      return null;
    }
    final epochs = <VendorEpoch>[];
    // One label per second of the window, recorded or not: the seconds the
    // stager calls unobserved stay out, so they read as unobserved here too.
    for (var i = 0; i < s4.length; i++) {
      final stage = s4[i];
      if (!const {'wake', 'light', 'deep', 'rem'}.contains(stage)) continue;
      final t = sub.tsSec[lo] + i;
      final last = epochs.isEmpty ? null : epochs.last;
      if (last != null && last.stage == stage && last.endSec == t) {
        epochs.last = VendorEpoch(last.startSec, t + 1, stage);
      } else {
        epochs.add(VendorEpoch(t, t + 1, stage));
      }
    }
    if (epochs.isEmpty) return null;
    return VendorNight(
      deviceId: deviceId,
      source: kRawNightSource,
      decodedAtSec: epochs.last.endSec,
      epochs: epochs,
    );
  }
  return null;
}

/// What of [deviceId]'s stored day was made from its raw seconds, for the
/// day's `raw_night` block: `stages` when we staged the night off them,
/// `beats` when its own beats own the night's HRV (not a strap's), `temp` when
/// it recorded skin temperature it does not otherwise send. Null when none,
/// which is every day without a detailed recording.
Future<Map<String, Object?>?> rawNightBlock(String family, String deviceId,
    {required String sleepSource, required Object? window}) async {
  if (!kRawFamilies.contains(family)) return null;
  // A wearable's night reads 'auto' only off [rawNight]: its other nights are
  // the device's ('vendor_staged') or the HR-led window ('auto_fallback').
  final stages = sleepSource == 'auto';
  final beats = await nightBeatOwner(family, deviceId, window) == 'own';
  final v = window is Map && window['value'] is Map ? window['value'] : window;
  final temp = family == kPolarLoopFamily &&
      v is Map &&
      v['onset_ms'] is num &&
      v['offset_ms'] is num &&
      (await (await LocalDb.instance).rawQuery(
        'SELECT 1 FROM decoded_onehz WHERE device_id = ? AND rec_ts >= ? '
        'AND rec_ts <= ? AND skin_temp_c IS NOT NULL LIMIT 1',
        [deviceId, v['onset_ms'] ~/ 1000, v['offset_ms'] ~/ 1000],
      ))
          .isNotEmpty;
  return stages || beats || temp
      ? {
          if (stages) 'stages': true,
          if (beats) 'beats': true,
          if (temp) 'temp': true,
        }
      : null;
}

/// The method tags of a night staged off a wearable's own raw seconds, and of
/// the readiness composite that took its own beats' HRV.
const String kRawStagesMethod = 'accel_hr_1hz';
const String kOwnBeatsReadinessMethod = 'composite_rhr_own_beats';

/// [column] for a stored [day] made from raw seconds (its `raw_night` block):
/// the stages, the window and the rows read off beats are ours, with the
/// device's own figures still beside them. [column] itself on any other day.
Map<String, Cell>? rawColumn(Map<String, Cell>? column, Object? rawNight) {
  if (column == null || rawNight is! Map) return column;
  Cell off(String row, String method,
          {num? Function(Map day, Map crossDay)? ours, String? device}) =>
      Cell(
        ours: ours ?? column[row]!.ours,
        ourMethod: method,
        device: device ?? column[row]!.device,
        estimated: column[row]!.estimated,
        estimatedMethod: column[row]!.estimatedMethod,
        reason: column[row]!.reason,
      );
  return {
    ...column,
    if (rawNight['stages'] == true) ...{
      'sleep_window':
          off('sleep_window', kRawStagesMethod, ours: (d, _) => nightInBedMin(d)),
      'sleep_stages': off('sleep_stages', kRawStagesMethod,
          ours: (d, _) => scalar(d, 'deep_min')),
      'efficiency_awakenings': off('efficiency_awakenings', kRawStagesMethod,
          ours: (d, _) => scalar(d, 'efficiency')),
    },
    if (rawNight['temp'] == true)
      'skin_temp': Cell(
        ours: (d, _) => scalar(d, 'skin_temp_z'),
        ourMethod: 'skin_temp_c',
        reason: Why.needsThreeNightsTemp,
      ),
    if (rawNight['beats'] == true) ...{
      for (final row in const [
        'hrv',
        'respiratory_rate',
        'stress',
        'irregular_rhythm',
      ])
        row: off(row, kRrRingMethod),
      'readiness': off('readiness', kOwnBeatsReadinessMethod),
    },
  };
}

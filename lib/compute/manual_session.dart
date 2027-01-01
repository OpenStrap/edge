// manual_session.dart — pure policy for USER-ENTERED workout windows.
//
// Two flows let the athlete own the times on a COMPLETED session:
//   * "Log a past workout" — an effort the band never surfaced at all.
//   * "Edit times"         — correcting a window that is real but wrong.
//
// WHY THIS EXISTS. The auto-detector (`analytics/.../workout/auto_detect.dart`)
// deliberately reports the HARD-EFFORT CORE, not wall-clock: a minute only
// counts at >= RHR + 0.45*(HRmax-RHR) (`hrrFloorFraction`), a dip longer than
// 90 s breaks the span (`maxDipS`), and the survivor must hold >= 12 min
// (`minSustainedMin`). That tuning is correct for a "did you work out?" prompt
// — it was calibrated against a sedentary week where a looser gate fired 30
// false windows — but it means warm-up, cool-down and inter-set rest fall out.
// An hour of mixed-intensity training routinely lands as ~25 detected minutes.
// Nothing was broken; the athlete just needs a way to say what actually
// happened. Until now the only session writer was `startWorkout`, which stamps
// `DateTime.now()`, so there was no such way.
//
// EVERYTHING HERE IS PURE — no I/O, no DB, no clock. The caller passes
// `nowSec`, the existing session spans and the 1 Hz HR samples it read, so all
// of it is unit-testable (test/manual_session_test.dart).
//
// HONESTY CONTRACT. `strain` and `calories` are computed ONLY from real 1 Hz
// HR inside the window, through the same published methods the day-level
// derivation uses (Banister TRIMP -> log-squash strain; Keytel 2005 calories).
// No HR in the window — because it predates the `rawRetentionDays`
// `decoded_onehz` retention, or the band was off — means those columns stay
// NULL and the UI renders "—". A duration alone NEVER becomes a strain or a
// calorie figure.

import 'dart:convert';
import 'dart:math' as math;

import 'package:openstrap_analytics/onehz.dart' as ana;

import 'hr_max.dart' show cadenceAwareMaxHrAt, kHrSmoothWindow, smoothedMaxHr;
import 'profile.dart';

/// Shortest window we accept. Below a minute the 1 Hz substrate cannot say
/// anything useful and the entry is almost certainly a mis-tap.
const int kMinManualWorkoutSec = 60;

/// Longest window we accept. This is TYPO PROTECTION (a wrong date turning a
/// 45-minute run into a 3-day session), not a physiological claim — 24 h still
/// admits a 100-mile ultra or an Ironman.
const int kMaxManualWorkoutSec = 24 * 60 * 60;

/// Why a proposed window was rejected. Ordered by check sequence.
enum ManualWindowError {
  /// end <= start — a zero or negative-length session.
  endNotAfterStart,

  /// Shorter than [kMinManualWorkoutSec].
  tooShort,

  /// Longer than [kMaxManualWorkoutSec].
  tooLong,

  /// The window ends after "now". We never accept a session from the future.
  inFuture,

  /// The window intersects one already in the log. Overlap would double-count
  /// the same minutes and confuse `savedSpans` auto-detect exclusion.
  overlapsExisting,

  /// Retiming a scored session whose new window has no 1 Hz heart rate left
  /// behind it (pruned past retention, or never on the band — a WHOOP import).
  /// The rescore would come back empty and the replace-write would blank the
  /// banked strain, calories, HR, zones and trace with nothing to rebuild
  /// them from, so the edit is refused instead.
  scoreNotRecomputable,
}

extension ManualWindowErrorMessage on ManualWindowError {
  /// User-facing copy. Plain, specific, no jargon.
  String get message => switch (this) {
        ManualWindowError.endNotAfterStart =>
          'The end time has to be after the start time.',
        ManualWindowError.tooShort => 'A workout has to be at least a minute.',
        ManualWindowError.tooLong => "That's longer than 24 hours — check the date.",
        ManualWindowError.inFuture => "That window hasn't happened yet.",
        ManualWindowError.overlapsExisting =>
          'That overlaps a workout already in your log.',
        ManualWindowError.scoreNotRecomputable =>
          "The heart rate behind this workout is no longer stored, so moving "
              "its times would erase its strain and calories.",
      };
}

/// Thrown by the repo when a proposed window fails [validateManualWindow].
///
/// The form validates as you type, but the form is not the only caller and its
/// overlap snapshot can be stale by the time you hit save — so the write path
/// checks again and refuses rather than trusting the UI.
class ManualWindowException implements Exception {
  final ManualWindowError error;
  const ManualWindowException(this.error);
  @override
  String toString() => 'ManualWindowException: ${error.message}';
}

/// A `[startSec, endSec]` span of a session already saved — used to reject an
/// overlapping entry. `id` lets an EDIT skip its own row.
class SessionSpan {
  final String id;
  final int startSec;
  final int endSec;
  const SessionSpan(this.id, this.startSec, this.endSec);
}

/// Validate a user-proposed window. Returns null when it is acceptable.
///
/// [editingId] is the row being retimed, if any — its own span is excluded
/// from the overlap check so a session never collides with itself.
///
/// A saved row with a null/absent `end_ts` (a still-running or stranded
/// `status='live'` row) is passed in by the caller with its end synthesized
/// as "now" so it still overlap-checks; a literal `endSec <= startSec` span
/// is treated as unusable and skipped.
ManualWindowError? validateManualWindow({
  required int startSec,
  required int endSec,
  required int nowSec,
  List<SessionSpan> existing = const [],
  String? editingId,
}) {
  if (endSec <= startSec) return ManualWindowError.endNotAfterStart;
  final dur = endSec - startSec;
  if (dur < kMinManualWorkoutSec) return ManualWindowError.tooShort;
  if (dur > kMaxManualWorkoutSec) return ManualWindowError.tooLong;
  if (endSec > nowSec) return ManualWindowError.inFuture;
  for (final s in existing) {
    if (s.id == editingId) continue;
    if (s.endSec <= s.startSec) continue; // stranded/live row — nothing to test
    // Half-open intersection: touching end-to-start is fine (back-to-back
    // sessions are legitimate), genuine overlap is not.
    if (startSec < s.endSec && s.startSec < endSec) {
      return ManualWindowError.overlapsExisting;
    }
  }
  return null;
}

/// Everything we could derive for a manual window from the 1 Hz substrate.
/// Every field is nullable/empty when its input was absent — see the honesty
/// contract in the file header.
class ManualSessionStats {
  /// Mean HR over the window, or null with no worn HR.
  final int? avgHr;

  /// Peak HR over the window, or null with no worn HR.
  final int? maxHr;

  /// Headline 0–21 strain (Banister TRIMP -> log squash). Null unless HR,
  /// resting HR, HRmax and sex are ALL present — every one is a term in the
  /// formula, so a missing one cannot be defaulted.
  final double? strain;

  /// Keytel 2005 active kcal. Null unless HR, age, weight, sex and HRmax are
  /// all present.
  final double? calories;

  /// Minutes in Z1..Z5 (5 elements), or empty with no HR.
  final List<double> zoneMinutes;

  /// How many 1 Hz HR samples backed the numbers above. 0 means the window has
  /// no substrate — the caller should tell the user the entry was saved but
  /// cannot be scored.
  final int hrSampleCount;

  /// Seconds of the window those samples stand for: [hrSampleCount] for a
  /// 1 Hz stream, a minute a sample for a wearable's minute HR. Completeness
  /// and trace replacement compare THIS, never the row count.
  final int coveredSec;

  const ManualSessionStats({
    this.avgHr,
    this.maxHr,
    this.strain,
    this.calories,
    this.zoneMinutes = const [],
    this.hrSampleCount = 0,
    this.coveredSec = 0,
  });

  /// True when the window had no 1 Hz HR at all — pruned, or band not worn.
  bool get isUnscored => hrSampleCount == 0;
}

/// Mean HR per whole minute across [hrTs]/[hrBpm]. Banister weights each entry
/// as one minute, so feeding it raw 1 Hz samples would inflate TRIMP ~60x.
/// Samples are assumed ascending by ts (the DB returns them ordered); a minute
/// with no sample simply produces no entry rather than a zero.
List<double> hrPerMinute(List<int> hrTs, List<int> hrBpm) {
  if (hrTs.length != hrBpm.length || hrTs.isEmpty) return const [];
  final out = <double>[];
  var bucket = hrTs.first ~/ 60;
  var sum = 0.0;
  var n = 0;
  for (var i = 0; i < hrTs.length; i++) {
    final b = hrTs[i] ~/ 60;
    if (b != bucket) {
      if (n > 0) out.add(sum / n);
      bucket = b;
      sum = 0;
      n = 0;
    }
    if (hrBpm[i] > 0) {
      sum += hrBpm[i];
      n++;
    }
  }
  if (n > 0) out.add(sum / n);
  return out;
}

/// Minutes spent in each of Z1..Z5.
///
/// [zoneSet] is THE app's zone set (`trainingZones`) — banded on the OBSERVED
/// ceiling and the measured resting HR once both exist, and on the age estimate
/// until then. It is a parameter, not derived here, because both anchors are
/// cross-day reads this pure scorer has no way to make. Pass it: a session that
/// persists a `zone_min` split binned differently from the `zone_bands` its own
/// detail screen recomputes is the TS-03a defect, one layer up.
///
/// [zoneMaxHr] is the fallback ceiling for a caller with no set in hand, and it
/// resolves to the SAME %HRmax bands (`zonesFromMaxHr`) the inline loop here
/// used to hard-code. 0 means "no ceiling": no age, or a strap we have no
/// calibrated ceiling for, so no split.
///
/// [hrTs] (parallel to [hrBpm]) weights each sample by the seconds it stands
/// for: the gap to the next, capped at the stream's median gap (the last
/// sample takes the median). A 1 Hz stream's median gap is 1 s, so every
/// sample is one second exactly as without it; a wearable storing one HR a
/// minute gets 60 s a sample instead of 1 (counted as seconds, its zone
/// minutes read 60x short). A gap longer than the median is unobserved time,
/// never zone time. Null: one second a sample. [cadenceSec], when given,
/// replaces the median as the cap: the caller's stream cadence measured
/// BEFORE off-skin samples were dropped, so a contact gap cannot widen it.
/// [capsSec] (parallel to [hrTs]) replaces both with each sample's OWN
/// source cadence, for a window that mixes a minute-HR wearable with a 1 Hz
/// sensor. [endSec] clips the last sample's span at the window's end (never
/// under 1 s, so a 1 Hz stream counts as before).
List<double> zoneMinutesFor(
  List<int> hrBpm,
  double zoneMaxHr, {
  ana.HeartRateZoneSet? zoneSet,
  List<int>? hrTs,
  int? cadenceSec,
  List<int>? capsSec,
  int? endSec,
}) {
  final set = zoneSet ??
      (zoneMaxHr > 0 ? ana.HeartRateZones.zonesFromMaxHr(zoneMaxHr) : null);
  if (hrBpm.isEmpty || set == null) return const [];
  final span = hrTs != null && hrTs.length == hrBpm.length
      ? sampleSpansSec(hrTs, capSec: cadenceSec, capsSec: capsSec, endSec: endSec)
      : null;
  final secs = List<int>.filled(5, 0);
  for (var i = 0; i < hrBpm.length; i++) {
    final v = hrBpm[i];
    if (v <= 0) continue;
    final z = set.zoneNumber(v.toDouble());
    if (z >= 1) secs[z - 1] += span?[i] ?? 1;
  }
  return [
    for (var z = 0; z < 5; z++)
      double.parse((secs[z] / 60.0).toStringAsFixed(2)),
  ];
}

/// Seconds each sample of ascending [ts] stands for: the gap to the next,
/// capped at the median gap (or [capSec]); the last takes the cap. 1
/// everywhere on a gapless 1 Hz stream.
List<int> sampleSpansSec(List<int> ts,
    {int? capSec, List<int>? capsSec, int? endSec}) {
  if (capsSec != null && capsSec.length == ts.length) {
    return [
      for (var i = 0; i < ts.length; i++)
        i + 1 < ts.length
            ? (ts[i + 1] - ts[i]).clamp(1, capsSec[i] < 1 ? 1 : capsSec[i])
            : endSec == null
                ? (capsSec[i] < 1 ? 1 : capsSec[i])
                : (endSec - ts[i]).clamp(1, capsSec[i] < 1 ? 1 : capsSec[i]),
    ];
  }
  if (ts.length < 2) return List<int>.filled(ts.length, capSec ?? 1);
  final median = capSec ?? medianGapSec(ts);
  return [
    for (var i = 0; i < ts.length; i++)
      i + 1 < ts.length
          ? (ts[i + 1] - ts[i]).clamp(1, median)
          : median,
  ];
}

/// Per-minute HR for the samples whose cadence is a minute or coarser: each
/// stands for its span's seconds, accumulated across samples so a clipped
/// span adds a fraction of a minute rather than a whole one. A minute is
/// emitted per whole 60 s, at the mean HR of the seconds it holds (a minute
/// made of 30 s at 180 and 30 s at 80 is 130, not the HR of whichever
/// sample completed it); a sample spanning whole minutes emits its own HR.
List<double> sparseMinutes(List<int> hr, List<int> caps, List<int> spans) {
  final out = <double>[];
  var openSec = 0; // seconds in the minute being filled
  var openHrSec = 0; // their HR-seconds
  for (var i = 0; i < hr.length; i++) {
    if (caps[i] < 60) continue;
    var left = spans[i];
    while (left > 0) {
      final take = left < 60 - openSec ? left : 60 - openSec;
      openSec += take;
      openHrSec += hr[i] * take;
      left -= take;
      if (openSec == 60) {
        out.add(openHrSec / 60);
        openSec = 0;
        openHrSec = 0;
      }
    }
  }
  return out;
}

/// The median gap of ascending [ts], at least 1 s; 1 with under two samples.
int medianGapSec(List<int> ts) {
  if (ts.length < 2) return 1;
  final gaps = [for (var i = 1; i < ts.length; i++) ts[i] - ts[i - 1]]..sort();
  final m = gaps[gaps.length ~/ 2];
  return m < 1 ? 1 : m;
}

/// Headline 0–21 strain from per-minute mean HR, or null when an anchor the
/// Banister formula actually needs is missing.
///
/// THE ONE STRAIN METHOD. Everything that puts a number on the 0–21 dial goes
/// through here: the day-level pipeline, a manually logged session, a retimed
/// one, an auto-detected one, and the live gauge. They used to disagree —
/// the live session accrued `strain += %HRR * 0.01` per second, which is
/// uncited, uncapped, and measured 25.33 where this returns 11.62 for the same
/// hour (2.18x, and past the top of its own scale after ~50 min); auto-detected
/// sessions wrote no strain at all. Sharing a dial while not sharing a method
/// made "workout strain" and "daily strain" incomparable numbers that merely
/// looked alike.
///
/// [restingHr], [hrMax] and the profile's sex are all TERMS in the formula — a
/// missing one abstains rather than substituting a default (the old live path
/// silently used 30 y / 70 kg / 60 bpm).
///
/// [hrMax] is passed IN rather than read off [profile]: since TS-03a the HR
/// ceiling is a property of the strap that measured the window as well as the
/// athlete's age (`estimatedMaxHr`), and this scorer is device-agnostic. Null
/// — no age, or an uncalibrated/unstamped strap — abstains.
///
/// [quietHrr] is THIS user's quiet-waking level for the day the window sits in
/// (`personalQuietLevelBefore`) — the level that day's own strain was priced
/// on, so a bout and its day are on one baseline. Null abstains: the 0.20
/// population reference billed being awake as load for some users and erased
/// real workouts for others. [quietSettled] false only lowers confidence
/// inside analytics; the value is the same.
double? strainFromPerMinuteHr(
  List<double> perMinuteHr, {
  required Profile profile,
  required double? restingHr,
  required double? hrMax,
  required double? quietHrr,
  bool quietSettled = true,
}) {
  final sex = profile.sex?.toLowerCase();
  if (perMinuteHr.isEmpty ||
      hrMax == null ||
      restingHr == null ||
      sex == null ||
      quietHrr == null) {
    return null;
  }
  // Banister TRIMP above the quiet level over the window's own minutes, with
  // exercise minutes never offset by quiet ones — the same analytics call the
  // day headline makes, so "workout strain" and "daily strain" are one method.
  final score = ana.strainScoreFromSeries(
    perMinuteHr,
    restingHr: restingHr,
    maxHr: hrMax,
    quietHrr: quietHrr,
    sex: workoutSex(sex) == 'female' ? ana.Sex.female : ana.Sex.male,
    quietSettled: quietSettled,
  );
  return score.present ? score.value : null;
}

/// Score a manual window from its 1 Hz HR.
///
/// [hrTs]/[hrBpm] are the substrate samples INSIDE the window (ascending,
/// same length, `hr > 0` — exactly what `LocalDb.hrSamplesInRange` returns).
/// [restingHr] is the nightly/user RHR; [profile] supplies age/weight/sex.
///
/// Uses the SAME published methods as the day-level derivation so a manual
/// session and the day it sits in are on one scale: `ana.strainScoreFromSeries`
/// against [quietHrr] (the session day's level) for strain, `ana.Calories.estimateBoutCalories`
/// (Keytel 2005) for kcal. A missing anchor makes the dependent metric null.
///
/// [hrMax] is THE ceiling for this window — `estimatedMaxHr(age, family)`,
/// resolved by the caller, which is the only layer that knows which strap
/// measured it. It bands the zones AND anchors TRIMP and Keytel: those were two
/// separate ceilings (220−age for the zone split, Tanaka for the anchors), so
/// one session persisted a `zone_min` split the `zone_bands` recomputed on its
/// own detail screen disagreed with (TS-03a). Null — no age, or an
/// uncalibrated/unstamped strap — means no zone split and no scored strain or
/// calories, not a substituted default.
///
/// [pauses] are the session's (start, end) epoch-ms pauses, whose samples the
/// caller already left out: strain minutes are cut from active time, or each
/// part minute beside a pause would be priced as a whole one.
ManualSessionStats computeManualSessionStats({
  required List<int> hrTs,
  required List<int> hrBpm,
  required Profile profile,
  required double? hrMax,
  double? restingHr,
  ana.HeartRateZoneSet? zoneSet,
  double? quietHrr,
  bool quietSettled = true,
  List<int>? hrCadenceSec,
  int? endSec,
  List<(int, int)> pauses = const [],
}) {
  if (hrTs.isEmpty || hrTs.length != hrBpm.length) {
    return const ManualSessionStats();
  }
  // Off-skin samples are dropped ONCE, here, and every scored field below is
  // built from the survivors. `hrSamplesInRange` already filters `hr > 0` in
  // SQL so production never sees a zero, but the filter must not depend on
  // that: forwarding the raw list to the calorie estimator billed each dropped
  // second at the resting rate, so a window with lost contact scored kcal that
  // avgHr, strain and the zone bands had all correctly ignored.
  final wornTs = <int>[];
  final worn = <int>[];
  final caps = hrCadenceSec != null && hrCadenceSec.length == hrTs.length
      ? <int>[]
      : null;
  for (var i = 0; i < hrBpm.length; i++) {
    if (hrBpm[i] > 0) {
      wornTs.add(hrTs[i]);
      worn.add(hrBpm[i]);
      caps?.add(hrCadenceSec![i]);
    }
  }
  if (worn.isEmpty) return const ManualSessionStats();
  // The stream's own cadence, off EVERY sample: dropping off-skin seconds
  // leaves gaps that would otherwise read as a coarser stream and bill the
  // lost contact as zone time.
  final cadence = medianGapSec(hrTs);

  // Each sample's seconds when the rows say their source: a window mixing a
  // wearable's minute HR with a 1 Hz strap would otherwise let the dense rows
  // dominate the mean.
  final spans = caps == null
      ? null
      : sampleSpansSec(wornTs, capsSec: caps, endSec: endSec);
  final coveredSec = spans == null
      ? worn.length
      : spans.fold<int>(0, (a, b) => a + b);
  final avg = spans == null
      ? worn.reduce((a, b) => a + b) / worn.length
      : [for (var i = 0; i < worn.length; i++) worn[i] * spans[i]]
              .fold<int>(0, (a, b) => a + b) /
          coveredSec;
  // Strain is priced per minute. A sample sparser than a minute (a ring's
  // 5-minute HR) stands for every minute its span covers, not just the one
  // minute bucket it falls in, or a fully covered hour of 5-minute HR scores
  // as 12 minutes. Their seconds are carried across samples and a minute is
  // emitted per whole 60 s, so a span the window's end clipped to 90 s is
  // 1.5 minutes of the run, not 2. Dense samples keep their minute means.
  final activeTs = pauses.isEmpty
      ? wornTs
      // From the first sample, not the wall minute, so 60 s of work is one
      // minute wherever in a minute it began.
      : [
          for (final t in wornTs)
            t - wornTs.first - pausedSecIn(pauses, wornTs.first, t),
        ];
  final perMin = spans == null
      ? hrPerMinute(activeTs, worn)
      : [
          ...hrPerMinute(
            [for (var i = 0; i < worn.length; i++) if (caps![i] < 60) activeTs[i]],
            [for (var i = 0; i < worn.length; i++) if (caps![i] < 60) worn[i]],
          ),
          ...sparseMinutes(worn, caps!, spans),
        ];

  final age = profile.ageYears?.toDouble();
  // THE peak, spike-suppressed, at the point every save goes through (#127).
  // This was a raw `reduce(max)` and one caller re-smoothed it afterwards, so a
  // manually logged or retimed session banked the transient — and once the raw
  // window is pruned there is nothing left to correct it from. Smoothing here
  // means the stored value is the same quantity the re-score and the Heart page
  // report, rather than three producers agreeing by convention.
  // The smoothing window is SAMPLES: 5 of them is 5 s at 1 Hz but 5 minutes
  // on a wearable storing one (already averaged) HR a minute, which would
  // report a five-minute median as the peak. A stream sampled at least as
  // coarsely as the window takes no further smoothing.
  // Per source when the rows say which source each is (a window can mix a
  // minute-HR wearable with a 1 Hz strap); otherwise the stream's own step.
  final step = sampleSpansSec(wornTs, capSec: cadence, capsSec: caps)
      .fold<int>(0, (a, b) => b > a ? b : a);
  final peak = (caps != null
          ? cadenceAwareMaxHrAt(worn, caps, age: age?.round())?.$1
          : smoothedMaxHr(worn,
              age: age?.round(),
              window: step >= kHrSmoothWindow ? 1 : kHrSmoothWindow));
  // null when the plausibility reject empties the series: no raw-max fallback,
  // an implausible peak (1..29 junk, 221+ spikes) must not be banked.
  final weightKg = profile.weightKg;
  final heightCm = profile.heightCm;
  final sex = profile.sex?.toLowerCase();

  final strain = strainFromPerMinuteHr(perMin,
      profile: profile,
      restingHr: restingHr,
      hrMax: hrMax,
      quietHrr: quietHrr,
      quietSettled: quietSettled);

  double? calories;
  if (profile.hasCalorieAnchors &&
      hrMax != null &&
      age != null &&
      weightKg != null &&
      heightCm != null &&
      sex != null) {
    // Real anchors only — `usedDefaultAnchors` stays false, so we are never
    // persisting a kcal figure built on a fabricated 220/60. Height too: the
    // resting floor reads it, and the day path abstains without it.
    // each sample is billed its own span, expanded to 1 s rows (gap cap 1).
    // With per-sample cadences a hole in a 1 Hz stream is not bridged just
    // because a minute-HR source shares the window. Without them, a gap is
    // bridged up to the live gauge's cap (or the stream's own cadence if
    // coarser, so a 5-minute stream bills 5 minutes per sample); the last
    // sample runs to endSec, at most one cadence.
    final bridge = cadence > ana.Calories.defaultMergeGapCapS
        ? cadence
        : ana.Calories.defaultMergeGapCapS.round();
    final calSpans = spans ??
        [
          for (var i = 0; i < wornTs.length; i++)
            i + 1 < wornTs.length
                ? (wornTs[i + 1] - wornTs[i]).clamp(1, bridge)
                : endSec == null
                    ? cadence
                    : (endSec - wornTs[i]).clamp(1, cadence),
        ];
    final kTs = <int>[], kHr = <double>[];
    for (var i = 0; i < worn.length; i++) {
      for (var k = 0; k < calSpans[i]; k++) {
        kTs.add(wornTs[i] + k);
        kHr.add(worn[i].toDouble());
      }
    }
    final bout = ana.Calories.estimateBoutCalories(
      kTs,
      kHr,
      profile: ana.WorkoutUserProfile(
        weightKg: weightKg,
        heightCm: heightCm,
        age: age,
        sex: workoutSex(sex),
      ),
      hrmax: hrMax,
      restingHr: restingHr,
      mergeGapCapS: 1,
    );
    if (!bout.usedDefaultAnchors && bout.kcal > 0) calories = bout.kcal;
  }

  return ManualSessionStats(
    // an all-implausible window has no peak and no reading to average either
    avgHr: peak == null ? null : avg.round(),
    maxHr: peak,
    strain: strain,
    calories: calories,
    // 0 is `zoneMinutesFor`'s own "no ceiling" input → an empty split.
    zoneMinutes: zoneMinutesFor(worn, hrMax ?? 0,
        zoneSet: zoneSet,
        hrTs: wornTs,
        cadenceSec: cadence,
        capsSec: caps,
        endSec: endSec),
    hrSampleCount: worn.length,
    coveredSec: coveredSec,
  );
}

/// Stable id for a manually logged session. Keyed on the START SECOND so
/// re-logging the same window is idempotent under `putSession`'s
/// INSERT-OR-REPLACE rather than piling up near-duplicates.
String manualSessionId(int startSec) => 'manual:$startSec';

/// The (start, end) epoch-ms pauses in a session's `pauses_json`. Empty when
/// none are stored or the text cannot be read.
List<(int, int)> pauseSpansOf(Object? json) {
  if (json is! String || json.isEmpty) return const [];
  try {
    return [
      for (final v in jsonDecode(json) as List)
        ((v[0] as num).toInt(), (v[1] as num).toInt()),
    ];
  } catch (_) {
    return const [];
  }
}

/// Seconds of [spans] inside [startSec, endSec), each span in whole seconds as
/// the live clock counts it.
int pausedSecIn(List<(int, int)> spans, int startSec, int endSec) {
  var sum = 0;
  for (final (a, b) in spans) {
    final ms = math.min(b, endSec * 1000) - math.max(a, startSec * 1000);
    if (ms > 0) sum += ms ~/ 1000;
  }
  return sum;
}

/// Build the `sessions` row for a manual entry or a retimed session.
///
/// [existing] is the current row when EDITING — its `id`, `source` and
/// `created_at` are preserved so a retimed live session stays attributed to
/// how it was originally captured (the detail screen's AUTO tag depends on
/// this) and does not jump to the top of any created-at ordering.
///
/// Absent stats are written as explicit nulls, NOT omitted: `putSession` is
/// INSERT-OR-REPLACE, so an omitted key on an edit would silently retain the
/// stale value computed for the OLD window.
/// [sessionId] and [source] override the defaults for a session that is not
/// hand-entered — an auto-detected bout confirmed by the athlete keeps its
/// `auto:` id and `auto` attribution while still being scored through this one
/// path. Ignored when [existing] is given (an edit keeps what it already had).
Map<String, dynamic> buildManualSessionRow({
  required int startSec,
  required int endSec,
  required String type,
  required ManualSessionStats stats,
  required int createdAtMs,
  Map<String, dynamic>? existing,
  String? sessionId,
  String source = 'manual',
}) {
  final id =
      (existing?['id'] as String?) ?? sessionId ?? manualSessionId(startSec);
  final zone = stats.zoneMinutes;
  // With the pauses stored, the ones inside the new window come off it.
  final spans = pauseSpansOf(existing?['pauses_json']);
  // Without them (a session from before they were kept), only the stored
  // minutes say how long it was paused: carry that over, or a retime counts
  // it as exercise.
  // The minutes are floored, so up to 60 s of difference is not a pause.
  final spanMin = (endSec - startSec) ~/ 60;
  final oldStart = (existing?['start_ts'] as num?)?.toInt();
  final oldEnd = (existing?['end_ts'] as num?)?.toInt();
  final oldMin = (existing?['duration_min'] as num?)?.toInt();
  final pausedSec = oldStart == null || oldEnd == null || oldMin == null
      ? 0
      : oldEnd - oldStart - oldMin * 60;
  final pausedMin = pausedSec > 60 ? pausedSec ~/ 60 : 0;
  // Where the pause sat is not stored, so a trim can have removed any part of
  // it (Finish tapped long after stopping): there only the old active minutes
  // cap it. A window at least as long as the old one still holds the pause.
  final durationMin = spans.isNotEmpty
      ? (endSec - startSec - pausedSecIn(spans, startSec, endSec)) ~/ 60
      : pausedMin == 0
      ? spanMin
      : endSec - startSec >= oldEnd! - oldStart!
          ? spanMin - pausedMin
          : math.min(spanMin, oldMin!);
  return {
    'id': id,
    'start_ts': startSec,
    'end_ts': endSec,
    'type': type,
    'status': 'done',
    'calories': stats.calories,
    'strain': stats.strain,
    'max_hr': stats.maxHr,
    // Banked, not recomputed on read: the 1 Hz window this was measured over is
    // pruned at `rawRetentionDays`, and an average that vanishes from every
    // workout older than that is worse than one stored beside the peak it
    // belongs with.
    'avg_hr': stats.avgHr,
    'duration_min': durationMin,
    'zone_min_json': jsonEncode(zone.any((v) => v > 0) ? zone : const <num>[]),
    // Steps and HRR belong to the window, not the entry: `steps` came from the
    // live pedometer we never ran, and `hrr_bpm` is refilled retrospectively
    // by the derivation engine from the substrate around `end_ts`. Clearing
    // them on an edit is correct — the old values described the old window.
    'steps': null,
    'hrr_bpm': null,
    'source': (existing?['source'] as String?) ?? source,
    'created_at':
        (existing?['created_at'] as num?)?.toInt() ?? createdAtMs,
    // The athlete's own word about the session, not the window: a retime
    // keeps it, or REPLACE resets private to 0 and drops the rating.
    if (existing != null) ...{
      'private': existing['private'] ?? 0,
      'rpe': existing['rpe'],
      'load_kg': existing['load_kg'],
      'body_kg': existing['body_kg'],
      'entered_distance_m': existing['entered_distance_m'],
      'pauses_json': existing['pauses_json'],
    },
  };
}

/// Ids of active suggestions whose window intersects a just-saved session.
///
/// A manual entry that covers the detector's fragment must retire that
/// fragment, or the athlete is left staring at a "did you work out?" card for
/// the workout they just logged. Same half-open intersection as the overlap
/// check. [suggestions] are `workout_suggestions` rows.
List<String> supersededSuggestionIds(
  List<Map<String, dynamic>> suggestions, {
  required int startSec,
  required int endSec,
}) {
  final out = <String>[];
  for (final s in suggestions) {
    final id = s['id'];
    final sStart = (s['start_ts'] as num?)?.toInt();
    final sEnd = (s['end_ts'] as num?)?.toInt();
    if (id is! String || sStart == null || sEnd == null) continue;
    if (sEnd <= sStart) continue;
    if (startSec < sEnd && sStart < endSec) out.add(id);
  }
  return out;
}

/// The best available scoring of a live-captured session's window: the tallies
/// the live gauge accumulated in RAM, reconciled against a re-score of the SAME
/// window from the 1 Hz substrate.
class ReconciledSessionScore {
  const ReconciledSessionScore({
    this.strain,
    this.calories,
    this.maxHr,
    this.zoneMinutes = const [],
    this.changed = false,
  });

  final double? strain;
  final double? calories;
  final int? maxHr;
  final List<double> zoneMinutes;

  /// True when the substrate improved on at least one stored field — the only
  /// case worth a write.
  final bool changed;
}

/// Reconcile a stored live session against a substrate re-score of its window.
///
/// WHY THIS EXISTS (issue #206): a live session's strain/calories/zone minutes
/// are accumulated in RAM, one tick per second, by the foreground app. That
/// accumulator sees nothing while the app is suspended — iOS suspends the 1 Hz
/// `Timer.periodic` the moment the app backgrounds, and an app the OS kills
/// mid-workout resumes with an EMPTY accumulator (`_reconcileOrphanedLiveWorkout`
/// rehydrates the row, not the tallies). Stop the workout after that and the
/// stored strain describes only the handful of minutes the app happened to be
/// awake for — commonly a few sub-resting minutes, whose Banister TRIMP is
/// exactly 0, which `strainScore` reports as a confident `0.0`. The user sees a
/// real duration, real avg/max HR and real zone bands next to "0.0 Strain".
///
/// The band, meanwhile, banked the whole window at 1 Hz. Once that window has
/// drained into `decoded_onehz`, re-scoring it through the SAME method
/// ([computeManualSessionStats]) recovers the real number.
///
/// THE MERGE RULE IS `max`, and that is deliberate — not a heuristic:
/// both numbers are the same monotone function (TRIMP is a sum of
/// per-minute non-negative terms) evaluated over SUBSETS of one window's
/// minutes. The live tally saw the minutes the app was awake for; the substrate
/// sees the minutes the band has drained so far. Each is therefore a LOWER
/// BOUND on the true score, and the larger one is strictly the better estimate.
/// Taking the max can never double-count (it is a max over two views of one
/// window, not a sum) and it is monotone under repeated application, so calling
/// this again after more of the window drains only ever improves the value and
/// converges. Averaging or preferring one source outright would both be wrong:
/// the substrate is empty right after a workout (the band has not offloaded
/// yet) and the live tally is empty after an app kill.
///
/// Absent stays absent: a null on both sides stays null rather than becoming
/// `0.0`. [substrate] must be the re-score of exactly `[start_ts, end_ts)`.
ReconciledSessionScore reconcileSessionScore({
  required double? liveStrain,
  required double? liveCalories,
  required int? liveMaxHr,
  required List<double> liveZoneMinutes,
  required ManualSessionStats substrate,

  /// True when [substrate] covers essentially the whole window, i.e. the band
  /// has finished handing this workout over.
  ///
  /// It then REPLACES the live tally rather than being maxed against it, and
  /// that distinction matters more than it looks. The `max` rule is only
  /// monotone while the scoring function is fixed, and it is not: the score
  /// depends on the trailing nightly resting HR and on Tanaka HRmax, both of
  /// which move. Maxing every re-score against the stored value would make a
  /// session converge to the highest strain ANY resting-HR the profile has
  /// ever reported would have produced — one artefactually low nightly RHR
  /// would inflate a workout permanently, with no way back down. Once the
  /// window is fully covered there is nothing left to recover, so the honest
  /// value is simply the current score.
  bool substrateIsComplete = false,
}) {
  // No substrate for this window (not drained yet, or pruned) — the live tally
  // is all the evidence there is.
  if (substrate.isUnscored) {
    return ReconciledSessionScore(
      strain: liveStrain,
      calories: liveCalories,
      maxHr: liveMaxHr,
      zoneMinutes: liveZoneMinutes,
    );
  }

  // ONE definition of the rule, for every scalar. Complete coverage: the
  // substrate IS the answer, falling back to the live value only where it has
  // nothing to say. Partial: both sides are lower bounds over subsets of the
  // same minutes, so the larger is the better estimate and the smaller is just
  // a less complete view.
  T? better<T extends num>(T? live, T? sub) {
    // `sub ?? live`, NOT `sub`. A null from a complete substrate is "I have
    // nothing to say", not "the answer is nothing": a max HR of null means no
    // worn samples survived, while the live tally actually watched the session
    // happen, and a null strain means the profile no longer carries the anchor
    // the score needs — neither is grounds for destroying a real measurement
    // taken when it did.
    //
    // The cost of that is real and accepted: a calorie figure fabricated by an
    // older build (30 y / 70 kg / male, before the live tick learned to
    // abstain) is never cleared by a re-score. Making the null authoritative
    // would heal those, and would also wipe legitimately scored sessions
    // whenever the substrate happens not to be able to score them, which is
    // the worse trade.
    if (substrateIsComplete) return sub ?? live;
    if (live == null) return sub;
    if (sub == null) return live;
    return live >= sub ? live : sub;
  }

  final strain = better<double>(liveStrain, substrate.strain);
  final calories = better<double>(liveCalories, substrate.calories);
  // MAX HR IS NOT A LOWER BOUND, so `better` is the wrong rule for it (#127).
  // Strain and calories accumulate: over a subset of the window each is a floor,
  // and the larger of two floors is the better estimate. A maximum moves the
  // other way — an artefact only ever makes it BIGGER, so `max(live, substrate)`
  // is a ratchet that a single PPG transient wins forever. It did: a session
  // saved before the peak was smoothed carries a spike in `max_hr`, the
  // substrate re-scores it to the real figure, and the ratchet put the spike
  // straight back on every pass under 90 % coverage.
  //
  // The substrate is the same band's record of the same window with artefact
  // rejection applied, and it is what the Heart page and the day's Peak HR are
  // read from — so when it has a peak, that is the peak, and every surface says
  // the same number. The live value survives only where the substrate has none.
  //
  // THE COST, accepted: a window the band never fully hands over can report a
  // peak lower than the live tally saw. That is not a new understatement — it
  // is the same one the session's HR trace and the day's Peak HR already show
  // for those minutes, and #127 is a complaint about two screens disagreeing,
  // not about the peak being low.
  final maxHr = substrate.maxHr ?? liveMaxHr;

  // Zone minutes are a vector of the same lower-bound quantity, so take the
  // side with more total measured minutes rather than mixing two partial
  // splits (a per-element max would invent a total neither source observed).
  // Same shape as `better`: an empty substrate vector says nothing, so it must
  // not wipe a stored split just because coverage is complete (zone minutes
  // need a HRmax the profile may not carry, so an empty vector is a real case).
  double total(List<double> z) => z.fold(0.0, (a, b) => a + b);
  final zone = substrate.zoneMinutes.isEmpty
      ? liveZoneMinutes
      : (substrateIsComplete ||
                total(substrate.zoneMinutes) > total(liveZoneMinutes)
            ? substrate.zoneMinutes
            : liveZoneMinutes);

  final changed =
      strain != liveStrain ||
      calories != liveCalories ||
      maxHr != liveMaxHr ||
      zone.length != liveZoneMinutes.length ||
      [for (var i = 0; i < zone.length; i++) zone[i] != liveZoneMinutes[i]]
          .contains(true);

  return ReconciledSessionScore(
    strain: strain,
    calories: calories,
    maxHr: maxHr,
    zoneMinutes: zone,
    changed: changed,
  );
}

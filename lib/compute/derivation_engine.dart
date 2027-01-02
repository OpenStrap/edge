// DerivationEngine — the on-device compute COORDINATOR (MAIN ISOLATE).
//
// Current flow (per trigger):
//   1. Decide WHICH calendar days need compute (force / pending span / latest
//      freshness-critical day).
//   2. Build / refresh the first primitive, `sleep_session_candidates`, from a
//      bounded overlap window only when needed.
//   3. Load the exact calendar-day substrate + exact sleep-window substrate for
//      the target day, then build one PreparedDerivationDay from those pieces.
//   4. Run the pure day pipeline off-isolate, then compute the second
//      primitive, `wake_day_features`, directly from the local-day substrate.
//   5. Persist day_result as the materialized UI surface, plus compact baseline
//      artifacts (`rolling_artifact`, `crossday_input`) for downstream reuse.
//   6. Run cross-day / notifications from those compact artifacts and prune raw
//      only after a force/full-history sweep, never before derived.
//
// Finalized-day rescans are still allowed for baseline-dependent scalars
// (readiness/recovery, illness/anomaly, stress), but they now gate off the
// rolling baseline artifact instead of recomputing the signature ad hoc from
// metric_series each time.

import '../data/activity_store.dart';
import '../sync/reset_gate.dart';
import '../models/activity_suggestion.dart';
import '../state/prefs.dart';
import '../state/vitals_only.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:isolate';
import 'dart:math' as math;

import 'quiet_level_seed.dart' show seedQuietHrrHistoryOnce;
import 'strain_backfill.dart' show backfillStrainScale;
import 'stress_archive_fill.dart' show fillStressFromArchive;
import 'stress_backfill.dart' show backfillStressScale;
import 'readiness_calibration_backfill.dart'
    show backfillReadinessCalibration, seedRecentReadinessZ;

import 'package:crypto/crypto.dart' show sha1;
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm, Sqflite;
import 'package:flutter/foundation.dart';
import 'findings.dart';
import 'nap_overlap_cleanup.dart';
import 'nap_edits.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import '../data/json_fallback.dart' show hypnogramRowsOf;
import '../data/live_coverage_policy.dart' show CoverageSpan, ResolvedDaySteps;
import '../data/step_calibration.dart';

import '../ble/adapters/signals.dart';
import '../data/coverage_resolver.dart';
import '../data/db.dart';
import '../data/day_label.dart';
import '../data/storage_operation.dart';
import '../data/series_codec.dart';
import '../notify/fired_keys.dart';
import '../notify/notification_center.dart';
import '../notify/notification_event.dart';
import '../notify/tap_router.dart' show activitySuggestionRoute;
import '../telemetry/firebase_bridge.dart';
import '../telemetry/telemetry_service.dart';
import 'crossday_pipeline.dart';
import 'derive_pacing.dart';
import '../ble/adapters/_registry.dart' show kDeviceRmssdFamilies;
import 'inputs/canonical.dart';
import 'inputs/device_night_samples.dart' show deviceNightRmssd;
import 'inputs/garmin_inputs.dart'
    show
        isWearableFamily,
        kHrCadenceSec,
        kMethodFamily,
        kOneHzRunGapSec,
        kWearableFamilies,
        methodFamily;
import 'inputs/oura_inputs.dart' show kOuraFamily, ouraStrapOwnsNight;
import 'inputs/raw_inputs.dart' show rawNightBlock;
import 'inputs/ultrahuman_inputs.dart' show ultrahumanDayBlock;
import 'hr_max.dart'
    show
        cadenceAwareMaxHrAt,
        cadenceAwareMinHrAt,
        estimatedMaxHr,
        kHrFloorBpm;
import 'movement_floor_policy.dart' as mfp;
import 'sleep_profile_policy.dart';
import 'ed2b_checkpoint_diagnostics.dart';
import 'staged_sleep_cache.dart';
import 'ed2b_stream_diagnostics.dart';
import 'cardio_rows_cache.dart';
import 'night_rr_state.dart';
import 'night_checkpoint.dart';
import 'substrate_retention.dart';
import 'substrate_union.dart';
import 'derive_prepare.dart';
import 'hr_dip_baseline.dart';
import 'onehz_pipeline.dart';
import 'strain_duration.dart';
import 'step_cadence.dart';
import 'profile.dart';
import 'substrate.dart';
import 'vendor_sleep.dart';

/// Analytics/bundle version — bump to force a recompute of non-finalized days.
/// v3: Walch 2019 stager + 4-class stages (light/deep/rem), robust nocturnal HRV,
/// 0–21 strain, skin-temp-z baseline fix, baseline-need signals.
/// v4: finalization + retention anchored on the DATA EDGE (last drained record
/// timestamp), not the wall clock — a buffer-and-sync band's wall-clock time is
/// irrelevant. Bumping resets per-version finalization so any day the old wall-
/// clock logic prematurely LOCKED (before its flash fully drained) re-derives.
/// v5: sleep HR-dip is confidence-only — no longer relocates onset. Validated on
/// real data: the old trim shoved a true 02:15 onset to 02:41, discarding ~26
/// min of real early sleep. Window onset now stands; stager decides wake within.
/// v6: replaced the Walch ML stager with a transparent cardiorespiratory rule
/// stager (motion + HR + RMSSD vs the night's own baseline). Walch over-called
/// wake (solid night read 60% eff) and ignored RR; the rule stager uses RR and,
/// on real data, lifts a true solid night to ~94–99% eff with a plausible
/// light/deep/REM mix. Honest ESTIMATE (conf scales with RR coverage).
/// v7: CALENDAR-day model (local midnight→midnight) replaces wake-to-wake. A
/// day's sleep = the main sleep that ENDED that morning; recovery follows into
/// the day, strain = that day's waking activity. Deletes the wake-scan day
/// boundaries / 36 h horizon / back-extension; recompute = the calendar day(s)
/// new data touches. Day keys are now plain calendar dates.
/// v8: STRESS (Baevsky SI, windowed median → 0–100 score) + relative SpO₂
/// (overnight desaturation index) now computed, persisted to day_result +
/// metric_series, and surfaced (Today tiles, stress screen, day/week/month/3M
/// trends). Stress validated on real data (SI ~47–52, low/normal resting).
/// v9: ACTIVITY-MINUTES — coarse 1 Hz movement proxy (wrist orientation change;
/// 1 Hz can't do ENMO/steps — Nyquist). Persisted + trended. Validated on real
/// data (~477 active min on a full day). True step counts remain live-IMU only.
/// v10: active calories (Keytel), HR zones, nocturnal nadir/waking, sleep-need
/// 8 h default; activeMin stored as double (fixes the int→double? derive crash).
/// v11: SLEEP CYCLES corrected to Rosenblum 2024 "fractal cycles" (HRV-adapted):
/// peak-to-peak of the smoothed per-minute RMSSD series, NOT categorical REM-
/// episode counting. Validated on real data (4 / 2 cycles, ~90–100 min each).
/// v12: nocturnal nadir INSTANT (`sleeping_hr_nadir_ts`) added so the card shows
/// "NADIR @ HH:MM" instead of "@ -"; seam-side, getDayStrain now routes the
/// cross-day EWMA-ACWR `load` to the strain detail. Full seam↔screen audit.
/// v13: computable gaps filled — HRV stability (CV) + Poincaré irregular-beat
/// screen (pipeline), and engine-injected blocks: wear segments, waking
/// daytime-HRV timeline, nocturnal restlessness, and sleep periods (main+naps).
/// v14: trend scalars for sleep-stage minutes (rem/deep/light/tst) + lf_hf +
/// hrv_cv (→ metric_series); per-5-min day `activity_curve` for the "Your day"
/// timeline. (Peak/lowest-HR + their @times are computed seam-side from the HR
/// curve, no derived change.)
/// v15: efficiency + worn_min scalars → metric_series (sleep-efficiency & wear
/// trends); + _trendKey fixes (resting_hr→rhr, skin_temp→skin_temp_z, sleep→tst_min).
/// v16: ADDITIVE analytics surfaced into the bundle — (a) an Edwards zone-sum
/// "effort" strain beside the 0–21 headline: NEVER SHIPPED, and removed
/// entirely at v68 — no producer was ever written, so `strain_effort` was a
/// permanently-null key in `metric_series`; (b) top-level `baselines` block: Winsorized-EWMA personal baselines (rhr/hrv/resp) with
/// z/delta/ratio + cold-start status; (c) `advanced_sleep` block: a 4-class
/// Cole–Kripke/DoG stager's main-session AASM metrics + hypnogram (parallel
/// ESTIMATE; the single-source `sleep` block stays the headline). Bumping
/// re-derives non-finalized recent days so the new blocks populate.
/// v17: STEPS (24/7 ESTIMATE = ambulatory-minutes × cadence, personalized by the
/// live 100 Hz pedometer's cadence calibration) + TOTAL DAILY ENERGY (TDEE via
/// HR-flex: Mifflin BMR floor + active Keytel surplus). New scalars `steps` +
/// `calories_total` → metric_series; `steps`/`calories_total` bundle blocks. 1 Hz
/// still can't COUNT steps (Nyquist) — real counts come from live streaming, which
/// also tunes this estimate. Bumping re-derives non-finalized days so they fill.
// v20: principled nap detection (van Hees immobility + HR-dip) → `naps` block +
// `nap_min` scalar; cross-day Sleep Coach (need/bedtime/cycle-wake/performance),
// Strain Coach (recovery-gated target), VO₂max + Fitness Age, all in the crossday
// bundle.
// v21: all-day HRV line (`series.hrv_day`, epoch rolling RMSSD over 24/7 RR).
// v22: all-day RESP line (`series.resp_day`, rolling RSA br/min) + relative
// SKIN-TEMP trend (`series.skin_temp_day`) for the Timeline graph.
// v23: all-day HRV (`series.hrv_day`) now rejects ectopic/missed-beat pairs
// (Malik 20% rule) + clips to ≤220 ms, killing the non-physiological 400+ ms
// spikes.
// v24: picks up the analytics sleep-algorithm rewrite (multi-session detection +
// bridging + main-session pick via AdvancedSleepStager). Bumping re-derives
// non-finalized days so past nights restage; "Re-analyze data" restages all.
// v25: 24/7 irregular-rhythm SCREEN (day-span RR → `irregular_rhythm_flag` +
// notification), heart-rate recovery (HRR) per auto-detected bout → `hrr_bpm`,
// breathing-rate variability (`brv_cv`/`brv_slope`), opt-in auto-workout
// SUGGESTIONS (workout_suggestions table + notification), and low-confidence
// WRIST ORIENTATION during sleep (NOT body position). Bumping re-derives
// non-finalized days; "Re-analyze data" restages all.
// v26: integration bump — the oxygen/workout PR externalized active-calorie
// compute to `Calories.activeEnergy` (Keytel + height term) without a version
// bump; combined with the v25 features above, bump so finalized days recompute
// onto the new calorie formula instead of silently carrying the old values.
// v27: WEAR fix — worn-time / coverage / on-off segments were defined as hr>0,
// which misreads daytime PPG drop-out as off-wrist and collapsed a 24 h-worn day
// to ~the sleep window (~7-8 h). Wear is now RECORD presence (gap-detected), in
// both the `worn_min` scalar (onehz_pipeline) and the `_wearBlock` detail. Bump
// so finalized days recompute the corrected wear ("Re-analyze data" restages all).
// v28: SLEEP rescue — manual sleep entry + HR-led fallback. When accel-led
// detection finds nothing, an HR-dip fallback now proposes a window (source
// 'auto_fallback', low confidence); a user can type/confirm a window
// (sleep_override table → source 'manual'/'confirmed') which force-derives even
// a finalized day. Bump so fallback-eligible days restage.
// v29: COUNTER-RESET RECOVERY. The decoded substrate now dedupes by timestamp
// (rec_ts, newest-wins) instead of by the strap counter, which resets on reboot
// and silently quarantined every post-reboot day (empty "today", strain –). The
// DB v17 migration (_rebuildCanonicalDecodedStore) rebuilt decoded_onehz/
// decoded_rr time-keyed, the write path REPLACEs on rec_ts, and the substrate
// loader falls back to decoding raw_records directly for ranges whose decoded
// rows are absent — so previously-quarantined days now have data. Bump so those
// days (and any finalized day derived while data was missing) recompute against
// the recovered substrate.
// v32: SLEEP-STAGE fix — the REM detector depended on a respiration signal
// (`resp`) that no real caller ever supplied (WHOOP 4's R24 record has no
// respiration-ADC channel), so it was unconditionally NaN and the primary
// REM rule could never fire — nights collapsed to almost-all-light. Also
// resolved a three-implementation ambiguity (`cardioStager` vs
// `AdvancedSleepStager` v1/v2 — only v1 was ever actually wired, despite
// `cardioStager` being the one documented as fixing Walch 2019's WAKE-bias)
// via a head-to-head comparison; `cardioStager` (StagingMethod.cardio) is now
// the wired default. ALSO in this same (unshipped) bump: `dailyStepEstimate`'s
// doc had always promised a "run of >= minBoutMin consecutive ambulatory
// minutes" bout gate that was never actually implemented — every minute that
// individually passed the ENMO+HR gate summed directly into steps, so a
// handful of scattered, non-contiguous minutes overnight (a brief HR lift
// during a turn-over) could report several thousand phantom steps the moment
// someone woke up having never walked. `minBoutMin` (default 3) is now a real
// gate. Bumping re-derives non-finalized days so past nights/days restage;
// ALREADY-FINALIZED history needs "Re-analyze data" to pick up BOTH corrected
// staging and corrected steps — this is the one bump so far where that's
// worth actually telling users about, since it affects months of history,
// not just going forward.
// v37: SLEEP-STAGE fix #2 (real-device root cause, not synthetic) — v32 fixed
// the dead REM path but a real overnight capture showed cardioStager still
// massively over-called WAKE (~6h on a night truth was ~3min) and under-
// called REM (~40min vs a ~2h42m truth). Root cause: BOTH the motion
// ("gravity 1 g reference") and HR ("sleeping HR baseline") features were
// single WHOLE-NIGHT scalars. This real device's decoded gravity-vector
// magnitude is NOT perfectly orientation-invariant — different STATIC sleep
// postures read up to ~13% apart in |accel| despite near-zero within-epoch
// variance (i.e. genuinely still), so 389/421 "big move" epochs that night
// were this artifact, not real movement, and produced WAKE blocks too long
// for Webster rescore to bridge back. Separately, the whole-night HR arousal
// threshold misread the sleep-onset HR-decay transient (elevated HR for the
// first ~60-90 min while settling) as sustained arousal. `cardio_stager.dart`
// now computes both references as LOCALLY-ADAPTIVE rolling windows, plus a
// local p25 (not median) floor specifically for the REM gate — REM recurs on
// ~90 min ultradian cycles and is a minority of any local window, so a local
// MEDIAN self-dilutes from REM's own periodic elevation. Verified on the real
// capture: wake 294->1 min, light 173->337 min, deep 26->58 min, rem 41->139
// min, against an Apple Watch Ultra ground truth of wake=3 light=330 deep=38
// rem=162 min for the same night. Bump so this genuinely different (much more
// accurate) staging recomputes; "Re-analyze data" needed for finalized nights.
// v38: audit-fix sweep, two changes actually touch output. (1) analytics'
// `readinessLnRmssd` was including tonight's own value in its own baseline
// window (`historyLnRmssd.sublist(start)` ran to the end of the list instead
// of stopping before it) - pulled the mean/sd toward tonight, understating
// how far off a genuinely suppressed/elevated night reads, worst exactly
// when the window is smallest. Now strictly prior nights only, changing
// `readiness_lnrmssd`'s z/cv/value for every day. (2) day windows here used
// `_localDayLabelToSec(day) + 86400`, assuming every local day is exactly
// 24h - wrong on the two DST-transition days a year (23h/25h), which could
// clip or over-include a day's substrate window right at the boundary. Now
// `_localNextDayLabelToSec` asks DateTime for the actual start of the next
// day. Bump so recent days recompute onto the corrected readiness baseline;
// only matters for history on the rare day that crossed a DST transition.
// v39: night-tail sleep runs shorter than the 60-min standalone floor are no
// longer dropped when they continue the overnight chain (advanced_stager
// detectSleep) — a pre-dawn arousal that split off a <60-min tail was
// truncating the sleep-window offset at the arousal. Bump so affected days
// recompute the corrected (later) offset and downstream sleep/readiness metrics.
// v42: PERSONALIZED, self-improving cardio stager. (1) REM feature upgrades in
// cardioStager — LF/HF from the RR Lomb–Scargle spectrum + R(k)=mean|ΔIHR|,
// OR-combined with the RMSSD drop and gated by atonia + an HR floor (recovers
// under-called REM), plus a 3-epoch median flicker filter. (2) A rolling
// per-user sleep profile (baselines key `sleep_user_profile`) EWMA-folded after
// each finalized night and blended (bounded ≤0.5, growing with nights, 0 at
// cold start) with tonight's per-night-local baselines — so staging gets better
// over time while per-night-local always leads. Deep stays a low-confidence
// NREM sub-split (deep_low_confidence). The profile self-seeds across this
// re-derivation sweep; no explicit migration. Bump so every day re-stages.
// v43: readinessComposite now falls back to a mean/SD z when the robust (median
// +MAD) z is degenerate (MAD==0 on a tightly-clustered quantized baseline —
// whole-bpm RHR / integer skin-temp ADC), which was intermittently blanking the
// whole readiness score to "—" on nights that had valid sleep. Bump so days that
// were previously absent-for-that-reason recompute a real score.
// v44: two consistency fixes; neither changes a scalar that a previously
// FINALIZED day_result already had right, but both affect data availability/
// consistency going forward. (1) A day whose offloaded second-half compute
// (naps/workouts/HRR/wear/curves/wake-features) failed or timed out — but
// whose headline scalars (readiness/RHR/RMSSD) already succeeded — could get
// marked finalized and treated as fully "derived" by the raw-pruning guard,
// permanently losing the raw substrate needed to ever fill in those missing
// fields on retry. Now tracked via a new `partial` day_result column and
// excluded from both age-based finalization and the pruning guard until the
// second half actually completes. (2) The wake_day_features early-read
// artifact (what the Today repo shows before the full day result is ready)
// was copying the pre-hybrid-correction 1Hz-only step/calorie estimate
// instead of the corrected real-100Hz+1Hz hybrid value computed moments
// later in the same pass — the final day_result was always correct, only
// this transient early read was stale. Bump so any day currently sitting
// non-finalized re-derives with both fixes in effect.
// v45: cardioStager REM LF/HF hot-path fix. `_windowRemFeatures` fed ABSOLUTE
// epoch seconds (~1.75e9) into the per-30-s-epoch Lomb–Scargle, forcing every
// sin/cos onto libm's __kernel_rem_pio2 multi-precision slow path. Over a full
// night (~1000 epochs × 240 freqs × ~180 beats × 2 loops) that is tens of
// millions of slow-path trig calls — and because v42 runs staging on the MAIN
// isolate (for the ambient profile blend), it landed on the UI thread and
// produced recurring multi-second freezes → Android ANRs (Crashlytics 0.9.13:
// libm.so __kernel_rem_pio2 / sin / cos, "slow operations in main thread").
// Fix rebases beat times to the window start; L-S is time-shift invariant so
// LF/HF is unchanged in exact arithmetic (only last-ULP float differences, which
// is why a bump is warranted). Bump so non-finalized days re-stage on the fast
// path. Paired with this: `_sleepCandidateForDay` now runs the whole staging +
// profile-fold on a WORKER isolate (the analytics ambient profile globals are
// re-armed inside the `Isolate.run` closure and returned as plain JSON) instead
// of the main/UI thread — so the residual staging CPU no longer blocks the UI
// even before the ~10× trig win.
// v46: readiness-blank-"—" fix — `_seriesMean` trailing-28 window fix +
// analytics re-pin picking up the `robustZ`->`z` fallback (v43 above,
// analytics#26) so quantized baselines with MAD==0 stop intermittently
// blanking a legitimate score.
// v47: readiness's RHR input (`rhrToday` in onehz_pipeline.dart) no longer
// accepts the `rhr` metric's daytime-HR fallback — it now requires an actual
// detected sleep session (`hasSleep && sleepHr.isNotEmpty`), matching how
// HRV/resp/temp were already gated. Previously a no-sleep day could still
// produce a full numeric readiness score off RHR alone (a few minutes of live
// daytime HR masquerading as overnight resting HR), which is how a fresh
// install could show "Readiness 100" ~10 minutes after first wearing the
// strap. Also removed `getDayStress`'s `100 - readiness` fallback in
// local_repository_impl.dart — it fabricated a stress-looking number whenever
// the real Baevsky SI was absent, violating the never-impute rule; the UI
// already correctly renders "—" when `score` is null. Bump so affected days
// re-derive without a same-day, no-sleep readiness/stress score.
// v48: audit sweep across compute + the sibling analytics package.
//
// EDGE-LOCAL changes, which ship the moment this constant lands:
//   - The per-sweep baseline snapshot is genuinely frozen. `appendScalars` is
//     gone; the history is dated and loaded once, and `valuesBefore(key, date)`
//     excludes the target day from its own baseline. A re-derive sweep could
//     previously append each finished day back into the shared window and evict
//     a real old day, collapsing median/MAD toward duplicated recent values —
//     the same pollution shape edge#108 fixed on the load path.
//   - A day is no longer allowed to sit inside its own readiness baseline, and
//     lnRMSSD no longer double-appends today.
//   - `nocturnalRhr` is now fed the positionally-dense day series instead of a
//     compacted one, so its 30-minute window is real wall-clock again.
//   - Profile imputation (age 30 / 70 kg / sex m / RHR 60) no longer persists
//     strain, calories and zones as if they were measured.
//   - SRI no longer drops the one hypnogram segment per night that crosses
//     local midnight; CTL/ATL/TSB now sees a calendar-dense series so fitness
//     and fatigue decay across rest days.
//   - Historical days resolve their timezone offset at their own timestamp
//     rather than through today's offset.
//
// SIBLING-PACKAGE changes ride along with this bump: the analytics sweep from
// the same review (sleep no longer reporting a no-data window as light sleep,
// the Lipponen-Tarvainen threshold on the signed dRR series, abstention on
// degenerate dispersion, the reconciled TRIMP stack, circular social jetlag)
// and the protocol decode fixes. This was NOT true when v48 was first written —
// pubspec.yaml still pointed at the pre-fix SHAs then, and this note said so.
// The pins were moved as part of v49; see the pin-status note above it.
// v49: steps/activity rebuilt on a calibration-invariant feature.
//
// Diagnosed on a real user database: the day reported 39,384 steps against a
// true value of ~2,000. ENMO is `mean(max(0, |a| - gRef))` and gRef is
// auto-calibrated per day from the stillest samples — which are the long sleep
// block, where the wrist sits in a different orientation. gRef came out at
// 0.9797 that day vs ~1.032 on every other, and since ENMO subtracts it from
// every sample, a reference 0.05 g low adds 0.05 g to every minute: exactly the
// 0.05 g walking floor. Sweeping gRef over the identical samples gave 42,155
// steps at 0.97 and 0 at 1.02 — the signal and the calibration error are both
// ~0.05 g, so no threshold could have fixed it.
//
// The analytics package now decides activity from the per-axis high-passed
// dynamic amplitude (gravity is DC in the sensor frame; any per-axis offset or
// gain error cancels exactly), anchored on a PERSONAL floor pooled from
// trailing days rather than an absolute constant or a same-day baseline — both
// of which were measured to fail, in opposite directions.
//
// Edge side of that change:
//   - `dyn_p90` joins the baseline series: each day persists its own high
//     quantile of the dynamic amplitude, and the next day's derive takes the
//     MEDIAN across trailing days (self-excluded, like every other baseline) as
//     its floor. Below the minimum history the estimator ABSTAINS — a day with
//     no personal baseline now reports the real 100 Hz count only, instead of a
//     fabricated 1 Hz number.
//   - `active_min` is persisted as a first-class series. Minutes are what 1 Hz
//     can resolve; steps are derived from them as a range.
//   - The steps bundle carries the range + the floor used, and says plainly
//     when the 1 Hz estimate is absent.
//
// This bump also re-derives days whose stored step figure came from the old
// estimator.
//
// PIN STATUS: as of this bump pubspec.yaml points at the analytics and protocol
// PR-branch commits, so everything described in v48 AND v49 is genuinely in the
// build — the edge code physically cannot compile against the older analytics
// pin, which is how we know. Those pins must move to the merge commits (and
// this must bump again) when the sibling PRs land. Verify any analytics claim
// made here with `git show <pinned-sha>:<file>` before trusting it; a changelog
// citing a change the pinned SHA never contained is how v43 documented a
// readiness fix that stayed broken for three releases.

// v50: the sibling PRs merged; pubspec.yaml now pins the resulting `main`
// commits (analytics f5ccae6, protocol a98cd70) instead of the PR-branch heads
// v49 briefly pointed at.
//
// A version bump is required even though no edge SOURCE line changed with it.
// kAlgoVersion identifies the code that PRODUCED a day_result, and that code
// includes the pinned siblings: a device holding v49 rows built against the
// PR-branch SHAs must re-derive against the merged ones rather than serve them
// as equivalent. Treating "same content, different commit" as not worth a bump
// is the assumption that lets a stale bundle survive a dependency change.
//
// Verified at the merge commits themselves, not inferred from the PRs being
// green: steps.dart carries the new step API, rr_correction.dart has the
// signed-dRR `seg.add(x[k])`, advanced_stager.dart has maxAccelCarryForwardSec,
// live.dart has kKnownRecordVersions.

// v51: edge#170 — autoDetectWorkouts' motion-confirmation gate (tuned for
// arm-swing activities) silently dropped every low-limb-swing cardio window
// (cycling/rowing: the wrist stays still on a handlebar/oar) no matter how
// strong the HR signal was. analytics#32 (PR-branch head, pinned above —
// repin to main once merged) adds an HR-ONSET bypass: the gate is skipped
// only when mean bpm over the candidate's first 3 min rises >=25 bpm versus
// the 3 min immediately before it (Whipp & Wasserman 1972 phase-II kinetics),
// which fires on genuine exercise starts but NOT on slow-drifting elevations
// (fever/heat/anxiety) that have no discernible onset — so this changes which
// suggestions autoDetectWorkouts emits without loosening the false-positive
// gate it exists to protect.
// v52: the rolling per-user sleep profile (`sleep_user_profile`) was folded on
// EVERY staging pass for a day, not once per day — a real 12-day export carried
// `nights: 1348`. Two consequences, both bad: `personalWeight` pinned at its
// 0.5 cap from the first sweep, and an EWMA collapsed onto whichever day was
// re-derived last. Replaying that profile against the same 11 nights moved wake
// 4.3% -> 36.4% and deep 1.9% -> 0.0% on the worst night, i.e. the
// personalization layer was re-creating the wake over-call cardioStager exists
// to avoid. Fixed by (1) folding at most once per day_id (tracked in the
// profile payload), (2) withholding the profile from staging until
// kMinNightsForSleepProfile nights (van der Aar 2025: gains need >=3 nights and
// ~17.5% of subjects get WORSE from personalization), and (3) discarding
// pre-tracking profiles, which cannot be repaired, so they rebuild honestly.
// Bump so every day re-stages without the corrupt blend.
// v53: repin analytics to main @ #34 — the sleep-stager decision layer is
// rewritten. Deep and REM were boolean conjunctions AND-ing one informative
// axis with one null one (rmssd, Cohen's d -0.13 deep / -0.02 REM) and one
// INVERTED one (mean HR, d +0.31 for deep, i.e. deep sleep runs slightly
// FASTER than light on the wrist), so all three could only co-fire by
// coincidence — which is why deep sleep came out as isolated 30-second specks
// that the 3-min minimum-bout rule then deleted. Scored against 99 PSG-labelled
// wrist nights those rules managed kappa 0.036, with deep PPV 5.7% against a
// 4.5% base rate and REM 12.1% against 14.0% — at or below chance for both.
// Now weighted robust-z scores (weights = the measured effect sizes) over
// Rk / hrSd / sdnn / lfhf, with rmssd and mean HR dropped: kappa 0.128, 0.132
// on held-out subjects, deep 53.0/12.9 and REM 52.6/20.7 sens/PPV. Every day's
// hypnogram, stage minutes and sleep-derived scalars change, so every day must
// re-derive. Also picks up the protocol realtimeRr bound (live HRV no longer
// sees implausible sub-100ms "beats" from a misaligned 0x28 frame).
// v54: NOOP CSV imports now bank the export's `step_counter` as REAL steps.
// NOOP's schema gained a `steps` stream (and a `band_sleep_state` column that
// shifted event_kind/event_payload) — the importer read columns by name so it
// never misparsed, but it dropped `steps` into its default branch and every
// imported day reported steps = 0 while the band had actually counted them
// (2,572 over the 3.5 h in the OpenStrap/edge#160 export). The counter is now
// differenced into contiguous runs and written to `live_coverage`, the same
// table the live 100 Hz pedometer uses, so imported and live days count steps
// identically and the 1 Hz estimate still cannot double-count those minutes.
// Only the `steps`/`active_min` block of IMPORTED days changes; no live-sync
// output moves. NOTE this bump does not retro-fix an existing import — imported
// days are force-finalized snapshots with no stored raw to recompute from, so
// an already-imported day needs a re-import to pick its steps up.
// v55: NAPS. Daytime naps were "detected" by the NOCTURNAL detector, which
// rejects them on purpose — `AdvancedSleepStager.minSleepMin = 60` exists so
// "daytime naps and stray still-blocks stay excluded", and anything centred
// 11:00–20:00 local additionally needed ≥90 min plus an HR dip. So the 20–45
// min afternoon nap was STRUCTURALLY undetectable, and `detectNaps` advertised
// a 20-min floor it could never reach, returning an empty list with a
// reassuring (and false) "no qualifying naps (20 min–3 h)" note.
//
// SIBLING (analytics): new `sleep/nap.dart` — the only nap source. Enumerates
// every van Hees z-angle immobility bout on the complement of the main sleep
// window (an ANGLE, so it does not inherit the ~13% |accel| spread across
// static postures), requires an HR dip against the AWAKE-DAYTIME baseline
// rather than a night-dominated whole-day median, and reports TST and in-bed
// separately. No sleep-stage claim: a 30-min nap holds no complete cycle and
// the daytime HR duty cycle will not support a 4-class partition. The shared
// immobility primitive is factored out as `immobilityMask` so night and nap
// run one implementation. Specifics worth knowing:
//   - The awake baseline excludes the main sleep AND every detected bout. It
//     cannot include the candidate's own seconds or the hours of tonight's
//     sleep the nap window borrows, or the dip gate becomes self-suppressing —
//     the quieter the sleep, the lower the bar it must beat.
//   - Under 10 min of awake HR, the day is not judged at all. A median over a
//     handful of samples is not a baseline, and every verdict hangs off it.
//   - Durations are WALL CLOCK, not sample counts. The substrate is a
//     positional array with pruning/sync holes, so a run also breaks at a
//     timestamp discontinuity; otherwise an unobserved hour reads as unbroken
//     stillness and 20 min of evidence reports a 2 h nap.
//   - Deferral is CHAIN-aware. Deferring only the bout that touches the array
//     end is not enough: an ordinary 6-min awakening at 01:50 splits tonight's
//     sleep, and only the trailing half touches the end. Every bout chained to
//     an unfinished one (within napChainGapSec) is unfinished too.
// Verify the analytics pin actually contains this before shipping the bump
// (AGENTS §3.5).
//
// EDGE-LOCAL changes, which ship the moment this constant lands:
//   - `_sleepPeriods` no longer runs its OWN nap detector (20-min stillness
//     runs). That second notion disagreed with `detectNaps` on real days —
//     the committed `payload.json` shows a 21-minute period alongside
//     `naps.count: 0` — and fed a different screen. One source now (§3.8).
//   - Periods speak the contract the Sleep-periods screen actually reads
//     (`onset_ts`/`wake_ts`/`duration_min`/`efficiency`), which it never did:
//     every nap card rendered "0m" with a red confidence dot regardless of
//     what was detected. `duration_min` is minutes ASLEEP for both the main
//     sleep and naps, which were previously different units under one label.
//   - `nap_min` is TST, not the in-bed span. It is subtracted 1:1 from sleep
//     need, so crediting in-bed minutes over-credited every nap by its awake
//     time and always erred toward recommending LESS sleep.
//   - An unfinished bout is DEFERRED, not emitted (see the sibling notes). With
//     a 3 h post-midnight buffer the first hours of TONIGHT'S sleep were being
//     written as a multi-hour "nap" for the day that was ending, then counted
//     again as tomorrow's main sleep.
//   - The main sleep period's TST/efficiency are carried into the day-blocks
//     isolate. That isolate builds its own `scMap` seeded with `rhr` alone, so
//     reading `scMap['tst_min']` there yields null forever — which would have
//     made every main-sleep card read "—". Efficiency is normalized from the
//     stored percent to the 0..1 the card contract uses.
//   - `total_asleep_min` is null when any listed period's minutes are unknown.
//     Summing a null as 0 printed a confident total short by exactly the part
//     we could not measure, and the hero arc divides by it.
//   - `sleep_coach.nap_credit_min` is the credit ACTUALLY applied, not the raw
//     nap minutes: `sleepNeed` clamps to [6 h, 11 h] after subtracting, so a
//     large credit is only partly realized.
//   - Today-scoped reads require an explicit `is_today` stamp on the cross-day
//     record. Taking the last record positionally is yesterday on any day whose
//     row has not been derived yet.
//   - Off-wrist and charging spans are passed to the detector from the strap's
//     own WRIST_OFF/WRIST_ON and CHARGING_ON/OFF events. These were decoded
//     and persisted to `band_events` all along and never used; a band on a
//     table or charger is motionless and is the dominant nap false positive.
//   - Absent ≠ zero: when nap detection cannot judge a day, `nap_min` is left
//     UNWRITTEN, and the sleep-need credit reads TODAY only. It previously
//     fell back through `_lastNum` to YESTERDAY's nap minutes (§3.3).
//   - `sleep_coach.nap_credit_min` exposes the credit that was subtracted, so
//     the coach card can show it instead of silently shrinking the ring.
//
// Days re-derive so naps, nap_min, sleep_periods and sleep need are rebuilt.
// v56: the STRAIN half of the same today-scoping bug. v55 fixed `nap_min` but
// left `sleep_coach.need`'s other today-scoped input reading through
// `_lastNum`, so a day whose strain compute abstained built tonight's strain
// bonus out of an EARLIER day's workout — the identical §3.3 imputation, in the
// identical function, two lines apart. Measured on a 7-day fixture: a carried
// strain of 18 inflated `need_sec` by 2314 s (38.6 min) over a today-abstained
// day. Now `_todayNum`.
//
// Direction note, because it differs from v55 and the difference matters: naps
// are SUBTRACTED and strain is ADDED, so while both inputs floor at 0, that
// floor is an upper bound on need for naps and a LOWER bound for strain.
// Abstaining to 0 strain therefore recommends up to 45 min LESS sleep, not
// more. It is still correct — carrying yesterday forward is not a safety margin
// but noise around the true value (it inflates need only when yesterday
// happened to be harder than today), and strain is a same-day accumulating
// quantity that genuinely starts at 0 — but it is not the cautious direction.
// Because it is not, it is not allowed to be silent either:
//   - `sleep_coach.strain_bonus_min` reports the minutes the bonus ACTUALLY
//     added, measured like `nap_credit_min` (re-run with strain zeroed and
//     diff), so the [6 h, 11 h] clamp cannot make the card claim an increase
//     `need_sec` never took.
//   - It is NULL, never 0, when today produced no strain reading. A confident 0
//     says "you rested"; null says "we could not measure today's strain, so
//     tonight's need is short by up to 45 min". Collapsing those would re-hide
//     exactly what the today-scoping fix exposed.
//   - The Sleep Coach card renders the applied bonus as a "+Xm added for
//     today's strain" line (`strainBonusCaption`), mirroring the nap credit.
//     The card stays SILENT on null, matching the nap precedent — surfacing
//     "today's strain was not measured" to the user is a product decision, and
//     the bundle carries the distinction for whoever takes it.
//
// Days re-derive so sleep need, bedtime, wake and sleep performance are rebuilt.

// NOTE ON NUMBERING: v55 and v56 above are the nap/strain work (PR #204),
// which merged first. The three entries below are this branch's, renumbered
// from 55/56/57 to 57/58/59 so the constant stays STRICTLY MONOTONIC. That is
// load-bearing, not cosmetic: the derive gate matches algo_version EXACTLY
// while the read seam serves MAX(algo_version), so a version that goes
// backwards writes rows nobody reads and re-derives forever.
//
// v57: THE 1 Hz STEP ESTIMATE IS DELETED. Steps are now real-measured only.
//
// Diagnosis on a real user DB (2026-08-03): the app reported 2,645 steps for a
// day the user took under 400. It was 23 "active minutes" x an assumed 115 spm.
// Both halves of that conversion are invalid at 1 Hz, and neither is fixable by
// re-tuning:
//   * Cadence is NOT IDENTIFIABLE. Gait is 1.4-2.3 Hz (Straczkiewicz 2023,
//     doi:10.1038/s41746-022-00745-z); at 1 Hz every fundamental is sub-Nyquist
//     and 80/100/140/160 spm alias to the same 0.333 Hz. No published step
//     detector exists below 10 Hz.
//   * The minutes were never specifically ambulation. At the wrist, arm work
//     out-accelerates walking (stirring ~104 mg, chopping ~139 mg vs walking
//     ~66 mg ENMO), so a movement threshold cannot isolate gait even at full
//     rate: wrist devices emit 22-27 false steps/min during dishes, reaching
//     and driving (O'Connell 2017, doi:10.1371/journal.pone.0169616) while
//     detecting slow walking at sensitivity 0.05. The two errors have OPPOSITE
//     sign, so no gain constant corrects both.
// Confirmed against this DB's own ground truth: the single window where the
// 100 Hz pedometer and 1 Hz overlap had HR 95->108 and dynAmp 0.31-0.40 g, and
// the REAL count was 11 steps in 3.1 min (3.5 spm) where the estimator would
// have assigned ~115 spm.
//
// What changes: `scalars.steps` is now ABSENT unless a gait-capable source
// measured the day (band 100 Hz, phone pedometer, or a NOOP import — all in
// `live_coverage`). Days with no such source lose their step number entirely
// rather than showing an invented one. `active_min` survives as an explicitly
// NON-locomotion movement-volume index (bundle key `movement`) and is no longer
// coverage-excluded, since there is no longer a step total it could double-count
// into. Steps also stopped being written to Apple Health / Health Connect, both
// because the old value was fabricated and because we now READ the phone's own
// pedometer from that store and must not feed our copy back to ourselves.
// Every day's steps/active_min move, so every day must re-derive.
// v58: movement minutes rebuilt on MEASURED evidence. Every change below was
// proven against 4 days of this user's real 1 Hz substrate before being made;
// two proposals were REFUTED by the same tests and deliberately NOT built.
//
//   * HR GATE DELETED. `restingHr + 8 bpm` changed active minutes by exactly
//     ZERO on every day tested. At RHR ~62 it sits at ~6% of heart-rate
//     reserve — below every ACSM band — and 73-100% of covered minutes already
//     cleared it. It also failed in the wrong direction: PPG HR is least
//     reliable during the motion being gated, so a dropout deleted minutes the
//     accelerometer measured fine. `dailyActiveMinutes` no longer accepts HR.
//   * x3 CEILING DELETED. It rejected ZERO minutes on all 4 days with
//     0.42-0.55 g of headroom, and cannot fire on artifacts (a 3 s knock
//     averages ~0.23 g, below the FLOOR). The only thing it could ever exclude
//     was a genuinely hard session.
//   * FLOOR IS NOW FROZEN after a 14-day enrollment, not recomputed daily. A
//     threshold derived from the signal it thresholds cancels the trend it
//     exists to report: scaling a real day's dynAmp gave 37 active minutes at
//     1x, 1.5x, 2x AND 3x activity when recomputed, versus 23 -> 254 frozen.
//     Re-freezes only on device/wrist change, a 30-day wear gap, or 365 days.
//   * NOT BUILT (proven unnecessary): accel autocalibration — offset and
//     uniform gain cancel exactly through the high-pass and the floor
//     normalisation (+5% gain moves the gate decision by 0.0000); only
//     anisotropic gain survives at ~1-3%. And gravity/forearm orientation —
//     it solved the ambulation problem v55 deleted. A sleep-anchored floor was
//     also tested and REFUTED: CV 138.6% across days vs 9.3%, and on one night
//     it landed above the entire day's range (would report zero).
//   * SEMANTICS CORRECTED. The R24 1 Hz accel field is a fused GRAVITY vector,
//     not acceleration: across 269,486 real samples ||a|| is p50 1.027 g with
//     0.030% above 1.3 g, and during the single most vigorous minute of a day
//     it was 1.033 g +- 0.006 (0 of 420 samples above 1.2 g). So `dynAmp`
//     measures how fast the wrist RE-ORIENTS, not how hard it accelerates, and
//     ENMO/MAD over this substrate are ~(1.03 - gRef): a pure calibration
//     artifact with zero signal. That is the true root cause of the original
//     42,155-steps-at-gRef-0.97 / 0-at-1.02 collapse.
// active_min moves on every day; steps are unaffected by this bump.
//
// v59 - review follow-up: the ABSENT `steps` block stops labelling itself. It
//   carried `tier: 'ESTIMATE'` alongside `value: null`, and `Metric.parse` maps
//   that tier to `beta: true`, so a day with no measurement at all rendered the
//   estimate badge. Absent now means absent: `tier: null` (parsing to
//   MetricTier.unknown) and an empty `inputs_used`. No VALUE changes, but the
//   persisted bundle does, so days derived at v58 must be re-derived to pick it
//   up. `ABSENT` was deliberately NOT invented as a fifth tier — `Tier.all` in
//   analytics is a closed set of four published grades.
//
// v60 - the all-day HRV and respiratory curves advance their cadence cursor on
//   every ATTEMPT rather than only on a successful estimate. `_dayRespCurve`
//   left `lastEmit` unset whenever rsaRespRate came back absent — and absent is
//   the EXPECTED daytime case, because daytime RSA is movement-confounded — so a
//   confounded stretch re-ran the triple Lomb-Scargle once per beat instead of
//   once per five minutes. That is what exhausted the 90 s day-blocks budget and
//   left days persisted headline-only. `_dayHrvCurve` had the same shape plus an
//   O(window) sum that ran before its cadence gate was checked. Both curves keep
//   their sampling intent; points that were previously emitted a beat or two
//   after a failed attempt now land on the next cadence tick instead.
// v61 - NAP EDITS. The nap detector's answer is now a PROPOSAL: a nap the user
//   logged is added, and one they rejected is suppressed, replayed over the
//   detector's output on every derivation rather than written into it (so a
//   better detector later still respects "there was no nap here"). Rejection
//   matches by OVERLAP, not by exact bounds, because the detector's boundaries
//   shift between runs and an edit that stopped applying when a boundary moved
//   by a minute would be worse than useless.
//
//   This moves numbers, which is why it is a version bump rather than a read
//   path: `nap_min` is summed over the merged list, so a logged nap credits
//   against sleep need and sleep debt exactly as a detected one does — that
//   was the explicit product decision, not an accident of where the code sat.
//   Days carrying an edit are force-derived alongside sleep-override days, so
//   an edit to an already-finalized day actually takes effect.
// v62 - ONE CALORIE PASS PER DAY, with the wake/whole-day split made explicit.
//   The day's energy figures were produced twice, by two different pieces of
//   code, and the two did not agree.
//
//   * `calories` was summed by a derivation-local copy of Keytel
//     (`_keytelCaloriesWake`) that billed the FULL Keytel rate on every active
//     minute, while `Calories.dailyEnergy`'s active component nets the basal
//     minute out because the total already counts it. The same minute was paid
//     for twice — `calories` high by basalPerMin x active-minutes, ~70 kcal on
//     a day with one hard hour, scaling with active time.
//   * `calories_total` was then OVERWRITTEN further down the day block by a
//     second `dailyEnergy` call with different gating and a different span (a
//     flat 1440 minutes of BMR rather than the minutes actually covered), so
//     the persisted pair came from two different estimates.
//   * Both propagated: the Health export writes BASAL_ENERGY_BURNED as
//     `calories_total - calories`, so the exported basal was wrong by tens of
//     kcal/day, in either direction.
//
//   Both scalars and the TDEE bundle block now come from ONE `wakeDayEnergy`
//   pass, published in one place, so `total - active == basal` holds by
//   construction. The local Keytel copy is deleted and the duplicate
//   `dailyEnergy` is gone.
//
//   THE SPLIT, stated once so it stops drifting. `calories` is ACTIVE energy
//   over the WAKE span. `calories_total` is TDEE: Mifflin BMR pro-rated over
//   the minutes of the calendar day the substrate actually covers — sleep
//   included, because basal metabolism does not stop overnight — plus that same
//   active surplus. Feeding the whole-day series to the active term bills sleep
//   as exercise: `dailyEnergy`'s HR-flex gate is 0.50 x Tanaka HRmax, i.e.
//   104 - 0.35*age bpm, only 79.5 bpm at age 70, so an older sleeper's ordinary
//   nocturnal heart rate clears it for the whole night. `onehz_pipeline`'s
//   early-read `calories` is the same active-over-wake quantity off the same
//   series; `wakeDayEnergy` is canonical and the pipeline mirrors it.
//
//   SAME BUMP, second change: the day's calories now require a real HEIGHT and
//   go absent without one. `dailyEnergy` defines active as the SURPLUS over the
//   Mifflin basal minute, so the Mifflin height term sits inside the active
//   figure as well as the total — standing 170 cm in for an unknown height
//   moves both. On a 35 y / 80 kg male with 600 wake minutes at 130 bpm, 150 cm
//   against 195 cm is active 6500 vs 6383 and total 8068 vs 8232 kcal. Those
//   are persisted scalars and they are exported to Apple Health / Health
//   Connect, so the stand-in writes a body the user does not have into their
//   health record. An absent input makes the dependent metric absent. A
//   height-less profile that used to get an active figure now gets none until
//   height is filled in; nothing else about the day changes.
//
//   SAME BUMP, third change: TRIMP's sex constant read `sex == 'f'` while the
//   calorie path beside it accepted 'female' too, so a profile written by the
//   profile screen (whose options are male/female/other) scored female calories
//   and MALE strain off one field. Both now go through `workoutSex`. This moves
//   strain, not just calories, for anyone stored as 'female'.
//
//   There is no fitness model here and no sleep gate on the calorie path. An
//   earlier cut of this change fed a resting-HR-derived VO2max into Keytel's
//   fitness-adjusted variant, gated on the day having produced a sleep-derived
//   resting HR. Both are gone: the estimator's error exceeds the spread of the
//   quantity it estimates, and running it made a trait metric move by tens of
//   kcal/day on ordinary night-to-night resting-HR noise. The published
//   age/mass/sex model is the only one used.
//
//   Each of these moves numbers on a derived day, hence the bump; finalized
//   days recompute onto the corrected figures.
//
//   The SESSION paths changed alongside them and carry no algo version of their
//   own, which is NOT the same as being recomputed on read. `stopWorkout`
//   writes the live figure into `sessions.calories`, and the substrate re-score
//   only replaces it when the band handed over at least 90% of the window; a
//   session whose stream came back sparse keeps the live number permanently.
//   That number changed here: the tick used to bill a bare Keytel rate every
//   second the band reported a heart rate, with no activity gate and no resting
//   floor, and now bills through the same per-sample gate, resting floor and
//   gap cap as the re-score. Already-stored sessions are left alone — they are
//   not re-derived — so the change applies from this version forward.
// v63 - RR BEATS ARE FETCHED BY rec_ts, NOT BY COUNTER SPAN.
//   The derivation pages 1 Hz frames ordered by rec_ts and then pulled that
//   page's RR beats with `decodedRrByCounterRange(first.counter, last.counter)`.
//   The strap's counter resets on every reboot, so the moment a page straddled
//   one the span was inverted or nonsensical and the query returned nothing:
//   the page decoded with an EMPTY beat list, and every beat-derived figure for
//   that stretch — RMSSD, SDNN, the HRV curve, and the readiness that leans on
//   them — silently came back absent or computed off whatever beats survived on
//   the other pages. Both tables carry rec_ts (indexed), so the lookup uses the
//   page's own rec_ts bounds and pulls exactly its beats.
//
//   Days already finalized at v62 hold those RR-less results permanently — they
//   are never revisited at the same version — so this needs the bump to be
//   re-derived onto real beats.
// v64 - THREE CHANGES TO WHAT REACHES THE 1 Hz SUBSTRATE.
//   1. R-R beats are no longer read for record versions whose field map is
//      unconfirmed. v7 carries hr at offset 27 and v18 at 14, so those layouts
//      are demonstrably not v24's, yet the beats were being read off v24's map
//      and the 200..2500 ms filter passed enough of them to hand RMSSD a full
//      set of invented intervals. RMSSD/SDNN/HRV move for any day built from
//      those versions.
//   2. A record only decodes if its packet type says it is one. The dispatch
//      keyed on inner[1], which is the version on a data frame but the sequence
//      byte on a control frame, so roughly 2 in 256 control frames decoded as a
//      trusted record — hr and an accel vector read out of log text. The
//      substrate re-decodes stored hex, so any such row is gone now.
//   3. Gen4 v25 records stay archived instead of being banked. They carry a
//      timestamp and a gravity vector and no heart rate at all, and hr is NOT
//      NULL with 0 meaning off-skin — so banking them would have asserted the
//      band was off the wrist for every one of those seconds.
//
//   day_result is keyed (day_id, algo_version), so days finalized at v63 keep
//   results built on the old substrate unless the version moves.
//
//   NOT in this bump, though both were candidates: the accel-coverage gate and
//   the R10-lite exclusion both landed at v63 already. Check the pinned SHA
//   before citing a sibling-package change here — a bump whose stated cause is
//   not in the pinned code is how a fix was believed shipped for three releases
//   while the pin never carried it.
//
// v65: THE 0–21 HEADLINE STRAIN SCALE IS RECALIBRATED.
//
//   `strainScore` was `min(21, ln(TRIMP+1)/ln(1.5))` over whole-waking-day
//   Banister TRIMP. Two things were wrong with that, and they compounded:
//
//     * Whole-day TRIMP counts every waking minute above resting, so ~16 h of
//       ordinary living accrues ~180 TRIMP before any exercise. Log base 1.5 is
//       steepest near zero, so that overhead alone bought ~13 of the 21 points:
//       on a real bundle an INACTIVE full-wear day scored 12.8.
//     * Each further point cost 1.5x the load, so 21 sat at TRIMP ~4987 —
//       roughly 35 h at 80 % HRR. The top third of the scale was unreachable;
//       a marathon read ~15.8. The whole usable range was about 8 to 16.
//
//   Strain is now the load earned ABOVE a quiet-waking baseline (20 % of HRR,
//   scaled by the wake window actually observed, so partial wear is not charged
//   a full day's overhead), mapped by 21·ln(1+u·14)/ln(15) with u = net/400.
//   Anchored on real days: inactive ~0, rest + a walk 2-4, a 45-min moderate
//   run 8-11, a 90-min hard session 14-17, 5 h at 160 bpm 21.
//
//   SAME BUMP: `strainTarget`'s recovery bands are rebased onto that
//   distribution (they asked for "recover 4-8" on a scale whose floor was 13),
//   and its fatigue/freshness tests are now ratios against CTL — they compared
//   raw TRIMP in the hundreds against thresholds of 10 and 5, sized for the
//   0-21 scale, so they fired on ordinary week-to-week noise. The intraday
//   `strain_curve` also picks up Banister's 0.64/0.86 scale coefficient, which
//   it had been dropping entirely (it accumulated a TRIMP 1.5625x the day's).
//
//   Days inside the raw-retention window re-derive from substrate on this bump.
//   Older days have no raw to re-derive from, so `strain_backfill.dart` rebuilds
//   their headline from the stored TRIMP + wake window instead — see that file
//   for why that is exact and what it deliberately drops.
// v66: THREE analytics outputs change shape or value.
//
//   1. CIRCADIAN, newly computed. `circadianNonparametric` (IS/IV/RA/L5/M10,
//      van Someren 1999) and `cosinor` (Halberg/Nelson 1979) were written,
//      tested and never called from edge. They now run in the cross-day rollup
//      over a new per-day field, `hourly_hr` — 24 local-hour HR means projected
//      from the stored `series.hr_curve`. HR, not accelerometry, because the
//      1 Hz substrate is pruned at `rawRetentionDays` and `day_result` is
//      not: no multi-day accel exists to analyse. Only runs of
//      calendar-CONSECUTIVE days whose 24 bins are ALL covered are admitted
//      (no imputation — a filled hour is exactly the smooth signal IS
//      rewards), and each family abstains with the standard
//      `need_baseline:have=H,need=N` note below its own minimum (7 days
//      nonparametric, 3 cosinor). New bundle keys: `circadian_rhythm`,
//      `circadian_cosinor`, `circadian_coverage`.
//
//   2. STEPS on gen5. `stepMotionCounter` was decoded, stored in
//      `decoded_onehz.step_count` and read back, but `Substrate` had no field
//      for it, so derivation never saw it and a WHOOP 5 user with a real wrist
//      pedometer got no steps unless they enabled the phone one. The channel is
//      now carried end to end; the counter is cumulative u16, so the day's total
//      is the sum of PLAUSIBLE positive deltas — a wrap is recovered modulo
//      65536, a reset fails the plausibility budget and contributes nothing.
//      The band counter outranks `live_coverage`; both are disclosed. Gen4 has
//      no such counter and is unaffected (its every second reads ABSENT, not 0).
//
//   3. SLEEP CYCLES gain their Metric envelope. `sleep.cycles_metric` is
//      `sleepCyclesMetric` over the same detection the raw `cycle_count` /
//      `cycles_mean_min` keys already carried, so tier and confidence are read
//      rather than asserted by the UI. The raw keys are unchanged.
//
//   ALSO on this bump: `crossDayArtifactUsableToday` now checks the
//   `algo_version` it has always stamped. It did not, so a bump that changes the
//   per-day row SHAPE (as this one does, adding `hourly_hr`) would have been
//   served the pre-bump artifact for the rest of that day.
// v67: ABSENCE STOPS READING AS A MEASUREMENT. Schema v39 makes the six sensor
//   columns of `decoded_onehz` nullable, so a record that carried no accel /
//   no optical / no thermal reading is no longer written as a real zero, and the
//   readers that consumed those zeros now see absence.
//
//   1. ACCEL. `(0, 0, 0)` has a z-angle of exactly 0.0° and an ENMO of 1.0 —
//      i.e. absent accel read as a PERFECTLY STILL wrist to active minutes, the
//      activity curve, restlessness, the sleep restlessness map and ENMO, and
//      as a motionless wrist to auto-workout detection (a missed workout).
//      `Substrate.accelPresentAt` existed and had exactly one consumer, the van
//      Hees coverage gate; every other feed now consults it too, and
//      `accelSamples()` marks absent seconds `valid: false` (which `enmoSeries`
//      and `positionSeries` already honour). Active minutes, the activity curve
//      and restlessness are now fractions over OBSERVED seconds, not over all
//      seconds — a day with accel gaps moves.
//
//   2. HEART RATE gains a physiological bound at the substrate. The gen4
//      TRUSTED decode path (v24/v12) returned the HR byte verbatim, so one
//      corrupt-but-CRC-valid byte of 250 passed the `hr > 0` filter and became
//      the day's max HR. Out-of-range now reads as the existing "no usable HR
//      this second" 0 — never clamped into the range, which would invent a
//      plausible reading. Applied here rather than in the decoder because
//      rejecting there costs the whole record, accel and RR with it.
//
//   3. `fit_quality` / `fit_warning` are GONE. They scored band tightness from
//      `skinContact`, which is not a contact measurement (it is the sign+
//      exponent half of a float32) and was a hardcoded 0 on the decoded path.
//
//   4. CPC IS WITHDRAWN, not absent. `cpc_ratio` is gone from the bundle and
//      from `metric_series`: its "respiration surrogate" was the NN series
//      itself, so the number was the RR periodogram HF/LF ratio under another
//      name (measured agreement 1.0000085). It never measured cardiopulmonary
//      coupling; it needs a real respiration channel to come back.
//
//   5. FROM ANALYTICS (verify the pinned SHA carries these before shipping —
//      the v43 lesson): `lf_hf`/`lf`/`hf`/`total` are now physical PSD in
//      ms²/Hz rather than dimensionless (0.095 → 2.20 on a synthetic) and are
//      Welch-averaged over band-appropriate segments; `ulf` is absent rather
//      than 0.0; sleep staging, the illness CUSUM and the anomaly detector all
//      moved (a real night went wake 17.5 → 26.0 min, TST 516.5 → 508.0); and
//      `round6` returns null on a non-finite input instead of passing a NaN on.
//
//   6. THREE substituted inputs stop being substituted. `hrRecovery` now gets
//      `tsSec`, so "+60 s" is clock time rather than +60 ARRAY POSITIONS on a
//      gappy tail (it overstated the drop, read as a fitness marker);
//      `enmoSeries` gets `expectedMinutes: 1440`, so coverage is not 1.0 for a
//      day worn 4 h out of 24; and the sleep coach no longer substitutes a
//      population 8 h for a missing personal OSD — need, bedtime, wake and
//      sleep performance are ABSENT until an OSD estimate exists.
//
//   ALSO on this bump: the cross-day rollup artifact is stamped with
//   `algo_version` / `built_for_day` / `built_at_epoch` so the reader can fail
//   closed instead of serving a previous version's VO₂max, fitness age, sleep
//   need, strain target and illness flags; and its encode is sanitised, because
//   ONE non-finite double used to make `jsonEncode` throw and drop the ENTIRE
//   bundle (see `sanitizeForJson`).
//
// v68 — ONE bump for the whole sweep (compute + analytics). Everything below is
// recomputed by the same derive pass this constant gates, so it is deliberately
// a single increment rather than one per fix:
//
//   1. STRAIN STOPS BEING BUILT ON A DAYTIME "RESTING" HR. The offloaded second
//      half took its TRIMP reference from `scalars.rhr`, which back then fell
//      back to daytime HR for the general resting-HR card (it no longer does),
//      and then overwrote `scalars.strain` with the result — so a day where the
//      pure pipeline abstained (`clinical.strain` "—") still published a
//      number, off an awake reference ~20 bpm high. It now reads the
//      nocturnal-only `scalars.rhr_nocturnal` (the same value readiness uses),
//      and when neither that nor a user-entered resting HR exists, strain is
//      ABSENT: the scalar is written NULL (overwriting any stale value) and
//      `clinical.strain` is stamped absent with it. Affected days lose or lower
//      their strain — that is the fix, not a regression.
//
//   2. `hrv_timeline`'s `t` is EPOCH SECONDS. It was seconds-since-the-first-NN
//      (`correctRr` re-bases its clock to 0) on a view whose contract — and the
//      coach's prompt — say epoch, so coach SQL over it returned 1970 and no
//      join to `hr_curve` could ever match. Its first point also now requires a
//      full 5-min window instead of being an RMSSD over 10 beats (~8 s) drawn
//      on the same line as the real windows.
//
//   3. `strain_effort`, `spo2` and `odi_per_hour` are gone from `metric_series`
//      (and from the coach's advertised keys). Nothing has ever produced them:
//      12 rows, 0 values, on every install. A metric this app does not produce
//      has no entry and no key.
//
//   4. The one-shot strain rescale prices the quiet-waking baseline over the
//      window the pipeline actually used (`series.strain_curve`, one point per
//      wake minute) instead of `worn_min − tst_min`, which was off by −15..+22
//      min on every real day measured. Days that cannot supply it now abstain.
//
//   5. Personal baselines withhold z/delta/ratio/in_normal_range until at least
//      one real night has been folded (analytics no longer seeds a baseline at
//      the midpoint of the metric's physiological bounds), and the resting-HR
//      percentile-of-you is oriented lower-is-better.
//
//   6. FROM ANALYTICS on this bump: `correctRr` advances its clock by the REAL
//      interval on a spline-corrected beat (it was dropping ~1 s of record per
//      correction, inflating cvhr per-hour and shortening hrvFreq's span).
//
// v69 — the sweep bump, and the repin that should have come with v67. The pins
// sat on analytics cef6fe4 / protocol 3ea0290 while every local run built the
// sibling working copies through pubspec_overrides.yaml, so v67 and v68 both
// cite analytics behaviour no shipped build ever had. pubspec.yaml now pins
// analytics beaeafa and protocol e33e53a, and those SHAs are repeated below as
// kAnalyticsPin/kProtocolPin so a future repin cannot skip this constant.
//
// What moves on a re-derive:
//
//   1. ACTIVE MINUTES are the z-angle wake quantity, always — never ENMO. Days
//      derived after the movement floor froze change value, which is the point.
//      With no usable accel (or under 60 samples) `active_min`, `activity.value`
//      and the restlessness block are NULL rather than 0: a day nobody wore the
//      band was reporting a measured zero.
//
//   2. THE IRREGULAR-RHYTHM SCREEN is analytics' shared one, not edge's second
//      copy. Differences are taken only between beats adjacent in the INPUT (a
//      dropped artifact run was manufacturing one huge spurious difference), it
//      needs 500 beats rather than 20, it is ABSENT instead of publishing
//      sd2 = 0 with "regular" on a degenerate series, the flag now also wants
//      pNN70 >= 30%, and confidence scales with beat count and artifact
//      fraction instead of sitting at a hardcoded 0.5. `flag` can be null.
//
//   3. SLEEP SEGMENTATION uses the habitual-midsleep prior, which was written
//      and never called. Anyone with 14+ stored nights whose midsleep is far
//      from 03:30 can see a different sleep block picked on nights with
//      competing candidates — so TST, staging, nocturnal RHR/RMSSD and
//      readiness all move with it. Biggest behavioural change in the batch.
//
//   4. SKIN TEMP EXISTS ON GEN5. `skin_temp_adc`, `skin_temp_z` and readiness's
//      temp driver were permanently absent there. Units stay relative either
//      way (gen4 ADC, gen5 centi-°C) and are only ever read as a z against the
//      user's own baseline — but a history that crosses a gen4 -> gen5 swap
//      takes one baseline step while the z re-settles.
//
//   5. FROM ANALYTICS (beaeafa, and this time the pin carries them): personal
//      baselines withhold z/delta/ratio/in_normal_range until a real night is
//      folded instead of seeding at the midpoint of the physiological bounds;
//      resting-HR percentile-of-you is lower-is-better; the circadian
//      non-parametrics (m10/l5/relative amplitude and their onsets) are OMITTED
//      when any hour of day was unobserved rather than filled with the grand
//      mean and 0.0; readiness_composite drops the `meaningful` key and the
//      SWC-gated tail on its note; chronotype's absent-note text changed.
//
//   6. FROM PROTOCOL (e33e53a): a gen4 band on a record version whose field map
//      we never confirmed (v7/v9/v18, unknown) reports spo2/skin-temp/ppg/
//      ambient ABSENT instead of bytes read off a guess — relative ODI and the
//      ADC-derived wellness inputs go from a number to honest absence on those
//      bands. v24/v12 are untouched. A gen5 v18 record with an out-of-range HR
//      byte now decodes (hr absent, beats/temp/steps kept) instead of landing
//      in raw_archive, so gen5 gains decoded_onehz rows it never had.
//
//   ALSO: `crossday.recent[]` carries an `unsettled` bool, `hrv_timeline` keeps
//   the v68 epoch fix, and the strain/energy paths are unchanged.
// v70 — the device seam. Which band measured a day is now an INPUT to the
// numbers derived from it, and a day that cannot say which band that was gets
// no number instead of gen4's. Pins move to analytics 98d42b6; protocol stays
// at e33e53a, unchanged and sealed.
//
// READ THIS FIRST — WHAT WILL LOOK LIKE A REGRESSION AND IS NOT:
//
//   `decoded_onehz.device_family` arrived at schema 41. It is NULL on every row
//   written before that, on every import and on every raw replay — which is all
//   of today's data. So on a re-derive of any EXISTING day, everything
//   downstream of the HR ceiling goes ABSENT: strain, TRIMP, the day's HR
//   zones, wake-day calories, and every session's zone_bands/zone_min. That is
//   the contract working, not a break. We do not know what measured those
//   seconds, so we cannot say where their ceiling is, and gen4's number is not
//   a default for a strap we did not identify. Days recorded from here on carry
//   the family and keep their numbers. Already-banked session strain/kcal/zone
//   splits are NOT destroyed — reconcile keeps the stored value; it is the
//   re-score and the on-read recompute that abstain.
//
// What moves on a re-derive:
//
//   1. ONE HR CEILING, DEVICE-DISPATCHED. There were five: `220 − age` in
//      local_repository_impl, app_state and analytics' load_trimp; Tanaka
//      `208 − 0.7·age` inlined in onehz_pipeline and crossday_pipeline; and
//      `(220 − age) + 25` in hr_max. A session stored its zone_min against one
//      and its detail screen recomputed zone_bands against the other, for the
//      same session, with nothing on screen saying so. Everything routes
//      through `estimatedMaxHr(age, family)` now. At 30 the ceiling goes
//      190 → 187 and at 60 160 → 166, so BAND MEMBERSHIP CHANGES: 150 bpm at
//      age 30 was Z3 and is now Z4. `hrCeilingForAge` is deliberately NOT
//      folded in — it is an artefact-plausibility bound with headroom, and
//      clipping it to the training ceiling would eat real effort.
//
//   2. Both families carry Tanaka today, and they are listed SEPARATELY on
//      purpose. The ceiling a strap's zones sit on is a property of what that
//      strap can measure at intensity, so the day gen5 earns its own number it
//      changes one entry in hr_max.dart rather than everyone's.
//
//   3. TWO NEW `metric_series` KEYS: `midsleep_sec` and `sleep_onset_sec` —
//      signed seconds either side of 04:00 LOCAL, tz-corrected per instant and
//      unwrapped. Not a second-of-day, not an epoch. FORWARD-ONLY: midsleep was
//      never persisted, the 1 Hz substrate they come from is pruned at
//      `rawRetentionDays` and a day locks ~48 h after wake, so no past night
//      can be given one.
//
//   4. `day_result` stamps `source: 'band'`. An importer's day is a different
//      vendor's derived score and must carry its own tag; a day whose
//      provenance is genuinely unknown stays NULL and is never retro-filled.
//
//   5. `decoded_onehz.hr` stores NULL where it stored 0 — off-skin is absence,
//      not a heartbeat. No number the app produces changes (every reader
//      already gated `hr > 0`), but a new query must not assume NOT NULL.
//
//   6. FROM ANALYTICS (98d42b6, the device-seam commit — and only that):
//      * `device.dart`: `calibrationFor()` returning null for an unstamped
//        strap, or for one this metric has no numbers for, rather than handing
//        back gen4's constants. This is what (1) dispatches on. No registry, no
//        shared constants file and no closed list of families — a metric
//        declares its own String-keyed map next to itself and refuses when the
//        stamp is not a key in it.
//      * journal correlations ran 9 numeric fields against 4 outcomes behind a
//        per-test gate. That is 36 simultaneous tests, so ~2 spurious
//        "meaningful" findings per user were guaranteed by construction.
//        Benjamini-Hochberg over the grid now, so FINDINGS DISAPPEAR and an
//        empty result is a real answer the card has to be able to say.
//      * habits are custom fields with max == 1, so a 0/1 variable was getting
//        a Spearman rho and a Theil-Sen "slope per unit". They route to
//        difference-of-means.
//      * `hrRecovery` publishes a fitted tau off a 180 s tail with a residual
//        gate, alongside hrr-60 rather than replacing it. It abstains often —
//        the recovery is biphasic and one exponential conflates the phases.
//      * the weekday effect is Kruskal-Wallis first, then a permutation test on
//        the max deviation, so the 7-way selection is paid for. Without that it
//        is a machine for manufacturing superstitions about Saturdays.
//      * sleep runs terminate at unobserved instead of merging across it.
//      * the apnea screen returns the per-cycle depths and widths it was
//        already accumulating and throwing away.
//      * `vo2maxEstimate` and `physiologicalAge` are GONE: 15.3·maxHr/rhr is
//        k/rhr, a restatement of a line already on screen, and the age function
//        then counted rhr twice in the same direction. Edge stopped calling
//        both before this pin, so nothing on screen loses a value.
//
//   7. FROM PROTOCOL: nothing. e33e53a is unchanged and sealed.
//
//   NOT IN THIS PIN, SO NOT AT THIS VERSION: the rest of this wave's analytics
//   work is UNCOMMITTED in the sibling working copy — the journal lag
//   realignment, SRI's `pairs`, the sleep stage ranges, `stageIntervals`,
//   `cvhrPersonalDistribution`, `alertnessForecast`, `sessionHrCeiling`,
//   `tempCircadian`'s family dispatch. Local runs see them through
//   pubspec_overrides.yaml; a clean checkout does not, and edge lib/ already
//   calls nine of those symbols. Commit analytics and repin at the NEXT
//   version — this is exactly the v67/v68 failure, one commit from repeating.
//
//   ALSO, not a re-derive: schema 43 (`source` on decoded_onehz/decoded_rr,
//   `external_hr`, `imported_measurement`, `sessions.cadence_spm`,
//   `sessions.rpe`) and `Substrate.hrValid` (gen5-only, no consumer yet).
//
// v71 — the algorithms audit. No new feature in here. Every item is a number we
// could not stand behind, either corrected or withdrawn. Pins do not move:
// analytics stays 391ede4, protocol stays e33e53a, sealed and unread.
//
// READ THIS FIRST — THE PIN DOES NOT CARRY THE FIXES BELOW, YET.
//
//   Every analytics change in this block is UNCOMMITTED in the sibling working
//   copy. 391ede4 is analytics HEAD and predates all of it. So a local build
//   (pubspec_overrides.yaml) derives a day at v71 with these numbers and a
//   clean checkout derives the SAME day at v71 with v70's — the collision this
//   constant exists to prevent, and the v67/v68 failure with the sides swapped.
//   Do not cut a build off this pin. Commit analytics, repin, and bump again in
//   the same change; then this block is true. Until then v71 is local-only.
//   Both sibling branches are also UNPUSHED (analytics
//   `fix/numerical-correctness`, protocol `fix/gen5-bounds-and-write-guard`),
//   so these SHAs resolve on this machine and nowhere else.
//
// WHAT DROPS OR GOES ABSENT — the part that reads like a regression:
//
//   1. ACTIVE ENERGY FALLS, HARD. `dailyEnergy` bills only the minutes actually
//      above the flex-HR gate. Measured through the real code on the real DBs:
//      gen4 median daily ACTIVE 1,955 -> 48 kcal, total 1,544-5,582 -> 793-3,437
//      kcal/day; MG active 539 -> 9, 3,042 -> 680, 695 -> 0. A quiet day now
//      reads essentially basal, because that is what it was. This is the number
//      people eat against, and the Apple Health / Health Connect ACTIVE_ENERGY
//      export moves with it. Already-derived days keep the old inflated figure
//      until re-derived. Strain, TRIMP, steps and active minutes are unchanged.
//
//   2. NIGHTLY RMSSD REFUSES ON A JITTERY NIGHT. The lag-1 autocorrelation of
//      the NN difference series (`diff_acf1`, new key on every night) separates
//      real beat-to-beat variability from per-second beat quantisation. Both
//      WHOOP 5 nights in the corpus refuse — so readiness on a W5 runs on its
//      other three drivers — MG drops 87.7/82.9/76.9 -> 58.0/52.7/48.0 ms, and
//      gen4 comes down 2-13%. `rmssd_ms`/`pnn50_pct` are absent on all five
//      gen5/MG nights and none of the thirteen gen4 ones; `rmssd_nocturnal` is
//      absent on gen5/MG and 0.1-1.8 ms lower on gen4. `confidence` moved on
//      every night, 0.95 -> 0.30..0.82 — the old value was a constant wearing a
//      measurement's clothes. Refusal note prefix `rmssd_refused:acf1=`.
//      Everyone's `ln_rmssd` history is now on a slightly different scale than
//      the days before it: the trailing baseline re-converges, the transition
//      day reads off. Deliberately NOT a device-family gate — MG and W5 are the
//      same family and land on opposite sides of it, so the night's own signal
//      is the better judge and an unknown strap gets judged on its data.
//
//   3. READINESS REFUSES ON A COLD START. Under 2 surviving inputs, or under
//      0.5 of the weight, the composite is '—' rather than a score built out of
//      one driver and a shrug. Two of seventeen real gen4 days go: 2026-08-03
//      (was 44.7) and 08-07 (was 0.8). Note prefix `need_inputs:`.
//
//   4. THE TEMP DRIVER REFUSES UNTIL WE MEASURE A SETTLED FRACTION. A nightly
//      skin-temp mean over a window that includes warm-up and off-wrist is not
//      a nightly skin temp. Nothing supplies a settled fraction yet (see
//      BLOCKED), so the driver is refused everywhere and readiness runs on
//      three drivers: 7 of 17 gen4 days shift, all within 2.1 points except
//      08-14 at -7.6. THE CHANNEL IS UNTOUCHED — `skin_temp_raw` ingest,
//      `skinTempAdc`, `skinTempZ`, `skinTempCoverage`, `tempIllnessFlag`,
//      `menstrualCoverline`, `tempCircadian` all still exist and still publish.
//      What is gated is one nightly mean's fitness to be used, and the band is
//      one-sided on purpose so a fever is never trimmed.
//
// BASELINES, AND THEREFORE EVERYTHING GATED ON A Z:
//
//   5. `Baselines.update` — the engine under recovery, illness and stress.
//      Measured on real gen4 nights: resting_hr spread +11.0%, hrv spread
//      +5.6%, |z| down 11.5% and 5.6%. Every z threshold in the stack shifts
//      with it. `nightsSinceUpdate` now also increments on a hard-outlier
//      night, so fourteen consecutive rejected nights correctly read `stale`
//      instead of `trusted`.
//
//   6. SLEEP CONFIDENCE moves on 3 of 8 real gen4 nights, largest 0.440 ->
//      0.600. It scales `stageIntervals` half-widths and stamps three sleep
//      Metrics, so the stage ranges on screen widen or narrow with it.
//
// THINGS THAT COULD NEVER FIRE, AND NOW CAN:
//
//   7. `glassBoxReadiness` published an empty `drivers` list and "nothing moved
//      beyond your normal day-to-day noise" on essentially every night. Both
//      populate now. The `past_mdc` JSON key is unchanged on the wire but means
//      "outside your usual spread" (SWC), which is what the detail screen's
//      copy already said.
//
//   8. `overreachingConjunction` was structurally unable to fire.
//      `nights_elevated` can be non-zero and `both_point_same_way` true.
//
//   9. Cross-day circadian: `circadian_rhythm`, `circadian_cosinor` and
//      `circadian_coverage` go from permanently absent to populated.
//
// THINGS THAT DISAPPEAR:
//
//  10. JOURNAL INSIGHTS GET MUCH STRICTER — permutation p, Benjamini-Hochberg q
//      over the whole grid. A small journal now produces zero insight rows
//      where it produced several, and zero is the honest answer the card has to
//      be able to say. New optional `p`/`q`; thin rows come back
//      `insufficient` with `need_history:have=N,need=M`, which nothing reads
//      yet and should be surfaced.
//
//  11. `alertnessForecast` changes shape, LENGTH (the curve now ends with the
//      waking day, so it varies with sleep duration), trough window and note.
//      Any golden over that curve moves.
//
//  12. Withdrawn keys and wrong attributions: `prsa` loses `risk_tier` (no
//      readers), `segmentChangePoints` says GREEDY / Killick 2012 and doubles
//      its default penalty (no production callers), `sleepDebt` loses a
//      citation it never implemented.
//
//  13. `multivariateAnomaly`'s default gate is 1.25x-13.23x wider under 90
//      nights of baseline. Zero flags before and zero after on the real corpus,
//      so nothing on screen changes today — it removes ~4%/night of false-flag
//      exposure during a new user's first month.
//
// BLOCKED ON EDGE WIRING — INERT AT THIS VERSION, EACH ONE LINE, EACH ITS OWN
// BUMP WHEN IT LANDS:
//
//   * `onehz_pipeline.dart:296/:388` — `correctRr(d.sleepRrMs)` /
//     `correctRr(d.dayRrMs)` want `rrTsMs: d.sleepRrTsMs` / `d.dayRrTsMs`. The
//     default path is byte-identical, so nothing moves until they are passed.
//     The moment they are: the analysed span goes from 0.13-0.87 of the window
//     to 0.99-1.00, LF/HF moves on 12 of 13 nights and CROSSES 1.0 — the line
//     people read as sympathetic-vs-vagal — on three (MG 08-12 0.65 -> 1.53,
//     W5 08-11 0.72 -> 1.25, gen4 08-09 0.88 -> 1.01), VLF by up to 33x, and
//     rsaRespRate stops publishing 9.00 br/min on gen4.
//   * `onehz_pipeline.dart:329` — `hrvTime(nn, nnTimesMs: nnTimes)` wants
//     `artifactFraction: artifactFraction`, already in scope twelve lines above
//     where `hrvFreq` gets it. Worth 13.7-15.3% of confidence on the MG nights
//     and 1.8-5.1% on gen4; until then half of item 2's confidence fix is dead.
//   * Nothing measures a settled fraction, so `nightlySkinTemp` is unwired and
//     item 4 fails closed everywhere. When it lands, nightly skin temp becomes
//     the mean of the settled portion rather than of the window: +0.2 to +6.0
//     counts on real gen4 nights, and the stored `skin_temp_adc` history is
//     old-rule until a recompute regenerates it.
//
// RULINGS, unchanged and re-checked: protocol sealed, not read, not edited.
// The gen4 skin-temp channel stays. SpO2 still refuses on every day of every
// DB. `_crossDayWindow` is still 90. Water is still a reminder.
//
// STALE IN THIS FILE, not fixed here because it is another owner's diff: the
// comments at :4377, :4425, :5023 and the header block at :637-666 all still
// quote the old 0.50*HRmax flex gate that item 1 moved.
//
// v74: WEAR COVERAGE divided by the wrong thing, and a charging caveat.
//
//   1. `coverage_pct` was `wornSec / (last sample - first sample)` — the span
//      of the DATA, not the day. A band worn 9-11am and nowhere else reported
//      100%, and `day_strain` renders that number as the sentence "The band saw
//      N% of this day". The denominator is now the OBSERVABLE day: local
//      midnight → min(data edge, next local midnight), both bounds from the day
//      LABEL so the two DST days are 23 h/25 h rather than a hardcoded 86400.
//      A day still in progress divides by the part of it that has elapsed, so a
//      fully-worn morning still reads 100% instead of "60% missing" for hours
//      that have not happened. Every finalized day re-derives onto a LOWER
//      number wherever the band came off before the last record of the day —
//      on a partly-worn day this is the whole point, and it is the first time
//      that sentence has been true. Nothing else consumed the field: three
//      screens read it (day_strain, investigate, health_screen) and all three
//      already handle null.
//   2. `wear.segments` followed the same span, so the hole between midnight and
//      the first record was invisible — which would now contradict the
//      percentage beside it. Leading and trailing off-segments are emitted, and
//      `sum(on)/observable == coverage_pct` exactly. `longest_off_min` can grow
//      on a day that started late; that is the measurement, not a regression.
//   3. Charging INSIDE the scored sleep window is flagged (`sleep_charging`),
//      after being scored, staged and fed into baselines unremarked on 2 of 9
//      real nights. A battery-pack swap is not a wrist-off event — the strap
//      stays on the wrist and keeps logging, so no wear signal can see it. NO
//      confidence penalty: see `sleepChargingBlock` for the mechanism argument. The
//      charging/wrist-off span read also widened back to sleep ONSET, which is
//      before local midnight on any normal night, so a pre-bed top-up that
//      opened and closed before the day's first record is no longer missed.
//   4. Comment-only: the daytime-stress refusal at `_daytimeHrv` claimed gen5's
//      `signalQualityLogVariance` is "dropped before the DB". Since schema 43
//      it is written to `decoded_onehz.signal_quality_logvar`. Still unread, and
//      deliberately so — it is gen5/MG-only, so gating on it makes the same
//      night answer differently on two straps. The refusal's construct argument
//      is untouched and is the one that carries it.
// v75 — THE ISSUE AUDIT. Every issue and discussion ever filed was re-checked
// against the shipped tree; these are the ones that were still true. Four
// numbers move, and each moved because it was wrong, not because it was tuned:
//   1. READINESS carries its fourth driver. `tempInput` refused on every night
//      ever shipped, because `settledFraction` was never passed from this side
//      — the driver was documented, weighted 0.10, and unreachable. The other
//      three renormalised over 0.90 and quietly absorbed it. Nights the strap
//      cannot vouch for (device_family NULL, pre-schema-41, imports, gen5) are
//      refused BY NAME now instead of silently.
//   2. READINESS BANDS are the score's own quantiles. The composite is a
//      logistic with no scale parameter, so its centre is 50 — and 50 was
//      labelled "Take it easy". Half of every user's nights read as a warning
//      by construction, and "Good to go" needed every input ~1.4 SD above
//      personal median at once. The score did not change; the verdict did.
//   3. PEAK HR stopped contradicting itself. The workout producers smoothed
//      through hr_max.dart, the day peak still did reduce(math.max) over raw
//      1 Hz — so the strain card and the timeline printed different numbers off
//      the same beats (#127, closed once already). Manual saves and the
//      below-coverage reconcile fed it unsmoothed too.
//   4. CALORIES and STRAIN follow the analytics gates above, and both abstain
//      rather than guess: a day with no resting HR now has no calorie figure
//      instead of billing every waking minute as active.
// Also here, changing nothing derived: a night never re-stages shorter than the
// one already banked (#242 — the guard only fired on a FAILED pass and never
// compared tst_sec, which is why a fixed night came back wrong a few syncs
// later), and absent accel stays absent instead of coalescing to zero.
// v76 — IMPORTED DAYS WERE SETTING THE BASELINE THEY ARE SUPPOSED TO STAY OUT
// OF. The rule that a vendor export never feeds a personal baseline was enforced
// on the WRITE path only — three call sites check `isMeasuredDay`, while
// `_BaselineHistoryCache.load()` read `metric_series` with no source filter at
// all. Both importers write real series rows through `putDayResult`, so four of
// the eight baselines (`rhr`, `rmssd`, `readiness`, `resp_rate`) were being set
// partly by somebody else's algorithm. The other four escaped by accident, not
// design — the importers happen to write `skin_temp_z` rather than
// `skin_temp_adc`.
//
// NOOP is NOT foreign, which is the part worth remembering: `NoopIngest` holds a
// DerivationEngine and feeds it reconstructed 1 Hz substrate, so those days are
// our own maths and are stamped `source: 'band'`. Only `whoop_export` and
// `cloud_v2` are somebody else's.
//
// `source` is NULL for every day written before schema 43 and the backfill
// deliberately never fills it, so filtering on `source = 'band'` would have
// deleted genuine early history — a pollution bug traded for a data-loss one.
// It is decidable anyway: both importers put `imported: true` in the day
// bundle, which is what the write path has always tested. `importedDates()` is
// the union of both eras and the seam everything else reads through.
//
// Readiness, the illness CUSUM, and the training-zone and live-strain RHR
// anchors all move for anyone with an import in range. For a user who never
// imported this is a strict no-op: the set is empty and every read is unchanged.
// Days already finalized keep the score they were derived with — raw is pruned,
// so no bump can heal them.
// v77 — WALKING FINALLY PRICES INTO ACTIVE ENERGY (issue: "Walking calories
// are not counted"). MOT-02's HR-flex gate deliberately bills nothing below
// the ACSM moderate floor — right for HR (Keytel has no fitted data there),
// but it left a one-hour walk at 95 bpm adding ZERO active kcal while its
// steps counted fine. MT-05 established the 1 Hz accel cannot fill that gap;
// measured CADENCE can. `Calories.dailyEnergy` (analytics, CADENCE-Adults:
// 100/110/120/130 spm ↔ 3/4/5/6 METs) now prices sub-gate minutes whose
// measured cadence clears the study's own moderate floor, at (MET−1)
// basal-minutes of surplus. Edge feeds it the day's resolved `live_coverage`
// spans through ONE mapping (`cadenceSpmForMinutes`) from BOTH energy passes
// — the coordinator's canonical `wakeDayEnergy` and the pipeline's early-read
// mirror — so the two bill a walk identically. A minute the HR gate accepts
// still bills by HR alone (never both), an unmeasured minute stays basal, and
// a day with no pedometer coverage is byte-identical to v76. The TDEE block
// discloses the term (`live_coverage_pedometer` in inputs_used + the walking
// kcal in the note) only on days it actually priced something. Landed on
// main via edge#283/analytics#52 before this branch's own v78/v79 below;
// nothing here changes it.
//
// v78 — BAND-AGNOSTIC GROUPS A AND C (renumbered from this branch's own v77
// during the merge with #283 above — main had already claimed 77 for the
// walking term by the time this landed, and two different output changes
// cannot share one kAlgoVersion). The 1 Hz assumption comes out of the
// metrics that were counting array positions and calling them seconds, and four
// gen4 defects found on the way out. Eight entries move a published number:
//   1. A1 — BEAT TIMES REACH THE READ PATH. `decoded_rr.beat_ts_ms` (the
//      record's own sub-second anchor) was written and never SELECTed, so every
//      beat sat on a whole-second staircase and no dropout under 1 s was
//      visible. LF/HF and `span_sec` move with the re-anchored axis.
//
//      MAGNITUDE, CORRECTED 2026-08-23 against the owner's own gen5 export.
//      The +0.031% first recorded here was a LOWER BOUND — it came from a
//      measurement that forced `tsSubsec = 0`, isolating the staircase→chain
//      term and none of the real sub-second effect. On 2026-08-22: RMSSD
//      78.571 → 73.198 (−6.84%), pNN50 −0.56%, SDNN −1.36%, and n_beats
//      31177 → 30948 (−0.73%). 2026-08-23 moved the other way (+0.02%), so it
//      is per-night, not a constant shift.
//
//      SDNN and the beat COUNT both move, which the original note said they
//      would not. Not a defect: `beat_ts_ms` anchors a record's LAST beat and
//      walks backwards through the durations, so a 4-beat record's first beat
//      lands ~1444 ms BEFORE its own `rec_ts` (measured, and it scales one RR
//      per beat exactly as that model predicts). `_beatTimes`' dropout test is
//      `(rrTsMs[i] - rrTsMs[i-1]) - rrMs[i] > 1000`; on the staircase two beats
//      inside one record differed by 0 ms so it could NEVER fire. Sub-second
//      dropouts were structurally invisible. They fire now, the re-anchor set
//      changes, and `hrv_time`'s contiguous-pair mask changes with it — the
//      interval VALUES are untouched.
//
//      0.41% of beats (624/151,595, worst −1490 ms) step backwards where two
//      records overlap. Handled, not a hazard: `cur = (dropout && anchored >
//      cur) ? anchored : cur + rrMs[i]` never takes a backwards jump. `rr_ts_ms`
//      measured 0.00% non-monotonic only because a whole-second staircase is
//      trivially so — it hid the overlap rather than preventing it.
//
//      UNVALIDATED IN MAGNITUDE. Nothing available says whether 73.198 or
//      78.571 is closer to truth: the band's `hr` comes from the same beat
//      detector as `rr_ms`, so it is not independent evidence. That is the
//      simultaneous-H10 experiment, and this is its second reason to happen.
//   2. A2 — ACCEL VALIDITY SURVIVES SEGMENTATION. `AccelSample.valid` was
//      dropped converting to the segmenter's own type, so a night the strap
//      never vouched for was staged as if it had. Measured: 8 h of
//      `valid:false` published `TST 28619s, efficiency 100.0%`; it is absent
//      now.
//   3. A3 — BEATS WITH NO FRAME ARE KEPT. RR was looked up only inside the
//      frames loop, so a beat whose second has no `decoded_onehz` row was
//      discarded — and gen4's hr-only historical R10-lite produces exactly
//      those. The 1 Hz substrate is the UNION of frame and beat seconds now.
//   4. A4 — READINESS NEEDS 14 NIGHTS, not 3. A 3-night baseline is three
//      numbers: its MAD is routinely one quantum wide or zero, which is how a
//      degenerate z reached the logistic and the ring flashed a rail. Sub-
//      quantum spreads are refused outright rather than z-scored.
//   5. C1 — THE 30-MINUTE TROUGH IS 30 MINUTES. `nocturnalRhr` walks a wall
//      clock (`onehz_pipeline.dart`, `tsSec: sleepTs`) instead of counting 1800
//      positions. At a perfectly dense 1 Hz the two coincide; on real nights
//      they do not, because real nights have holes. Measured over this owner's
//      export: 2026-08-13 and 2026-08-14 are bit-identical (1 and 243 missing
//      seconds), 2026-08-12 moves 62.952 → 62.857 bpm (506 missing seconds of
//      25,262 — the positional window was averaging over ~30.5 min of clock and
//      missing the real trough). The wall-clock answer is the correct one, and
//      the same edit is what lets the metric exist at all at 60 s and 300 s,
//      where it previously abstained. It feeds readiness's 0.30-weight driver.
//   6. C9 — no metric credits a sample whose cadence cannot be measured. One
//      `sampleCadenceSeconds` with an ABSTENTION replaces three median-interval
//      helpers with numeric fallbacks; a band slower than 300 s used to have
//      every reading credited as one second (~300x zone undercount) and now has
//      no zone figure at all.
//   7. C13 — an unstamped substrate carrying a step counter reports
//      `band_measured: null`. Without a device stamp there is no modulus to
//      unwrap it with, and a guessed one publishes a step count at tier HIGH.
//   8. THE SAME TREATMENT FOR R-R AND FOR GRAVITY, which the list above missed
//      on the way past and which move published numbers exactly as items 1-7
//      do. `kMinPlausibleHr`/`kMaxPlausibleHr` had a sibling added either side
//      of it in `substrate.dart` and both are new here:
//        * `kMinPlausibleRrMs..kMaxPlausibleRrMs` (250..2400). Only `rr <= 0`
//          was dropped before, so a corrupt-but-CRC-valid interval reached
//          RMSSD, pNNx and every frequency-domain read. It drops the BEAT, not
//          the record — the surviving beats keep the placement `beatTimesMs`
//          already gave them.
//        * `kMaxSustainedAccelG` (4.0). `accelPresentAt` rejected only an exact
//          `(0,0,0)` fill; a second-long mean above 4 g is not a wrist either,
//          and it is now absent rather than present. That reaches every accel
//          consumer — van Hees, ENMO, movement minutes, the sleep segmenter —
//          because absent accel is NOT stillness.
//      Both refuse rather than clamp, for the reason `plausibleHrOrNull` does.
// v79 — REVIEW PASS ON v78 (renumbered along with it, see v78's note above).
// One edge fix and four analytics fixes, all in the same "a rejected reading
// must not still move a kept one" family v78 was itself about.
//   1. `beatTimesMs` (`substrate.dart`) let an interval `plausibleRrOrNull`
//      would go on to REJECT (positive but outside 250..2400 ms) still walk
//      every EARLIER beat in the record back by it, before the caller ever
//      saw the rejection. The interval that placed beat i-1 now has to pass
//      the same plausibility test placing beat i's own reading already does
//      — an implausible one breaks the chain (null, same as non-positive)
//      instead of silently displacing a beat that is kept.
//   2. `nocturnalRhr` (analytics) could reach a window with zero on-skin
//      samples and land `sum / count` as NaN, which then LATCHES as the
//      night's best trough (`m < best` is false for a NaN on either side) —
//      a present metric with a NaN value. Only reachable with
//      `minCoverage: 0`, which no call site in this repo passes; the fix is
//      defensive, no WHOOP output moves.
//   3. `_rescaleCounts` (analytics sleep stager) multiplied an
//      already-cadence-invariant gravity-delta sum by the cadence a second
//      time — the sum is already `epochSec * rate` independent of sample
//      count, so the extra factor inflated a slower-than-1Hz band's
//      Cole-Kripke score up to 5x. `cadenceSec == 1` at 1 Hz makes the factor
//      a no-op, so no WHOOP output moves.
//   4. `cardio_stager`'s epoch grid could silently drift from its own
//      reported `epochSec` whenever the measured cadence did not divide it
//      evenly — it abstains on that mismatch now rather than publish a grid
//      whose real spacing does not match its own label. WHOOP's 1 Hz cadence
//      always divides the 30 s epoch evenly, so no WHOOP output moves.
//   5. Readiness's sub-quantum-dispersion guard (analytics, following A4
//      above) only ran when `robustZ` came back null, missing a baseline
//      with nonzero MAD but still-quantized SD (whole-bpm RHR alternating
//      58/59: MAD 0.5, SD ~0.52, both below the 1-bpm quantum). Runs for
//      every quantized input now. THIS ONE CAN MOVE A WHOOP READINESS SCORE
//      — a baseline that happens to sit in that MAD-nonzero/SD-sub-quantum
//      gap now refuses by name instead of contributing a z-score built on
//      quantization noise.
// Days already finalized keep the score they were derived with — raw prunes at
// `rawRetentionDays`, so no bump can heal them.
//
// v80 — irregular-rhythm 24/7 SCREEN false-positive fix. `irregularBeatScreen`
// (analytics) computed one Poincaré SD1/SD2 + pNN70 ratio blended across an
// entire calendar day (sleep + rest + exercise + posture changes). Real user
// data showed EVERY sampled day sat at or over both thresholds (sd1/sd2
// 0.63-0.81 vs 0.70 cutoff; pnn70 27-56% vs 30% cutoff) — the "medical"
// notification was firing almost daily, because ordinary daily physiological
// variability alone clears these thresholds when blended into one number; the
// thresholds were never validated for a 24h aggregate (traced to an
// uncalibrated commit, PR #12). Fix: the screen now also requires the same
// two conditions hold independently in a real fraction (default 50%) of
// short (5-min) mostly-stationary windows across the day — i.e. sustained,
// not just present once in the blend. Wired at both call sites
// (`onehz_pipeline.dart`'s day-span AND sleep-only screens) via the new
// `nnTimesMs` param. THIS CAN MOVE `irregular_rhythm_flag` from 1→0 on days
// that were false-flagging; it cannot move it 0→1 (strictly stricter).
// PIN GATE (invariant #5): do not release with a pubspec pin that predates
// the analytics commit landing `_sustainedAcrossWindows` in
// irregular_rhythm.dart, or recomputing v80 against a sibling without it
// would silently keep firing the false positive.
//
// PIN GATE (invariant #5): v77 above cites the analytics walking term
// (OpenStrap/analytics#52). Do not release with a pubspec pin that predates
// that merge — recomputing v77+ against a sibling that cannot price walking
// would burn the version on nothing.
//
// v81 — ACTIVE ENERGY WORKOUT-GAP CREDIT. `applyDayActivity`'s calorie figure
// is built entirely from `daySub.hr` (the day's own continuous 1 Hz trace)
// and never read `sessions` at all — so a workout that scored its own
// calories through the SEPARATE session pipeline (`computeManualSessionStats`
// / the live-tick accumulator) contributed nothing to Active Energy whenever
// the band lost PPG contact for its whole window, which is common for a
// wrist-gripping or arm-swinging session (lifting, a brisk walk) next to a
// low-motion one (Pilates) that keeps contact. `applyDayActivity` now takes
// this day's `sessions` rows and credits a DONE, non-private session's own
// `calories` into the day total ONLY when `daySub` has ZERO real HR samples
// across that session's whole window — never a partial one, so a window the
// trace already priced is never double-billed. THIS CAN RAISE `calories` /
// `calories_total` for a day with a workout the day trace fully missed;
// every other day is unaffected.
// v82 — THE ZONE CEILING IS `max(observed, age estimate)`.
// `trainingZones` (compute/hr_max.dart) preferred `observedCeilingBpm` whenever
// one existed, in either direction. But that number is one-sided evidence:
// holding 195 proves the ceiling is at least 195, while holding 166 cannot tell
// "never went maximal" from "maxes at 166" — and on a wrist the first is far
// commoner. So a 25-year-old whose hardest HELD effort was 166 was banded at
// Z5 = 0.9·166 ≈ 149 bpm and banked 13 of the 16 minutes of a steady run in
// "Max effort". On the session-detail path the ceiling is even set by the
// session being graded — `_zoneAnchors` takes the all-time max including today
// (the day pipeline and the live tick do NOT: `observedHrCeilingBpm` is
// strictly-before, and `LiveWorkoutState.zoneSet` is pinned at start).
//
// The observed ceiling now anchors zones only when it REACHES the age line,
// which is the only direction in which it bounds anything. Below it, zones stay
// on `208 − 0.7·age`, LABELLED as the estimate. There is deliberately no
// tolerance band: a switch at `estimate − k` would move every edge k bpm on a
// 0.1 bpm change in a ceiling that creeps up over months, while `max` is
// continuous. `observed`/`karvonen` therefore now mean "this user beat the
// population line", which is a narrower and truer claim than before.
//
// WHAT ACTUALLY MOVES, for affected users only — narrower than it first looks,
// and the two exceptions are both worth knowing:
//
//   * `zone_timeline` and `zone_source` move: both come off the pure pipeline's
//     `trainingZones` set (onehz_pipeline.dart:630).
//   * The day's `zones` DO NOT, because they never sat on the observed ceiling
//     in the first place. The second derivation half recomputes them from
//     `estimatedMaxHr` alone (`_wakeZoneMinutes` at :4662, `zonesFromMaxHr` at
//     :4680) and `bundle['zones'] = wake['zones']` at :4920 overwrites the
//     pipeline's. So the day BARS have always been Tanaka-binned while the
//     footnote beside them read `zone_source`. That is a separate, pre-existing
//     one-source-per-concern break (§3.8) and it is NOT fixed here; fixing it
//     means threading the anchors through `_DayBlocksInput` across the isolate
//     boundary, which moves `zones` for every user and is its own change.
//   * Sessions rebin only where they still can. `getWorkout` recomputes
//     `zone_bands` on every open, from the substrate or the frozen trace, so
//     the DETAIL card is always current. The persisted `zone_min` behind the
//     bars is rewritten by `rescoreRecentSessions(sinceDays: 3)` and by the
//     rescore on open — but a session whose raw aged out past
//     `rawRetentionDays` keeps the split it was scored with. Old cards are not
//     healed by this bump, and no bump can heal them.
//
// TS-05's 28-day distribution disappears for anyone it was drawn for off a
// below-line ceiling, which is that gate working: `zonesAreMeasured` was never
// true of bands whose 100 % nobody reached. Strain, TRIMP and calories DO NOT
// MOVE — they anchor on `estimatedMaxHr`, never on the observed ceiling.
//
// `hr_ceiling_bpm` itself is untouched: the ceiling and its date are still
// measured, still stored and still served, so the zones screen keeps saying
// "highest we have seen: 166 on 3 Aug". It just no longer becomes everyone's
// 100 %. No sibling pin moves — this is entirely an edge-side anchor choice.
//
// RENUMBERED ON THE MERGE, 81 → 82. Both sides of this merge bumped to 81:
// main for the active-energy workout-gap credit above, this branch for the
// zone anchor. Two different derivations cannot share one number — that is
// the whole contract of this constant, and main's 81 is the one already on
// main, so it keeps it. Nothing about the zone change itself moved.
//
// 82 → 83 (edge#305): a re-derive at the retention-cutoff edge could produce
// null rhr/rmssd/readiness for a day whose sleep-window substrate had aged
// out while daytime HR survived, and — because `metric_series` is unversioned
// — silently clobber a good historical baseline point, collapsing the
// readiness baseline out from under later nights. That re-derive is now
// declined (see the guard in `_derivePreparedDay` right after `producedNothing`)
// so the older, complete row keeps being served. Also: the readiness z-cap
// abstention now populates `readiness_absent_diag` with its own
// `unstable_baseline:` reason instead of leaving it null (onehz_pipeline.dart).
//
// v83's guard was `hasSleepWindow && sleepSubEmpty && nightScalarsNull`
// (:4204) — #305's own writeup named this exact shape ("a sleep-window
// boundary check") as insufficient, with a counterexample: a day whose stager
// found NO window at all (`hasSleepWindow` false) still hit the original
// clobber, unprotected. The v83 fix also declined by early `return` rather
// than writing a protected row state, which is the OTHER approach #305 names
// and rejects ("wedges the pruner... retried every pass forever") —
// mitigated only by the pre-existing generic `_maxRawHoldDays` bound (14
// days), not by anything added for #305. v83 did ship #305's third proposed
// fix in full (the dedicated `unstable_baseline:` diagnostic).
//
// 83 → 84: repins both siblings to their main #-audit merges. protocol
// 6664854 -> 471034c (#42, live-decode-path fixes only — no persisted
// decoder moves, see the protocol pin comment). analytics 187e026 -> 1fa8144
// (#59): `sessionHrCeiling`'s corroboration window no longer lets a single
// un-averaged sample count as sustained motion (was reachable at the very
// first trailing-window iteration), and `irregularBeatScreen`'s
// sustained-window check no longer diffs across a beat that artifact
// rejection removed as if it were adjacent. Both feed stored scalars
// (`hr_ceiling_bpm` via `sessionHrCeiling` at :7662; the 24 h and sleep
// irregular-rhythm screens via `irregularBeatScreen` in onehz_pipeline.dart),
// so this bump is real, not a repin-only formality.
//
// 84 → 85 (edge#305, closing the gap left by v83): `nightSubstrateRegressed`
// no longer requires THIS pass to have found a sleep window (:4232). The
// counterexample v83 missed — a re-stage whose RR/HR substrate aged out and
// came back `NO_SLEEP_DETECTED` instead of a truncated window — is now
// declined the same way as the truncated-window case. Safety against
// clobbering a genuinely-honest "no sleep that night" derive still comes from
// the caller's existingHadNight check, not from this shape test: a day that
// never had real sleep never had an existing result with real night scalars
// to protect. #305 is now fully closed.
//
// 85 → 86 (analytics#40, closing edge#204's workaround): `_attachNaps`'s
// midnight dedup used to guess a bout was already-counted from
// `nap.startSec == 0`, which only ever matched the FIRST bout of the day's
// window — a fragment chained onto it by a brief arousal (`napChainGapSec`)
// has `startSec > 0` but is just as edge-anchored, and slipped through
// uncounted, double-crediting its minutes to both days. Analytics now
// propagates a real `NapWindow.startsAtRecordEdge` flag through the whole
// chain (nap.dart); `_attachNaps` tests that flag directly instead of
// re-deriving it from the index. Real output change (nap minutes / sleep
// need on days with a midnight-arousal-split nap), so the bump is real.
//
// 86 → 87 (M5, edge-only — no sibling repin): the multi-device coverage
// resolver lands. Three real output changes, all gated on more than one
// device actually having contributed to a day (a single-device install's
// `day_result.payload_json` is byte-identical — see coverage_resolver.dart
// §2 and test/multidevice_coverage_derive_test.dart's identity-case
// assertion):
//   1. THE SUBSTRATE ROW FILTER. `_loadSubstrateRange`'s page loop now
//      admits a `decoded_onehz`/`decoded_rr` row only when its `device_id`
//      matches the resolved span owner for its second, once more than one
//      device has real coverage. Before this, two devices' rows for the
//      same second both entered the substrate and the union/dedup logic in
//      `addDecodedPage` kept whichever page happened to arrive first —
//      order-dependent, not owner-decided.
//   2. PER-OWNER wristOff/charging MASKING. A window owned by device A is
//      masked by device A's own off-body/charging events only; before this,
//      one unfiltered query over the whole nap/sleep window meant band B on
//      the charger could exclude band A's real worn night.
//   3. `series.coverage` is written into the bundle (omitted entirely, not
//      `{}`, on any day with one contributor) — the per-signal span
//      attribution a future device-aware UI reads (M6).
// Do NOT read this as citing an analytics change: the baseline-dispersion-
// below-quantum guard (readiness_composite.dart) some earlier draft of this
// bump would have named is ALREADY IN the pinned SHA below — citing it here
// would repeat the v43 mistake (a changelog naming a change the pin already
// had) in exactly the shape that kept "readiness —" live for three releases.
// kAnalyticsPin/kProtocolPin are UNCHANGED: M5 touches no analytics or
// protocol code.
// v88 — THE BEAT AXIS IS HELD NON-DECREASING (`monotonizeBeatAxis`,
// substrate.dart). `beat_ts_ms` is a modelled beat position walked backwards
// from the record's sub-second anchor, so two records whose anchors sit closer
// than one beat place N+1's first beat before N's last. Measured on a live
// install: 94 inversions across 39,066 beats in a single day.
//
// Analytics binary-searches that axis and asserts it ascends. The assert is
// compiled out in RELEASE — so shipped builds did not throw, they mis-selected
// each 300 s window's beats, and every affected day was banked at v87 from a
// window gather that had silently skipped or duplicated beats. Those results
// cannot be told apart from good ones after the fact, which is exactly what a
// version bump is for: the days re-derive instead of being served from cache
// (`finalizedDayIds` / `sleepSessionCandidate` both key on kAlgoVersion).
//
// Real output change on affected days — window membership moves by up to the
// inversion depth (672 ms measured) — so the bump is real. Interval VALUES and
// their order are untouched by the repair; only the modelled clock moves.
// kAnalyticsPin/kProtocolPin are UNCHANGED: the repair is entirely edge-side.
//
// 88 → 89 (movement-floor DST fix): `daysSinceFrozen` (movement_floor_policy.dart)
// used to run `.difference().inDays` on the parsed LOCAL `DateTime`s directly.
// A span crossing a spring-forward transition loses that day's missing hour,
// so a real 10-day gap floored to 9 — the same trap `dayLabelBefore` above is
// built to avoid, just missed here. Now both dates are normalized to UTC
// midnight before diffing. Changes the movement-floor staleness/re-freeze
// decision (and therefore `active_min`) for any day whose gap from the
// frozen-on date spans a DST transition. Real output change, so the bump is
// real. kAnalyticsPin/kProtocolPin are UNCHANGED: edge-only fix.
//
// 89 → 90 (skin_temp_z quantum guard): onehz_pipeline.dart's `skinTempZ` was
// gated only on `sd > 0` against the raw-ADC baseline history, with no floor
// for the ADC channel's own quantization step. analytics already guards this
// exact channel (`tempInput(..., quantum: 1)` in readiness_composite.dart),
// refusing when the baseline SD sits below 1 ADC count even though a nonzero
// SD passed the naive check. `skinTempZ` now requires `sd >= 1` too, so a
// baseline oscillating between two adjacent ADC counts abstains instead of
// reporting an inflated z. Feeds `tempIllnessFlag`/`multivariateAnomaly` and
// the raw health_screen display value (readiness's own temp driver already
// went through the guarded `tempInput` path and is unaffected). Real output
// change on the affected sub-quantum-dispersion nights, so the bump is real.
// kAnalyticsPin/kProtocolPin are UNCHANGED: edge-only fix.
//
// 91 → 92 (baevskyStressIndex is now gap-aware): passes `nnTimesMs` at the
// one call site (onehz_pipeline.dart) so a charging/off-wrist hole inside a
// sleep window segments the 256-beat sliding window instead of one window
// straddling the gap and reading the pre/post-gap RR jump as MxDMn — the
// same bug class `cvhrApneaScreen` already had a fix for. Real output change
// for any night that had an internal gap. kAnalyticsPin bumped alongside
// this (analytics PR #70).
//
// 90 → 91 (`_resolveOwnership` drops newly-paired devices): once a signal's
// `signal_priority` had ANY stored row, a device that started declaring that
// signal afterward (paired later, no stored row) was never added to the
// candidate list `resolveOwnership` reads — its real `device_coverage` was
// silently excluded from ownership resolution forever. Now any coverage-only
// device is unioned in below the stored ranking (sorted, in-memory only,
// never persisted — same property as the empty-priority fallback). Real
// output change for any user who customized priority for a signal and then
// paired another device that also declares it. kAnalyticsPin/kProtocolPin
// UNCHANGED: edge-only fix.
//
// 92 → 93 (HRV frequency-domain Welch gap guard, analytics PR #72): the
// Welch segmenter in hrv_freq.dart only rejected a segment by beat count,
// never by time-completeness, so a mid-window gap (BLE reconnect, off-wrist
// moment) could still publish a bogus LF/HF/VLF/ULF/lf_hf/nu_lf/nu_hf/total
// reading at Tier.high. Now gated on both an endpoint-span check and a
// largest-single-gap check. Real output change for any night with an
// internal HRV-frequency-window gap. kAnalyticsPin bumped alongside this.
// Verified: `git show 82857106e41c346b4edf9ad617829a5ddd1cc5c1:lib/src/onehz/clinical/hrv_freq.dart |
//   grep -n 'segSec \* 0.8\|segSec \* 0.2'`
//
// 93 → 94 (`overreachingConjunction` rhr quantum guard, analytics PR #73):
// an alternating whole-bpm rhr baseline (58/59) has a small nonzero MAD that
// is unresolvable rounding noise, not real dispersion — the guard
// `dispersionBelowQuantum` already applies on this same rhr channel in
// illness_cusum/readiness_composite/event_detection. Without it, a 1bpm rise
// could clear the gate and fire the "both facts point the same way" card on
// nothing. kAnalyticsPin repinned to analytics PR #73's merged main SHA.
//
// 94 → 95 (`glassBoxReadiness` rhr/temp quantum guard, analytics PR #75):
// same gap as #73, but on the stored "readiness_glassbox" narrative/drivers
// key crossday_pipeline still writes — glassBoxReadiness never gated its
// 0.5*scale rhr/temp standardization with dispersionBelowQuantum, so a
// quantized baseline (e.g. alternating 58/59 bpm) could get named a driver
// off rounding noise. edge's `_glassInput` calls now pass `quantum: 1` on
// both channels. kAnalyticsPin repinned to analytics PR #75's merged main
// SHA. This changes the stored drivers list for real users, so it gets a
// version bump despite being narrative-only, not a headline-score change.
// 95 → 96 (`_resolveOwnership`/substrate splice, accel1Hz/ppgRedIr/
// skinTempRaw priority): `signal_priority` and the device-priority screen are
// generic over every InputSignal a paired device declares, but the substrate
// loader admitted a whole `decoded_onehz` row (accel + ppg + skin-temp
// bundled with hr in one row) purely on the hr1Hz ownership winner for that
// second — a user's explicit accel1Hz/ppgRedIr/skinTempRaw priority order had
// no effect at all. `_resolveOwnership` now resolves those three signals too,
// and a contended second splices each field group in from its OWN owner's row
// when that device has one, instead of following hr1Hz. No output change for
// any single-device install or any pairing where those three signals are not
// actually contended (`group.length < 2` short-circuits to the unchanged row).
// kAnalyticsPin/kProtocolPin UNCHANGED: edge-only fix.
// 96 → 97 (temp_circadian zero-variance guard, analytics main @ 0441ef9):
// `_nonparam` divided by `varTot/diffN` with no zero-variance guard, so a
// flat or heavily-quantized skin-temp window reported
// interdailyStability=0.0 / intradailyVariability=0.0 as measured instead of
// withheld — a fabricated-metric bug on `circadian_lifestyle`'s stored
// output. kAnalyticsPin repinned to analytics main's tip (one commit past
// PR #75's merge SHA).
// 97 → 98 (day zone bars on ONE set, edge#333): the second half recomputed
// the day's `zones` off `estimatedMaxHr` alone and overwrote the pipeline's,
// while `zone_timeline`/`zone_source`/`zone_max_hr` stayed on the pipeline's
// `trainingZones` set. Anyone whose observed ceiling reached the age line got
// age-estimate bars under a footnote naming the measured ceiling. The
// recompute is gone; `zones` is the pipeline's, binned off the same per-minute
// wake series and set as the timeline. Moves `zones` for those users, and
// marginally for everyone (per-minute means instead of raw 1 Hz). The bars
// also gate on the set, not the age estimate, so a manual or observed set with
// no age gets bars instead of "add your age". Edge-only.
// 98 → 99 (crossday sleep performance + SRI, edge#493): performance scored an
// older night's TST when last night had none; SRI paired non-adjacent nights
// across a missing day. Edge-only.
// 99 → 100 (SRI, edge#494): 'unobserved' minutes no longer count as asleep,
// and a gap of any length pads one grid. Edge-only.
// 100 → 101 (crossday, edge#501): imported days' vendor scores are masked out
// of the rollup, and today's night counts as settled once the data edge is
// past its wake, so illness/anomaly alerts can fire the same day. Edge-only.
// 101 → 102 (gen5 step counter calibration, edge#474): the strap_counter
// total is scaled by a per-(family, wearing) factor learned against
// phone-only days (step_calibration.dart; factor 1.0 until 3 admissible days
// exist), the steps bundle gains `counter_wearing` / `counter_calibration` /
// `counter_coverage`, and strap_counter confidence is 0.9..0.98 by evidence.
// `band_measured` stays the raw ticks. gen4 has no counter. Edge-only.
// 102 → 103 (band-state night END, gen5/MG): an AUTO night now ENDS at the
// band's own last SLEEP second when the band's continuously observed tail
// after it is ≥ 10 min awake (UP/WAKE, no re-settling) — the lie-in is no
// longer counted as sleep, so in-bed/TST/efficiency and the wake time move
// earlier on those mornings (`sleep.band_offset_trim_sec` records the seconds
// removed). Naps cannot reclaim that tail: the nap main-sleep exclusion runs
// to the UNTRIMMED end (`_DayBlocksInput.napExcludeEndSec`). A band-corrected
// night replaces a banked longer one with the same onset, bounded to the
// corroborated tail (`isRicherSleep`). The morning readiness pin, which fires
// at `sleepOffsetSec + 1 h`, now freezes earlier on those mornings. UNCHANGED:
// onset, stages, which day owns the night (decided on the untrimmed end),
// gen4 (no band envelope), manual/confirmed overrides and the HR-led
// fallback. Analytics change: OpenStrap/analytics PR #80; kAnalyticsPin
// repinned to analytics main @ 4fc2b12, which also carries #81-#85.
// 103 → 104: detected naps require review; only accepted naps receive sleep credit.
// Detector methods and sibling pins are unchanged.
// 104 → 105 (gen5 on-chip step counter spans, issue #475): a strap_counter
// day also stores hourly `steps.spans` off the counter's per-record times,
// scaled to the calibrated `value`, so the day screen can place them. Edge-only.
// 105 → 106 (sweep batch, edge#506 #512): manual HR zones reach the day
// derive (Profile.toMap dropped `hr_zone_bounds`, so zone timeline/zone_source
// banded on the automatic set); the habitual-midsleep prior reads the bare
// `SleepWindow.toJson()` every writer stores (it never had history and every
// night anchored on the 03:30 cold start); tonight's sleep begun before
// midnight leaves the waking series behind strain/TRIMP/zones/calories,
// daytime HRV and the HR dip, and is no longer also booked as this day's nap
// (`PreparedDerivationDay.tonightSleepOnsetSec`); a saved session's HRR
// abstains when recording resumed more than 30 s after its end. Edge-only.
// 106 → 107: analytics main @ c0effea, #86 rmssd gate refuses noise windows, so the stored rmssd/hrv can go null or move.
// 107 → 108: a ring's own hypnogram stages the main sleep (`vendor_staged`, above auto, below the user's override) when it passes the plausibility gate. Edge-only.
// 108 → 109: analytics main @ 27b0ba4, #87: at low resting hr a breathing line that stays steady in Hz across the night lets rmssd publish (floor confidence) where the jitter gate refused it.
// 109 → 110: analytics main @ b7d5819, #78 #88-#91. Sleep detection no longer bridges unobserved recording gaps; bridges capped at 90 min. rmssd is one nightly estimator, the mean of the sleep session's 5-min windows, absent when the RR stream banks more beat-time than elapsed or no window has 20 clean differences; the RSA respiratory rate survives sensor gaps; strain (and the new trimp_net) is priced against the user's own quiet-waking level (quiet_hrr, median of 28 prior days, abstains under 3). Days derived before 110 keep their stored values.
// 110 → 111 (#315): new scalar `sdnn_window`, the mean of 5-min-window SDNNs over the sleep NN (windows under 21 beats left out); the Apple Health HRV SDNN sample now carries it instead of the drift-inflated whole-night `sdnn`, which is unchanged. Edge-only.
// (no bump) The multi-device wearable paths (`compute/inputs/`, the partial readiness composite, wearable worn-minutes and skin-temp cadence, ring nights) only run for a wearable whose developer flag is on and which is the active wearable; flags default off and a flag-off device contributes nothing. WHOOP output is unchanged, pinned by test/whoop_freeze_golden_test.dart against goldens generated from main.
// 111 → 112 (recovery calibration): analytics main @ 77fe373 (#95). Readiness merges HRV and RHR into one autonomic input (mean of their oriented z's, weight 0.70) and maps the composite z through the user's own spread once 14 prior nights exist: score = logistic(0.65·(z − ĉ)/σ̂), σ̂ = MAD×1.4826 of the trailing `readiness_z` series floored at 0.3, ĉ = its median capped to ±0.5 (re-centring; calibrating before 14 nights). The per-day composite z is stored as `readiness_z`; `readiness_calibration_backfill.dart` rebuilds it from stored drivers and re-scores days whose raw is pruned. readiness_lnrmssd's z/SWC/band use the prior window's median + MAD.
// 112 → 113 (contributed-data study, edge-only): day strain is floored at the
// strain of a finished, non-private session that day; a main sleep under 3 h
// yields no resting HR (absent with the reason) and so no RHR readiness input
// or `rhr` baseline entry; a day with no night of its own prices strain and
// energy on the median of prior nightly RHR (3+ nights, typed RHR first); an
// HR-led fallback window under 3 h or starting 10:00-19:00 local is not the
// main sleep (day sleepers exempt); WHOOP 5 nights get `skin_temp_dev_c` (°C
// against the median of prior nightly means, 14+ nights); WHOOP 4 nights
// store `skin_temp_ambient_r` and the illness watch leaves out WHOOP 4 nights
// whose skin temp tracks ambient (|r| >= 0.8, or unmeasured). One-shot,
// raw-free: days derived before v106 drop naps overlapping the next night.
// 113 → 116 (edge-only; 114 and 115 are claimed by the open sleep-continuation
// change): the temperature illness flag scores the raw nightly skin temp, not
// skin_temp_z, and the illness anomaly standardises it once; the skin temp
// baseline leaves out unsettled nights and the nightly mean drops the cold
// warm-up samples; a warm-bedroom night no longer hides an open skin temp run
// and unstamped nights no longer blind the watch for a week; the Plews
// rolling-7 lnRMSSD history is dated by calendar night and a night with no
// sleep-session RMSSD stores no band; BRV honours the breathing-rate artifact
// gate; the readiness breakdown ranks tonight against the same device's
// history; the cycle-phase flag counts days across DST; the day strain curve
// carries a workout-raised headline; a logged nap over the main sleep is
// counted once; an implausible stored age is named as the reason strain,
// calories and zones are absent.
// 116 → 117 (#624): the cross-day rollup reads each night's onset/wake/mid-sleep
// on the clock it was lived on (`clock_shift_sec`, recovered from the stored
// `sleep_onset_sec`), so after a zone change the Sleep Coach targets, typical
// wake, chronotype and social jetlag no longer move by the zone difference. A
// re-derive keeps the stored night's clock. Unchanged for a user who has not
// changed zone. Edge-only.
// 117 → 118 (edge-only): a legacy nap snapshot fully inside the corrected
// main window is no longer counted on top of it; partial overlaps keep their
// recorded minutes, and a nap the user put back stays theirs.
// 118 → 119: analytics main @ 3a7ca34 (#100, #101, #97, #98). Nights: a night
// split by a long awakening keeps both halves, its early-morning end is no
// longer dropped or booked as a nap, recording gaps are not counted as sleep or
// bridged by sleep cycles, a night still running at midnight is not scored
// half-finished, and immobility is measured in seconds whatever the cadence;
// cardiopulmonary coupling is gone. Scores: readiness and nightly HRV/stress
// are steadier across gaps and less confident on a short history; the illness
// watch no longer flags an unusually good night and carries across a short
// gap; the CVHR screen's confidence scales with analysed hours and its
// "running higher" verdict is null until 6 older nights exist within 30 days;
// sleep need/debt, vo2max and the strain target abstain on thin data; the
// temperature rhythm and alertness forecast use local time. Steps: the live
// pedometer counts from stride periodicity. Workouts: a 5-15 min rest with HR
// still raised stays inside one suggested workout.
// 119 → 120 (gen5/MG steps): the on-chip counter answers whenever it counted
// more than the windowed live/phone sources, instead of only when they counted
// nothing, so a short tracked walk no longer hides the day's chip total.
// gen4 (no counter) is unchanged. Edge-only.
// 120 → 121 (nap cap 3 h): naps are capped at kMaxNapSec on every path —
// detected bouts via dropOversizedNaps AND stored edits replayed through
// applyNapEdits — so a pre-cap manual nap longer than 3 h no longer counts
// into naps/nap_min. Days derived at v120 keep their stale naps without this
// bump.
// 121 → 122 (analytics #99 @ f8e7d3c): RR artifact-run cap 32;
// toleranced batch aggregators hrvTime, banisterTrimp, ctlAtlTsb, cosinor,
// timeInZone and circadianNonparametric move last digits; Lomb–Scargle origin,
// singular-cosinor abstention, non-finite guards and IrregularScreenState's
// irregular-screen gaps change outputs. Retains the cosinor significance gate,
// nullable phase/amplitudeP, RSA floor guard and checkpoint v3, and SRI rules.
// Pooled-run batch staging labels unchanged; cardio caching respects run bounds.
// D35 queries coverage and resolves half-open ownership through inclusive to + 1,
// excluding non-owner rows at the last second. D36 folds only the target night's
// own observation, none when absent; forward-only, preserving existing profiles
// and folded_days. The restricted E15 walk now also applies to folding passes.
// 122 → 123 (analytics #99 + #98 @ 801c825): restore the observed 5-15 min
// workout rest bridge, including the duration-cap and saved-session overlap
// guards, while retaining #99's incremental, accumulator and checkpoint APIs.
// 123 → 124 (analytics main #102-#110 @ a438df4): retain #98's workout
// rest bridge and adopt the merged clock policies: HRV/RSA/CVHR abstain on
// regressing clocks; frequency HRV omits re-anchored overlap up to 5%.
// Cosinor refuses unidentifiable phase columns and non-finite designs;
// irregular screening abstains on degenerate SDNN; missing stage scores widen
// uncertainty. The #102 batch output changes and D35/D36 remain as at v122;
// #110 tags each night observation with its staged window, so D36 folds the
// chosen night's own observation (the one whose window overlaps it), none when
// no window does, instead of the longest of the search window's sessions.
// HrvFreqStream v2, CardioRowCache v3 and policy-bound PRSA states require cold
// rebuilds of old checkpoints, isolated by this algorithm version.
// 124 → 125 (no analytics change): the strain rescale restamped old bundles
// at v124 with only strain rewritten, so they publish a readiness that never
// went through the calibrated mapping. The one-shot readiness backfill
// (re-keyed v125) re-scores them into v125 rows; v124 rows stay as written.
// 125 → 126 (edge-side recalibration, no sibling repin): stress score. The
// Baevsky SI -> 0-100 map floored at SI 20, clamping every genuinely low night
// (SI < 50 is Baevsky's own "low" band) to a flat 0 and losing all variation
// for high-HRV sleepers (#631). `kStressScoreFloorSi` is now 5.
// stress_backfill.dart rescales stored history in place from each day's own
// `stress.si` so the trend has no step at the bump. User-visible: every stress score moves
// up once (e.g. SI 160 reads ~72, was ~61); nights that read 0 now read low.
// 126 → 127 (edge-side derive fixes, no sibling repin): the daytime-HRV and
// resting-resp stillness gate now reads the gravity-removed vector (a minus
// its trailing mean), not ||a|-1 g| which only measured a posture's calibration
// offset, so resp_day and daytime HRV windows move; active_min skips tonight's
// sleep when it began before midnight; vendor (device-reported) sleep ownership
// counts covered TIME not rows, so sparse substrates are not called unclaimed;
// ring naps no longer bridge ring-off holes; the quiet-level repass counts
// wearable-only days as substrate; calories absence names resting_hr.
// 127 → 128 (no analytics change): the Helio strap joins the sparse-HR
// wearables (kHrCadenceSec 60 s, method family hr_1min), so its days derive
// resting HR, nadir, strain, calories and an rhr-only readiness off its
// minute HR, served by the declaration-built column (sparseColumn). Its skin
// temperature rides on its HR rows (skin_temp_z). No band or other wearable
// output moves.
// 128 → 129 (no analytics change): policy exception PE-1 (owner decision
// 2026-11-22). On a night with no beat-derived HRV of ours, an admitted
// wearable's (kDeviceRmssdFamilies: helio_strap) own RMSSD readings, gated
// (>= 6 plausible in our night) and taken as ln(mean), are readiness's HRV
// input against that device family's own nights (`ln_rmssd_dev`; readiness_z
// is per device family there too). Served as ours, method
// composite_device_hrv. Band days and every other wearable unchanged.
// 129 → 130 (no analytics change): a wearable's own daily step count
// (owner decision 2026-11-22) joins the steps ladder as a whole-day answer
// beside the gen5 chip counter: the day's steps are the larger of it and the
// windowed band/phone sum, never their total. Wearable days only; a band day
// has no active-wearable count.
// 130 → 131 (no analytics change): the readiness breakdown (glass-box) ranks
// a PE-1 night's HRV too. A night with no beat RMSSD but the device's own
// readings (`ln_rmssd_dev`) feeds exp(ln_rmssd_dev) as the HRV row, against
// the same device family's earlier nights only, tagged source device_rmssd.
// Cross-day only; a band night has no `ln_rmssd_dev`, so nothing else moves.
// 131 → 132 (no analytics change): a day whose steps the active wearable's
// own count won names it: `inputs_used` ['wearable_pedometer'] and its own
// note, where it still named the phone pedometer it outcounted (the Home card
// read "Phone"). Wearable days only; every other day's envelope unchanged.
// 132 → 133 (no analytics change): a wearable that stores skin temperature as
// its own records (the Helio's temperature rounds start on their own second)
// had every reading dropped, because the sparse substrate reads only rows
// with HR. Each reading now joins the HR row of its minute. Wearables whose
// temperature already rode on the HR rows, and every band day, unchanged.
// 133 → 134 (no analytics change): stager.nrem_pct is null, not 0.0, for a
// night whose source reports no NREM stage (as rem_pct and wake_pct already
// were), and an early-read calories absence names the missing resting heart
// rate (`need_input:name=resting_hr`). Stored day output only, no score moves.
// 134 → 135 (no analytics change): a history of more than 400 days of
// crossday rows now gets its daily load (CTL/ATL/TSB) from the dense per-day
// series over the newest 400 days, where older rows used to fall back to the
// compressed per-row series. Typical band users unchanged; stored crossday
// output only.
// 135 → 136 (no analytics change): six derive fixes. A ring or watch-only
// night now reaches the sleep-profile fold; a failed second half of a finished
// day is rescanned instead of settling on the old baseline; daytime HRV (and
// the hrv_day curve) only pairs beats no more than 1.5 intervals apart, and a
// gap in the accelerometer ends a still run and a restlessness bout instead of
// counting as stillness. Band days move only through the HRV pairing and the
// restlessness gap rule; stored day output only.
// 136 → 137 (no analytics change): three derive fixes. Cross-day percentiles
// and the readiness breakdown only rank tonight when the newest row is stamped
// today, not yesterday's; the rolling HRV timeline skips differences across
// holes and needs 10 real pairs; a night still going at midnight is owned by
// the day it ends. Band days move through all three; stored day output only.
// 137 → 138 (analytics change): the sleep-regularity grid walks each hypnogram
// segment through the minutes it TOUCHES, stepping elapsed time, instead of
// deriving its span from the clock-minute difference of its endpoints
// (segmentClockMinutes in crossday_pipeline). Across the autumn fall-back the
// clock steps back an hour, so a sub-hour segment straddling it marked up to
// ~1390 clock-minutes observed/asleep instead of its true ~10, inflating SRI;
// spring over-counted similarly. The walk keeps touched-minute parity with the
// old span on non-DST nights, so while the bump re-derives every day still on
// disk (rows are immutable per version), only nights whose hypnogram segments
// (sleep or wake) cross a DST change get a different SRI value. In the
// repeated autumn hour each clock-minute keeps its first occurrence only.
// 138 → 139: resp_day inside the sleep window now matches the nightly
// estimator, a 10-minute window with no stillness gate. Daytime windows are
// unchanged.
// 139 → 140 (no analytics change): wearable wear and day HR. A minute or
// 5-minute wearable's wear block treats each reading as covering its cadence
// and only calls a gap longer than two readings off (5-min wearables showed
// ~0% worn); its day peak and low HR skip the 1 Hz smoothing window. The
// restlessness map reads the gravity-removed movement amplitude instead of
// |‖a‖ - 1 g|, so a still night no longer paints a flat ~0.3. Band days move
// only through the restlessness map; stored day output only.
// 140 → 141 (no analytics change): the first movement floor freeze is built
// from the first 14 dyn_p90 days and frozen the day after them, instead of
// from whichever day's worker took the lock first, so a backlog lands on the
// same floor a day-by-day install does. A session starting exactly at the
// next midnight belongs to the next day only. Band days move through
// active minutes when their floor was first frozen out of order; stored day
// output only.
// 141 → 142: strain and the quiet level are priced on the median of the prior
// nights' resting HR instead of this morning's (analytics steadyRestingHr). The
// level is stored against each earlier day's own night, so a higher night
// shrank every minute of an ordinary day against it and strain read 0.0; the
// day after a hard session is the usual case. Strain, trimp_net, quiet_hrr and
// the strain curve move; stored history re-scores on the recompute.
// 142 → 143: a day whose energy would come out above 5x basal (hours of
// artifact HR over the flex gate billed 7-9k kcal, analytics #111) now has no
// energy instead of that figure. Only such days move; stored day output only.
// 143 → 144: manual session scoring stops before the sample at end_ts and bills
// sparse HR at its own cadence; training load decays across the days since the
// newest row, and the overreaching and sleep debt windows count calendar days;
// a day where workout detection was skipped no longer carries a stale
// workout_suggestions list; analytics pin moves to 26034e9 (luteal flags skip
// closed cycles over 60 days, the multivariate anomaly run carries across
// short unscored gaps); hr fallback no longer drops the first sample after a
// hole (analytics #119); incremental minutes score strain from the series
// (analytics #120); the quiet level behind the repass gates is read per method
// family. Stored day output only.
// 144 → 145: tonight's sleep need no longer adds the debt on top of the baseline.
// The baseline is the p75 of free nights and the debt is that same p75 minus the
// habitual night, so the gap counted twice and a 7 h weekday / 9 h weekend sleeper
// was told 11 h. Need, recommended bedtime, wake and sleep performance move for
// the day the cross-day rollup is built for; days already stored keep the need
// they were stored with.
// 145 → 146: WHOOP 4 skin temperature comes from the record's u16@72 (a
// relative temperature candidate) instead of u16@68, which is not a
// temperature (protocol parseV24Status). `skin_temp_adc`, `skin_temp_z` and
// readiness's temperature driver move on gen4. Records that carry no @72
// degrade to no reading, never to @68. Nights stored under an older version
// hold @68 counts, so they are left out of the baseline rather than
// compared against @72. The ambient check now measures @72 against ambient.
// gen4's 40-count settle band was measured on @68, so there is no settled
// fraction or settled mean for @72 until one is measured: the nightly mean is
// the raw one and readiness's temperature driver is refused for gen4. (Since
// the analytics pin carries #123, `gen4_u16_72` has its own band: see 154.)
// 146 → 147: three sleep fixes and one analytics pin. Analytics moves to
// e3836c2 (main, with the vo2max figures, #124-#126): the personal profile can no longer pull the arousal gate below
// tonight's own (a night with hr well above the usual for a few hours on a still
// wrist read as hours of wake), a wake run that rests on hr alone with no
// movement in or next to it is scored as sleep, and the low-hr rmssd gate takes
// a second look. The opt-in HMM re-stager can no longer add wake the
// motion-aware stager did not see. A nap the opt-in setting logged on its own no
// longer counts when the night it sits in covers at least half of it: it can be
// logged mid-night, before any saved sleep exists to overlap, so the first hours
// showed up twice, in the night's total and as "other sleep". Naps the user
// typed or tapped are never dropped. Sleep stages, wake, TST, efficiency, sleep
// debt and the naps list move; stored day output only.
// 147 → 148: protocol and analytics repin to main (5ee83a8, 0989edb). Gen4 skin
// temperature gets its measured u16@72 settle band back, so gen4 readiness
// score and confidence move. Respiratory rate stops withholding low heart rate
// nights and calls a peak on the alias limit ambiguous. Baselines re-seed after
// a level shift, sleep cycles keep the hrv series when none are found, the
// relative ODI waits for an hour of observed time, and calories and auto
// detect treat an unusable profile or missing resting hr as absent. Lomb-Scargle
// bins land on every labelled bin. Stored day output only.
// 148 → 149: protocol and analytics repin to main (a08804b, e84aae2). The night
// hrv shape keeps the last beat when it lands on an exact bin multiple, and
// sleep cycle lengths refuse near-duplicate onsets, so hrv shape and cycle
// outputs move on stored days. Stored day output only.
// 149 → 150: analytics repin to main (5d2899f). Sleep cycle rmssd is absent
// when the ectopy drop leaves under half the pairs, and the temperature
// circadian IS/IV need two days of epochs (gated on minutes) instead of
// reporting a fake 1.0 from one. Stored day output only; the freeze fixtures
// do not exercise either case, so only their stamps move.
// 150 → 151: analytics repin to main (e47ddca). The hr-led sleep window fallback
// counts a sample as low only when the sample itself is valid, so smoothing no
// longer fills dropouts and pushes run edges past the last real sample. Stored
// day output only; the freeze fixtures do not hit a dropout inside a low run, so
// only their stamps move.
// 151 → 152: the sleep staging rr slice now includes beats inside the search
// window's last second, like the hr slice always did, so the rmssd gate can see
// a few more beats at the window end. Staged output on stored nights can move;
// the freeze fixtures do not put a beat in that second, so only their stamps
// move.
// 152 → 153: protocol and analytics repin to main (32b5604, 4011a04). The
// advanced stager's rr sort now keeps tied beats in arrival order (rr ts is
// whole seconds, List.sort is unstable), so the successive differences the rmssd
// gate reads are no longer shuffled; and sleep cycles gate on raw observed
// minutes, not the smoothed series. Staged sleep (light/deep/rem seconds) on
// stored nights can move; protocol's changes (advertising name fallback, opcode
// 45 in dangerousCmds) touch no stored number. Stored day output only.
// 153 → 154: a workout's submax VO2max is no longer limited to one km that
// lasts 300 s. A run faster than 5:00/km throughout is rated on the fewest
// consecutive steady full kms that reach 300 s (`selectSteadyBout`,
// gps/route_math.dart), so such sessions gain a `vo2max_estimate` and the
// standing VO2max built from them can move. Sessions with a km of 300 s keep
// the estimate they had, except that a longest km without HR now falls back
// to the next qualifying km instead of giving none. The route is now clipped
// to the session's exact current window (the route screen keeps a 5 s pad),
// so a shortened workout no longer rates kms outside it. No day metric
// changes.
// 154 → 155: the WHOOP 4.0's own sleep flag (v24 inner[80] bits 4-5, the same
// 2-bit code as gen5) is now stored in `band_sleep_state` on every gen4 decode
// path (live drain, raw replay, raw-hex substrate), so the band-state
// end-of-night trim (analytics band_offset.dart) runs on gen4 nights as it
// already did on gen5. Gen4 sleep end, TST and the stages after the trimmed
// lie-in can move on nights decoded after this build; nights stored before it
// have no flag and do not move. gen5 output unchanged.
// 155 → 156: edge#1382. A day with no night of its own (no sleep, or one under
// 3 h) now runs workout detection against the resting HR its strain already
// uses, the typed value or the median of the prior nights, instead of skipping
// it. `workout_suggestions` on such a day goes from null to the detected
// bouts; a day with its own night, and a day with no resting HR from anywhere,
// are unchanged. The freeze fixtures' days all have a night, so only their
// stamps move.
// 156 → 157: the cross-day readiness breakdown's temperature row follows the
// readiness composite's own decision instead of the device family. The
// analytics pin has carried #123 since 148, so gen4 nights (handed over as
// `gen4_u16_72`) get a settled fraction and readiness has used the driver on
// settled nights, while the breakdown hid it for every gen4 night; and gen5 has
// no settle band, so readiness has never used its temperature, while the
// breakdown showed it. The engine now stores, per cross-day record,
// `skin_temp_in_readiness`: true only when the composite produced a score and
// listed `temp` in `inputs_used`. The breakdown shows the row only then.
// Readiness itself does not move; the breakdown payload can (gen4 settled
// nights gain the row; gen5 nights, unsettled or short nights and short
// baselines lose it).
// 157 → 158: the overnight HR dip compares sleep HR with the waking day BEFORE
// the sleep (previous wake to this onset), not the day that follows it, and
// leaves out saved workouts and moving minutes. `hr_dip` / `dip_pct` move and
// are fixed from the moment the night is scored; with no HR from the day before
// (first day of wear, pruned raw) the dip is absent. Nothing else moves.
// 158 → 159: other wearables only. The HR-led sleep window allows a hole of
// three samples when the device's HR is slower than one per 100 s, so one missed
// 5-min reading no longer splits the night, and Ultrahuman staging moved with
// it. The bump lets finished nights with their input still kept score again.
// WHOOP output does not move.
// 159 → 160: the moving minutes 158 leaves out of the dip's waking side are now
// found by wrist orientation, the rule `active_min` already uses
// ([Substrate.movingMinutes]). The old cut, mean |a| above 1.1 g, almost never
// fires on the band's fused gravity vector (~1.03 g still or moving), so
// activity that was not a saved workout still read as a deeper dip. `hr_dip` /
// `dip_pct` move, and are absent when under an hour of still waking HR is left
// ([kDipMinStillMinutes]). `active_min` and everything else do not move.
// 160 → 161: analytics repin to its main @ 12fbd0e. A detected workout past
// 120 min is kept when wrist motion confirms it (analytics#162), so
// `workout_suggestions` can gain long bouts; none is lost. Coming with the pin:
// walking calories priced by cadence use Moore 2021's equation (#151); staging
// keeps sub-second beat times (#159), so sleep stages and the session HRV can
// move; two equal beats in a row no longer count as an acceleration anchor
// (#145), so `prsa_ac` moves. On the freeze fixtures only `prsa_ac` moves.
// 161 → 162: analytics repin to #175. A night whose HRV every beat-only jitter
// test refuses is now checked against the wrist's own breathing motion
// (`sleepAccel`), so at a low sleeping heart rate `rmssd` / `ln_rmssd`, and the
// readiness that reads them, can appear where they were blank. A night that
// already had an HRV keeps its number. On the freeze fixtures only the stamps
// move.
// 162 → 163: WHOOP 5 walks counted by the band's own step counter now add
// walking calories (`calories`, `calories_total`), and its ticks in minutes the
// night scored asleep are no longer steps. `skin_temp_z` is
// scored against a spread of at least 0.25 °C on every family that stores
// centi-degrees, not 0.01. `sdnn_window`
// leaves out the over-counted windows the headline RMSSD already drops. A band
// span partly inside a still phone hour keeps only its part outside it, so
// `steps` can move on those days. Gen4 moves only through the last two.
// 163 → 164: analytics repin to #181. Resting HR, the sleeping low and the HR dip skip readings with no
// heartbeats behind them (`beatBackedHr`), so a loose band's false low stretch
// no longer sets `rhr` and lifts `readiness`. An HR-led night banked while its
// dip was still going at the end of the data gives way to a night that ends
// later, even a shorter one, so a mid-night sync can no longer hold the day on
// the evening before. Nights without either keep their numbers.
// 164 → 165: retain the load split and zone rates for the day planner.
// Measured scores and the saved-session floor are unchanged.
// 165 → 166: an Oura ring times the same beats on two light sensors, and both
// were stored on top of each other. One sensor stands per five minutes now, so
// HRV, breathing rate and stress move on ring days. Nothing moves without a ring.
// 166 → 167: each WHOOP day also stores `daytime_beats`, the 5-min beat sums the
// daytime stress screen reads. No stored number moves.
// 167 → 168: analytics repin to #187. The cross-day bundle gains `illness_watch`,
// a first-night check that skin temperature is up along with resting HR or
// breathing. Two sleep changes come with the pin: a lie-in no longer keeps the
// night open because the band called part of it still (analytics#174), so some
// detected nights end earlier, and an awakening over 90 min inside a typed or
// confirmed night is wake (analytics#177). Nights with neither keep their numbers.
// 168 → 169: walk suggestions. On a band with a step counter (gen5),
// `workout_suggestions` can gain brisk walks that stay under the detector's
// heart-rate gate: 20 minutes or more at 100 steps/min or more
// (`autoDetectWalks`, analytics#172, already in the pin). A walk that overlaps
// a saved workout or a bout found by heart rate is left out. gen4 has no step
// counter, so nothing moves there, and no other number moves.
const int kAlgoVersion = 169;

/// First algo version whose gen4 skin temp comes from u16@72. Older gen4 (or
/// unstamped) days hold u16@68 counts and stay out of baselines and records.
const int kGen4TempCutover = 146;

/// The skin-temp nights the baseline admits: not imported, not another
/// family's, not stamped below the temp cutover for gen4, and stamped at all
/// (no stamp, nothing says it is not a u16@68 night). Shared by the baseline
/// loader and the `need_baseline` night count so they cannot drift.
Set<String> skinTempAdmittedDates(
  Iterable<String> dates,
  Set<String> imported,
  Set<String> foreignFamily,
  List<Map<String, dynamic>> versions,
) {
  final stamped = <String>{};
  final legacy = <String>{};
  for (final r in versions) {
    final d = r['date'];
    if (d is! String) continue;
    stamped.add(d);
    if (isLegacyGen4Temp(
        r['algo_version'] as num? ?? kAlgoVersion, r['device_family'])) {
      legacy.add(d);
    }
  }
  return {
    for (final d in dates)
      if (stamped.contains(d) &&
          !legacy.contains(d) &&
          !imported.contains(d) &&
          !foreignFamily.contains(d))
        d,
  };
}

/// How many stored skin-temp nights the baseline would admit right now.
Future<int> skinTempBaselineNights() async => skinTempAdmittedDates(
      [
        for (final r in await LocalDb.metricSeries('skin_temp_adc'))
          if (r['date'] case final String d) d
      ],
      await LocalDb.importedDates(),
      await LocalDb.foreignFamilyDates(ignore: kWearableFamilies),
      await LocalDb.metricSeriesVersions(),
    ).length;

/// True for a stored day whose skin temp is the legacy @68 quantity.
bool isLegacyGen4Temp(num? algoVersion, Object? family) =>
    (algoVersion ?? kAlgoVersion) < kGen4TempCutover &&
    (family == null || family == 'gen4');

/// Backfills rewrite old days under the current version; without this the
/// stored @68 temp would then pass the version masks. Drops the temp scalars
/// from [payload] when the stored day is legacy; true if it did (caller must
/// also clear the `skin_temp_adc` series row).
bool stripLegacyGen4Temp(Map<String, dynamic> payload, num? algoVersion) {
  final sc = payload['scalars'];
  if (sc is! Map || !isLegacyGen4Temp(algoVersion, payload['device_family'])) {
    return false;
  }
  sc.remove('skin_temp_z');
  sc.remove('skin_temp_adc');
  return true;
}
/// The sibling SHAs this version was derived against, asserted against
/// pubspec.yaml in test/db_serve_version_and_reads_test.dart.
///
/// A day_result stamps kAlgoVersion and nothing else, so two builds pinning
/// DIFFERENT analytics at the SAME version serve each other's days as
/// equivalent — and `_pruneOldDecoded` throws the substrate away behind them,
/// so it is not repairable after the fact. That is exactly what happened
/// between v67 and v68. Repinning without touching this block fails the suite,
/// one line above the constant you then have to bump.
// Both siblings move with this bump, and both move NUMBERS this time — which
// is the whole reason the version goes up. analytics: one active-energy gate
// on heart-rate reserve instead of %HRmax (the day and the bout used to
// disagree by 8-35 bpm depending on age and rest), and a measured quiet-waking
// level under strain instead of a population constant that scored a day with
// no activity at all somewhere between 6.9 and 12.1 out of 21. protocol: v25
// stops emitting a gravity vector from offsets that were refuted on real data.
// Both siblings moved again after their own review passes, and kAlgoVersion
// deliberately did NOT: those fixes reject NaN and ±inf, which no sensor ever
// produced and no baseline ever held. For a user whose data is valid, every
// number out of both packages is byte-identical, so a bump would invalidate
// every stored day to recompute the same answers.
//
// This repin picks up the analytics perf pass, and kAlgoVersion holds at 76 for
// the same reason: the stager does the same arithmetic in fewer passes. The one
// place that could have gone wrong was sorting the HR window before `stddev`,
// which re-orders a float summation — that is computed before the sort now, and
// the real overnight capture staged identically down to the last digit of
// confidence.
//
// The protocol repin to b7990e1 also holds at 76, and this one is checkable
// rather than argued: diff the two pins and the gen4 record decoder
// (`lib/src/records.dart`) is untouched, as is every gen4 line in the package
// export. What moved is the gen5 surface — the hello map, the control plane,
// the command surface and the v18/v20/v22/v26 field maps — plus their tests.
// For anyone on a gen4 strap every number out of this package is byte-identical
// across the repin, so a bump would invalidate every stored day to recompute
// the same answers. The gen5 records it adds are new: no released build could
// decode them, so no stored day at v76 was derived from one, and there is
// nothing for a same-version serve to confuse.
//
// The protocol repin to 4ce8f02 (protocol #33 rebased onto b7990e1) holds at
// 76 and is checkable the same way: the whole hop is one commit adding alarm
// COMMAND builders (alarmRev1Payload and friends) plus their exports and
// test. Commands go TO the strap; no decoder line moves, so no stored number
// can.
//
// The analytics repin to a077a4a (the #52 merge, landed via edge#283) is the
// OPPOSITE case from every hop above: it exists to move a number. #52 adds
// the cadence→MET walking term to `Calories.dailyEnergy` (CADENCE-Adults),
// which is exactly what v77 above prices in — the bump and the v77 migration
// cover the hop, and the hop is exactly #52 (diff the two pins: calories.dart
// and its tests, nothing else).
//
// THE ANALYTICS DEBT THIS BLOCK RECORDED IS PAID (v78/v79 above, this
// branch's own work, merged after #283 landed a077a4a on main). Four of the
// items above (A2, A4, C1's window, C9) live in analytics, and for most of
// this branch's life they were UNCOMMITTED: `pubspec_overrides.yaml` pointed
// the local build at `../analytics`, so a dev build already ran them while
// the pin (`d9362a6`) did not contain a line of them — a build shipping this
// constant against that pin would have served days derived from different
// maths under one version number, the exact v67/v68 failure. The pin is
// `d6ba41c` now and carries all four, checkable one at a time:
//   git show d6ba41c:lib/src/onehz/sleep/segment.dart | grep 'valid: trimmedAccel'
//   git show d6ba41c:lib/src/onehz/wellness/readiness_composite.dart \
//     | grep 'readinessCompositeMinBaseline = 14'
//   git show d6ba41c:lib/src/onehz/clinical/nocturnal.dart | grep 'tsSec'
//   git show d6ba41c:lib/src/onehz/util.dart | grep 'sampleCadenceSeconds'
// The guard test compares this constant to pubspec.yaml and would not have
// caught the gap — both were consistent the whole time. Whether the pinned SHA
// contains the change a bump CITES is still a thing a human checks; v43 shipped
// a changelog for an analytics fix its pin never had, and the bug it claimed to
// fix stayed live for three releases.
// Repin to analytics main @ #51 merge (7105256), review-fix pin for this
// branch's own PR (#280). #51 is a strict descendant of a077a4a (#51 merged
// AFTER #52 on analytics main), so this pin carries the walking term too —
// no separate hop needed. No further kAlgoVersion move for THIS repin: the
// only lib/ diff over 353c6bc is #52's `Calories.dailyEnergy` gaining an
// optional `cadenceSpmPerMin` param and a `walking` result field (both edge
// call sites use named field access and never pass the new param), so with
// no caller passing it `active`/`basal`/`total` are byte-identical to before
// — the walking-cadence NUMBER change already happened at v77 above, via
// #283's own a077a4a pin, before this branch's pin moved past it.
// Repin to analytics main @ #53 merge (187e026), one hop on top of 7105256.
// This is the v80 PIN GATE above being closed: #53 lands `nnTimesMs` on
// `irregularBeatScreen`, which onehz_pipeline.dart (this same v80 change) was
// already calling — the pin was never moved when kAlgoVersion went to 80, so
// a clean checkout failed `flutter analyze` (undefined_named_parameter) and
// would have recomputed v80 against a sibling without the sustained-window
// fix it claims. No other symbol changed; no further kAlgoVersion move.
//
// REPIN (this branch) @ 6664854 — protocol main at the OpenStrap/protocol#35
// merge commit ("record HELLO revision instead of gating parsing"). The old
// pin's parser returned null for any hello body whose revision byte was not
// 1; this branch makes HELLO MANDATORY, so under that gate a firmware that
// bumped the revision could not connect at all. #35 records the byte in
// `helloRevision` and reads the fixed revision-1 offsets regardless.
//
// The hop from 19d7291 is ahead 3 / behind 0, and its ONLY lib/ diff is
// #35's `lib/src/control.dart` (+4/-5) — the dropped `if (body[0] != 1)`.
// The other two commits are the #34 merge (2c8448b), whose head 19d7291 this
// pin already WAS, so the oura/generic-HRS wire formats edge#280 imports come
// across unchanged. NO kAlgoVersion bump: hello feeds connection identity and
// state, not the derivation pipeline — no decoder for a persisted record
// moves, so no stored number can. This constant moves together with
// pubspec.yaml's `ref:` and pubspec.lock
// (test/db_serve_version_and_reads_test.dart pins them equal, so a partial
// repin fails the suite).
//
// MERGE (main → this branch): each side moved ONE pin and neither moved
// the other, so this is both repins standing, not a choice between them.
// main took analytics 7105256 → 187e026 (the v80 gate above); this branch
// took protocol 19d7291 → 6664854. kAlgoVersion is main's 81 — this branch
// moves no derivation maths, which is why its own note says NO bump.
// REPIN (this branch) @ 96d47d7 — protocol `feat/garmin-gfdi-protocol`, on
// top of the #42 merge above. Adds `garmin.dart` only: COBS + Multi-Link
// framing, the GFDI frame/CRC16, the device-information parser, and a
// minimal protobuf reader for one battery round trip — a new module, no
// existing decoder touched. NO kAlgoVersion bump: nothing on the
// derivation/persisted-record path moves.
//
// MERGE (main → this branch): main's own repin below (protocol tip fe1464d)
// already contains 96d47d7 as an ancestor (verified: `git merge-base
// --is-ancestor 96d47d7 fe1464d` on the protocol repo) — main's pin is
// strictly ahead, nothing this branch's garmin repin added is lost by
// taking it.
//
// REPIN (this branch): protocol PR #51 head @ 1caf448, on top of 471034c —
// same reasoning as pubspec.yaml's comment beside the `ref:`. This branch
// needs the Ultrahuman wire format that #51 adds and main doesn't have yet.
// NO kAlgoVersion bump: Ultrahuman's `signals` stays `const {}`, so nothing
// this pin adds is ever read by a decoder.
//
// MERGE (main → this branch): main's own repin below (protocol tip fe1464d)
// already contains 1caf448 as an ancestor (verified: `git merge-base
// --is-ancestor 1caf448 fe1464d` on the protocol repo) — main's pin is
// strictly ahead, nothing this branch's repin added is lost by taking it.
// REPIN (this branch) @ fbda904 — protocol OpenStrap/protocol#49 head, which
// adds the o2ring frame envelope/parser. NO kAlgoVersion bump: o2ring's
// adapter `signals` stays `const {}` (excluded from `kDerivableSources`), so
// nothing this pin adds is ever read by a decoder the derivation pipeline
// calls — no stored number can change.
//
// MERGE (main → this branch): main's own repin below (protocol tip fe1464d)
// already contains fbda904 as an ancestor (verified: `git merge-base
// --is-ancestor fbda904 fe1464d` — PR#49/o2ring-protocol is folded in via the
// `d297055` merge commit) — main's pin is strictly ahead, nothing this
// branch's repin added is lost by taking it.
//
// REPIN (this branch): protocol `feat/wearfit-howear-protocol` @ 1cf8e61, one
// commit ahead of #42 (471034c). Adds the wearfit/howear frame codec
// (parseWearFitFrame/wearFitCmdGetBattery/parseWearFitBattery) this branch's
// adapter calls. `signals` for the new adapter is `const {}` (no derivable
// source), so this touches no decoder any existing day_result reads. NO
// kAlgoVersion bump.
//
// REPIN (main) @ b819ee0 — protocol `feat/ringconn`, 2 commits on top of
// 471034c. Adds the ring's frame codec (`parseRingConnFrame` and friends);
// no decoded field, so no kAlgoVersion move. Must match pubspec.yaml's
// `ref:` — see this file's own note above.
//
// MERGE (main → this branch): this branch's repin (wearfit @ 1cf8e61) and
// main's (ringconn @ b819ee0) are parallel protocol commits, neither an
// ancestor of the other. protocol's own `origin/main` already merged both
// (PR#50 wearfit-howear, PR#48 ringconn, and everything after) — this pin
// moves to that tip (fe1464d) to match pubspec.yaml's `ref:` rather than
// picking one single-device SHA over the other. Verified: `1cf8e61` (this
// branch's own pin) IS an ancestor of `fe1464d` — the wearfit protocol
// commit is already folded in, nothing is lost by moving to the tip.
//
// REPIN (main) @ 0441ef9 — analytics main, one commit past #75 above. Fixes
// temp_circadian.dart's zero-variance division producing fabricated
// interdailyStability/intradailyVariability=0.0 instead of null on a flat
// skin-temp window (see pubspec.yaml's comment beside the `ref:` for the
// verification command). kAlgoVersion bumped 96 -> 97, see the changelog
// entry above.
// REPIN @ 9fc1d6a — analytics PR #80 (band-state night end:
// bandTrimmedOffsetSec, segmentSleep(bandSleepState:),
// SleepSegmentation.bandOffsetTrimSec), on OpenStrap/analytics main, for v100
// above.
// REPIN @ c0effea: analytics main, #79 + #86 (rmssd gate), for v105.
// REPIN: feat/multidevice-analytics head (ring settle band), WHOOP output
// unchanged; re-point at the analytics main merge commit.
// REPIN @ 77fe373: analytics main, #95 merge (readiness autonomic
// merge + spread calibration + capped re-centring + robust lnRMSSD
// centre), for v112.
// REPIN @ 3a7ca34: analytics main, #101 + #100 + #97 + #98, for v119.
// REPIN @ f8e7d3c: rebased analytics #99, for v122 above.
// REPIN @ 801c825: merge #98's workout rest bridge into #99, for v123.
// REPIN @ 614a48e: upstream main, merged #102-#109 and #98, for v124.
// REPIN @ a438df4: analytics main, #110 (each night observation carries its
// staged window), still v124: that version had not shipped, so no stored day
// was derived at it with the previous pin.
// REPIN @ b92686a: analytics main, #113 merge (hmm stager and lutealFlags moved
// in from edge, code unchanged), no kAlgoVersion bump: WHOOP output is the
// same.
// REPIN @ 75219ea: analytics main, #175 merge (wrist motion confirms breathing), for v162.
// REPIN @ f2bb1ff: analytics main, #181 merge (HR with no beats behind it), for v164.
// REPIN @ f49df4b: analytics main, #185 (sleepStagesV2, off by default). No
// stored number moves, so no bump.
// REPIN @ 5895975: the same plus #183 (cycle engine). No stored number moves, so no bump.
// Holds #182 (daytime stress) too, for v167.
// REPIN @ cefa1d5: analytics main, #187 merge (illness watch, #174, #177), for v168.
const String kAnalyticsPin = 'cefa1d54bbdc3d70ac1db2dcff2e2ed5efcb68bd';
// Repinned to analytics main's tip, which carries BOTH PR #72 (hrv_freq
// Welch gap guard) and PR #73 (overreachingConjunction rhr quantum guard) —
// the two independent kAlgoVersion bumps above (93 and 94). Verified both
// fixes are present at this SHA:
//   `git show eed6dc9:lib/src/onehz/human/overreaching_conjunction.dart |
//      grep -n dispersionBelowQuantum`
//   `git show eed6dc9:lib/src/onehz/clinical/hrv_freq.dart |
//      grep -n 'segSec \* 0.8\|segSec \* 0.2'`
// Previously repinned to analytics PR #70's merged main SHA (was the pre-squash branch
// commit 47847fa, orphaned once the PR squash-merged) — same content, see
// pubspec.yaml's comment for the verification command.
// REPIN (this branch, superseded by the merge): polar pmd's own protocol
// needs `feat/polar-pmd-protocol` (87ee803), but protocol's own `origin/main`
// tip below is THAT SAME PR's merge commit — verified
// (`git merge-base --is-ancestor 87ee803… fe1464d…`) — so main's pin already
// carries this branch's wire format; nothing is lost by taking it as-is.
// NO kAlgoVersion bump either way: polar pmd's adapter declares no signal.
//
// REPIN (main): protocol dafit/moyoung head @ 06cb5f2 — the DaFit/MOYOUNG-V2
// frame envelope. NO kAlgoVersion bump: dafit carries no derivable signal.
// Protocol's own origin/main has since merged dafit/moyoung along with #47
// (zetime), #48 (ringconn) and #50 (wearfit) — 06cb5f2 is verified an
// ancestor of the tip below.
// REPIN (main, superseded further): the ring11m adapter's own protocol needs
// `feat/ring11m-protocol` (c6cc5ef), but protocol's own `origin/main` tip
// below is THAT SAME PR's merge commit — verified — so main's pin already
// carries that wire format too. NO kAlgoVersion bump: ring11m declares no
// signal either.
// REPIN (main, superseded further): protocol main @ bc7d8d0 — PR#54 lands
// the Labrador (WHOOP MG ECG) parser this branch's ECG capture pipeline
// calls. NO kAlgoVersion bump: ECG is not a derived `day_result`/
// `metric_series` output, it is its own store (`ecg_reading` etc., schema
// v54) with nothing feeding the existing metrics.
// REPIN: protocol oura sleep-phase decoder (#71 merge) @ f04931b, on top of bc7d8d0.
// NO kAlgoVersion bump: the stage minutes land in `observation`, which no
// derivation reads.
// REPIN: protocol main @ ecb512b (#72-#77).
// REPIN: feat/multidevice-verified-decoders head; re-point at the protocol
// main merge commit. Re-pointed at that branch's Huami gap fix (minutes()
// empty after a counter gap); NO kAlgoVersion bump: the adapter already
// decoded only gap-free transfers, so no output changes.
// REPIN: protocol main @ b4fde6a (#81 Mi scale 7-byte history count, on top
// of #82 decoder hardening). NO kAlgoVersion bump: decode runs at ingest, so a
// bump re-derives nothing differently; WHOOP output unchanged (freeze goldens).
// REPIN: protocol main @ fbadb5b (#84 realtime packet decoder, #85 image
// update payload builders). NO kAlgoVersion bump: neither is read by any
// derivation; WHOOP output unchanged (freeze goldens).
// REPIN: protocol feat/zepp-family @ d74cbc8 (Huami2021 transport for the
// Helio Strap, additions only on top of fbadb5b). Its decoders feed the
// Helio adapter at ingest; WHOOP output unchanged (freeze goldens).
// REPIN: protocol feat/zepp-family @ f2398ab (#86 head: review fixes to the
// Huami2021 transport and decoders). Ingest only; WHOOP output unchanged.
// REPIN: protocol feat/zepp-family @ e4ccba2 (an activity round whose count
// doesn't fit 4- or 8-byte records decodes to nothing). NO kAlgoVersion bump:
// ingest only, and the Helio adapter already passes the checked count; WHOOP
// output unchanged.
// REPIN: protocol main @ dc699ce (the #86 merge commit). Same file tree as
// e4ccba2, so nothing decodes differently. NO kAlgoVersion bump. The
// pubspec and lock moved to it in 304d306d; this constant did not.
// REPIN @ c0341bc: protocol main, #92 merge (small wire reads moved in from
// edge), no kAlgoVersion bump: WHOOP output is the same.
// REPIN @ d05b4df: protocol feat/polar-pftp tip (a commit main contains): #90
// parseV24Status (the v24 tail) and the Polar Loop file protocol (#111), without
// the huami start-date and gen5 type-gate changes that landed on main after it.
// Gen4 skin temperature moves to its u16@72 in this bump: see kAlgoVersion 146.
// REPIN @ 4e16567: protocol feat/raw-wearables (#140), new parsers for what a
// Polar Loop, a Helio Strap and a Garmin watch bank with detailed recording on.
// On the way: v24 status docs and getters, a stricter Pebble packet window. NO
// kAlgoVersion bump: no stored row came from these parsers before, and WHOOP
// output is the same (freeze goldens).
// REPIN @ 3685e5b: protocol fix/garmin-long-stage, on main's #137. Garmin sleep and minute times,
// and a faster Zepp OS key exchange with the same keys. NO kAlgoVersion bump:
// both act when a file is read, so what a sync stored stays as it is, and
// nothing a WHOOP record goes through changed.
const String kProtocolPin = '3685e5bf16a3ac28c2e397b14a3c19cb34fc92f8';

// Fold idempotency, the minimum-nights warm-up, and legacy-payload handling
// all live in SleepProfilePolicy (pure, unit-tested) — see
// lib/compute/sleep_profile_policy.dart for the evidence behind each rule.

/// Raw is kept this many days behind the data edge, then pruned at a local
/// midnight (derived stays). A day stays recomputable until 48 h past its last
/// record, so its derive window (from the previous noon) keeps at least 48 h
/// of substrate past finalization; the day's own rows last a day longer.
const int rawRetentionDays = 5;

/// A day stays recomputable until the data edge is this far past the day's
/// LAST record (`endSec`, ≈ the end of the calendar day), then FINALIZES
/// (locks). So a full day locks ~72 h after it starts. More flash may still
/// drain within this buffer.
const int _finalizationSec = 48 * 3600;

/// How many trailing derived days feed readiness/composite baselines.
const int _baselineWindowDays = 28;

/// Readiness is meant to be a stable MORNING score, but a day stays recomputable
/// for ~48 h (`_finalizationSec`) and every re-derive overwrites the persisted
/// readiness scalar. As the night's flash finishes draining and the trailing
/// 28-day baseline shifts, the surfaced value legitimately drifts through the
/// day (#128: "morning it was 49, now 45"). Once today's overnight is genuinely
/// COMPLETE we PIN the first such readiness as the headline so it stops moving.
///
/// "Complete" cannot be "a sleep-bearing row exists" — that is true as soon as
/// the FIRST one lands (mid-drain), so pinning on it could freeze a
/// partial-night value. We instead require the drained data edge to
/// have moved at least this far PAST the sleep offset (wake): the whole sleep
/// window is then decoded and the segmentation-placed wake is settled, so the
/// overnight inputs are final. Same "edge past the window" model finalisation
/// uses, anchored at wake+margin rather than wake+48 h. Conservative but still
/// reached within the first post-wake sync in practice; raise it to trade a
/// slightly later freeze for more safety margin.
const int _headlineFreezeMarginSec = 60 * 60;

/// How long after a night's wake we stop waiting for the data edge to pass
/// it. A strap that went quiet right after waking (flat battery, taken off and
/// not recording) never moves the edge again, and the night we hold is then
/// the whole night as far as any sync will ever know.
// ponytail: wall-clock give-up; a persisted "drain complete" marker would be exact.
const int kOvernightGiveUpSec = 12 * 60 * 60;

/// Whether a night whose sleep ends at [sleepOffsetSec] is SETTLED: the drained
/// data edge has moved [_headlineFreezeMarginSec] past the wake, so the window
/// is no longer just where the sync happened to stop (#448: mid-drain, the
/// newest record is still inside the night and the stager closes the window at
/// it, so a partial night and its readiness showed as this morning's). Home and
/// the readiness freeze both read this, on the same band-only edge
/// ([LocalDb.lastDecodedRecTs]).
///
/// [nowSec] enables the wall-clock give-up. Only Home passes it: a drain that
/// stalled mid-night looks exactly like a strap that went quiet at wake, and
/// Home recovers on the next derive, but the freeze pins for the whole day, so
/// it waits for the edge.
///
/// A null [sleepOffsetSec] is a night with no window yet. Mid-drain that is
/// usually an edge still before sleep onset, not a night without sleep, so it
/// only settles once the band edge has caught up to [nowSec], or gone quiet
/// for the give-up. A caught-up edge before local noon is still a night that
/// may not have started (awake at 00:30, the coming sleep has no window yet),
/// so "no sleep" waits for noon.
bool overnightSettled({
  required int? sleepOffsetSec,
  required int dataEdgeSec,
  int? nowSec,
}) {
  if (sleepOffsetSec == null) {
    if (nowSec == null) return false;
    final now = DateTime.fromMillisecondsSinceEpoch(nowSec * 1000);
    return (now.hour >= 12 &&
            dataEdgeSec >= nowSec - _headlineFreezeMarginSec) ||
        nowSec >= dataEdgeSec + kOvernightGiveUpSec;
  }
  return dataEdgeSec >= sleepOffsetSec + _headlineFreezeMarginSec ||
      (nowSec != null && nowSec >= sleepOffsetSec + kOvernightGiveUpSec);
}

/// How long the band's data edge must run past a detected wake before that
/// wake counts as CONFIRMED rather than "where the sync happened to stop".
/// Mid-drain the stager closes the window at the newest record, so a wake
/// sitting at the edge is no wake at all.
// ponytail: fixed 30 min; tune against real drain timings if provisional flickers.
const int kWakeConfirmMarginSec = 30 * 60;

/// A pin is only trusted for the night whose wake is within this of its own.
const int kPinWakeToleranceSec = 60 * 60;

/// A night whose wake is before this local hour, or that slept less than
/// [kMinPinSleepSec], is never frozen: the reported 2-instead-of-28 morning was
/// a pin taken off the first three hours of a night still in progress.
// ponytail: population heuristics; a night-shift sleeper never pins and reads
// the live final value instead, which is the safe side.
const int kMinPinWakeHour = 3;
const int kMinPinSleepSec = 3 * 60 * 60;

/// Today's recovery headline, in the one vocabulary every surface reads.
enum RecoveryState { nightInProgress, provisional, finalReady }

extension RecoveryStateWire on RecoveryState {
  String get wire => switch (this) {
        RecoveryState.nightInProgress => 'night_in_progress',
        RecoveryState.provisional => 'provisional',
        RecoveryState.finalReady => 'final',
      };
}

/// Where today's night stands: a wake the edge has not yet run
/// [kWakeConfirmMarginSec] past is still in progress; a confirmed wake whose
/// window has not settled ([overnightSettled]) is provisional; settled is
/// final. No window at all and not settled is null: nothing says the user is
/// asleep (an unworn night reads the same until noon), so no state is claimed.
///
/// [drainedEmptyAtSec] is when a connected drain last found the band holding
/// nothing past this row's edge ([LocalDb.drainedEmptyAtFor]). A strap that
/// went quiet at wake never moves the edge again, but a drain that comes back
/// empty [kWakeConfirmMarginSec] after the wake proves there was nothing more
/// to come, so it confirms the wake exactly as the edge would have. It only
/// confirms: settling (and so the readiness pin) still waits on
/// [overnightSettled], unchanged.
RecoveryState? recoveryStateOf({
  required int? wakeSec,
  required int dataEdgeSec,
  int? nowSec,
  int? drainedEmptyAtSec,
}) {
  if (overnightSettled(
      sleepOffsetSec: wakeSec, dataEdgeSec: dataEdgeSec, nowSec: nowSec)) {
    return RecoveryState.finalReady;
  }
  if (wakeSec == null) return null;
  final confirmEdge = drainedEmptyAtSec != null && drainedEmptyAtSec > dataEdgeSec
      ? drainedEmptyAtSec
      : dataEdgeSec;
  return confirmEdge >= wakeSec + kWakeConfirmMarginSec
      ? RecoveryState.provisional
      : RecoveryState.nightInProgress;
}

/// Whether a night is a plausible MAIN night to freeze (see [kMinPinWakeHour]).
bool pinnableNight({required int wakeSec, int? onsetSec}) {
  final wake = DateTime.fromMillisecondsSinceEpoch(wakeSec * 1000);
  if (wake.hour < kMinPinWakeHour) return false;
  return onsetSec == null || wakeSec - onsetSec >= kMinPinSleepSec;
}

/// The cross-day inputs an importer fills with its vendor's own scores.
const _crossDayVendorScoreKeys = [
  'rhr',
  'rmssd',
  'rmssd_dev',
  'readiness',
  'resp_rate',
  'skin_temp_z',
];

/// The frozen morning readiness headline that should be persisted/surfaced for
/// [today], given the current pin and a fresh look at today's live readiness and
/// whether today's overnight is genuinely COMPLETE. Pure so the freeze semantics
/// are unit-tested without the derive/DB machinery.
///
/// - Not yet a complete overnight → no pin (the headline tracks the live value).
/// - First complete overnight → pin the live value.
/// - Later same-day looks → keep the FIRST pin (the whole point: no daytime
///   drift — a re-derive that would RAISE or LOWER the score is ignored).
/// - A new day → the prior day's pin no longer applies; re-pins once the new
///   day's overnight completes.
/// - Same day, but the night's wake [wakeSec] moved a margin or more from the
///   pinned one → a different sleep block is now the night (segmentation only
///   bridges gaps under an hour, so a long mid-night awakening settles the
///   first block, then a later one takes over as main sleep). Re-pins once that
///   night settles; until then the old pin holds.
@visibleForTesting
({String day, int value, int? wakeSec})? nextFrozenHeadline({
  required String today,
  required bool overnightComplete,
  required int? liveReadiness,
  required ({String day, int value, int? wakeSec})? current,
  int? wakeSec,
  int? onsetSec,
}) {
  // A pin with no wake (written by an older build) cannot say which night it
  // is, so a night that does know its wake replaces it once that night settles.
  final sameNight = current != null &&
      current.day == today &&
      (wakeSec == null ||
          (current.wakeSec != null &&
              (wakeSec - current.wakeSec!).abs() < kPinWakeToleranceSec));
  final pinnable =
      wakeSec == null || pinnableNight(wakeSec: wakeSec, onsetSec: onsetSec);
  // A re-derive can shrink the same night below a main night (onset moved);
  // its old pin no longer describes a pinnable night, so it is not held.
  if (sameNight) return pinnable ? current : null; // pinned; hold
  if (overnightComplete && pinnable && liveReadiness != null) {
    // first complete settle of this night → pin
    return (day: today, value: liveReadiness, wakeSec: wakeSec);
  }
  if (current != null && current.day == today) return current;
  return null; // nothing to pin yet for today
}

/// Composes one substrate-loader page's `decoded_onehz` rows into the frames
/// the derive worker actually decodes — SIGNAL-LEVEL ownership, not row-level.
///
/// `decoded_onehz`'s key is `(device_id, ts_ms)`, so a contended second can
/// have one row per paired device, each carrying hr AND accel AND ppg AND
/// skin-temp together. A row is admitted by its hr1Hz ownership (hr/rr live
/// nowhere else), but accel1Hz/ppgRedIr/skinTempRaw ride along in that same
/// row — and a user can rank a DIFFERENT device for those via
/// `signal_priority` (the device-priority screen, `LocalDb.setSignalPriority`)
/// without that ranking ever taking effect, because the whole row followed
/// whichever device won hr1Hz. This splices each field group in from
/// whichever row that signal's OWN ownership actually names, when that
/// device has a row at this second — never fabricated, just re-attributed.
///
/// A single-device day, or a signal never actually contended for a given
/// second, never enters the splice path (`group.length < 2` / same owner
/// short-circuits to the row unchanged) — byte-identical to before this
/// existed. `@visibleForTesting` so the splice logic is checkable directly,
/// without staging a whole night through the derive/DB machinery.
@visibleForTesting
List<Map<String, dynamic>> composeOneHzFrames(
  List<Map<String, dynamic>> decodedRows,
  Map<InputSignal, List<OwnedSpan>> ownership,
) {
  final oneHzSpans = ownership[InputSignal.hr1Hz] ?? const <OwnedSpan>[];
  final accelSpans = ownership[InputSignal.accel1Hz] ?? const <OwnedSpan>[];
  final ppgSpans = ownership[InputSignal.ppgRedIr] ?? const <OwnedSpan>[];
  final skinTempSpans = ownership[InputSignal.skinTempRaw] ?? const <OwnedSpan>[];
  // Ownership resolves a span per signal even on a single-device install, so
  // empty spans alone never catch that case: with one device in the page every
  // splice below returns its base row.
  final device = decodedRows.isEmpty ? null : decodedRows.first['device_id'];
  if ((accelSpans.isEmpty && ppgSpans.isEmpty && skinTempSpans.isEmpty) ||
      decodedRows.every((r) => r['device_id'] == device)) {
    // Nothing to splice — skip the grouping allocation entirely and fall back
    // to the plain row filter.
    if (oneHzSpans.isEmpty) return decodedRows;
    return [
      for (final r in decodedRows)
        if (_ownedBy(oneHzSpans, r)) r,
    ];
  }

  final byRecTs = <int, List<Map<String, dynamic>>>{};
  for (final r in decodedRows) {
    final ts = (r['rec_ts'] as num?)?.toInt();
    if (ts != null) byRecTs.putIfAbsent(ts, () => []).add(r);
  }

  Map<String, dynamic> splice(
    Map<String, dynamic> base,
    List<OwnedSpan> spans,
    List<String> cols,
  ) {
    final group = byRecTs[(base['rec_ts'] as num).toInt()]!;
    if (spans.isEmpty || group.length < 2) return base;
    final baseDeviceId = base['device_id'] as String? ?? LocalDb.kPrimaryDeviceId;
    final owner = spanAt(spans, (base['rec_ts'] as num).toInt())?.deviceId;
    if (owner == null || owner == baseDeviceId) return base;
    Map<String, dynamic>? ownerRow;
    for (final r in group) {
      if ((r['device_id'] as String? ?? LocalDb.kPrimaryDeviceId) == owner) {
        ownerRow = r;
        break;
      }
    }
    if (ownerRow == null) return base;
    // COPY THE WHOLE GROUP, including a null column — `device_coverage`
    // declares `ppgRedIr` when EITHER raw PPG channel is present (db.dart),
    // so the owner's row can carry one channel and not the other, and both
    // skin-temp columns are independently nullable. Copying only the
    // non-null columns left the base (wrong device's) value sitting in the
    // other column, combining fields from two devices in one frame.
    //
    // ponytail: `device_family`/`device_id` are deliberately NOT re-stamped
    // here — the returned frame still carries the hr1Hz owner's. `_families`
    // (derive_prepare.dart)'s day-wide family singleton, which
    // `calibrationFor`/`estimatedMaxHr` read for ENMO-cut and HR-max
    // constants, is therefore keyed off whichever device won hr1Hz, not off
    // whoever actually supplied a spliced accel1Hz reading. A gen4+gen5
    // pairing where the user ranks a DIFFERENT device for accel1Hz than for
    // hr1Hz can apply the hr-owner's family calibration to the other
    // family's accel — narrower than the row-level bug this fix closes (it
    // needs both a cross-family pairing AND divergent per-signal priority),
    // but real. Upgrade path: thread a per-signal device/family map through
    // `Substrate` (a new field per anchor signal, not the single
    // `deviceFamily`) to the ENMO/HR-max call sites — real scope, deferred
    // rather than rushed into this fix.
    return {...base, for (final c in cols) c: ownerRow[c]};
  }

  return [
    for (final r in decodedRows)
      if (_ownedBy(oneHzSpans, r))
        splice(
          splice(
            splice(r, accelSpans, const ['ax', 'ay', 'az']),
            ppgSpans,
            const ['spo2_red_raw', 'spo2_ir_raw'],
          ),
          skinTempSpans,
          const ['skin_temp_raw', 'skin_temp_cand', 'skin_temp_c'],
        ),
  ];
}

bool _ownedBy(List<OwnedSpan> spans, Map<String, dynamic> r) {
  if (spans.isEmpty) return true;
  final owner = spanAt(spans, (r['rec_ts'] as num).toInt())?.deviceId;
  if (owner == null) return true;
  return owner == (r['device_id'] as String? ?? LocalDb.kPrimaryDeviceId);
}

/// The index where [rows]' trailing `rec_ts` group starts — 0 when every row
/// shares one second, `rows.length - 1` when the last row's second is alone.
///
/// `rows` must already be rec_ts-ascending (`decodedOneHzBatchByRecTsRange`'s
/// own order, and the substrate loader's `carry ++ page` concatenation
/// preserves it — carry only ever holds rows from an EARLIER page). Used to
/// hold a contended second's trailing rows back to the next page rather than
/// splicing `composeOneHzFrames` against a group `decodedOneHzBatchByRecTsRange`'s
/// LIMIT happened to cut in half. `@visibleForTesting` so the boundary walk
/// is checkable without staging a 2000-row page through the DB.
@visibleForTesting
int trailingRecTsGroupStart(List<Map<String, dynamic>> rows) {
  final boundaryTs = (rows.last['rec_ts'] as num).toInt();
  var i = rows.length - 1;
  while (i > 0 && (rows[i - 1]['rec_ts'] as num).toInt() == boundaryTs) {
    i--;
  }
  return i;
}

/// Test seam: the rolling baseline window the readiness computation actually
/// runs against, loaded exactly as production does. Exposed to assert the read
/// path ignores a polluted `rolling_artifact` and rebuilds from `metric_series`.
@visibleForTesting
Future<List<double>> debugBaselineWindow(String key) async =>
    (await _BaselineHistoryCache.load()).values(key);

/// The `quiet_hrr` levels before [date] a day of [deviceFamily] is priced on:
/// the same per-method-family read the day derive makes, for callers outside
/// a sweep (a saved session, the live gauge) and the repass gates below.
Future<List<double>> quietHrrLevelsBefore(
        String date, String? deviceFamily) async =>
    (await _BaselineHistoryCache.load(only: const ['quiet_hrr']))
        .valuesBefore('quiet_hrr', date,
        family: DerivationEngine._baselineFamily('quiet_hrr', deviceFamily));

/// Test seam: resolve the shared movement floor for [dayId] against the
/// stored baseline history, exactly as a day derive does.
@visibleForTesting
Future<double?> debugFrozenMovementFloor(String dayId) async =>
    DerivationEngine._frozenMovementFloor(
        await _BaselineHistoryCache.load(), dayId);

/// Test seam: the EXACT per-day baseline windows one derivation sweep would feed
/// the readiness pass, in dispatch order (`orderedDays` is newest-first).
///
/// Pins the two properties the sweep path must have — the snapshot is loaded
/// ONCE and never mutated as days complete, and each day's window self-excludes
/// that day's own date. Both were violated by the old `appendScalars` sweep.
@visibleForTesting
Future<List<List<double>>> debugSweepBaselineWindows(
  String key,
  List<String> orderedDays, {
  String? deviceFamily,
}) async {
  final history = await _BaselineHistoryCache.load();
  return [
    for (final day in orderedDays)
      history.valuesBefore(key, day,
          family: DerivationEngine._baselineFamily(key, deviceFamily)),
  ];
}

/// Test seam: one day_result row + payload as the cross-day record.
@visibleForTesting
Map<String, dynamic>? debugCrossDayRecord(
        Map<String, dynamic> row, Map<String, dynamic> payload) =>
    DerivationEngine._crossDayRecord(row, payload);

/// Test seam: the baseline signature [DerivationEngine.rescanRecent] gates on,
/// rebuilt from the current `metric_series`.
@visibleForTesting
Future<String> debugBaselineSignature() async =>
    (await _BaselineHistoryCache.load()).toArtifactJson()['signature']
        as String;

/// How long the device has to sit in a new timezone (>=3h from the guard's
/// baseline) before a heavy pass releases the travel hold on its own. Long
/// enough that a layover or a same-day hop does not trigger it.
const int kTzTravelSettleMs = 24 * 60 * 60 * 1000;
const int _tzJumpThresholdMin = 180;

/// One step of the timezone-travel guard, pure so it can be tested without a
/// database or a real clock. [stored] is the decoded `tz_travel_guard`
/// payload; `write` is what to persist (null = leave it as it is).
///
/// `offset_min` is the baseline zone and only moves when no jump stands.
/// While one does, `away_offset_min`/`away_since_ms` record which zone the
/// device is in and since when, so the hold can end once that zone has
/// stood for [kTzTravelSettleMs] instead of waiting for a manual restage.
@visibleForTesting
({bool held, bool settled, Map<String, Object?>? write}) evaluateTzTravelGuard({
  required Map<dynamic, dynamic>? stored,
  required int nowOffsetMin,
  required int nowMs,
}) {
  final lastOffsetMin = (stored?['offset_min'] as num?)?.toInt();
  final jumped = lastOffsetMin != null &&
      (nowOffsetMin - lastOffsetMin).abs() >= _tzJumpThresholdMin;
  if (!jumped) {
    return (
      held: false,
      settled: false,
      write: {'offset_min': nowOffsetMin},
    );
  }
  final awayOffsetMin = (stored?['away_offset_min'] as num?)?.toInt();
  final awaySinceMs = (stored?['away_since_ms'] as num?)?.toInt();
  // A different away zone (a second hop) or a clock that went backwards
  // restarts the wait rather than counting time spent somewhere else.
  if (awayOffsetMin != nowOffsetMin ||
      awaySinceMs == null ||
      awaySinceMs > nowMs) {
    return (
      held: true,
      settled: false,
      write: {
        'offset_min': lastOffsetMin,
        'away_offset_min': nowOffsetMin,
        'away_since_ms': nowMs,
      },
    );
  }
  return (
    held: true,
    settled: nowMs - awaySinceMs >= kTzTravelSettleMs,
    write: null,
  );
}

@visibleForTesting
({List<String> days, String reason}) selectLightDeriveDays({
  required Set<String> rawDays,
  required List<String> pendingDays,
  required String today,
}) {
  if (rawDays.contains(today) && pendingDays.contains(today)) {
    return (days: [today], reason: 'today-priority');
  }
  return (days: [pendingDays.last], reason: 'latest-pending');
}

class _DeriveScope {
  final bool fullHistory;
  final List<String> targetDays;
  final String reason;

  /// EVERY day label that still has 1 Hz substrate on disk — not just the ones
  /// this pass targets. The raw-prune guard needs the whole set: a day that
  /// aged out of the light scope while still un-derived is exactly the day
  /// whose raw must not be deleted, and it is by definition not in
  /// [targetDays]. Comes free from the `decodedRecTsMaxByDay()` that selects
  /// the scope, so nothing extra is queried for it.
  final List<String> rawDays;

  const _DeriveScope({
    required this.fullHistory,
    required this.targetDays,
    required this.reason,
    this.rawDays = const [],
  });
}

/// One (date, value) sample of a baseline series.
typedef _DatedValue = ({String date, double value});

class _BaselineHistoryCache {
  _BaselineHistoryCache(this._series, [this._families = const {}])
      : _prefixMax = {
          for (final entry in _series.entries)
            entry.key: _buildPrefixMax(entry.value),
        };

  /// `_prefixMax[key][i]` = the largest value among `_series[key][0..i]`
  /// inclusive. Built once here (the series is frozen for the sweep) so
  /// [maxBefore] can answer in O(log n) instead of rescanning the whole
  /// series on every call — a full-history rescan per target day, per
  /// baseline key, made a sweep over N days of history O(N²).
  static List<double> _buildPrefixMax(List<_DatedValue> series) {
    final out = List<double>.filled(series.length, 0);
    var best = double.negativeInfinity;
    for (var i = 0; i < series.length; i++) {
      if (series[i].value > best) best = series[i].value;
      out[i] = best;
    }
    return out;
  }

  /// The count of entries in [series] (sorted ascending by date) whose date
  /// is strictly before [beforeDate] — i.e. the exclusive end index of the
  /// "before" window. Binary search: [series] is immutable for the sweep and
  /// already date-ascending (see [_series]'s doc comment).
  static int _beforeIndex(List<_DatedValue> series, String beforeDate) {
    var lo = 0, hi = series.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (series[mid].date.compareTo(beforeDate) < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  final Map<String, List<double>> _prefixMax;

  /// `key -> date -> method family` of each stored value (`metric_method`,
  /// else the day's stamped device family). BASELINES ARE PER METHOD FAMILY:
  /// a day derived from a 1-min wearable is scored only against 1-min days,
  /// a band day only against band days. A date with no family is never
  /// foreign (unknown is not a seam), and a band-only history has nothing to
  /// exclude, so it reads exactly as before.
  final Map<String, Map<String, String>> _families;
  final Map<String, List<_DatedValue>> _byFamily = {};

  /// The wearable's and the band's newest rows, read once per pass (this
  /// cache lives exactly one pass) for [_agingEdgeFor]: the wearable read
  /// scans its whole HR history, too much to repeat for every day.
  Future<int?>? _wearableEdge, _bandEdge;

  /// [key]'s series restricted to [family] (see [_families]); the whole
  /// series when nothing in it is of another family.
  List<_DatedValue> _seriesFor(String key, String? family) {
    final all = _series[key] ?? const <_DatedValue>[];
    final fams = _families[key];
    // A day of no single family (a strap swap, legacy rows) is a band's, so
    // its baselines are the band's method family: a wearable's days never
    // reach them. A band-only history is all that family (or unstamped), so
    // it still reads whole.
    if (family == null && key != 'skin_temp_adc') {
      family = methodFamily('gen4');
    }
    // A wearable's skin temperature takes only the nights stamped as that
    // device's: an unstamped day (written before the stamp existed) is most
    // likely a band's, in another sensor's unit.
    bool wearable(String? f) => isWearableFamily(f);
    final strict = key == 'skin_temp_adc' && wearable(family);
    // A day of no single family (a strap swap, legacy rows) is a band's, and
    // a band's skin temperature never takes a wearable's nights either.
    if (key == 'skin_temp_adc' &&
        family == null &&
        fams != null &&
        fams.values.any(wearable)) {
      return _byFamily.putIfAbsent('$key|', () => [
            for (final v in all)
              if (!wearable(fams[v.date])) v,
          ]);
    }
    if (!strict &&
        (family == null ||
            fams == null ||
            fams.values.every((f) => f == family))) {
      return all;
    }
    return _byFamily.putIfAbsent('$key|$family', () => [
          for (final v in all)
            if ((fams?[v.date] ?? (strict ? null : family)) == family) v,
        ]);
  }

  /// The baseline series this cache carries, keyed by `metric_series.key`.
  static const List<String> keys = [
    'ln_rmssd',
    'rmssd',
    'rhr',
    'resp_rate',
    'skin_temp_adc',
    'enmo_median_night',
    'readiness',
    // The readiness composite z — later days' scores are calibrated against
    // its spread (`calibratedReadinessScore`).
    'readiness_z',
    // PE-1: an admitted wearable's own night RMSSD (ln), its own baseline.
    'ln_rmssd_dev',
    // Per-day high quantile of the calibration-invariant dynamic accel
    // amplitude. The 1 Hz activity estimator's floor is anchored on the MEDIAN
    // of this series across trailing days, never on a same-day value: a
    // single-day threshold collapses on a quiet day and passes everything,
    // which is the mirror image of the absolute-constant failure it replaced.
    'dyn_p90',
    // TS-03 — the per-day OBSERVED heart-rate ceiling (bpm). Not a baseline
    // like the rest: nothing is z-scored against it and it is never averaged.
    // It rides in this cache because it is a `metric_series` key the day's
    // derive needs the PRIOR days' values of, which is exactly what this
    // snapshot is (see [maxBefore]).
    'hr_ceiling_bpm',
    // Each day's own quiet-waking level (median wake %HRR). Strain is priced
    // against the median of the PRIOR days' values — a trait, never the day
    // under test. Unitless, so no family-seam mask applies.
    'quiet_hrr',
  ];

  /// DATED baseline samples, ascending by date, one entry per day (metric_series
  /// is keyed `(date, key)` with REPLACE, so it is structurally de-duplicated).
  ///
  /// IMMUTABLE for the lifetime of one derivation sweep. There is deliberately
  /// no mutator: the previous `appendScalars` mutated this shared snapshot as
  /// each day of a sweep finished, which re-introduced exactly the duplicate-day
  /// pollution the load path was rewritten to prevent — `load()` had ALREADY
  /// read the persisted values of the days about to be re-derived, so appending
  /// each finished day again (and evicting a real old day to stay at 28) left
  /// later days in the sweep reading a window with up to 21 duplicated recent
  /// values in descending date order. Median/MAD then collapsed toward the
  /// repeated value and readiness went blank/wrong — the load-path bug, moved
  /// into the sweep path. A sweep now reads ONE frozen snapshot, and each day
  /// derives its own window from it by date.
  final Map<String, List<_DatedValue>> _series;

  /// Load the rolling baseline window that feeds the readiness/illness
  /// computations. This ALWAYS rebuilds from `metric_series` — the canonical
  /// scalar store, keyed `(date, key)` with REPLACE, so it is structurally one
  /// value per day.
  ///
  /// We deliberately do NOT trust the persisted `rolling_artifact` for history.
  /// That artifact was written from an in-memory cache with no day identity, so
  /// repeated same-day re-derives could stack duplicate copies of today into the
  /// window; once enough slots matched, the readiness composite's robust z-score
  /// hit MAD=0 and went absent — the blank readiness ring. A polluted artifact
  /// is still valid JSON, so trusting it on read would let that pollution reach
  /// the computation on the first post-upgrade derive (and, when every day is
  /// finalized and `run()` does no work, forever). Rebuilding from the
  /// de-duplicated store on every load makes the read path immune and self-heals
  /// any already-polluted install.
  ///
  /// NOTE ON THE QUERY: `LocalDb.metricSeries(key)` with NO `limit` is the whole
  /// series, `date ASC` — the dates are what make a per-day `date < target`
  /// window possible at all. It must NOT be given a `limit` (that is `date ASC
  /// LIMIT n`, i.e. the OLDEST n — the opposite of a trailing window); the
  /// trailing window is taken here, in Dart, per target day.
  ///
  /// IMPORTED DAYS ARE EXCLUDED. `LocalDb.isMeasuredDay` kept another vendor's
  /// export from OVERWRITING a measured day, but nothing kept it out of the
  /// window on the way back in: a WHOOP or cloud import writes real
  /// `metric_series` rows for `rhr`, `rmssd`, `readiness` and `resp_rate`, and
  /// this load read them like any other day. Their scores are a different
  /// algorithm's output over a different (or no) substrate, so blending them in
  /// moves the median every personal z-score is taken against — silently, for
  /// as long as the window is, and worst exactly when someone imports their
  /// history on day one and has nothing else in the window at all.
  ///
  /// The mask is taken ONCE per load and applied to every key, because the
  /// query behind it scans day bundles (see [LocalDb.importedDates]).
  ///
  /// A SECOND, NARROWER MASK rides along: days measured by a different BAND
  /// FAMILY, applied only to [LocalDb.familySeamKeys]. That one is not about a
  /// foreign algorithm — it is this app's own maths over a sensor whose units
  /// differ (`skin_temp_adc` is a gen4 ADC count on one side of a strap swap
  /// and a gen5 centi-degree on the other), so it is masked PER-METRIC rather
  /// than blanket: a family seam that only makes a number noisier (RHR, RMSSD)
  /// stays in the window. Empty for a user who has never changed generation,
  /// which is why it moves no number today.
  /// [only] limits the per-key series reads to those keys, and skips the family
  /// seam scan when none of them is a seam key. The imported mask and the
  /// version/family reads still run: the quiet gates need both to price a day
  /// on its own method family.
  static Future<_BaselineHistoryCache> load({List<String>? only}) async {
    final keys = only ?? _BaselineHistoryCache.keys;
    final imported = await LocalDb.importedDates();
    final foreignFamily = keys.any(LocalDb.familySeamKeys.contains)
        ? await LocalDb.foreignFamilyDates(ignore: kWearableFamilies)
        : const <String>{};
    final versions = await LocalDb.metricSeriesVersions();
    Future<List<_DatedValue>> hist(String key) async {
      final rows = await LocalDb.metricSeries(key);
      final admitted = key == 'skin_temp_adc'
          ? skinTempAdmittedDates([
              for (final r in rows)
                if (r['date'] case final String d) d
            ], imported, foreignFamily, versions)
          : null;
      final seam = {
        if (LocalDb.familySeamKeys.contains(key)) ...foreignFamily,
      };
      final out = <_DatedValue>[];
      for (final row in rows) {
        final date = row['date'];
        final value = row['value'];
        if (date is! String || date.isEmpty || value is! num) continue;
        if (imported.contains(date) || seam.contains(date)) continue;
        if (admitted != null && !admitted.contains(date)) continue;
        out.add((date: date, value: value.toDouble()));
      }
      return out;
    }

    final loaded = await Future.wait([for (final k in keys) hist(k)]);
    // Each value's method family (see [_families]).
    final dayFamily = <String, String>{
      for (final r in versions)
        if (r['date'] case final String d)
          if (methodFamily(r['device_family'] as String?) case final String f)
            d: f,
    };
    final families = <String, Map<String, String>>{
      for (final k in keys)
        k: {...dayFamily, ...await LocalDb.metricFamilies(k)},
    };
    // A wearable's skin temperature is its own sensor's unit and site (a
    // ring's finger in centi-°C is not another ring's, nor a band's wrist),
    // so its baseline is that device family's nights, not the resolution's
    // (see [_seriesFamily]). Band days keep their method family.
    for (final r in versions) {
      final d = r['date'], f = r['device_family'] as String?;
      if (d is String && isWearableFamily(f)) {
        families['skin_temp_adc']?[d] = f!;
      }
    }
    return _BaselineHistoryCache({
      for (var i = 0; i < keys.length; i++) keys[i]: loaded[i],
    }, families);
  }

  /// The trailing [_baselineWindowDays] values for [key], oldest→newest.
  ///
  /// This is the WHOLE window including the newest day; it backs the persisted
  /// rolling artifact + the rescan signature, which describe "the baseline as it
  /// currently stands". Per-day derivation must use [valuesBefore] instead.
  List<double> values(String key) => _trailing(_series[key] ?? const []);

  /// The trailing [_baselineWindowDays] values for [key] STRICTLY BEFORE
  /// [beforeDate] (`date < ?`), oldest→newest — the baseline for deriving the
  /// day labelled [beforeDate].
  ///
  /// SELF-EXCLUSION IS THE POINT. The previous derive of the same day has
  /// already written its own row to `metric_series`, so an unfiltered trailing
  /// window contained TODAY: every light pass after the first z-scored today's
  /// RHR/HRV/temp against a baseline that already contained today (pulling the
  /// baseline toward the value under test and understating a genuinely
  /// off day), and the lnRMSSD stack — which is contractually handed
  /// `[...history, today]` and takes all-but-last as its baseline — counted it
  /// a second time. v38 fixed precisely this self-inclusion inside analytics;
  /// this is the same defect at the edge layer that feeds it. Dates strictly
  /// AFTER the target are excluded too: a baseline is prior days, and a backfill
  /// sweep must not let later days leak into an older day's baseline (which
  /// would also make the result depend on sweep order).
  /// The set of dates that actually have a stored value for [key].
  ///
  /// Used to detect wear GAPS: a date with no `dyn_p90` row means the band
  /// produced no usable motion that day.
  Set<String> datesFor(String key) => {
        for (final s in _series[key] ?? const <_DatedValue>[]) s.date,
      };

  /// The LARGEST value of [key] over every stored day strictly before
  /// [beforeDate], or null when there is none.
  ///
  /// Deliberately NOT windowed to the trailing 28 like [valuesBefore]: this
  /// backs "highest we've seen", and a ceiling that silently drops out of the
  /// window would move every zone boundary in the app with nothing on screen
  /// saying why. The date it happened is shown next to it, so an old one is
  /// visible rather than anonymous.
  double? maxBefore(String key, String beforeDate, {String? family}) {
    final series = _seriesFor(key, family);
    final end = _beforeIndex(series, beforeDate);
    if (end == 0) return null;
    if (!identical(series, _series[key])) {
      return series.take(end).map((v) => v.value).reduce(math.max);
    }
    // Every key present in _series has a matching _prefixMax entry by
    // construction (built together in the constructor from the same
    // entries) — this is unreachable today, but `?[...]` costs nothing and
    // survives a future refactor that builds one map without the other.
    return _prefixMax[key]?[end - 1];
  }

  /// The first [n] stored values of [key] with their dates, oldest first
  /// (fewer when fewer exist).
  List<_DatedValue> leading(String key, int n) {
    final series = _series[key] ?? const <_DatedValue>[];
    return series.length <= n ? series : series.sublist(0, n);
  }

  List<double> valuesBefore(String key, String beforeDate, {String? family}) {
    final series = _seriesFor(key, family);
    final end = _beforeIndex(series, beforeDate);
    final from = _windowStart(key, series, beforeDate, end);
    return [for (var i = from; i < end; i++) series[i].value];
  }

  /// Start of the 28-row window ending at [end]. `quiet_hrr` is also bounded
  /// to 28 CALENDAR days: its doc says "trailing 28 days", and after a wear
  /// gap the last 28 rows are weeks-old levels passed off as current.
  static int _windowStart(
      String key, List<_DatedValue> series, String beforeDate, int end) {
    var from = end <= _baselineWindowDays ? 0 : end - _baselineWindowDays;
    if (key == 'quiet_hrr') {
      final cutoff = dayLabelBefore(beforeDate, ana.quietHrrWindowDays);
      if (cutoff == null) return from;
      while (from < end && series[from].date.compareTo(cutoff) < 0) {
        from++;
      }
    }
    return from;
  }

  /// The `yyyy-MM-dd` dates of exactly the entries [valuesBefore] returns for
  /// the same arguments, index for index. A rows window can't tell a night
  /// from yesterday from one three weeks back across a wear gap; the dates
  /// let a calendar-windowed baseline drop the stale ones.
  List<String> datesBefore(String key, String beforeDate, {String? family}) {
    final series = _seriesFor(key, family);
    final end = _beforeIndex(series, beforeDate);
    final from = _windowStart(key, series, beforeDate, end);
    return [for (var i = from; i < end; i++) series[i].date];
  }

  static List<double> _trailing(List<_DatedValue> samples) {
    final from = samples.length <= _baselineWindowDays
        ? 0
        : samples.length - _baselineWindowDays;
    return [for (var i = from; i < samples.length; i++) samples[i].value];
  }

  /// The dated quiet levels [_quietFingerprint] covers, newest included, as
  /// `[date, value]` pairs: what [rescanRecent] compares against the list it
  /// stored last time to find the days whose strain window moved.
  List<List<Object>> quietWindowEntries() {
    final series = _series['quiet_hrr'] ?? const <_DatedValue>[];
    const span = _rescanWindowDays + _baselineWindowDays + 1;
    final from = series.length <= span ? 0 : series.length - span;
    return [
      for (var i = from; i < series.length; i++)
        [series[i].date, series[i].value],
    ];
  }

  /// Every history value a derive of [date] can read, hashed: each series'
  /// entries strictly before [date] with their method family (the windows
  /// `valuesBefore`/`maxBefore` serve), plus every `dyn_p90` entry, whose
  /// dates the frozen movement floor reads whole. Days after [date] are left
  /// out, so today's values moving through the day do not unsettle the days
  /// before it.
  ///
  /// Kept per day: the series never change for this cache's lifetime, and
  /// every derived day is fingerprinted twice.
  String inputsBefore(String date) =>
      _inputsBefore[date] ??= _hashInputsBefore(date);

  final Map<String, String> _inputsBefore = {};

  String _hashInputsBefore(String date) {
    final b = StringBuffer();
    for (final key in _series.keys.toList()..sort()) {
      final series = _series[key]!;
      final fams = _families[key];
      final end =
          key == 'dyn_p90' ? series.length : _beforeIndex(series, date);
      b.write('|$key:');
      for (var i = 0; i < end; i++) {
        final v = series[i];
        b
          ..write(v.date)
          ..write('=')
          ..write(v.value)
          ..write('@')
          ..write(fams?[v.date] ?? '')
          ..write(',');
      }
    }
    return sha1.convert(utf8.encode(b.toString())).toString();
  }

  /// Strain's quiet-waking level is a baseline too, and [rescanRecent] has to
  /// re-price the recent days when ANY of their windows moves — a count and a
  /// median of the whole series do not see that: each day is priced on the
  /// median of the days strictly BEFORE it, so a value can change under one
  /// day's window while the overall count and median stay put (e.g. yesterday
  /// .15 → .25 in [.10,.10,.20,.20,.20,.15,.30] moves today's baseline .175 →
  /// .20 and leaves both unchanged). So this fingerprints the DATED entries
  /// themselves — every one that can sit in the window of a day the rescan
  /// covers: the [_rescanWindowDays] + [_baselineWindowDays] stored days
  /// before the newest.
  ///
  /// THE NEWEST IS LEFT OUT while no stored day comes after it. It is then
  /// normally today's, rewritten on every light derive as the wake series
  /// grows, and no day yet sits on a window holding it. Hashing it re-ran the
  /// whole rescan window on every heavy pass for nothing. Once ANY baseline
  /// series has a later day (one too short to write its own level, say, which
  /// may already be finalized), that day was priced on it, so it is hashed.
  String _quietFingerprint() => _datedFingerprint('quiet_hrr');

  /// [_quietFingerprint]'s rule for any trailing-window series: every dated
  /// value an earlier day's window can see, newest excluded until a later day
  /// exists.
  String _datedFingerprint(String key) {
    final series = _series[key] ?? const <_DatedValue>[];
    const span = _rescanWindowDays + _baselineWindowDays;
    final newest = series.isEmpty ? null : series.last.date;
    final laterDay = newest != null &&
        _series.entries.any((e) =>
            e.key != key &&
            e.value.isNotEmpty &&
            e.value.last.date.compareTo(newest) > 0);
    final end = series.isEmpty ? 0 : series.length - (laterDay ? 0 : 1);
    final from = end <= span ? 0 : end - span;
    final dated = [
      for (var i = from; i < end; i++)
        '${series[i].date}=${series[i].value.toStringAsFixed(6)}',
    ].join(',');
    return sha1.convert(utf8.encode(dated)).toString().substring(0, 12);
  }

  Map<String, dynamic> toArtifactJson() {
    double? avg(List<double> xs) {
      if (xs.isEmpty) return null;
      return xs.reduce((a, b) => a + b) / xs.length;
    }

    String fmt(double? v) => v == null ? 'na' : (v * 100).round().toString();
    final rhr = values('rhr');
    final rmssd = values('rmssd');
    final temp = values('skin_temp_adc');
    final resp = values('resp_rate');
    final readiness = values('readiness');
    // PE-1's device night RMSSD feeds readiness too, dated like the quiet
    // levels (a reshuffle that keeps the median still moves a day's window).
    // Only when the series has values: a band-only install's signature reads
    // exactly as before.
    final hasDev = (_series['ln_rmssd_dev'] ?? const []).isNotEmpty;
    final signature =
        'v$kAlgoVersion|n${rhr.length}|rhr${fmt(_median(rhr))}|rmssd${fmt(_median(rmssd))}'
        '|temp${fmt(_median(temp))}|resp${fmt(_median(resp))}'
        '${hasDev ? '|dev${_datedFingerprint('ln_rmssd_dev')}' : ''}'
        // Strain reads the trailing nights' resting HR itself now, so a moved
        // night with the same count and median still moves a day's reference.
        // Before `|q`: a quiet-only change is told apart by cutting there.
        '|r${_datedFingerprint('rhr')}'
        '|q${_quietFingerprint()}';
    return {
      'algo_version': kAlgoVersion,
      'signature': signature,
      'series': {
        'ln_rmssd': values('ln_rmssd'),
        'rmssd': rmssd,
        'rhr': rhr,
        'resp_rate': resp,
        'skin_temp_adc': temp,
        'readiness': readiness,
      },
      'rolling': {
        'rhr': avg(rhr),
        'rmssd': avg(rmssd),
        'readiness': avg(readiness),
        'n': rhr.length,
      },
    };
  }
}

/// Background re-trigger window: how far back from the DATA EDGE a
/// baseline-dirty rescan re-derives days (including finalized ones). Kept ≤ the
/// raw-retention window so every day in scope still has raw to re-derive from;
/// older days simply aren't in the substrate and are naturally excluded.
const int _rescanWindowDays = 21;

/// Per-day-local page/row accumulator for the prepare stage (see
/// `_prepareTargetDay`/`_loadSubstrateRange`). Deliberately NOT shared
/// `_diag` state — under concurrent per-day processing, multiple days
/// resetting/incrementing the same shared counters would race and produce
/// garbage diagnostics. Each day gets its own instance; only the final
/// per-day total is merged into the shared running max, once.
class _PrepareStats {
  int pages = 0;
  int rows = 0;
}

class _PrepareUnion {
  RetainedSubstrate? load;
  Substrate? search;
  Map<InputSignal, List<OwnedSpan>> ownership = const {};
  Map<InputSignal, List<String>> priority = const {};
}

/// Run [worker] over [items] with at most [concurrency] running at once. Each
/// of up to [concurrency] "lanes" pulls the next unclaimed item as soon as
/// it's free — a mix of fast (empty/mostly-empty day) and slow (heavy
/// backlog day) items keeps every lane continuously busy, rather than
/// lock-stepping in fixed-size batches where one slow item stalls an entire
/// batch. Pure orchestration: no DB/isolate awareness of its own — every
/// caller in this file catches errors INSIDE [worker] itself (a day that
/// fails is marked skipped and processing continues), so a throwing [worker]
/// is not part of the normal contract here, but note that (per
/// `Future.wait`'s default behavior) an uncaught throw would propagate out
/// and NOT stop already-in-flight sibling lanes from completing their
/// current item first.
///
/// This is the ONE place run()/runDays()/rescanRecent() get their real,
/// multi-core parallelism from — replacing what used to be a fully
/// sequential `for` loop that left every core but one idle during a
/// multi-day backlog sweep.
@visibleForTesting
Future<void> runWithConcurrency<T>(
  List<T> items,
  int concurrency,
  Future<void> Function(T item) worker,
) async {
  if (items.isEmpty) return;
  final poolSize = math.min(concurrency, items.length).clamp(1, items.length);
  var nextIndex = 0;
  Future<void> lane() async {
    while (true) {
      final myIndex = nextIndex;
      if (myIndex >= items.length) return;
      nextIndex++; // no `await` since the read above — atomic claim
      await worker(items[myIndex]);
    }
  }

  await Future.wait(List.generate(poolSize, (_) => lane()));
}

/// Minimal async mutex: serializes read-modify-write sections that concurrent
/// day workers ([runWithConcurrency]) would otherwise interleave.
///
/// Dart's scheduler makes a single statement atomic, but NOT a
/// read → decide → write sequence with `await`s in it: every lane can observe
/// the pre-write state before any of them writes. The shared movement floor is
/// exactly that shape, so it needs one.
class _AsyncLock {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final completer = Completer<void>();
    final previous = _tail;
    _tail = completer.future;
    return previous
        .then((_) => action())
        .whenComplete(completer.complete);
  }
}

/// "Now, in data time": [bandEdge] (the band's newest row, or null) or the
/// active wearable's newest reading, whichever is later. A user who moved
/// from the band to a wearable keeps the band's old rows, and their edge
/// alone would hold every newer wearable day short of finalizing. With no
/// active wearable this is [bandEdge] unchanged.
Future<int?> _withWearableEdge(int? bandEdge) async {
  final w = await wearableLastTs();
  if (w == null || bandEdge == null) return bandEdge ?? w;
  return math.max(bandEdge, w);
}

/// The edge a day of [family] ages against before it finalizes: the edge of
/// the device that supplied it. [_withWearableEdge]'s max is right for "now"
/// (scope, pruning), but a band day aged on the ring's edge would lock while
/// the band still holds an undrained backlog for it. A wearable day ages on
/// the wearable's edge, every other day (band, unstamped, mixed) on the
/// band's. With no active wearable this is [dataNowSec] unchanged.
///
/// ponytail: a day that only had wearable rows when derived still ages on the
/// wearable's edge even if a band backlog for it drains later; telling a
/// stale band from a lagging one needs the band's last-sync time.
Future<int> _agingEdgeFor(String? family, int dataNowSec,
    [_BaselineHistoryCache? pass]) async {
  final w = await (pass == null
      ? wearableLastTs()
      : pass._wearableEdge ??= wearableLastTs());
  if (w == null) return dataNowSec;
  if (isWearableFamily(family)) return w;
  final band = await (pass == null
      ? LocalDb.lastDecodedRecTs()
      : pass._bandEdge ??= LocalDb.lastDecodedRecTs());
  return band ?? dataNowSec;
}

/// Test seam for [_agingEdgeFor].
@visibleForTesting
Future<int> debugAgingEdge(String? family, int dataNowSec) =>
    _agingEdgeFor(family, dataNowSec);

/// Where a [DerivationEngine.compactStorage] has got to.
enum CompactStep { prune, vacuum }

/// What a [DerivationEngine.compactStorage] did. Sizes are the database file
/// plus its WAL, in bytes.
class CompactResult {
  const CompactResult({
    required this.beforeBytes,
    required this.afterBytes,
    required this.freeBytes,
    required this.neededBytes,
    required this.vacuumed,
    this.deferred = false,
  });

  final int beforeBytes, afterBytes, neededBytes;

  /// True when the VACUUM was skipped because a writer that must not wait on
  /// it (a sync, a live session) started while the prune ran. The prune
  /// still ran.
  final bool deferred;

  /// Free space on the volume when it was checked; null when the platform
  /// could not say.
  final int? freeBytes;

  /// False when the free-space gate refused the VACUUM, or it was [deferred]
  /// (the prune still ran).
  final bool vacuumed;

  int get freedBytes => beforeBytes > afterBytes ? beforeBytes - afterBytes : 0;
}

/// The experimental HMM sleep staging switch (Settings), default off.
const kSleepHmmStagesPref = 'sleep_hmm_stages';

/// The newer light / deep / REM split (Settings), default off.
const kSleepStagesV2Pref = 'sleep_stages_v2';

/// The observation of the night [onsetSec, offsetSec): the recorded one whose
/// staged window overlaps it most, or null when none does. An observation with
/// no window (an older analytics) never matches, and the night folds nothing
/// rather than a session of another day.
@visibleForTesting
ana.SleepNightObservation? observationOfNight(
    List<ana.SleepNightObservation> obs, int onsetSec, int offsetSec) {
  ana.SleepNightObservation? best;
  var bestOverlap = 0;
  for (final o in obs) {
    final s = o.startTsSec, e = o.endTsSec;
    if (s == null || e == null) continue;
    final int lo = s > onsetSec ? s : onsetSec;
    final int hi = e < offsetSec ? e : offsetSec;
    final int overlap = hi - lo;
    if (overlap > bestOverlap) {
      best = o;
      bestOverlap = overlap;
    }
  }
  return best;
}

/// No more retries until the rolling baseline changes.
class RescanExhausted implements Exception {
  const RescanExhausted();
}

/// The travel guard protects finalized nights until the offset settles.
class RescanTravelHeld implements Exception {
  const RescanTravelHeld();
}

enum _CrossDayOutcome { done, deferred, failed }

class DerivationEngine {
  DerivationEngine({this.log, this.background = false, this.offloadActive});
  final void Function(String)? log;

  // ED-2b observations of the worker-owned caches and checkpoint path.
  final debugCheckpoints = Ed2bCheckpointDiagnostics();
  @visibleForTesting
  void Function(String day)? debugOnProfileFold;
  @visibleForTesting
  Future<void> debugFoldObservation(String day, String observation) =>
      _foldObservationIntoProfile(day, observation);
  @visibleForTesting
  // Optional observations follow the real day-bundle worker and its RAM owner.
  Ed2bStreamDiagnostics? debugNightStreams;
  @visibleForTesting
  void Function(Map<String, dynamic> input, Map<String, dynamic> output)?
      debugOnNightBundle;
  @visibleForTesting
  Uint8List? get debugCardioRowBytes =>
      _cardioRowChunks.isEmpty ? null : _cardioRowChunks.last.bytes;
  @visibleForTesting
  bool debugDisableCardioRows = false;
  @visibleForTesting
  int debugCardioRowHits = 0;
  @visibleForTesting
  int debugCardioRowMisses = 0;
  @visibleForTesting
  List<String> get debugCardioRowWorkerOperations => _cardioRowOperations.toList();
  @visibleForTesting
  void debugRekeyCardioRows({required int inputRevision,
      required int generation, required int algorithm}) {
    for (final c in _cardioRowChunks) {
      c.generation = generation;
      c.algorithm = algorithm;
      c.revisions.updateAll((_, fp) => (inputRevision, fp.$2, generation));
    }
  }
  @visibleForTesting
  bool debugDisableUnionLoads = false;
  @visibleForTesting
  int get debugUnionWorkerCuts => _unionWorkerCuts;
  @visibleForTesting
  void debugRekeyUnionAlgorithm(int algorithm) {
    for (final union in _retained.unions) { union.version = algorithm; }
  }
  @visibleForTesting
  void Function(int from, int to, String load)? debugOnSubstrateLoad;
  @visibleForTesting
  Future<(Map<InputSignal, List<OwnedSpan>>, Map<InputSignal, List<String>>)>
      debugResolveOwnership(int from, int to) => _resolveOwnership(from, to);
  @visibleForTesting
  Future<Substrate> debugLoadOwnedSubstrate(int from, int to,
      {required String day}) async {
    final (ownership, _) = await _resolveOwnership(from, to);
    return _loadSubstrateRange(from, to, dayId: day, ownership: ownership);
  }


  // ED-2a RED seams. Empty cache views and no-op controls describe the current
  // uncached engine. Counters below observe real worker work, never results.
  // E12/E13 back staging and retention; E18 backs finished-session reuse.
  final _stagedSleepCache = StagedSleepCache();
  @visibleForTesting
  bool debugDisableStagedSleepCache = false;
  @visibleForTesting
  int get debugStagedSleepCacheMaxDays => _stagedSleepCache.maxDays;
  @visibleForTesting
  set debugStagedSleepCacheMaxDays(int value) => _stagedSleepCache.maxDays = value;
  @visibleForTesting
  int get debugStagedSleepCacheSize => _stagedSleepCache.size;
  @visibleForTesting
  void debugStagedSleepCacheRekey(int version) => _stagedSleepCache.rekey(version);
  @visibleForTesting
  bool get debugDisableSubstrateRetention => _disableSubstrateRetention;
  @visibleForTesting
  set debugDisableSubstrateRetention(bool value) {
    _disableSubstrateRetention = value;
    if (value) _clearRetainedSubstrate();
  }
  bool _disableSubstrateRetention = false;
  @visibleForTesting
  int get debugRetainedSubstrateMaxDays => _retained.maxDays;
  @visibleForTesting
  set debugRetainedSubstrateMaxDays(int value) => _retained.maxDays = value;
  @visibleForTesting
  Set<String> get debugRetainedSubstrateDays => _retained.days;
  @visibleForTesting
  void debugRetainedSubstrateRekey(int version) => _retained.rekey(version);
  void trimForBackground() {
    _retentionInBackground = true;
    _clearRetainedSubstrate();
  }
  void resumeFromBackground() {
    _retentionLaunchedInBackground = false;
    _retentionInBackground = false;
  }
  void handleMemoryPressure() => _clearRetainedSubstrate();
  void dispose() {
    _retentionDisposed = true;
    _clearRetainedSubstrate();
  }

  final _retained = SubstrateRetention();
  final _unionLock = _AsyncLock();
  int _unionWorkerCuts = 0;
  final _cardioRowChunks = <CardioRowsChunk>[];
  final _cardioRowOperations = <String>{};
  final _nightStates = <String, NightRrState>{};
  final _checkpointPlans = <String, NightCheckpointPlan>{};
  int? _checkpointGeneration;
  static const _cardioRowsSlackSec = 3600;
  static const _cardioRowsMaxBytes = 8 * 1024 * 1024;
  int _retentionEpoch = 0;
  int? _retentionPassEpoch;
  bool _retentionInBackground = false;
  /// [background] tunes pacing for the life of the engine; retention instead
  /// follows the app: a process launched in the background that later reaches
  /// the foreground (resumeFromBackground) retains again.
  late bool _retentionLaunchedInBackground = background;
  bool _retentionDisposed = false;
  final _retentionPreparedDays = <String>{};
  bool get _canRetainSubstrate => !debugDisableSubstrateRetention &&
      !_retentionLaunchedInBackground && !_retentionInBackground && !_retentionDisposed &&
      (_retentionPassEpoch == null || _retentionPassEpoch == _retentionEpoch);

  void _clearRetainedSubstrate() {
    _retentionEpoch++;
    _retained.clear();
    _cardioRowChunks.clear();
    _nightStates.clear();
    _checkpointPlans.clear();
    debugNightStreams?.nightState.clear();
  }

  void _beginRetentionPass() {
    _retentionPassEpoch = _retentionEpoch;
    _retentionPreparedDays.clear();
    if (!_canRetainSubstrate) _retained.clear();
  }

  void _endRetentionPass() {
    _retained.retainDays(_retentionPreparedDays);
    _nightStates.removeWhere((day, state) {
      if (_retentionPreparedDays.contains(day)) return false;
      state.clear();
      return true;
    });
    _retentionPreparedDays.clear();
    _retentionPassEpoch = null;
    _checkpointPlans.clear();
  }

  void _dropRetainedDay(String day) {
    _retained.remove(day);
    _nightStates.remove(day)?.clear();
    _checkpointPlans.remove(day);
    _retentionPreparedDays.remove(day);
  }
  @visibleForTesting
  bool debugDisableSessionReuse = false;
  @visibleForTesting
  int debugCeilingComputed = 0;
  @visibleForTesting
  void debugSessionCacheRekey(int version) {
    for (final e in _ceilingCache.entries.toList()) {
      _ceilingCache[e.key] = (version: version, sig: e.value.sig,
          result: e.value.result);
    }
  }

  // One complete envelope and the unrounded bpm used to choose the winner.
  // Entries survive passes on this engine; oldest entries are evicted first.
  final _ceilingCache = <(String, String),
      ({int version, String sig, _SessionCeiling result})>{};
  static const _ceilingCacheMax = 128;
  final _ceilingInput = Expando<_CeilingInput>();

  Future<_CeilingInput?> _ceilingInputRevision(String day) async {
    try {
      final db = await LocalDb.instance;
      final generation = LocalDb.storeGeneration;
      final lo = _localDayLabelToSec(day);
      final hi = _localNextDayLabelToSec(day) - 1;
      final rows = await db.rawQuery(
          'SELECT bucket, rev FROM input_rev WHERE bucket >= ? AND bucket <= ? '
          'ORDER BY bucket', [lo ~/ 900, hi ~/ 900]);
      return (generation: generation, revisions: {for (final r in rows)
        (r['bucket'] as num).toInt(): (r['rev'] as num).toInt()});
    } catch (_) {
      return null; // Unavailable provenance always recomputes.
    }
  }

  /// The revision a night's RAM state is keyed on: every touched day's input
  /// revision summed over the sleep window, and the store generation.
  Future<(int, int)> _nightInputRevision(int sleepOnsetSec, int sleepOffsetSec) async {
    var revision = 0;
    var generation = LocalDb.storeGeneration;
    final first = DateTime.fromMillisecondsSinceEpoch(sleepOnsetSec * 1000);
    final last = sleepOffsetSec > sleepOnsetSec ? sleepOffsetSec - 1 : sleepOnsetSec;
    for (var date = DateTime(first.year, first.month, first.day);
        date.millisecondsSinceEpoch ~/ 1000 <= last;
        date = DateTime(date.year, date.month, date.day + 1)) {
      final fp = await LocalDb.inputDayFingerprint(dayLabelOf(date));
      revision += fp.revisionSum;
      generation = fp.generation;
    }
    return (revision, generation);
  }

  Future<int?> _sessionCeilingRevision() async {
    try {
      return await LocalDb.sessionCeilingRevision();
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, String>> _ceilingSignatures(
      PreparedDerivationDay day, List<Map<String, dynamic>> sessions,
      int? sessionRevision) async {
    final input = _ceilingInput[day];
    final sub = day.daySub;
    if (input == null || sub.isEmpty || sessionRevision == null) return const {};
    final current = await _ceilingInputRevision(day.date);
    if (current == null || input.generation != current.generation ||
        sessionRevision != await _sessionCeilingRevision()) {
      return const {};
    }
    final out = <String, String>{};
    for (final row in sessions) {
      final id = row['id']?.toString();
      final start = (row['start_ts'] as num?)?.toInt();
      final end = (row['end_ts'] as num?)?.toInt();
      if (id == null || row['status'] != 'done' || start == null ||
          end == null || end <= start) {
        continue;
      }
      final lo = math.max(start, sub.tsSec.first);
      final hi = math.min(end, sub.tsSec.last);
      if (hi < lo) continue;
      // E4 buckets are conservative at the clipped window's edges. Compare
      // before/after the load so a racing decoded write cannot certify a hit.
      String windowKey(_CeilingInput fp) => jsonEncode([
        fp.generation, for (final e in fp.revisions.entries)
          if (e.key >= lo ~/ 900 && e.key <= hi ~/ 900) [e.key, e.value],
      ]);
      final revision = windowKey(input);
      if (revision != windowKey(current)) continue;
      out[id] = jsonEncode([
        revision, sessionRevision, id, row['type'], row['status'], start, end,
        lo, hi, sub.deviceFamily, priorityKey(day.priority),
        for (final signal in const [InputSignal.hr1Hz, InputSignal.accel1Hz])
          [signal.name, for (final span in day.ownership[signal] ?? const <OwnedSpan>[])
            if (span.end > lo && span.start <= hi)
              [span.start, span.end, span.deviceId]],
      ]);
    }
    return out;
  }
  @visibleForTesting
  int debugStagingComputations = 0;
  @visibleForTesting
  void Function(bool mayFold, int segmentedDays, String? observation)? debugOnStagingWalk;
  @visibleForTesting
  bool debugDisableTargetDaySkip = false;
  @visibleForTesting
  Map<String, Object?> debugRetainedSubstrate(String day) => _retained.extras(day);
  @visibleForTesting
  Future<SleepSessionCandidate> debugSleepCandidate(String day) =>
      _sleepCandidateForDay(day);
  @visibleForTesting
  Future<PreparedDerivationDay?> debugPrepareDay(String day) =>
      _prepareTargetDay(day);
  @visibleForTesting
  Future<Substrate> debugLoadSubstrate(int from, int to, {required String day,
      Map<InputSignal, List<OwnedSpan>> ownership = const {}}) =>
      _loadSubstrateRange(from, to, dayId: day, ownership: ownership);


  /// EXPERIMENTAL, default off: re-stage the sleep window with the HMM
  /// classifier inside [deriveDayBundle]. Read from the pref on every pass so
  /// the foreground engine and every headless one agree, and a toggle takes
  /// effect without a relaunch. Any failure reads as off.
  static Future<bool> _hmmStagesOn() => _switchOn(kSleepHmmStagesPref);

  static Future<bool> _switchOn(String key) async {
    try {
      // reload(): a headless isolate caches its instance, so without it a
      // toggle made in the app is not seen until that isolate restarts.
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return prefs.getBool(key) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// True while a band offload is draining. The scheduler never STARTS a
  /// derive during one, but one can start mid-pass; the raw prune checks this
  /// before archiving each substrate bucket and stops for the pass, so a drain
  /// commit waits behind at most one in-flight bucket (see
  /// `SubstrateArchive.archiveAndDeleteBefore`). Null — never yield — for
  /// headless engines, which derive after the band has disconnected.
  final bool Function()? offloadActive;

  /// True when this engine was constructed inside a headless/background entry
  /// (iOS BGProcessingTask / BGAppRefreshTask, Android WorkManager, the
  /// post-drain background sync pass). The OS throttles CPU hard in those
  /// contexts, which changes two tuning decisions — see [_deriveConcurrency]
  /// and [_perDayTimeout]. Set at construction, not per-run, so a long-lived
  /// foreground engine can never inherit background tuning by accident.
  final bool background;

  /// PROCESS-WIDE, not per-engine. The thing it protects is the DATABASE, and
  /// there is one of those however many engines exist — but engines are built
  /// per call site (`lib/sync/background_sync.dart` constructs a fresh one for
  /// every headless wake), so an instance flag guarded nothing across them. Two
  /// passes could then derive the same day at once, and `partial`/`finalized`
  /// are decided before the write transaction, so the slower one's PARTIAL row
  /// could land on top of the faster one's complete row.
  static bool _running = false;

  static int _autoLoggedNaps = 0;

  /// How many naps the opt-in auto-log confirmed since the last call. Logging
  /// one queues a durable review job for its day; the day's nap credit only
  /// lands once that job runs, so the caller kicks it off after the pass
  /// instead of leaving it for the next app resume.
  static int takeAutoLoggedNaps() {
    final n = _autoLoggedNaps;
    _autoLoggedNaps = 0;
    return n;
  }
  bool get running => _running;

  /// Whether any pass (or another latch holder) has the latch right now.
  static bool get latched => _running;

  /// Hold or release the process-wide latch, as another pass would.
  @visibleForTesting
  static set debugRunning(bool v) => _running = v;

  /// "Delete everything" takes this same lock for the length of its wipe.
  /// A pass already running reads the store before the wipe and writes after
  /// it — day results, baselines and freshness for data that no longer
  /// exists — so the reset waits for it to finish first, and every pass that
  /// tries to start meanwhile takes the ordinary busy skip.
  ///
  /// Bounded: a pass still running after [bound] is not waited for, and the
  /// reset goes ahead without the lock (false). Each day already has its own
  /// timeout, so that is a wedged pass, not a slow one.
  static Future<bool> acquireForReset(
      {Duration bound = const Duration(seconds: 120)}) async {
    final waited = Stopwatch()..start();
    while (_running) {
      if (waited.elapsed >= bound) return false;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    _running = true;
    return true;
  }

  /// Release what [acquireForReset] took. Only after it returned true.
  static void releaseForReset() => _running = false;

  /// Run [body] under the process-wide derivation lock, returning [busy]
  /// unchanged if a pass is already in flight. Only for entry points that do
  /// NOT call another locked entry point (which would deadlock-by-skip).
  static Future<T> _withRunLock<T>(T busy, Future<T> Function() body) async {
    if (_running) return busy;
    _running = true;
    beginWearableDayIndexPass();
    try {
      return await body();
    } finally {
      endWearableDayIndexPass();
      _running = false;
    }
  }

  /// Run [body] under the derive latch if no pass is in flight, or return
  /// [busy] without running it. For opportunistic storage work (the
  /// automatic VACUUM) that must never overlap a derive or the archive
  /// replay inside one, and is fine to skip. [body] must not call a locked
  /// entry point.
  static Future<T> ifIdle<T>(T busy, Future<T> Function() body) =>
      _withRunLock(busy, body);

  /// Run [body] once no pass is in flight, holding the latch so none starts
  /// until it returns. For user deletes: a pass that built its substrate
  /// before the delete keeps writing `day_result`, `metric_series` and the
  /// baselines after it commits, and the deleted days come back with no
  /// substrate left to ever re-derive or remove them. Waits rather than
  /// skips, like [_withRunLock]'s import caller. [body] must not call a
  /// locked entry point (it would be skipped as busy).
  static Future<T> whileIdle<T>(Future<T> Function() body) async {
    while (_running) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    // No await between the loop's last check and taking the latch.
    _running = true;
    try {
      return await body();
    } finally {
      _running = false;
    }
  }

  /// The user's "Compact database": the retention prune and archive eviction
  /// a derive pass ends with, then a full `VACUUM` and a truncating WAL
  /// checkpoint, all under the derive latch (waiting, like [whileIdle], for a
  /// pass in flight). The prune is the pass's own: it holds unfinalized days
  /// exactly as [_pruneOldDecoded] does, and it never touches anything a
  /// drain has not committed, so commit-before-ACK is untouched — a drain that
  /// starts meanwhile only waits on the database lock, and a commit that
  /// cannot land is never acknowledged.
  ///
  /// The VACUUM runs only when [freeDiskBytes] reports at least twice the
  /// database (plus its WAL) free: it writes a whole second copy before it
  /// drops the first. Unknown free space counts as not enough.
  ///
  /// [busy] is asked again right before the VACUUM: the caller's own check
  /// ran before the prune, and a sync that started since would otherwise sit
  /// on the write lock for the whole rewrite.
  Future<CompactResult> compactStorage({
    required Future<int?> Function() freeDiskBytes,
    void Function(CompactStep step)? onStep,
    bool Function()? busy,
  }) => withStorageOperation(() => _compactStorage(
        freeDiskBytes: freeDiskBytes, onStep: onStep, busy: busy));

  Future<CompactResult> _compactStorage({
    required Future<int?> Function() freeDiskBytes,
    void Function(CompactStep step)? onStep,
    bool Function()? busy,
  }) =>
      whileIdle(() async {
        final before = await LocalDb.databaseBytesOnDisk();
        onStep?.call(CompactStep.prune);
        try {
          // The scope a pass would prune against: every day with substrate,
          // the wearable's included, so a pending one is held.
          final scope = await _deriveScope(heavy: true, force: false);
          final dataNowSec =
              await _withWearableEdge(await LocalDb.lastDecodedRecTs()) ?? 0;
          if (dataNowSec > 0) {
            await _pruneOldDecoded(scope.rawDays, dataNowSec);
          }
        } catch (e) {
          _log('compact: prune skipped: $e');
        }
        await _runStorageHousekeeping(long: true);
        final size = await LocalDb.databaseBytesOnDisk();
        final free = await freeDiskBytes();
        if (free == null || free < 2 * size) {
          return CompactResult(
            beforeBytes: before,
            afterBytes: size,
            freeBytes: free,
            neededBytes: 2 * size,
            vacuumed: false,
          );
        }
        if (busy?.call() ?? false) {
          return CompactResult(
            beforeBytes: before,
            afterBytes: size,
            freeBytes: free,
            neededBytes: 2 * size,
            vacuumed: false,
            deferred: true,
          );
        }
        onStep?.call(CompactStep.vacuum);
        if (!await LocalDb.vacuumAndCheckpoint()) {
          // The size below is measured on disk, WAL included, so the result
          // stays honest; the WAL shrinks at the next checkpoint.
          _log('compact: WAL not truncated, a reader held it');
        }
        return CompactResult(
          beforeBytes: before,
          afterBytes: await LocalDb.databaseBytesOnDisk(),
          freeBytes: free,
          neededBytes: 2 * size,
          vacuumed: true,
        );
      });

  final Map<String, dynamic> _diag = {
    'running': false,
    'stage': 'idle',
    'mode': null,
    'force': false,
    'started_at': null,
    'finished_at': null,
    'duration_ms': null,
    'raw_pages': 0,
    'raw_rows': 0,
    'max_day_raw_pages': 0,
    'max_day_raw_rows': 0,
    'scope_days': 0,
    'scope_reason': null,
    'prepared_days': 0,
    'todo_days': 0,
    'done_days': 0,
    'skipped_days': 0,
    'unchanged_days': 0,
    // List, not a single day — several days can be in flight concurrently
    // (see run()'s bounded worker pool).
    'active_days': <String>[],
    'concurrency': 1,
    'last_error': null,
  };

  Map<String, dynamic> snapshot() => Map<String, dynamic>.from(_diag);

  /// What the last [run] that actually started could not do. Its return value
  /// is the days it derived, so a pass that threw and a pass with nothing to
  /// derive both come back as 0; a caller reporting the outcome to the user
  /// reads these to tell them apart. Reset when a run takes the latch, so a
  /// run dropped by the latch leaves the previous run's values in place.
  /// Any later pass on this shared engine (a drain's light pass) resets them
  /// too, so a caller that must attribute the outcome to its own run passes
  /// [run]'s `onOutcome` instead of reading these after other awaits.
  ///
  /// Days [run] left alone in its last pass because nothing they read had
  /// moved (see [_dayInputFingerprint]).
  int lastRunUnchangedDays = 0;

  /// Test seam: derive every targeted day, as before the unchanged-day skip.
  @visibleForTesting
  static bool debugDeriveEveryDay = false;

  /// Test seam: the version [_dayInputFingerprint] keys on, to stand in for a
  /// [kAlgoVersion] bump.
  @visibleForTesting
  static int? debugFingerprintAlgoVersion;

  /// Everything a derive of [dayId] reads, hashed, or null when it must
  /// derive regardless (today: its result follows the wall clock).
  ///
  /// [run] re-derives every unfinalized day on every pass — on a soak with
  /// no new data, four to six days at 8-14 s each, the whole pass for
  /// nothing. A day is skipped when this matches the value stored by a
  /// derive of it that was a FIXED POINT: the fingerprint read just before
  /// that derive equalled the one read just after, so the derive rewrote
  /// nothing it reads (its own row, its neighbours', the review state, the
  /// sessions it scores). Deterministic compute over unchanged inputs then
  /// gives the same result again, so not running it is the same as running
  /// it. A day still converging (tonight's sleep landing on the next pass, a
  /// review row it just wrote) derives again until it is one.
  ///
  /// Mixed in: the algorithm version, the profile, the data edge (stored in
  /// the payload, so new data anywhere is a new result), the timezone the
  /// day's window is cut in, the session-sensor globals, the baseline history
  /// before the day, and [LocalDb.dayInputSignature] — the rows themselves.
  Future<String?> _dayInputFingerprint(
    String dayId,
    Profile profile,
    int dataNowSec,
    _BaselineHistoryCache history,
  ) async {
    if (dayId == todayLabel()) return null;
    final dayStart = _localDayLabelToSec(dayId);
    final dayEnd = _localNextDayLabelToSec(dayId);
    final wearable = await activeWearable();
    final rows = await LocalDb.dayInputSignature(
      dayId: dayId,
      prevDayId: localDateLabel(dayStart - 43200),
      nextDayId: localDateLabel(dayEnd + 43200),
      fromSec: dayStart - kNocturnalSearchLookbackSec - 86400,
      toSec: dayEnd + napBoundaryBufferSec + 86400,
      wearableDeviceId: wearable?.$1,
    );
    if (rows == null) return null;
    final now = DateTime.now();
    final finalized = (await LocalDb.finalizedDayIds(kAlgoVersion)).toList()
      ..sort();
    final head = [
      'v${debugFingerprintAlgoVersion ?? kAlgoVersion}',
      if (await _hmmStagesOn()) 'hmm',
      if (await _switchOn(kSleepStagesV2Pref)) 'stages2',
      // Holds the day unfinalized, so the day has one more derive to run.
      if (await LocalDb.archiveRedriveUnfinished()) 'replaying',
      dataNowSec,
      // The edges a day is aged against (band and wearable; see
      // [_agingEdgeFor]), from the pass's own memo.
      await _agingEdgeFor(null, dataNowSec, history),
      await (history._wearableEdge ??= wearableLastTs()),
      now.timeZoneName,
      now.timeZoneOffset.inMinutes,
      dayStart,
      dayEnd,
      jsonEncode(profile.toMap()),
      (LocalDb.sessionSensorSources.toList()..sort()).join(','),
      LocalDb.sessionWearableSource,
      '$wearable',
      history.inputsBefore(dayId),
      finalized.join(','),
    ].join('|');
    return sha1.convert(utf8.encode('$head#$rows')).toString();
  }
  String? lastRunError;
  int lastRunFailedDays = 0;

  /// Days whose derive threw in the last pass (not days merely lacking
  /// recordings). Cleared with [lastRunFailedDays].
  final Set<String> lastRunFailedDayIds = {};

  /// Run a derivation pass. [heavy]=false runs a bounded light pass over the
  /// freshness-critical day: TODAY when raw has reached today, else the latest
  /// pending day. [heavy]=true sweeps every recomputable day.
  /// [force]=true recomputes EVERY non-finalized day regardless of the cursor.
  /// A call while another pass holds the latch is DROPPED (returns 0); a
  /// caller that must run waits on [running] first. Returns the number of
  /// days computed.
  Future<int> run(
    Profile profile, {
    bool heavy = false,
    bool force = false,
    Set<String> editedDays = const {},
    void Function(int total)? onDaysPlanned,
    void Function(String day, int index, int total)? onDayDone,
    void Function(int failedDays, String? error)? onOutcome,
  }) async {
    if (_running) return 0;
    _running = true;
    _beginRetentionPass();
    beginWearableDayIndexPass();
    final startedAt = DateTime.now().millisecondsSinceEpoch;
    _diag
      ..['running'] = true
      ..['stage'] = 'scope'
      ..['mode'] = force ? 'force' : (heavy ? 'heavy' : 'light')
      ..['force'] = force
      ..['started_at'] = startedAt
      ..['finished_at'] = null
      ..['duration_ms'] = null
      ..['raw_pages'] = 0
      ..['raw_rows'] = 0
      ..['max_day_raw_pages'] = 0
      ..['max_day_raw_rows'] = 0
      ..['scope_days'] = 0
      ..['scope_reason'] = null
      ..['prepared_days'] = 0
      ..['todo_days'] = 0
      ..['done_days'] = 0
      ..['skipped_days'] = 0
      ..['unchanged_days'] = 0
      ..['active_days'] = <String>[]
      ..['concurrency'] = _deriveConcurrency
      ..['last_error'] = null;
    lastRunError = null;
    lastRunFailedDays = 0;
    lastRunFailedDayIds.clear();
    lastRunUnchangedDays = 0;

    FirebaseTraceHandle? runTrace;
    try {
      // Heavy/force passes only. Light passes run many times a day (including
      // all night in the background), and each trace is buffered + eventually
      // uploaded — periodic radio wakeups from a local-first app, for timings
      // the _diag map already captures locally.
      if (FirebaseBridge.isInitialized && (heavy || force)) {
        runTrace = await FirebaseBridge.startTrace('derivation_engine_run');
        runTrace.putAttribute('mode', force ? 'force' : (heavy ? 'heavy' : 'light'));
      }
    } catch (_) {}

    try {
      // From the flags, every pass: a headless wake derives before (or
      // without) the app's own start-up load.
      await refreshSessionSensorSources();
      // FIRST, ahead of every early return below: it reads only stored bundles,
      // so an install with bundles but no decoded rows (a restore) or with
      // every day finalized still gets its quiet levels — the live gauge and
      // session scoring need them as much as a derive does. And before the
      // history snapshot, so this very sweep prices strain on them. One-shot
      // (`compute_freshness`); a failure leaves the key unset and the next pass
      // retries — never fatal to the derive.
      _diag['stage'] = 'quiet_hrr_seed';
      var seeded = 0;
      try {
        seeded = await seedQuietHrrHistoryOnce(
          ageYears: profile.ageYears,
          enteredMaxHr: profile.enteredMaxHr,
          manualRestingHr: profile.restingHrManual?.toDouble(),
        );
        if (seeded > 0) _log('[derive] quiet_hrr seed: $seeded day(s)');
      } catch (e) {
        _log('[derive] quiet_hrr seed failed (will retry): $e');
      }
      // v112 readiness calibration: the readiness_z history the derive's
      // calibration reads, for the recent window only (bounded, decoded off
      // this isolate). The history-wide part and the re-score of days with
      // no substrate run after the sweep, in `finally`. One-shot.
      _diag['stage'] = 'readiness_z_seed';
      try {
        final z = await seedRecentReadinessZ();
        if (z > 0) {
          _log('[derive] readiness_z seed: $z day(s)');
          seeded += z;
        }
      } catch (e) {
        _log('[derive] readiness_z seed failed (will retry): $e');
      }
      // New levels move the baseline signature `rescanRecent` gates on.
      // Refreshed here, ahead of every early return: on a pass with nothing
      // to derive nothing else would, and the days the levels now price would
      // never be re-scored. Its own guard — the seed is already marked done,
      // so a failure here is not a seed failure; the next refresh catches up.
      if (seeded > 0) {
        try {
          await _refreshBaselines();
        } catch (e) {
          _log('[derive] baseline refresh after the quiet_hrr seed failed: $e');
        }
      }
      // Archived records today's decoder can read (old-firmware v12), back
      // into the decoded store ahead of the scope, so this pass derives the
      // days they fill. One-shot and foreground-only: it can be a million
      // frames, which a short background budget should not take on.
      if ((heavy || force) && !background) {
        _diag['stage'] = 'archive_redrive';
        try {
          final n = await LocalDb.redriveArchiveOnce();
          if (n > 0) _log('[derive] archive redrive: $n second(s) recovered');
        } catch (e) {
          _log('[derive] archive redrive failed (will retry): $e');
        }
        // Raw-free: old days that booked tonight's sleep as a nap.
        try {
          final n = await cleanNextNightNapsOnce();
          if (n > 0) _log('[derive] nap cleanup: $n day(s)');
        } catch (e) {
          _log('[derive] nap cleanup failed (will retry): $e');
        }
      }
      _diag['stage'] = 'scope';
      final scope = await _deriveScope(heavy: heavy, force: force);
      _diag
        ..['scope_days'] = scope.targetDays.length
        ..['scope_reason'] = scope.reason;
      final dataNowSec =
          await _withWearableEdge(await LocalDb.lastDecodedRecTs()) ?? 0;
      if (dataNowSec <= 0) {
        _log('derive: no decoded data');
        // A restored backup can hold every day and no decoded data. The
        // rollup is built from stored days, so a zone change still rebuilds
        // it here; otherwise the reader keeps abstaining on the old zone.
        if (await _crossDayZoneStale()) {
          await _refreshBaselines();
          await _runCrossDay(profile);
        }
        return 0;
      }
      // A prune run while the phone clock was ahead left its cursor past every
      // real row; nothing beyond the edge was there to cut, so bring it back
      // or every coming night reads as cut. To the edge day's local midnight:
      // a mid-day cut would fall inside the next night's search window.
      if ((await LocalDb.getCursorInt(_prunedBeforeCursor) ?? 0) >
          dataNowSec) {
        await LocalDb.setCursor(
            _prunedBeforeCursor, '${_localDayStartOf(dataNowSec)}');
      }
      final finalized = await LocalDb.finalizedDayIds(kAlgoVersion);
      // A user sleep override (manual / confirmed) must take effect even on a
      // FINALIZED (locked) day — it's the user's word. Force those back into the
      // todo set. (No-raw days are guarded in the per-day loop so we never
      // clobber a good manual result with an empty re-derive once raw is pruned.)
      final overrideDays = {
        ...await LocalDb.sleepOverrideDays(),
        // A nap edit on a finalized day has to take effect too — same reason.
        ...await LocalDb.napEditDays(),
        // A day whose override was just CLEARED is no longer listed above, but
        // its finalized row still holds the user's window (or the rejected
        // night) and has to be re-derived back to automatic.
        ...editedDays,
      };
      // While the archive replay is still filling old days, a day behind the
      // raw window waits for the end of it: derived half filled, its night
      // would then be kept over the whole one.
      final replayHoldSec = await LocalDb.archiveRedriveUnfinished()
          ? _localDayStartOf(dataNowSec - rawRetentionDays * 86400)
          : null;
      final todoDays = [
        for (final day in scope.targetDays)
          if ((!finalized.contains(day) || overrideDays.contains(day)) &&
              !windowTruncatedByPrune(day, replayHoldSec))
            day,
      ];
      if (todoDays.isEmpty) {
        _log('derive: all days finalized — nothing to do');
        // A day still owed a strain score is unfinalized, so it is normally in
        // the todo set; re-score it here too rather than leave it a pass.
        final rescored =
            await _quietLevelRepass(profile, dataNowSec, scope.rawDays);
        // A zone change with no day to derive still moves every past night's
        // clock: rebuild the rollup, or it keeps the old zone's reading.
        if (rescored > 0 || await _crossDayZoneStale()) {
          await _refreshBaselines();
          await _runCrossDay(profile);
          await _runNotifications();
        }
        await _pruneOldDecoded(scope.rawDays, dataNowSec);
        return rescored;
      }
      _diag['todo_days'] = todoDays.length;
      _diag['stage'] = 'history';
      final history = await _BaselineHistoryCache.load();
      _log(
        'derive: ${todoDays.length} day(s) '
        '(${force
            ? "force"
            : heavy
            ? "heavy"
            : "light"}; '
        '${scope.reason}; v$kAlgoVersion; '
        'concurrency=$_deriveConcurrency)',
      );

      // Newest-first: `scope.targetDays` sorts ascending (oldest first), which
      // is exactly backwards from what the user actually wants when they open
      // the app after a backlog — today/most-recent should be among the very
      // FIRST days dispatched, not the last one a long sweep gets to. A no-op
      // for the light path (0-1 days), so always safe to apply.
      final orderedDays = todoDays.reversed.toList();

      var done = 0;
      var completed = 0;
      var failures = 0;
      // Days whose second half failed (a partial row): not re-derived in
      // full, so they hold the timezone guard just like a failure does. A
      // decline or a tonight hold is not one, same test as rescanRecent.
      var incomplete = 0;
      var unchanged = 0;
      final activeDays = <String>{};
      _diag['stage'] = 'per_day';
      _diag['active_days'] = const <String>[];

      // One day's full prepare→compute→persist body (identical to the old
      // sequential loop's per-iteration work) — extracted so it can run as a
      // unit inside the worker pool below. Concurrency-safe: everything it
      // touches is either (a) day_id-keyed DB rows (independent across days),
      // (b) the read-only `history` snapshot (frozen before this loop starts,
      // refreshed only after it ends — see `_BaselineHistoryCache`), or (c)
      // shared counters mutated via single, non-`await`-split statements,
      // which Dart's cooperative single-threaded scheduler makes atomic
      // relative to the other concurrent workers even though the actual
      // isolate CPU work they await genuinely runs in parallel across cores.
      // A forced pass and a day the user just edited always derive.
      Future<String?> fingerprint(String dayId) async {
        if (force || editedDays.contains(dayId) || debugDeriveEveryDay) {
          return null;
        }
        try {
          return await _dayInputFingerprint(
              dayId, profile, dataNowSec, history);
        } catch (e) {
          _log('derive day $dayId: fingerprint failed, deriving: $e');
          return null;
        }
      }

      // The stored fingerprint is only an optimization: a read or write that
      // fails (SQLITE_BUSY with two isolates deriving) must cost the skip,
      // never the day.
      Future<String?> storedFingerprint(String dayId) async {
        try {
          return await LocalDb.deriveFingerprint(dayId);
        } catch (e) {
          _log('derive day $dayId: fingerprint read failed, deriving: $e');
          return null;
        }
      }

      Future<bool> storeFingerprint(String dayId, String? value) async {
        try {
          await LocalDb.putDeriveFingerprint(dayId, value);
          return true;
        } catch (e) {
          _log('derive day $dayId: fingerprint write failed: $e');
          return false;
        }
      }

      Future<void> processDay(String dayId) async {
        activeDays.add(dayId);
        _diag['active_days'] = activeDays.toList();
        try {
          final before = await fingerprint(dayId);
          if (before != null && before == await storedFingerprint(dayId)) {
            unchanged++;
            _diag['unchanged_days'] = unchanged;
            activeDays.remove(dayId);
            _diag['active_days'] = activeDays.toList();
            completed++;
            onDayDone?.call(dayId, completed, orderedDays.length);
            return;
          }
          // Cleared before the derive so an interrupted one cannot leave a
          // fingerprint vouching for the row it was rewriting.
          final cleared = await storeFingerprint(dayId, null);
          final prepared = await _prepareTargetDay(dayId);
          // Override day whose raw has been pruned (≥14 d): re-deriving would
          // produce an empty/absent result and clobber the user's manual sleep.
          // Keep the existing locked result instead.
          if (prepared != null &&
              prepared.daySub.isEmpty &&
              overrideDays.contains(dayId)) {
            _log('derive day $dayId skipped: override day, raw pruned — kept');
          } else if (prepared != null) {
            _diag['prepared_days'] = (_diag['prepared_days'] as int) + 1;
            final complete = await _derivePreparedDay(
                prepared, profile, dataNowSec, history,
                allowSessionReuse: !heavy && !force);
            done++;
            if (!complete &&
                (_secondHalfFailed.containsKey(dayId) ||
                    ((await LocalDb.dayResult(dayId))?['partial'] as num?)
                            ?.toInt() ==
                        1)) {
              incomplete++;
            }
            _diag['done_days'] = done;
            // Stored only when the derive was a fixed point; see
            // [_dayInputFingerprint]. Never for a partial or declined result
            // (two failures in a row can store the same row, and the day
            // would then never be retried), and never over a fingerprint
            // that could not be cleared first.
            if (complete &&
                cleared &&
                before != null &&
                before == await fingerprint(dayId)) {
              await storeFingerprint(dayId, before);
            }
          } else {
            _log('derive day $dayId skipped: no bounded window payload');
            await _markDaySkipped(
              dayId,
              _localNextDayLabelToSec(dayId),
              dataNowSec,
              reason: 'no_bounded_window_payload',
            );
            _diag['skipped_days'] = (_diag['skipped_days'] as int) + 1;
            _diag['last_error'] = 'no_bounded_window_payload day=$dayId';
            failures++;
          }
        } catch (e) {
          _log('derive day $dayId FAILED/skipped: $e');
          final dayEndSec = _localNextDayLabelToSec(dayId);
          await _markDaySkipped(
            dayId,
            dayEndSec,
            dataNowSec,
            reason: _skipReasonForError(e),
            detail: _skipDetail(e),
          );
          _diag['skipped_days'] = (_diag['skipped_days'] as int) + 1;
          _diag['last_error'] = '$e';
          failures++;
          lastRunFailedDayIds.add(dayId);
        }
        activeDays.remove(dayId);
        _diag['active_days'] = activeDays.toList();
        completed++;
        onDayDone?.call(dayId, completed, orderedDays.length);
      }

      // How many days this pass will compute, before the first one finishes
      // ([onDayDone] only counts days that are done, so on a one-day pass a
      // listener would otherwise learn the total at the very end).
      onDaysPlanned?.call(orderedDays.length);
      await _runDayPool(orderedDays, processDay);
      // BEFORE the prune below: a day still owed a strain score is re-scored
      // while its raw exists (and the prune holds it if this fails).
      _diag['stage'] = 'quiet_repass';
      done += await _quietLevelRepass(profile, dataNowSec, scope.rawDays);

      lastRunUnchangedDays = unchanged;
      if (unchanged > 0) {
        _log('derive: $unchanged day(s) unchanged since their last derive');
      }

      // 4. Cross-day rollup + notifications (best-effort). A day left alone
      // because nothing it reads moved still counts: the rollup and the
      // notifications ran on every such pass before the skip existed.
      if (done > 0 || unchanged > 0) {
        _diag['stage'] = 'baselines';
        await _refreshBaselines();
        _diag['stage'] = 'cross_day';
        await _runCrossDay(profile);
        _diag['stage'] = 'notifications';
        await _runNotifications();
      }
      // 5. Prune raw — never for a day still inside its raw window / not finalized.
      // Runs on EVERY derive, not just a full restage: `rawRetentionDays` is
      // the only cap on the 1 Hz substrate, and behind `scope.fullHistory` it
      // fired only on a manual "Re-analyze data", so an ordinary install grew
      // ~12 MB/day without bound. `_pruneOldDecoded` is day-scoped and bounded,
      // so it is safe to run this often.
      _diag['stage'] = 'prune';
      await _pruneOldDecoded(scope.rawDays, dataNowSec);
      // The timezone hold is a FULL-RESTAGE concept — only a restage actually
      // re-derives every held day — so clearing it stays behind fullHistory.
      if (scope.fullHistory) {
        // Re-baseline the travel guard — but ONLY if every targeted day
        // actually got re-derived under the current timezone. processDay
        // swallows per-day errors and marks the day skipped, so a restage can
        // "finish" with days still unresolved; clearing the hold then would
        // drop it without the adjacency ever having been fixed. (A day kept
        // deliberately — a pruned override day — is not a failure.)
        if (failures == 0 && incomplete == 0) {
          await LocalDb.putBaseline(
            'tz_travel_guard',
            jsonEncode({'offset_min': DateTime.now().timeZoneOffset.inMinutes}),
          );
        } else {
          _log(
            'derive: ${failures + incomplete} day(s) unresolved — keeping the '
            'timezone hold',
          );
        }
      }
      lastRunFailedDays = failures + incomplete;
      return done;
    } catch (e, st) {
      _diag['last_error'] = '$e';
      lastRunError = '$e';
      _clearRetainedSubstrate();
      _log('derive ERROR: $e\n$st');
      return 0;
    } finally {
      // Before any await: this run still holds the latch, so the fields are
      // its own on every exit path, early returns included.
      // Guarded: a throwing callback would skip `_running = false` below and
      // leave every later derive taking the busy skip until restart.
      try {
        onOutcome?.call(lastRunFailedDays, lastRunError);
      } catch (e) {
        _log('[derive] outcome callback threw: $e');
      }
      try {
        // Storage housekeeping runs here, after everything, still holding
        // `_running`. See _runStorageHousekeeping — this is the only place every
        // entry path and every early return actually reaches.
        _diag['stage'] = 'housekeeping';
        _endRetentionPass();
        await _runStorageHousekeeping(long: heavy || force);
        // ONE-SHOT: rescale stored strain onto the recalibrated scale. Days
        // inside the raw window re-derive from substrate above; everything older
        // has none, so its headline is rebuilt from the stored TRIMP + wake
        // window instead. No-ops after the first successful pass
        // (`compute_freshness`), and never fatal — a failed rescale must not take
        // the derive cycle down with it.
        //
        // AFTER the sweep, not before it. It used to be the first statement of
        // run(), so the one launch where it actually fires — the first after the
        // version bump, the launch the user is watching — spent a DB round trip
        // and a bundle decode+encode PER DAY OF HISTORY before today's data was
        // touched at all. Nothing in the sweep reads what it rewrites (it only
        // ever touches days older than `rawRetentionDays`, which no pass
        // re-derives), so the only thing the old ordering bought was that the
        // FIRST cross-day rollup after the bump saw the rescaled history rather
        // than the next one. Still holds `_running`, so nothing else can be
        // reading day_result while it rewrites.
        _diag['stage'] = 'strain_rescale';
        var strainRescaled = false;
        try {
          final rescaled = await backfillStrainScale(
            female: workoutSex(profile.sex) == 'female',
          );
          if (rescaled.didWork) {
            strainRescaled = true;
            _log('[derive] strain rescale: ${rescaled.bundleDays} day(s) '
                'rebuilt, ${rescaled.skipped} skipped (no TRIMP or no wake '
                'window)');
          }
        } catch (e) {
          _log('[derive] strain rescale failed (kept old values): $e');
        }
        // Same one-shot shape as the strain rescale and for the same reason:
        // low nights older than `rawRetentionDays` keep a floor-20 score that a
        // version bump alone cannot reach. Pure function of each day's stored
        // `stress.si`, so it needs no baseline (#631).
        _diag['stage'] = 'stress_rescale';
        var stressRescaled = false;
        try {
          final rescaled = await backfillStressScale();
          if (rescaled.didWork) {
            stressRescaled = true;
            _log('[derive] stress rescale: ${rescaled.bundleDays} row(s), '
                '${rescaled.seriesDays} trend point(s) rescaled in place, '
                '${rescaled.skipped} skipped (no stored index or imported)');
          }
        } catch (e) {
          // Each day commits on its own, so days before the failure stay
          // rescaled; the marker is not written, so the next pass resumes.
          stressRescaled = true;
          _log('[derive] stress rescale stopped, will retry next pass: $e');
        }
        // ONE-SHOT, after the sweep for the same reason as the strain rescale:
        // the rest of the readiness_z history, then a re-score of every day
        // below v112 that has no raw substrate left (substrate days were just
        // re-derived, or are retried next pass). A re-score rewrites stored
        // days, so the baselines and the cross-day rollup are refreshed here —
        // `finally` is reached by every early return, including "nothing to
        // derive" and "no decoded data".
        _diag['stage'] = 'readiness_calibration';
        var crossDayRebuilt = false;
        try {
          final r = await backfillReadinessCalibration(
            // Both substrate sources, as `_deriveScope` reads them: a wearable
            // day with rows is the derive's, not the re-score's.
            rawDays: substrateDays,
            zHistoryLoader: () async {
              final h = await _BaselineHistoryCache.load();
              return (day, fam) => h.valuesBefore('readiness_z', day,
                  family: _baselineFamily('readiness_z', fam));
            },
          );
          if (r.seeded > 0 || r.rescored > 0) {
            _log('[derive] readiness calibration: ${r.seeded} z seeded, '
                '${r.rescored} day(s) re-scored'
                '${r.forced > 0 ? ' (${r.forced} with substrate whose derive '
                    'never landed, from stored inputs)' : ''}');
            await _refreshBaselines();
          }
          if (r.rescored > 0) {
            crossDayRebuilt = await _runCrossDay(profile) == _CrossDayOutcome.done;
          }
        } catch (e) {
          _log('[derive] readiness calibration failed (will retry): $e');
        }
        // The strain or stress rescale rewrote stored days after the rollup of
        // this pass was built from the old values. When the calibration above did not
        // rebuild it (no work, or it failed), rebuild it here.
        if ((strainRescaled || stressRescaled) && !crossDayRebuilt) {
          try {
            await _refreshBaselines();
            await _runCrossDay(profile);
          } catch (e) {
            _log('[derive] cross-day refresh after the strain rescale failed: $e');
          }
        }
        // Older days' beats out of the archive, for the stress screen. Never in
        // a background window or beside an offload: each day is a big inflate.
        if (!background && !(offloadActive?.call() ?? false)) {
          _diag['stage'] = 'stress_archive';
          try {
            final n = await fillStressFromArchive(
                budget: Duration(seconds: heavy || force ? 20 : 5),
                shouldStop: offloadActive);
            if (n > 0) _log('[derive] daytime beats read back for $n day(s)');
          } catch (e) {
            _log('[derive] stress archive fill stopped, will retry: $e');
          }
        }
        // Restamp Today's freshness here, not in each caller: the iOS
        // background pass has no caller to do it, and getToday reads the
        // night from `overnight_day`, so a night settled in the background
        // kept serving the previous one.
        try {
          await LocalDb.refreshComputeFreshness();
        } catch (e) {
          _log('[derive] freshness refresh failed: $e');
        }
      } finally {
        endWearableDayIndexPass();
        _running = false;
        final finishedAt = DateTime.now().millisecondsSinceEpoch;
        _diag
          ..['running'] = false
          ..['stage'] = 'idle'
          ..['active_days'] = const <String>[]
          ..['finished_at'] = finishedAt
          ..['duration_ms'] = finishedAt - startedAt;
      
        try { await runTrace?.stop(); } catch (_) {}
      }
    }
  }

  Future<int> runDays(
    Profile profile,
    Set<String> days, {
    bool force = true,
    void Function(String day, int index, int total)? onDayDone,
  }) async {
    if (days.isEmpty) return 0;
    if (_running) return 0;
    _running = true;
    _beginRetentionPass();
    beginWearableDayIndexPass();
    lastRunFailedDays = 0;
    final startedAt = DateTime.now().millisecondsSinceEpoch;
    _diag
      ..['running'] = true
      ..['stage'] = 'scope'
      ..['mode'] = 'selected'
      ..['force'] = force
      ..['started_at'] = startedAt
      ..['finished_at'] = null
      ..['duration_ms'] = null
      ..['raw_pages'] = 0
      ..['raw_rows'] = 0
      ..['max_day_raw_pages'] = 0
      ..['max_day_raw_rows'] = 0
      ..['scope_days'] = days.length
      ..['scope_reason'] = 'selected-days'
      ..['prepared_days'] = 0
      ..['todo_days'] = 0
      ..['done_days'] = 0
      ..['skipped_days'] = 0
      ..['unchanged_days'] = 0
      ..['active_days'] = <String>[]
      ..['concurrency'] = _deriveConcurrency
      ..['last_error'] = null;
    try {
      await refreshSessionSensorSources(); // as [run] does
      final scope = _scopeForDays(days.toList(), reason: 'selected-days');
      // No band data at all: a device's banked nights are still days to
      // derive (the active wearable's), so their edge stands in as "now, in
      // data time".
      final dataNowSec = await _withWearableEdge(
              await LocalDb.lastDecodedRecTs() ??
                  await enabledVendorSleepEndTs()) ??
          0;
      if (dataNowSec <= 0) {
        _log('derive selected: no decoded data');
        return 0;
      }
      final finalized = await LocalDb.finalizedDayIds(kAlgoVersion);
      final todoDays = [
        for (final day in scope.targetDays)
          if (force || !finalized.contains(day)) day,
      ];
      if (todoDays.isEmpty) {
        _log('derive selected: all days finalized — nothing to do');
        return 0;
      }
      _diag['todo_days'] = todoDays.length;
      final history = await _BaselineHistoryCache.load();
      // Same bounded worker-pool pattern as run() — see its doc for why this
      // is safe (independent day_id-keyed writes + a frozen baseline shared
      // read-only across the whole batch).
      final orderedDays = todoDays.reversed.toList();
      var done = 0;
      var completed = 0;
      var failures = 0;
      final activeDays = <String>{};

      Future<void> processDay(String dayId) async {
        activeDays.add(dayId);
        _diag['active_days'] = activeDays.toList();
        try {
          final prepared = await _prepareTargetDay(dayId);
          if (prepared != null) {
            _diag['prepared_days'] = (_diag['prepared_days'] as int) + 1;
            final complete =
                await _derivePreparedDay(prepared, profile, dataNowSec, history);
            done++;
            if (!complete &&
                (_secondHalfFailed.containsKey(dayId) ||
                    ((await LocalDb.dayResult(dayId))?['partial'] as num?)
                            ?.toInt() ==
                        1)) {
              failures++;
            }
            _diag['done_days'] = done;
          } else {
            _diag['skipped_days'] = (_diag['skipped_days'] as int) + 1;
            _diag['last_error'] = 'no_bounded_window_payload day=$dayId';
            failures++;
          }
        } catch (e) {
          _log('derive selected day $dayId FAILED/skipped: $e');
          _diag['skipped_days'] = (_diag['skipped_days'] as int) + 1;
          _diag['last_error'] = '$e';
          failures++;
        }
        activeDays.remove(dayId);
        _diag['active_days'] = activeDays.toList();
        completed++;
        onDayDone?.call(dayId, completed, orderedDays.length);
      }

      await _runDayPool(orderedDays, processDay);
      done += await _quietLevelRepass(profile, dataNowSec);
      // A SELECTED re-analyze that happens to cover the whole raw history, with
      // every day resolved, is a full restage by any other name — it re-derived
      // every day under the current timezone, so it clears the travel hold too.
      // A partial selection deliberately does not: those days say nothing about
      // the ones still held.
      lastRunFailedDays = failures;
      if (force && failures == 0) {
        final rawDays = (await LocalDb.decodedRecTsMaxByDay()).keys.toSet();
        if (rawDays.isNotEmpty && rawDays.difference(days).isEmpty) {
          await LocalDb.putBaseline(
            'tz_travel_guard',
            jsonEncode({
              'offset_min': DateTime.now().timeZoneOffset.inMinutes,
            }),
          );
          _log('derive selected: full-coverage restage — timezone hold cleared');
        }
      }
      if (done > 0) {
        await _refreshBaselines();
        await _runCrossDay(profile);
        await _runNotifications();
      }
      return done;
    } catch (e, st) {
      _clearRetainedSubstrate();
      _log('derive selected ERROR: $e\n$st');
      lastRunFailedDays = days.length;
      return 0;
    } finally {
      try {
        _endRetentionPass();
        await _runStorageHousekeeping();
        final finishedAt = DateTime.now().millisecondsSinceEpoch;
        _diag
          ..['running'] = false
          ..['stage'] = 'idle'
          ..['finished_at'] = finishedAt
          ..['duration_ms'] = finishedAt - startedAt;
      } finally {
        endWearableDayIndexPass();
        _running = false;
      }
    }
  }

  static const int _rawDecodeBatchSize = 2000;
  static const int _maxDayRawRows = 500000;
  static const int _maxDayRawPages = 300;
  static const int _maxUnionBeats = 4 * _maxDayRawRows;

  Future<PreparedDerivationDay?> _prepareTargetDay(String dayId) async {
    try {
      final prepared = await _prepareTargetDayPayload(dayId);
      if (prepared == null || prepared.daySub.isEmpty) {
        _dropRetainedDay(dayId);
      } else if (_retentionPassEpoch != null) {
        _retentionPreparedDays.add(dayId);
      }
      return prepared;
    } catch (_) {
      _dropRetainedDay(dayId);
      rethrow;
    }
  }

  Future<PreparedDerivationDay?> _prepareTargetDayPayload(String dayId) async {
    // Per-day page/row totals used to live in the shared `_diag` map (reset
    // then accumulated across this day's 2-3 substrate loads). Under
    // concurrent per-day processing (see `run()`), multiple days resetting/
    // incrementing the SAME shared fields would race and produce garbage
    // diagnostics (never a correctness issue for the derived VALUES — this
    // is telemetry-only). Each day now gets its own local accumulator,
    // merged into the shared running max exactly once, below.
    final stats = _PrepareStats();
    final union = debugDisableUnionLoads ? null : _PrepareUnion();
    // Provenance BEFORE any load: a decoded write that lands while the
    // substrate is read then leaves the older revision attached to the newer
    // rows, which the signature check rejects. Read after, it would attach the
    // newer revision to rows that predate it and certify a stale ceiling.
    final ceilingInput = await _ceilingInputRevision(dayId);
    final useHmmStages = await _hmmStagesOn();
    final candidate = await _sleepCandidateForDay(dayId, stats: stats, union: union,
        useHmmStages: useHmmStages);
    final dayStart = _localDayLabelToSec(dayId);
    final dayEnd = _localNextDayLabelToSec(dayId);

    // M5: resolve ownership ONCE, over the union of every window this method
    // loads, and pass the same span lists to both the row filter and the
    // bundle write — the equality between them is then true by
    // construction, not an agreement between separate computations.
    // `_targetDayWindow` is cheap/pure (it has its own test seam,
    // `debugTargetDayWindow`) — called again here rather than hoisting the
    // call already inside `_sleepCandidateForDay`, which stays local to that
    // function and runs before `candidate` exists.
    final range = _targetDayWindow(dayId);
    final unionFrom = [
      dayStart,
      range.$1,
      if (candidate.present) candidate.sleepOnsetSec,
    ].reduce(math.min);
    final unionTo = [
      dayEnd - 1 + napBoundaryBufferSec,
      range.$2,
      if (candidate.present) candidate.sleepOffsetSec,
    ].reduce(math.max);

    final (ownership, priority) = union?.load != null &&
        union!.load!.from == unionFrom && union.load!.to == unionTo
        ? (Map<InputSignal, List<OwnedSpan>>.of(union.ownership),
            Map<InputSignal, List<String>>.of(union.priority))
        : await _resolveOwnership(unionFrom, unionTo);
    if (union != null && (union.load == null ||
        unionFrom < union.load!.from! || unionTo > union.load!.to!)) {
      // A banked candidate needs no search load. A live search already in
      // the holder can extend to a wider selected night by borrowing itself.
      final from = union.load == null
          ? math.min(dayStart, candidate.present ? candidate.sleepOnsetSec : dayStart)
          : unionFrom;
      final to = union.load == null
          ? math.max(dayEnd - 1 + napBoundaryBufferSec,
              candidate.present ? candidate.sleepOffsetSec - 1 : 0)
          : unionTo;
      union.load = await _loadUnion(dayId, from, to, ownership, stats: stats);
    }
    final windows = await _cutUnionWindows(union?.load, [
      (dayStart, dayEnd - 1 + napBoundaryBufferSec),
      (candidate.sleepOnsetSec, candidate.sleepOffsetSec - 1),
    ], ownership, dayStart: dayStart, dayEnd: dayEnd);

    // Load the day PLUS the nap boundary buffer in ONE pass (each
    // _loadSubstrateRange spawns its own isolate, so a second load would
    // double that cost) and slice the calendar day back out of it. Without
    // this, the live decoded path — run()/runDays()/rescanRecent(), i.e. every
    // non-import day — fell back to napSub == daySub and went on bisecting
    // naps at midnight.
    var napSub = windows.$1[0] ?? await _loadSubstrateRange(
      dayStart,
      dayEnd - 1 + napBoundaryBufferSec,
      dayId: dayId,
      stats: stats,
      ownership: ownership,
      load: 'day',
    );
    // A day the primary band never saw is the ACTIVE WEARABLE's, when one is
    // chosen and flagged on (inputs/canonical.dart). Never mixed: a day with
    // a single primary row stays the primary's, so WHOOP days cannot move.
    // "Saw" is the calendar day, the same test the scope and the re-derive
    // use (`decodedRecTsMaxByDay`): band rows only in the next morning's nap
    // buffer do not keep the wearable off a day it alone covers.
    final wearable = (windows.$2 ?? napSub.slice(dayStart, dayEnd)).isEmpty
        ? await activeWearable() : null;
    if (wearable != null) {
      await _resolveSparseOwnership(
          unionFrom, unionTo, wearable.$1, ownership, priority);
      napSub = await wearableSubstrate(
          wearable, dayStart, dayEnd - 1 + napBoundaryBufferSec);
    }
    final daySub = wearable == null && windows.$2 != null
        ? windows.$2! : napSub.slice(dayStart, dayEnd);
    Substrate sleepSub = Substrate.empty;
    if (candidate.present &&
        candidate.sleepOffsetSec > candidate.sleepOnsetSec) {
      sleepSub = wearable != null
          ? await wearableSubstrate(wearable, candidate.sleepOnsetSec,
              candidate.sleepOffsetSec - 1)
          : windows.$1[1] ?? await _loadSubstrateRange(
              candidate.sleepOnsetSec,
              candidate.sleepOffsetSec - 1,
              dayId: dayId,
              stats: stats,
              ownership: ownership,
              load: 'sleep',
            );
    }
    // Single safe merge into the shared max-tracking diagnostics — one
    // statement, no `await` in between, so it's atomic relative to any other
    // concurrently-running day's identical merge.
    if (stats.pages > (_diag['max_day_raw_pages'] as int)) {
      _diag['max_day_raw_pages'] = stats.pages;
    }
    if (stats.rows > (_diag['max_day_raw_rows'] as int)) {
      _diag['max_day_raw_rows'] = stats.rows;
    }
    // Tonight's sleep is the NEXT day's main sleep; it is only known once
    // that day has derived, and this day keeps re-deriving until it
    // finalizes, so it converges on the following pass. A day that would
    // finalize in the same pass its next day is still deriving is held back
    // ([PreparedDerivationDay.tonightPending]), or which of the two finished
    // first would decide its stored result for good.
    final nextDayId = localDateLabel(dayEnd);
    // One read, so the window and the stages always come from the same row.
    final nextRow = await LocalDb.dayResult(nextDayId);
    final nextSpan = (nextRow?['skipped'] as num?)?.toInt() == 1
        ? null
        : storedWindowSpan(nextRow?['window_json']);
    final tonight = tonightSleep(
      nextSpan,
      dayStartSec: dayStart,
      dayEndSec: dayEnd,
      sleepOffsetSec: candidate.present ? candidate.sleepOffsetSec : 0,
    );
    var dipHr = const <int>[];
    if (candidate.present) {
      final window = await _dipWindow(
          dayStart: dayStart, onsetSec: candidate.sleepOnsetSec);
      final before = wearable != null
          ? await wearableSubstrate(wearable, window.$1, window.$2 - 1)
          : await _loadSubstrateRange(window.$1, window.$2 - 1,
              dayId: dayId,
              stats: stats,
              ownership: (await _resolveOwnership(window.$1, window.$2)).$1,
              load: 'dip');
      dipHr = dipBaselineHr(before, window, await _workoutSpans(window));
    }
    final prepared = candidate.toPreparedDay(
      dipBaselineHr: dipHr,
      useHmmStages: useHmmStages,
      daySub: daySub,
      napSub: napSub,
      sleepSub: sleepSub,
      tonightSleepOnsetSec: tonight?.startSec ?? 0,
      tonightSleepOffsetSec: tonight?.endSec ?? 0,
      // Only a step counter's ticks are read against these.
      tonightAsleepMinutes: tonight == null ||
              ana.calibrationFor(_stepCounterModulus, daySub.deviceFamily) ==
                  null
          ? const {}
          : storedAsleepMinutes(nextRow?['payload_json'], tonight),
      // No span, not just no row: a stored '{}' is no window either. Not
      // `tonight == null`: a next night that starts after midnight has a
      // window but no tonight, and holding on it would hold every such day.
      tonightPending: (nextSpan == null && _passUnfinished.contains(nextDayId)) ||
          debugHoldTonight.contains(dayId),
      ownership: ownership,
      priority: priority,
    );
    // Wearable construction and supplied imports have other inputs; only the
    // canonical decoded load above can carry this revision provenance.
    if (wearable == null && ceilingInput != null) {
      _ceilingInput[prepared] = ceilingInput;
    }
    return prepared;
  }

  /// [next] (the following day's main sleep) when it is TONIGHT's from this
  /// day's side: begun inside this day and after its own sleep ended.
  static ({int startSec, int endSec})? tonightSleep(
    ({int startSec, int endSec})? next, {
    required int dayStartSec,
    required int dayEndSec,
    required int sleepOffsetSec,
  }) {
    if (next == null) return null;
    if (next.startSec < dayStartSec || next.startSec >= dayEndSec) return null;
    if (next.startSec < sleepOffsetSec) return null;
    return next;
  }

  /// Who owns each anchor signal over `[from, to]`, plus the order that
  /// answer resolved under.
  ///
  /// ONE resolver for every substrate load, because a window staged from one
  /// device's rows and scored from another's is two different nights. The two
  /// call sites pass different windows — staging's is candidate-INDEPENDENT
  /// (`_targetDayWindow`), the prepared day's is the union that includes the
  /// candidate — so the spans differ, but the rule producing them does not.
  Future<(Map<InputSignal, List<OwnedSpan>>, Map<InputSignal, List<String>>)>
      _resolveOwnership(int from, int to) async {
    // Loads include `to`; coverage queries and ownership spans are half-open.
    final end = to + 1;
    final ownership = <InputSignal, List<OwnedSpan>>{};
    // The order each signal ACTUALLY resolved under, carried on the prepared
    // day so `priority_hash` names it by construction instead of re-reading
    // `signal_priority` after the day computed (which could stamp an order
    // the user changed mid-derive, and cost a query per signal per day).
    final priority = <InputSignal, List<String>>{};
    for (final sig in const [
      InputSignal.hr1Hz,
      InputSignal.rrIntervals,
      // These three ride bundled inside the same `decoded_onehz` row as hr —
      // resolved here so a contended second can be spliced field-by-field
      // (see `composeOneHzFrames`) instead of the whole row silently
      // following whichever device won hr1Hz.
      InputSignal.accel1Hz,
      InputSignal.ppgRedIr,
      InputSignal.skinTempRaw,
    ]) {
      // BINDING: `signal_priority` ships EMPTY by design (M3 deliberately did
      // not seed a physics ladder). "No priority row" means "the primary
      // device owns this window", never "skip masking" and never "let every
      // candidate in unranked" — so an empty read here becomes a
      // single-candidate priority list of just the primary, not the raw
      // empty list `resolveOwnership` would otherwise read as "nothing is a
      // candidate; abstain". A second device's rows stay excluded from the
      // substrate until the user (or a future milestone's physics ladder)
      // gives it a rank — the conservative default, and the one that keeps
      // today's single-device installs byte-identical.
      final rawPriority = await LocalDb.signalPriority(sig);
      final coverage = await LocalDb.coverageIntervals(sig, from, end);
      var resolved = rawPriority.isEmpty
          ? const <String>[LocalDb.kPrimaryDeviceId]
          // A device with a coverage row here is definitionally declaring
          // this signal (db.dart's own contract for `device_coverage`).
          // Union it in below the stored ranking rather than dropping it —
          // otherwise any device paired after the user last customized
          // priority for this signal is silently excluded from ownership
          // forever, with no automatic re-seed path. Never persisted (see
          // note above): same in-memory-only property as the empty-priority
          // fallback.
          : [
              ...rawPriority,
              ...{for (final iv in coverage) iv.deviceId}
                  .difference(rawPriority.toSet())
                  .toList()
                ..sort(),
            ];
      // Rule R6: a flag-off device ranked for (or covering) this signal owns
      // nothing; its windows fall through to the next flag-on device. Nor
      // does a flag-on one whose rows these loads never read (`bandDay`).
      // Nothing left = the empty-priority default, never "abstain".
      if (rawPriority.isNotEmpty) {
        final kept = await flagOnOrPrimary(resolved, bandDay: true);
        resolved = kept.isEmpty ? const [LocalDb.kPrimaryDeviceId] : kept;
      }
      priority[sig] = resolved;
      ownership[sig] = resolveOwnership(
        coverage: coverage,
        priority: resolved,
        from: from,
        to: end,
        signal: sig,
      );
    }
    return (ownership, priority);
  }

  /// Sparse HR (a wearable storing HR a minute or more apart; coverage stamps
  /// it `hrSparse`, never `hr1Hz`) over `[from, to]`, added to [ownership]
  /// and [priority]. Only on a day the ACTIVE wearable decides: a band's day
  /// never resolves it, so a watch worn beside the band cannot add an owner
  /// (and a `coverage` key) to that day's payload. Unranked, the active
  /// wearable owns it, so of two paired watches only the chosen one's
  /// minutes count; in the priority (and so `priority_hash`) only once the
  /// user ranks it.
  Future<void> _resolveSparseOwnership(
    int from,
    int to,
    String activeId,
    Map<InputSignal, List<OwnedSpan>> ownership,
    Map<InputSignal, List<String>> priority,
  ) async {
    final rawSparse = await LocalDb.signalPriority(InputSignal.hrSparse);
    final sparseCoverage =
        await LocalDb.coverageIntervals(InputSignal.hrSparse, from, to);
    // Flag-off devices dropped (rule R6); [activeId]'s flag is on.
    final ranked = rawSparse.isEmpty
        ? const <String>[]
        : await flagOnOrPrimary([
            ...rawSparse,
            ...{for (final iv in sparseCoverage) iv.deviceId}
                .difference(rawSparse.toSet())
                .toList()
              ..sort(),
          ]);
    final sparsePriority = ranked.isNotEmpty ? ranked : [activeId];
    if (ranked.isNotEmpty) priority[InputSignal.hrSparse] = sparsePriority;
    ownership[InputSignal.hrSparse] = resolveOwnership(
      coverage: sparseCoverage,
      priority: sparsePriority,
      from: from,
      to: to,
      signal: InputSignal.hrSparse,
    );
  }

  Future<SleepSessionCandidate> _sleepCandidateForDay(
    String dayId, {
    _PrepareStats? stats,
    _PrepareUnion? union,
    bool? useHmmStages,
  }) async {
    final hmmStages = useHmmStages ?? await _hmmStagesOn();
    // A user sleep override is the source of truth — never serve the cached auto
    // candidate, and don't cache the override result (so a later edit / clear is
    // not shadowed by a stale artifact). The auto path keeps its finalized cache.
    // The RAM worker cache below keys the override itself, including edits.
    final overrideRow = await LocalDb.getSleepOverride(dayId);
    final override = overrideRow == null
        ? null
        : SleepWindowOverride(
            dayId: dayId,
            onsetSec: (overrideRow['onset_ts'] as num).toInt(),
            offsetSec: (overrideRow['offset_ts'] as num).toInt(),
            source: overrideRow['source'] as String? ?? 'manual',
          );

    if (override == null) {
      final finalized = await LocalDb.finalizedDayIds(kAlgoVersion);
      if (finalized.contains(dayId)) {
        final cached = await LocalDb.sleepSessionCandidate(dayId, kAlgoVersion);
        final raw = cached?['payload_json'];
        if (raw is String && raw.isNotEmpty) {
          try {
            final decoded = jsonDecode(raw);
            final cachedNight = decoded is Map
                ? SleepSessionCandidate.fromJson(
                    decoded.cast<String, dynamic>())
                : null;
            // A device's night is re-staged, not served from the cache: its
            // device may have had its flag turned off or lost the active
            // slot since (rule R6), and then nothing of it may remain.
            if (cachedNight != null &&
                !_deviceStaged(cachedNight)) {
              return cachedNight;
            }
          } catch (_) {
            // Fall through to rebuild the artifact.
          }
        }
      }
    }
    final range = _targetDayWindow(dayId);
    // OWNED ROWS ONLY, the same as every other substrate load. This window is
    // candidate-independent, so ownership CAN be resolved before the candidate
    // exists — and it has to be: staging the night off both devices' rows
    // while `napSub`/`sleepSub` score it off one device's is a window found in
    // a night that was never scored.
    final (searchOwnership, searchPriority) =
        await _resolveOwnership(range.$1, range.$2);
    final rowsEpoch = _retentionEpoch;
    _checkpointPlans.remove(dayId);
    NightCheckpointPlan? checkpointPlan;
    if (!debugCheckpoints.disabled && _canRetainSubstrate) {
      try {
        final db = await LocalDb.instance;
        final generation = LocalDb.storeGeneration;
        if (_checkpointGeneration != null && _checkpointGeneration != generation) {
          // Invalidate cached state while preserving the owners' work counters.
          for (final state in _nightStates.values) { state.clear(); }
          _cardioRowChunks.clear();
          _checkpointPlans.clear();
        }
        _checkpointGeneration = generation;
        final rows = await db.rawQuery(
          'SELECT bucket, rev FROM input_rev WHERE bucket >= ? AND bucket <= ? '
          'ORDER BY bucket', [range.$1 ~/ 900, range.$2 ~/ 900]);
        checkpointPlan = NightCheckpointPlan(range.$1, range.$2,
          {for (final r in rows) r['bucket'] as int: r['rev'] as int},
          generation, rowsEpoch, await LocalDb.storeIdentity(executor: db));
      } catch (_) {
        // Missing provenance costs a cold pass, never a partial adoption.
      }
    }
    Future<List<List<Object>>?> readRevisions() async {
      try {
        final out = <List<Object>>[];
        final first = DateTime.fromMillisecondsSinceEpoch(range.$1 * 1000);
        for (var d = DateTime(first.year, first.month, first.day);
            d.millisecondsSinceEpoch ~/ 1000 <= range.$2;
            d = DateTime(d.year, d.month, d.day + 1)) {
          final label = dayLabelOf(d);
          final fp = await LocalDb.inputDayFingerprint(label);
          out.add([label, fp.revisionSum, fp.revisionMax, fp.generation]);
        }
        return out;
      } catch (_) {
        return null; // Unavailable provenance costs a staging, never a hit.
      }
    }
    var revisions = (!debugDisableStagedSleepCache ||
            (!debugDisableCardioRows && _canRetainSubstrate))
        ? await readRevisions()
        : null;
    Substrate? cutSearch;
    if (union != null) {
      final from = range.$1;
      final to = _localNextDayLabelToSec(dayId) - 1 + napBoundaryBufferSec;
      final (owned, ranked) = await _resolveOwnership(from, to);
      union.ownership = owned;
      union.priority = ranked;
      union.load = await _loadUnion(dayId, from, to, owned, stats: stats,
          search: union, window: (from: range.$1, to: range.$2,
            ownership: searchOwnership));
      cutSearch = union.search;
      union.search = null;
      if (cutSearch == null) {
        final cuts = await _cutUnionWindows(union.load, [range], searchOwnership);
        cutSearch = cuts.$1.single;
      }
    }
    final searchSub = cutSearch ?? await _loadSubstrateRange(
      range.$1,
      range.$2,
      dayId: dayId,
      stats: stats,
      ownership: searchOwnership,
      load: 'search',
    );
    // A decoded-row replacement that commits during the load changes the rows
    // read after the key was taken; such a pass stages without the cache.
    if (revisions != null &&
        jsonEncode(await readRevisions()) != jsonEncode(revisions)) {
      revisions = null;
    }
    // PERSONALIZED STAGER (v42): stage on a WORKER isolate, NOT the main/UI
    // thread. cardioStager reads analytics "ambient" globals — the rolling sleep
    // profile (`cardioUserProfile`) it blends in (bounded ≤0.5) and the
    // observation-recording flag it folds back afterwards. Those globals are
    // ISOLATE-LOCAL (they don't cross `Isolate.run`), which is why v42 originally
    // ran staging on the main isolate — and, per-30-s-epoch over a full night,
    // that landed the trig/Lomb–Scargle load on the UI thread and produced the
    // recurring multi-second freezes → Android ANRs (Crashlytics 0.9.13). We now
    //   (1) read the profile from the DB HERE (the main isolate owns the DB) as
    //       plain JSON,
    //   (2) re-arm the ambient globals and run the staging + EWMA profile fold
    //       INSIDE the worker, and
    //   (3) return the staged candidate + folded profile as plain JSON to persist
    //       back on main.
    // The worker isolate dies after `Isolate.run`, so the recording flag can't
    // leak into the next day's derivation — no try/finally reset needed.
    final profileJson = await _loadSleepUserProfileJson();
    // Which day_ids have ALREADY been folded into that profile. See
    // [_kFoldedDaysKey] for why this exists and why a legacy profile that
    // lacks it is discarded rather than trusted.
    final foldedDays = SleepProfilePolicy.foldedDays(profileJson);
    // A fold is once per day_id, ever, so it must not take a pass that staged
    // the night while it was still going (the first light pass after 00:15
    // sees an hour of it). The day re-stages until it finalizes, so a pass
    // after the day's window has closed is always still to come.
    // The edge is that of whoever owns tonight's rows: a wearable-only night
    // has no band rows, and a band-only edge would never let it fold, but a
    // band night must not fold on a wearable that synced further.
    final owners = {
      for (final spans in searchOwnership.values)
        for (final s in spans) s.deviceId,
    };
    final wearableId = (await activeWearable())?.$1;
    final mayFold = SleepProfilePolicy.nightOver(
          dataEdgeSec: SleepProfilePolicy.foldEdge(
            bandEdge: await LocalDb.lastDecodedRecTs(),
            wearableEdge: await wearableLastTs(),
            bandOwns: owners.contains(LocalDb.kPrimaryDeviceId),
            wearableOwns: wearableId != null && owners.contains(wearableId),
          ),
          dayEndSec: range.$2,
        ) &&
        SleepProfilePolicy.shouldFold(
          alreadyFolded: foldedDays,
          dayId: dayId,
          hasOverride: override != null,
        );
    // The habitual-midsleep prior needs 14 distinct days and this call carries
    // ~36 h of substrate, so without the STORED windows the prior can never
    // fire in production and every night is anchored to the 03:30 cold start.
    // Read on main (the DB lives here) and capture into the worker.
    final priorSleep = await storedSleepHistory(excludeDay: dayId);
    // The band's own hypnogram, from its own table — never `observation`.
    // Gated inside calendarDays; an override outranks it, so skip the read.
    // Only a device that owns hr1Hz over the night may stage it — or any
    // device, when our own rows never saw that night (an unclaimed night).
    // Never a device whose flag is off (rule R6), nor one that is not the
    // active wearable.
    var vendorNights = override != null
        ? const <VendorNight>[]
        : ownedVendorNights(
            await enabledVendorNights(
                await LocalDb.vendorSleepNights(range.$1, range.$2)),
            searchOwnership[InputSignal.hr1Hz] ?? const [],
            primaryDeviceId: LocalDb.kPrimaryDeviceId,
            ourTsSec: searchSub.tsSec,
          );
    // A day the primary band never saw, staged by us off the active
    // wearable's own records when it keeps no hypnogram (inputs/canonical.dart).
    // "Saw" is the calendar day, the test that hands the day to the wearable
    // ([_prepareTargetDay]): band rows from the previous afternoon, before
    // the ring went on, must not leave the ring's night unstaged.
    final ownNight = override == null &&
            (searchSub.lastTs ?? -1) < _localDayLabelToSec(dayId)
        ? await wearableNight(range.$1, range.$2)
        : null;
    if (ownNight != null) {
      vendorNights = ownNight.source == kRawNightSource
          ? [ownNight, ...vendorNights]
          : [...vendorNights, ownNight];
    }
    String? stagingKey;
    if ((revisions != null && !debugDisableStagedSleepCache) || checkpointPlan != null) {
      try {
        final stagingWearable = override == null ? await activeWearable() : null;
        String inputKey(bool prefixContext) => stagingInputKey(
          fromSec: range.$1,
          toSec: range.$2,
          revisions: revisions ?? const [],
          sub: searchSub,
          ownership: searchOwnership,
          priority: searchPriority,
          override: override,
          profileJson: profileJson,
          priorSleep: priorSleep,
          vendorNights: vendorNights,
          activeWearable: stagingWearable,
          prefixContext: prefixContext,
          useHmmStages: hmmStages,
        );
        if (revisions != null && !debugDisableStagedSleepCache) stagingKey = inputKey(false);
        if (checkpointPlan != null) {
          // Prefix reuse omits revision aggregates. The durable store id
          // survives restart and changes when wipe/restore replaces inputs.
          checkpointPlan.context = sha1.convert(utf8.encode(jsonEncode([
            checkpointPlan.storeId, inputKey(true),
          ]))).toString();
          checkpointPlan.boundary = ((searchSub.lastTs ?? 0) + 1) ~/ 900 * 900;
        }
      } catch (_) {
        // A context that cannot be keyed still takes the ordinary worker path.
        checkpointPlan = null;
      }
    }
    // Cancellable + TIMED OUT. This site previously used a bare `Isolate.run`
    // with no timeout at all, so a hung staging pass never completed its future
    // — `_running` stayed true and `DeriveScheduler._drain` never returned, i.e.
    // all derivation was dead until app restart.
    final skipUnusedDays = !debugDisableTargetDaySkip;
    // Read here: a `_perDayTimeout` inside `stage` would capture `this` into
    // the context the worker closure ships, and the engine's callbacks (the
    // app's own fields) are not sendable.
    final stageTimeout = _perDayTimeout;
    final cacheRows = !debugDisableCardioRows && _canRetainSubstrate &&
        rowsEpoch == _retentionEpoch && revisions != null;
    final rowRevisions = <String, (int, int, int)>{
      for (final r in revisions ?? const <List<Object>>[])
        r[0] as String: (r[1] as int, r[2] as int, r[3] as int),
    };
    final rowGeneration = LocalDb.storeGeneration;
    final rowsLo = range.$1 - _cardioRowsSlackSec;
    final rowsHi = range.$2 + _cardioRowsSlackSec;
    _cardioRowChunks.removeWhere((c) =>
        c.generation != rowGeneration || c.algorithm != kAlgoVersion ||
        (c.overlaps(rowsLo, rowsHi) &&
          !c.matches(rowRevisions, rowGeneration, kAlgoVersion)));
    final sentChunks = cacheRows ? [for (final c in _cardioRowChunks)
      if (c.overlaps(rowsLo, rowsHi)) c] : <CardioRowsChunk>[];
    final rowBytes = [for (final c in sentChunks) c.bytes];
    if (checkpointPlan != null && checkpointPlan.boundary > range.$1 &&
        checkpointPlan.context != null) {
      // A RAM state clears itself when the input revision moved (see
      // NightRrState.context), so one that no longer matches is not a live
      // start: clear it here and let the compatible disk checkpoint restore
      // the night, instead of skipping it and reprocessing the whole night.
      final ram = _nightStates[dayId];
      var ramLive = ram?.canStream == true;
      if (ram != null && ramLive) {
        try {
          final w = ram.window;
          if (w == null) {
            ramLive = false;
          } else {
            final (rev, gen) = await _nightInputRevision(w.$1, w.$2);
            ramLive = ram.hasContext(rev, gen, kAlgoVersion);
          }
        } catch (_) {
          ramLive = false;
        }
        if (!ramLive) ram.clear();
      }
      if (!ramLive &&
          _nightStates[dayId]?.acceptsCheckpointAlgorithm(kAlgoVersion) != false) {
        try {
          debugCheckpoints.reads++;
          final row = await LocalDb.dayCheckpoint(dayId, kAlgoVersion,
              maxBytes: maxNightCheckpointBytes);
          if (row == null) {
            debugCheckpoints.misses++;
          } else {
            final context = checkpointPlan.context!;
            final from = checkpointPlan.from, through = checkpointPlan.through;
            final inputRevisions = checkpointPlan.revisions;
            final searchRr = searchSub.rrMs, searchTimes = searchSub.rrTsMs;
            final restored = await _runIsolateCancellable(
              () => decodeNightCheckpoint(row, dayId, kAlgoVersion, context,
                  from, through, inputRevisions,
                  searchRr: searchRr, searchTimes: searchTimes), _perDayTimeout,
              label: 'checkpoint-read $dayId');
            if (restored.rejection != null) {
              debugCheckpoints.reject(restored.rejection!);
              debugCheckpoints.misses++;
            } else if (LocalDb.storeGeneration == checkpointPlan.generation &&
                rowsEpoch == _retentionEpoch) {
              checkpointPlan.restored = restored.night;
              if (cacheRows && restored.cardio != null) rowBytes.add(restored.cardio!);
            }
          }
        } catch (_) {
          debugCheckpoints.misses++;
        }
      }
      checkpointPlan.cardio = rowBytes;
      _checkpointPlans[dayId] = checkpointPlan;
      while (_checkpointPlans.length > 3) {
        _checkpointPlans.remove(_checkpointPlans.keys.first);
      }
    }
    Future<(String, String?, int, Uint8List?, int, int, List<String>)> stage() =>
        _runIsolateCancellable(() {
      try {
        final p = profileJson == null
            ? null
            : ana.SleepUserProfile.fromJson(
                (jsonDecode(profileJson) as Map).cast<String, dynamic>());
        // Warm-up gate — see SleepProfilePolicy.shouldBlend. Note the profile
        // is only WITHHELD FROM STAGING here; accumulation into it happens on
        // the main isolate in _foldObservationIntoProfile, which re-reads the
        // current profile, so a withheld night still counts toward `nights`.
        ana.cardioUserProfile =
            SleepProfilePolicy.shouldBlend(p?.nights) ? p : null;
      } catch (_) {
        // Defense in depth: an incompatible/outdated persisted profile must
        // fall back to a cold start, never throw inside the worker (an uncaught
        // throw here bubbles to processDay's per-day catch → the day gets stuck
        // marked 'error' every pass until the row is fixed).
        ana.cardioUserProfile = null;
      }
      ana.cardioRecordObservations = true;
      ana.resetCardioObservations();
      debugSegmentedDayCount = 0;
      final rowOperations = <String>[];
      final ana.CardioRowCache? rowCache;
      if (cacheRows) {
        rowCache = decodeCardioRows(rowBytes);
        rowOperations.addAll(['decode:worker', 'merge:worker']);
      } else {
        rowCache = null;
      }
      final candidate = prepareSleepSessionCandidate(
        searchSub,
        targetDay: dayId,
        skipUnusedDays: skipUnusedDays,
        recordTargetOnly: true,
        override: override,
        priorSleep: priorSleep,
        vendorNights: vendorNights,
        rowCache: rowCache,
      );
      // Fold the TARGET sleep (most epochs of its own observations) into the
      // rolling profile — done here in the worker because the observations live
      // in THIS isolate's globals. Skipped for overrides. EWMA self-seeds.
      String? observationJson;
      // IDEMPOTENT PER DAY. `fold()` is an EWMA step that also increments
      // `nights`, and this path runs on EVERY staging pass for a day — an
      // algo-version bump, a BLE-drain re-derive, a backfill sweep. Without a
      // guard the same handful of real nights fold hundreds of times: a real
      // user export showed `nights: 1348` against 12 days of data, which pins
      // `personalWeight` at its 0.5 cap from day one and collapses the EWMA
      // onto whichever day was re-derived last. Measured effect of that
      // corrupt profile on the same nights: wake 4.3% -> 36.4%, deep 1.9% ->
      // 0.0%. One fold per day_id, ever.
      if (mayFold && candidate.present) {
        final obs = ana.takeCardioObservations();
        // THIS night's own observation, matched on the window it was staged
        // over. The search window also stages the day before's sessions; the
        // longest of all of them is not necessarily the night chosen.
        final main = observationOfNight(
            obs, candidate.sleepOnsetSec, candidate.sleepOffsetSec);
        if (main != null) {
          if (main.epochs >= 120) {
            // require ≥60 min — not a nap.
            // Return the raw OBSERVATION, not a folded profile. Folding here
            // would bake in the profile this worker read before staging began,
            // and a concurrent day may have written a newer one since. The
            // fold happens on the main isolate under the profile lock.
            observationJson = jsonEncode({
              'epochs': main.epochs,
              'hr_floor_p5': main.hrFloorP5,
              'hr_floor_p25': main.hrFloorP25,
              'hr_sleep_median': main.hrSleepMedian,
              'hr_arousal': main.hrArousal,
              'rmssd_med': main.rmssdMed,
              'rmssd_mad': main.rmssdMad,
              'enmo_still_cut': main.enmoStillCut,
              'enmo_move_cut': main.enmoMoveCut,
              'lfhf_med': main.lfhfMed,
              'rk_med': main.rkMed,
            });
          }
        }
      }
      final rowsOut = rowCache == null ? null :
          encodeCardioRows(rowCache, rowsLo, rowsHi);
      if (rowCache != null) rowOperations.add('prune:worker');
      return (jsonEncode(candidate.toJson()), observationJson,
        debugSegmentedDayCount, rowsOut, rowCache?.hits ?? 0,
        rowCache?.misses ?? 0, rowOperations);
    }, stageTimeout, label: 'sleep-staging $dayId');
    final hit = stagingKey == null ? null : _stagedSleepCache.lookup(
        dayId, kAlgoVersion, stagingKey, mayFold: mayFold);
    final String candidateJson;
    final String? observationJson;
    // Reuse worker output only; banked-night and fold checks below still run.
    if (hit != null) {
      candidateJson = hit.candidateJson;
      observationJson = mayFold ? hit.observationJson : null;
    } else {
      debugStagingComputations++;
      final result = await stage();
      if (checkpointPlan != null && result.$4 != null) {
        checkpointPlan.cardio = [result.$4!];
      }
      candidateJson = result.$1;
      observationJson = result.$2;
      debugCardioRowHits += result.$5;
      debugCardioRowMisses += result.$6;
      _cardioRowOperations.addAll(result.$7);
      if (_canRetainSubstrate && rowsEpoch == _retentionEpoch &&
          LocalDb.storeGeneration == rowGeneration && !debugDisableCardioRows) {
        _cardioRowChunks.removeWhere(sentChunks.contains);
        if (result.$4 != null && result.$4!.length <= _cardioRowsMaxBytes) {
          _cardioRowChunks.add(CardioRowsChunk(result.$4!, rowsLo, rowsHi,
            rowRevisions, rowGeneration, kAlgoVersion));
        }
        // Bound both disjoint windows and repeated fingerprint variants.
        final newest = _cardioRowChunks.fold<int>(rowsHi,
            (hi, c) => math.max(hi, c.hiSec));
        _cardioRowChunks.removeWhere((c) => c.hiSec < newest - 4 * 24 * 3600);
        while (_cardioRowChunks.length > 4 ||
            _cardioRowChunks.fold<int>(0, (n, c) => n + c.bytes.length) >
                _cardioRowsMaxBytes) {
          _cardioRowChunks.removeAt(0);
        }
      }
      debugOnStagingWalk?.call(mayFold, result.$3, observationJson);
      if (stagingKey != null) {
        _stagedSleepCache.store(dayId, StagedSleepEntry(
          algoVersion: kAlgoVersion,
          key: stagingKey,
          mayFold: mayFold,
          candidateJson: candidateJson,
          observationJson: observationJson,
        ));
      }
    }
    final candidate = SleepSessionCandidate.fromJson(
        (jsonDecode(candidateJson) as Map).cast<String, dynamic>());
    for (final f in candidate.flags) {
      if (f.startsWith('VENDOR_SLEEP_IGNORED:')) _log('derive $dayId: $f');
    }
    if (override == null) {
      // NEVER RE-STAGE A NIGHT SHORTER THAN THE ONE ALREADY BANKED (#242).
      //
      // A day re-stages on every pass for its first 48 h, and the substrate it
      // stages over does not only grow: `pruneDecodedBeforeRecTs` runs once the
      // covering day is derived, so a later pass can look at the same night
      // through less data and produce a shorter one — which then REPLACED the
      // good candidate, and the day rebuilt from it. That is the reported "it
      // got fixed, then a few syncs later it went back", and it is a write-path
      // defect, not a staging one (a mid-night wake bridges and sums correctly).
      //
      // The guard belongs HERE rather than on the day result: the candidate is
      // upstream of the sleep block, the hypnogram AND every sleep scalar, so
      // keeping the richer one keeps the whole day internally consistent.
      // Swapping a richer sleep block into a thinner day's bundle would pair
      // last pass's night with this pass's stage minutes.
      //
      // Keyed at this algo version, so a bump still re-stages from scratch —
      // that is what a bump is for. An override never reaches this branch, so a
      // user shortening their own night is untouched.
      final stored = await LocalDb.sleepSessionCandidate(dayId, kAlgoVersion);
      final storedJson = stored?['payload_json'];
      if (storedJson is String && storedJson.isNotEmpty) {
        try {
          final prev = SleepSessionCandidate.fromJson(
              (jsonDecode(storedJson) as Map).cast<String, dynamic>());
          // A banked device night is kept over a fresh pass only while the
          // same device stages this one: otherwise its device may no longer
          // stage here (flag off, or another wearable made active; rule R6).
          // The same device's fresh night can be shorter only because its
          // HR rows from the evening before were pruned.
          final sourceGone = _deviceStaged(prev) &&
              (prev.deviceId == null || prev.deviceId != candidate.deviceId);
          if (!sourceGone && keepsBankedNight(prev, candidate)) {
            _log('derive $dayId: kept the banked night '
                '(${_tstSec(prev)} s) over this pass\'s '
                '${_tstSec(candidate)} s — less substrate, not a shorter night');
            return prev;
          }
        } catch (_) {
          // Undecodable stored candidate — the fresh one is strictly better.
        }
      }
      await LocalDb.putSleepSessionCandidate(
        dayId: dayId,
        algoVersion: kAlgoVersion,
        payloadJson: candidateJson,
      );
      if (observationJson != null) {
        // BEST-EFFORT, and deliberately isolated from the day's success path.
        // The fold is bookkeeping; the day's real result is already persisted
        // above. `updateBaseline` takes an exclusive SQLite write lock, and the
        // whole point of this change is that two derivation isolates contend
        // for it — so SQLITE_BUSY here is an EXPECTED outcome, not an
        // exceptional one. Letting it escape would hit processDay's broad
        // catch, which calls `_markDaySkipped` and increments `failures`,
        // throwing away a fully computed day (and holding the timezone) over a
        // bookkeeping write.
        //
        // KNOWN LIMITATION — a swallowed failure here is PERMANENT for this
        // day, not retried. Once the day finalizes, the cached-candidate
        // short-circuit at the top of this method returns before staging runs,
        // so `observationJson` is never regenerated and the fold never happens.
        // Same for a day whose override is later removed if it already has a
        // cached candidate from before the override.
        //
        // Accepted deliberately rather than fixed: the profile is an EWMA with
        // a ~14-night horizon and a hard 0.5 blend cap, so one missing night is
        // a small perturbation, whereas a retry path needs durable pending
        // state and a way to distinguish "failed, retry" from "declined
        // permanently" (a <120-epoch nap never folds, and would otherwise
        // bypass the candidate cache and re-stage on every sweep forever).
        // If the fold ever stops being best-effort, that state machine is the
        // thing to build — do not simply bypass the cache.
        try {
          await _foldObservationIntoProfile(dayId, observationJson);
        } catch (e) {
          _log('sleep profile fold skipped for $dayId (day result kept, '
              'this night will not contribute to the profile): $e');
        }
      }
    }
    return candidate;
  }

  /// Fold one night's observation into the shared profile, serialised against
  /// every other day in the sweep.
  ///
  /// The profile is RE-READ inside the lock and [SleepProfilePolicy.shouldFold]
  /// re-checked, because the value this day read before staging is stale by
  /// definition — a concurrently-derived day may have folded since. Skipping
  /// that re-check is what turns a read-modify-write race into a lost fold plus
  /// a lost day_id, and the day then re-folds forever.
  Future<void> _foldObservationIntoProfile(
      String dayId, String observationJson) async {
    final Map<String, dynamic> o;
    try {
      o = (jsonDecode(observationJson) as Map).cast<String, dynamic>();
    } catch (_) {
      return;
    }
    double? d(String k) => (o[k] as num?)?.toDouble();
    final observed = ana.SleepNightObservation(
      epochs: (o['epochs'] as num?)?.toInt() ?? 0,
      hrFloorP5: d('hr_floor_p5'),
      hrFloorP25: d('hr_floor_p25'),
      hrSleepMedian: d('hr_sleep_median'),
      hrArousal: d('hr_arousal'),
      rmssdMed: d('rmssd_med'),
      rmssdMad: d('rmssd_mad'),
      enmoStillCut: d('enmo_still_cut'),
      enmoMoveCut: d('enmo_move_cut'),
      lfhfMed: d('lfhf_med'),
      rkMed: d('rk_med'),
    );
    // The whole read-modify-write happens inside ONE exclusive DB transaction.
    // A Dart mutex cannot do this job: derivation can run from MORE THAN ONE
    // ISOLATE (Android headless sync wakes construct their own DerivationEngine
    // off the main one), and a `static` lock has one copy per isolate — so a
    // background heavy pass and a foreground sweep would each read the same
    // profile, fold, and clobber the other, losing both the fold and its
    // day_id from folded_days. SQLite's write lock is cross-connection and
    // therefore cross-isolate.
    debugOnProfileFold?.call(dayId);
    await LocalDb.updateBaseline('sleep_user_profile', (current) {
      // Re-derive freshness INSIDE the transaction: the value this day read
      // before staging is stale by definition, another lane may have folded
      // since. Returning null leaves the row untouched.
      final usable = SleepProfilePolicy.usableProfileJson(current);
      final freshDays = SleepProfilePolicy.foldedDays(usable);
      if (!SleepProfilePolicy.shouldFold(
          alreadyFolded: freshDays, dayId: dayId, hasOverride: false)) {
        return null;
      }
      final ana.SleepUserProfile base;
      try {
        base = usable == null
            ? const ana.SleepUserProfile()
            : ana.SleepUserProfile.fromJson(
                (jsonDecode(usable) as Map).cast<String, dynamic>());
      } catch (_) {
        return null; // unreadable — leave it for the cold-start path
      }
      return jsonEncode(SleepProfilePolicy.withFoldedDays(
          base.fold(observed).toJson(), freshDays, dayId));
    });
  }

  /// Read the persisted per-user sleep profile (`baselines` key
  /// `sleep_user_profile`) as raw JSON, for passing into the staging worker
  /// isolate. Absent/corrupt ⇒ null (cold start). DB read stays on the main
  /// isolate (the DB owner); the worker reconstructs the profile from this JSON.
  ///
  /// A profile written before per-day fold tracking existed carries no
  /// [_kFoldedDaysKey] and therefore an untrustworthy `nights` count and an
  /// EWMA skewed by repeated re-folds of the same nights. We cannot repair it
  /// (there is no record of which days went in), so we DISCARD it and rebuild.
  /// That degrades to pure per-night-local baselines — the cold-start path
  /// cardio_stager.dart was validated on — and the profile re-earns its weight
  /// over the next few nights under the corrected accounting.
  Future<String?> _loadSleepUserProfileJson() async {
    final row = await LocalDb.baseline('sleep_user_profile');
    final raw = row?['payload_json'];
    if (raw is! String || raw.isEmpty) return null;
    // Validate here (mirrors the cached-candidate guard above) so a corrupt
    // payload becomes a cold start, per this method's contract — rather than
    // throwing later inside the staging worker's `jsonDecode(...) as Map`.
    return SleepProfilePolicy.usableProfileJson(raw);
  }

  /// Stored sleep windows for the trailing [days] days, as the history the
  /// habitual-midsleep prior takes ([calendarDays]'s `priorSleep`).
  ///
  /// `window_json` is a projected column, so this is one small query — no
  /// bundle decode. Days with no window contribute nothing; the prior itself
  /// abstains below 14 distinct days.
  ///
  /// [excludeDay] drops the day being staged: its stored window is the PREVIOUS
  /// derive's answer for the very question being asked, and a re-derive that
  /// reads its own last answer back is not reproducible. The same bound keeps
  /// LATER nights out: only strictly earlier days form the prior, so
  /// re-deriving an old day never sees what came after it.
  @visibleForTesting
  Future<List<({int startSec, int endSec, String dayKey})>>
  storedSleepHistory({int days = 60, String? excludeDay}) async {
    final out = <({int startSec, int endSec, String dayKey})>[];
    try {
      for (final r in await LocalDb.sleepWindowRows(
        days,
        before: excludeDay,
      )) {
        final dayKey = r['day_id'] as String?;
        if (dayKey == null || dayKey.isEmpty || dayKey == excludeDay) continue;
        final span = storedWindowSpan(r['window_json']);
        if (span == null) continue;
        out.add((startSec: span.startSec, endSec: span.endSec, dayKey: dayKey));
      }
    } catch (e) {
      _log('sleep history for midsleep prior FAILED/skipped: $e');
    }
    return out;
  }

  /// One `day_result.window_json` as epoch seconds, or null when it holds no
  /// window. Every writer (this engine and both importers) stores a BARE
  /// `SleepWindow.toJson()`; only reading a `value` envelope skipped every row,
  /// so the midsleep prior never had history. Envelope still accepted (its
  /// `value` is the string '—' on a night with no sleep).
  static ({int startSec, int endSec})? storedWindowSpan(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final env = decoded['value'];
    final v = env is Map ? env : decoded;
    final onsetMs = (v['onset_ms'] as num?)?.toDouble();
    final offsetMs = (v['offset_ms'] as num?)?.toDouble();
    if (onsetMs == null || offsetMs == null) return null;
    final startSec = (onsetMs / 1000).round();
    final endSec = (offsetMs / 1000).round();
    if (startSec <= 0 || endSec <= startSec) return null;
    return (startSec: startSec, endSec: endSec);
  }

  /// The E13 owner holds one union per day. Only the loading turn is serial:
  /// a neighbouring day can borrow its completed overlap while staging runs.
  Future<RetainedSubstrate?> _loadUnion(String dayId, int from, int to,
      Map<InputSignal, List<OwnedSpan>> ownership, {_PrepareStats? stats,
      _PrepareUnion? search, SubstrateUnionWindow? window}) {
    final epoch = _retentionEpoch;
    return _unionLock.run(() async {
    int generation;
    Map<int, int> revisions;
    try {
      final db = await LocalDb.instance;
      generation = LocalDb.storeGeneration;
      final rows = await db.rawQuery(
          'SELECT bucket, rev FROM input_rev WHERE bucket >= ? AND bucket <= ? '
          'ORDER BY bucket', [from ~/ 900, to ~/ 900]);
      revisions = {for (final r in rows)
        (r['bucket'] as num).toInt(): (r['rev'] as num).toInt()};
    } catch (_) {
      _dropRetainedDay(dayId);
      return null;
    }
    final context = substrateLoadContext(from, to, generation, ownership);
    final bases = _canRetainSubstrate ? [for (final base in _retained.unions)
      if (base.version == kAlgoVersion && base.generation == generation &&
          base.context == substrateLoadContext(base.from!, base.to!,
              generation, base.ownership)) base] : <RetainedSubstrate>[];
    final stretches = reusableUnionStretches(bases, from, to, revisions, ownership);
    final timeout = _perDayTimeout;
    final whole = stretches.length == 1 &&
        stretches.single.$1 == stretches.single.$3.from &&
        stretches.single.$2 == stretches.single.$3.to;
    final borrowed = whole ? <RetainedSubstrate?>[stretches.single.$3] :
        stretches.isEmpty ? <RetainedSubstrate?>[] :
        await _runIsolateCancellable(borrowUnionJob(stretches, ownership),
          timeout, label: 'union-borrow $dayId');
    if (!whole) _unionWorkerCuts += borrowed.whereType<RetainedSubstrate>().length;
    final parts = <RetainedSubstrate>[];
    Future<RetainedSubstrate?> read(int a, int b) async {
      debugOnSubstrateLoad?.call(a, b, 'union');
      final (sub, extras) = await _readSubstrateRange(a, b, dayId: dayId,
          stats: stats, ownership: ownership, retain: true,
          unionWindow: a == from && b == to ? window : null);
      if (extras.isEmpty) return null;
      final cut = extras.remove('union_window') as Substrate?;
      if (cut != null) {
        search?.search = cut;
        _unionWorkerCuts++;
      }
      return RetainedSubstrate(version: kAlgoVersion, context: context,
        revisions: revisions, sub: sub, extras: extras, cut: a,
        from: a, to: b, generation: generation, ownership: ownership);
    }
    var pos = from;
    for (var i = 0; i < stretches.length; i++) {
      final part = borrowed[i];
      if (part == null) continue;
      if (part.from! > pos) {
        final gap = await read(pos, part.from! - 1);
        if (gap == null) return null;
        parts.add(gap);
      }
      parts.add(part);
      pos = part.to! + 1;
    }
    if (pos <= to) {
      final gap = await read(pos, to);
      if (gap == null) return null;
      parts.add(gap);
    }
    var loaded = parts.length == 1 ? parts.single :
        await _runIsolateCancellable(
          joinUnionJob(parts, context, revisions, ownership), timeout,
          label: 'union-join $dayId');
    loaded ??= await read(from, to);
    if (loaded == null) return null;
    final rows = (loaded.extras['raw_rows_by_bucket'] as Map<int, int>)
        .values.fold(0, (int n, v) => n + v);
    _enforcePrepareBudget(dayId: dayId, fromRecTs: from, toRecTs: to,
        rangePages: (rows / _rawDecodeBatchSize).ceil(), rangeRows: rows);
    if (_canRetainSubstrate && epoch == _retentionEpoch &&
        LocalDb.storeGeneration == generation &&
        loaded.sub.length <= _maxDayRawRows &&
        loaded.sub.rrMs.length <= _maxUnionBeats) {
      // A sole borrowed part still carries its original, wider context.
      loaded = RetainedSubstrate(version: kAlgoVersion, context: context,
        revisions: revisions, sub: loaded.sub, extras: loaded.extras,
        cut: from, from: from, to: to, generation: generation,
        ownership: ownership);
      _retained.store(dayId, 'union', loaded);
    }
    return loaded;
    });
  }

  /// The calendar day deliberately keeps the buffered load's provenance and
  /// beat-time slice semantics, just as the separate-window path does.
  Future<(List<Substrate?>, Substrate?)> _cutUnionWindows(
      RetainedSubstrate? load, List<(int, int)> ranges,
      Map<InputSignal, List<OwnedSpan>> ownership,
      {int? dayStart, int? dayEnd}) async {
    if (load == null) return ([for (final _ in ranges) null], null);
    final timeout = _perDayTimeout;
    final cuts = await _runIsolateCancellable(
        cutUnionJob(load, ranges, ownership, dayStart, dayEnd),
        timeout, label: 'union-windows');
    _unionWorkerCuts += cuts.$1.whereType<Substrate>().length;
    if (cuts.$2 != null) _unionWorkerCuts++;
    return cuts;
  }

  Future<Substrate> _loadSubstrateRange(
    int fromRecTs,
    int toRecTs, {
    required String dayId,
    _PrepareStats? stats,
    Map<InputSignal, List<OwnedSpan>> ownership = const {},
    String load = 'direct',
  }) async {
    debugOnSubstrateLoad?.call(fromRecTs, toRecTs, load);
    if (toRecTs < fromRecTs) {
      _dropRetainedDay(dayId);
      return Substrate.empty;
    }
    final epoch = _retentionEpoch;
    String? context;
    Map<int, int>? revisions;
    if (_canRetainSubstrate) {
      try {
        final db = await LocalDb.instance;
        final generation = LocalDb.storeGeneration;
        final rows = await db.rawQuery(
          'SELECT bucket, rev FROM input_rev WHERE bucket >= ? AND bucket <= ? '
          'ORDER BY bucket', [fromRecTs ~/ 900, toRecTs ~/ 900]);
        revisions = {for (final r in rows)
          (r['bucket'] as num).toInt(): (r['rev'] as num).toInt()};
        context = substrateLoadContext(fromRecTs, toRecTs, generation, ownership);
      } catch (_) {
        // Missing revision provenance always takes the ordinary cold path.
        _dropRetainedDay(dayId);
      }
    } else {
      _dropRetainedDay(dayId);
    }
    final old = context == null ? null : _retained.lookup(dayId, load);
    final readFrom = old?.readFrom(kAlgoVersion, context!, revisions!, toRecTs);
    if (readFrom != null && readFrom > toRecTs) return old!.sub;
    try {
      final (sub, extras) = await _readSubstrateRange(
        readFrom ?? fromRecTs, toRecTs, dayId: dayId, stats: stats,
        ownership: ownership, seed: readFrom == null ? null : old,
        retain: context != null);
      if (_canRetainSubstrate && epoch == _retentionEpoch &&
          context != null && extras.isNotEmpty) {
        _retained.store(dayId, load, RetainedSubstrate(
          version: kAlgoVersion, context: context, revisions: revisions!,
          sub: sub, extras: extras,
          cut: math.max(fromRecTs, ((sub.lastTs ?? fromRecTs) ~/ 900) * 900)));
      } else {
        _dropRetainedDay(dayId);
      }
      return sub;
    } catch (_) {
      _dropRetainedDay(dayId);
      rethrow;
    }
  }

  Future<(Substrate, Map<String, Object?>)> _readSubstrateRange(
    int fromRecTs,
    int toRecTs, {
    required String dayId,
    _PrepareStats? stats,
    // M5: the resolved ownership spans for this call's window, keyed by
    // anchor signal. Every production caller supplies them (see
    // [_resolveOwnership]); the empty default is unfiltered, which is what a
    // single-device install resolves to anyway and what the direct-load tests
    // pass.
    Map<InputSignal, List<OwnedSpan>> ownership = const {},
    RetainedSubstrate? seed,
    bool retain = false,
    SubstrateUnionWindow? unionWindow,
  }) async {
    if (toRecTs < fromRecTs) return (Substrate.empty, const <String, Object?>{});
    final port = ReceivePort();
    // onError/onExit are LOAD-BEARING. Without them, an uncaught throw inside
    // the worker (a malformed SQLite row reaching one of the numeric reads in
    // its 'page' handler — the worker only ever reported errors from its
    // 'finish' branch) killed the isolate silently, and this side awaited
    // `result.future` FOREVER with `_running == true`: DeriveScheduler._drain
    // never returned and ALL derivation was dead until app restart. Now a
    // worker death fails the future, and the timeout below bounds the wait
    // even if no signal arrives at all.
    final isolate = await Isolate.spawn(
      derivationPrepareWorker,
      port.sendPort,
      onError: port.sendPort,
      onExit: port.sendPort,
    );
    final ready = Completer<SendPort>();
    final result = Completer<Substrate>();
    Map<String, Object?> extras = const {};
    // A failure completes BOTH completers, but we may bail out via `ready` and
    // never await `result` — register a listener so that error is never an
    // unobserved async error. (The real error still propagates via `ready`.)
    unawaited(result.future.catchError((_) => Substrate.empty));
    late final StreamSubscription<dynamic> sub;
    void fail(Object error) {
      if (!ready.isCompleted) ready.completeError(error);
      if (!result.isCompleted) result.completeError(error);
    }

    sub = port.listen((message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is Map && message['type'] == 'result') {
        final kind = message['kind']?.toString();
        if (kind == 'substrate') {
          final payload = ((message['payload'] as Map?) ?? const {})
              .cast<String, dynamic>();
          extras = ((message['retain'] as Map?) ?? const {}).cast<String, Object?>();
          final window = message['union_window'];
          if (window is Map) {
            extras = {...extras,
              'union_window': Substrate.fromTransfer(window.cast<String, dynamic>())};
          }
          if (!result.isCompleted) result.complete(Substrate.fromTransfer(payload));
        }
        return;
      }
      if (message is Map && message['type'] == 'error') {
        fail(Exception('prepare worker error: ${message['error']}'));
        return;
      }
      if (message is List) {
        // `onError` wire format ([error, stackTrace]) — an uncaught throw.
        fail(Exception('prepare worker crashed: '
            '${message.isNotEmpty ? message.first : "no detail"}'));
        return;
      }
      if (message == null) {
        // `onExit` — the isolate ended without ever sending a result.
        fail(StateError('prepare worker exited without a result'));
      }
    });
    // M5: the resolved spans for this call's window, one list per anchor
    // signal. Read once, outside the loop — `ownership` never changes while
    // this range loads.
    final rrOwnedSpans = ownership[InputSignal.rrIntervals] ?? const <OwnedSpan>[];
    bool owned(List<OwnedSpan> spans, Map<String, dynamic> r) {
      if (spans.isEmpty) return true;
      final owner = spanAt(spans, (r['rec_ts'] as num).toInt())?.deviceId;
      if (owner == null) return true;
      return owner == (r['device_id'] as String? ?? LocalDb.kPrimaryDeviceId);
    }
    try {
      final worker = await ready.future;
      worker.send({'type': 'config', 'mode': 'substrate', 'retain': retain,
        if (unionWindow != null) ...{'union_window': unionWindow,
          'load_from': fromRecTs, 'load_to': toRecTs, 'ownership': ownership},
      });
      if (seed != null) worker.send(seed.seed(fromRecTs));
      int? afterRecTs;
      int? afterCursor;
      String? afterDeviceId;
      int? afterTsMs;
      final rawRowsByBucket = <int, int>{
        if (seed != null)
          for (final e in (seed.extras['raw_rows_by_bucket'] as Map<int, int>).entries)
            if (e.key < fromRecTs ~/ 900) e.key: e.value,
      };
      var rangeRows = rawRowsByBucket.values.fold(0, (int n, v) => n + v);
      var rangePages = rangeRows ~/ _rawDecodeBatchSize;
      // Low water mark for the BEAT read, which is NOT the same window as the
      // frame read. Paging is driven by `decoded_onehz`, but a beat can exist
      // for a second with no 1 Hz row at all (gen4 R10-lite is hr-only and
      // stays out of that table — see db.dart `_queueDecodedOneHz`). Clamping
      // each page's beat read to that page's own first/last frame second
      // dropped every such beat that fell before the day's first frame, after
      // its last, or in the seam between two pages. Each page instead reads
      // beats from wherever the previous page stopped, and the tail is swept
      // after the loop — so the day's beat window is covered exactly once.
      var rrFrom = fromRecTs;
      // A contended second's OTHER row can land on the far side of a page
      // boundary — `decodedOneHzBatchByRecTsRange`'s LIMIT is applied after
      // ordering by rec_ts, not aligned to rec_ts groups. Composing a page
      // whose trailing rec_ts group is only half-present would keep the
      // hr1Hz-owner's own accel/ppg/skin-temp value for that ONE boundary
      // second instead of splicing in the other device's, so the group's
      // rows that arrived this round are held here until the rest of the
      // group is seen (or the range ends). Rare in practice — it takes a
      // page-sized batch of rows to land exactly mid-group — but the fix is
      // cheap and the alternative is a silent one-second attribution miss.
      var carry = const <Map<String, dynamic>>[];
      while (true) {
        final decodedRows = await LocalDb.decodedOneHzBatchByRecTsRange(
          limit: _rawDecodeBatchSize,
          fromRecTs: fromRecTs,
          toRecTs: toRecTs,
          afterRecTs: afterRecTs,
          afterCounter: afterCursor,
          afterDeviceId: afterDeviceId,
          afterTsMs: afterTsMs,
        );
        if (decodedRows.isNotEmpty) {
          _trackPrepareBatch(decodedRows.length);
          if (retain) {
            // Count sorted bucket runs, including rows ownership will drop.
            // This keeps the existing full-load row budget exact on a tail read.
            var i = 0;
            while (i < decodedRows.length) {
              final bucket = (decodedRows[i]['rec_ts'] as num).toInt() ~/ 900;
              var lo = i + 1, hi = decodedRows.length;
              while (lo < hi) {
                final mid = (lo + hi) >> 1;
                if ((decodedRows[mid]['rec_ts'] as num).toInt() < (bucket + 1) * 900) {
                  lo = mid + 1;
                } else {
                  hi = mid;
                }
              }
              rawRowsByBucket[bucket] = (rawRowsByBucket[bucket] ?? 0) + lo - i;
              i = lo;
            }
          }
          rangePages += 1;
          rangeRows += decodedRows.length;
          if (stats != null) {
            stats.pages += 1;
            stats.rows += decodedRows.length;
          }
          _enforcePrepareBudget(
            dayId: dayId,
            fromRecTs: fromRecTs,
            toRecTs: toRecTs,
            rangePages: rangePages,
            rangeRows: rangeRows,
          );
          // THE CURSOR ADVANCES OFF THE UNFILTERED PAGE, ALWAYS. `afterRecTs`/
          // `afterCursor` and the `decodedRows.length < _rawDecodeBatchSize`
          // break are driven by `decodedRows` alone — never by `carry` or the
          // filtered `frames`/`rrRows` sent to the worker. Filtering first
          // would stall the keyset cursor on a page whose surviving rows are
          // fewer than the batch size and silently truncate the day.
          final isFinalPage = decodedRows.length < _rawDecodeBatchSize;
          final combined =
              carry.isEmpty ? decodedRows : [...carry, ...decodedRows];
          final splitIdx = trailingRecTsGroupStart(combined);
          // splitIdx == 0 means the WHOLE page-sized batch shares one
          // rec_ts — a pathological amount of contention no real pairing
          // produces. Send it as-is rather than risk carrying forever.
          final toSend =
              (isFinalPage || splitIdx == 0) ? combined : combined.sublist(0, splitIdx);
          carry = (isFinalPage || splitIdx == 0)
              ? const <Map<String, dynamic>>[]
              // Plain maps: a sqflite row holds its whole result set, which
              // would be copied into the next worker message with it.
              : [
                  for (final r in combined.sublist(splitIdx))
                    Map<String, dynamic>.of(r),
                ];
          if (toSend.isNotEmpty) {
            // decoded_rr carries the same rec_ts as its decoded_onehz parent,
            // so [rrFrom, lastSentRecTs] is a range read on decoded_rr's
            // rec_ts index — no counter span (which broke across the strap's
            // reboot reset).
            final lastSentRecTs = (toSend.last['rec_ts'] as num).toInt();
            final rawRrRows = await LocalDb.decodedRrByRecTsRange(
              fromRecTs: rrFrom,
              toRecTs: lastSentRecTs,
            );
            rrFrom = lastSentRecTs + 1;
            final frames = composeOneHzFrames(toSend, ownership);
            final rrRows = [
              for (final r in rawRrRows)
                if (owned(rrOwnedSpans, r)) r,
            ];
            worker.send({'type': 'page', 'frames': frames, 'rr': rrRows});
          }
          final last = decodedRows.last;
          afterRecTs = (last['rec_ts'] as num?)?.toInt() ?? afterRecTs;
          afterCursor = (last['counter'] as num?)?.toInt() ?? afterCursor;
          afterDeviceId = last['device_id'] as String? ?? afterDeviceId;
          afterTsMs = (last['ts_ms'] as num?)?.toInt() ?? afterTsMs;
          if (isFinalPage) break;
          continue;
        }
        break;
      }
      // A page landed EXACTLY on `_rawDecodeBatchSize` as the true last page
      // (the next fetch came back empty) — its trailing group is still held.
      if (carry.isNotEmpty) {
        final lastRecTs = (carry.last['rec_ts'] as num).toInt();
        final rawRrRows = await LocalDb.decodedRrByRecTsRange(
          fromRecTs: rrFrom,
          toRecTs: lastRecTs,
        );
        rrFrom = lastRecTs + 1;
        final frames = composeOneHzFrames(carry, ownership);
        final rrRows = [
          for (final r in rawRrRows)
            if (owned(rrOwnedSpans, r)) r,
        ];
        worker.send({'type': 'page', 'frames': frames, 'rr': rrRows});
      }
      // The tail: beats after the last frame second (or, on a range with no
      // frames at all, the whole range). Usually zero rows and one indexed
      // lookup; when it is not, these are seconds the band recorded and only
      // reported beats for.
      if (rrFrom <= toRecTs) {
        final rawTailRr = await LocalDb.decodedRrByRecTsRange(
          fromRecTs: rrFrom,
          toRecTs: toRecTs,
        );
        final tailRr = [
          for (final r in rawTailRr)
            if (owned(rrOwnedSpans, r)) r,
        ];
        if (tailRr.isNotEmpty) {
          worker.send({
            'type': 'page',
            'frames': const <Map<String, dynamic>>[],
            'rr': tailRr,
          });
        }
      }
      worker.send(const {'type': 'finish'});
      // BOUNDED. `result.future` had no timeout at all, so any path that left
      // the worker unable to answer hung this call — and with it the whole
      // engine — permanently.
      final loaded = await result.future.timeout(
        _perDayTimeout,
        onTimeout: () => throw TimeoutException(
          'substrate prepare for $dayId timed out after $_perDayTimeout',
        ),
      );
      return (loaded, {
        ...extras, if (extras.isNotEmpty) 'raw_rows_by_bucket': rawRowsByBucket,
      });
    } finally {
      // ALWAYS tear down: on success, on error, and on timeout. The isolate is
      // killed rather than abandoned so a wedged worker can never outlive the
      // call that spawned it.
      await sub.cancel();
      port.close();
      isolate.kill(priority: Isolate.immediate);
    }
  }

  // Cumulative across the WHOLE run — safe under concurrent per-day
  // processing since each field is a simple, non-`await`-split increment
  // (order across days doesn't matter for a total). Per-day max tracking
  // moved to `_PrepareStats` + the single merge at the end of
  // `_prepareTargetDay`, since that DOES need per-day isolation.
  void _trackPrepareBatch(int rows) {
    _diag['raw_pages'] = (_diag['raw_pages'] as int) + 1;
    _diag['raw_rows'] = (_diag['raw_rows'] as int) + rows;
  }

  void _enforcePrepareBudget({
    required String dayId,
    required int fromRecTs,
    required int toRecTs,
    required int rangePages,
    required int rangeRows,
  }) {
    if (rangeRows > _maxDayRawRows || rangePages > _maxDayRawPages) {
      throw Exception(
        'day_prepare_budget_exceeded day=$dayId rows=$rangeRows '
        'pages=$rangePages range=$fromRecTs-$toRecTs',
      );
    }
  }

  Future<_DeriveScope> _deriveScope({
    required bool heavy,
    required bool force,
  }) async {
    final rawByDay = await LocalDb.decodedRecTsMaxByDay();
    // Days only the active wearable saw (inputs/canonical.dart) are up for
    // derivation too. No wearable chosen and flagged on = unchanged.
    final wearable = await activeWearable();
    if (wearable != null) {
      for (final MapEntry(:key, :value)
          in (await wearableRecTsMaxByDay(wearable)).entries) {
        rawByDay.putIfAbsent(key, () => value);
      }
    }
    if (rawByDay.isEmpty) {
      return const _DeriveScope(
        fullHistory: true,
        targetDays: [],
        reason: 'empty',
      );
    }
    final rawDays = rawByDay.keys.toList()..sort();
    if (force) {
      // A full restage resolves any held-back timezone-adjacent days on its
      // own, so it clears the guard — but only once it has actually RUN. See
      // the reset at the end of run(): clearing it here, at scope-selection
      // time, meant an interrupted restage still dropped the hold.
      return _scopeForDays(
        rawDays,
        reason: 'full-history',
        fullHistory: true,
        rawDays: rawDays,
      );
    }

    final finalized = await LocalDb.finalizedDayIds(kAlgoVersion);
    var pending = [
      for (final day in rawDays)
        if (!finalized.contains(day)) day,
    ];

    // decodedRecTsMaxByDay() buckets by the CURRENT device timezone, but
    // `finalized` was frozen under whatever timezone was active when each day
    // was derived. A real cross-timezone trip (not an ~1h DST shift) can make
    // the SAME rec_ts rows relabel to a day adjacent to one already finalized
    // — looking like a brand-new "pending" night that's really a duplicate, or
    // silently landing on an already-finalized day_id and looking lost. Once
    // that's detected, hold off auto-deriving anything adjacent to finalized
    // data until "Re-analyze data" (full restage) resolves it properly.
    final tz = await _tzTravelGuard();
    if (tz.held) {
      // Holding forever is worse than the relabel risk: every day that lands
      // next to a newly finalized one is held too, for the whole trip, and
      // nothing on screen tells the user that only "Re-analyze data" lets
      // them go. Once the new zone has stood for a day, a heavy pass does what
      // that restage would — derive every pending raw day under the current
      // zone — and the end of run() clears the hold if none of them failed.
      if (heavy && tz.settled) {
        _log(
          'derive: new timezone stable — deriving the held days and '
          'releasing the timezone hold',
        );
        return _scopeForDays(
          rawDays,
          reason: 'tz-travel-settled',
          fullHistory: true,
          rawDays: rawDays,
        );
      }
      final adjacent = <String>{
        for (final day in finalized) ..._adjacentDayIds(day),
      };
      final held = pending.where(adjacent.contains).toList();
      if (held.isNotEmpty) {
        _log(
          'derive: possible timezone change — holding ${held.length} day(s) '
          'adjacent to finalized data until Re-analyze data runs: $held',
        );
        pending = pending.where((d) => !adjacent.contains(d)).toList();
        if (pending.isEmpty) {
          // Everything pending was held. Falling through to the
          // 'latest-finalized-check' below would re-derive rawDays.last —
          // one of the very days just held — defeating the hold entirely.
          return _DeriveScope(
            fullHistory: false,
            targetDays: const [],
            reason: 'tz-travel-hold',
            rawDays: rawDays,
          );
        }
      }
    }
    if (pending.isEmpty) {
      return _scopeForDays(
        [rawDays.last],
        reason: 'latest-finalized-check',
        rawDays: rawDays,
      );
    }

    if (heavy) {
      return _scopeForDays(pending, reason: 'pending-span', rawDays: rawDays);
    }

    final light = selectLightDeriveDays(
      rawDays: rawByDay.keys.toSet(),
      pendingDays: pending,
      today: LocalDb.localDayLabelNow(),
    );
    // A pending day carrying the user's sleep window is derived with the
    // light pick too: a sync that backfills several nights would otherwise
    // leave a window typed before the band synced waiting for a heavy pass.
    // So is the day a workout suggestion is waiting on: past midnight the light
    // pick is the new day alone, and yesterday's workout would never be asked
    // about.
    final overridden = await LocalDb.sleepOverrideDays();
    final held = await LocalDb.heldSuggestionDays();
    final days = {
      ...light.days,
      ...pending.where((d) => held.contains(d) || overridden.contains(d)),
    }.toList()
      ..sort();
    return _scopeForDays(days, reason: light.reason, rawDays: rawDays);
  }

  /// The day before and after [dayId] ('YYYY-MM-DD'), DST-safe (goes through
  /// real DateTime arithmetic, not a raw ±86400s offset).
  static List<String> _adjacentDayIds(String dayId) {
    final d = DateTime.tryParse(dayId);
    if (d == null) return const [];
    return [
      dayLabelOf(DateTime(d.year, d.month, d.day - 1)),
      dayLabelOf(DateTime(d.year, d.month, d.day + 1)),
    ];
  }

  /// True right after the device timezone jumps by more than a real DST shift
  /// ever would (>=3h) — a strong signal of actual cross-timezone travel
  /// rather than a seasonal clock change. Stays true across repeated calls
  /// (derive runs many times a day) by only ever moving the persisted
  /// baseline offset when NO jump is detected — moving it unconditionally
  /// would make the very next call see lastOffset == nowOffset and silently
  /// drop the guard after a single pass. A full restage resets it, and so
  /// does a heavy pass once the new zone has stood for
  /// [kTzTravelSettleMs] (see _deriveScope).
  Future<bool> _timezoneTravelSuspected() async =>
      (await _tzTravelGuard()).held;

  Future<({bool held, bool settled})> _tzTravelGuard() async {
    final row = await LocalDb.baseline('tz_travel_guard');
    final raw = row?['payload_json'];
    Map<dynamic, dynamic>? stored;
    if (raw is String && raw.isNotEmpty) {
      try {
        final d = jsonDecode(raw);
        if (d is Map) stored = d;
      } catch (_) {
        // fall through — treat as unknown
      }
    }
    final step = evaluateTzTravelGuard(
      stored: stored,
      nowOffsetMin: DateTime.now().timeZoneOffset.inMinutes,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    final write = step.write;
    if (write != null) {
      await LocalDb.putBaseline('tz_travel_guard', jsonEncode(write));
    }
    return (held: step.held, settled: step.settled);
  }

  _DeriveScope _scopeForDays(
    List<String> days, {
    required String reason,
    bool fullHistory = false,
    List<String> rawDays = const [],
  }) {
    final sorted = days.toSet().toList()..sort();
    if (sorted.isEmpty || fullHistory) {
      return _DeriveScope(
        fullHistory: true,
        targetDays: sorted,
        reason: reason,
        rawDays: rawDays,
      );
    }
    return _DeriveScope(
      fullHistory: false,
      targetDays: sorted,
      reason: reason,
      rawDays: rawDays,
    );
  }

  /// `compute_freshness` key prefix (`<prefix><YYYY-MM-DD>`) marking a day
  /// whose strain abstained for want of a quiet-waking level that prior days
  /// could still supply. DURABLE on purpose: the day is held unfinalized and
  /// its raw is held from the prune (see [_pruneOldDecoded]) until a pass
  /// actually scores it — so a failed second pass, or the app being killed
  /// between passes, leaves it for the next run instead of losing it.
  static const String kQuietRepassKeyPrefix = 'quiet_repass:';

  /// Test seam: awaited at the start of [_quietLevelRepass] (with null) and
  /// before each day it re-derives. A throw simulates the pass failing — or,
  /// at the start, the process dying before it ran. Null in production.
  @visibleForTesting
  static Future<void> Function(String? day)? debugQuietRepassHook;

  /// Test seam: awaited just before a day's offloaded second half. A throw
  /// lands exactly where a second-half timeout does. Null in production.
  @visibleForTesting
  static Future<void> Function(String day)? debugSecondHalfHook;

  /// Of the days still owed a strain score ([kQuietRepassKeyPrefix]), the ones
  /// that have a personal quiet level now — the days [_quietLevelRepass]
  /// re-derives.
  ///
  /// A sweep prices every day on ONE frozen history snapshot. On a fresh
  /// install whose first sync brings a week, that snapshot holds no `quiet_hrr`
  /// at all, so every day abstains on strain — while each writes its own level
  /// for the days after it. A day whose level merely MOVED is not here: that
  /// is ordinary baseline drift, refreshed by [rescanRecent] like every other.
  @visibleForTesting
  static List<String> quietLevelRepassDays(
    Iterable<String> owedDays, {
    required List<double> Function(String day) after,
  }) => [
    for (final day in owedDays)
      if (ana.personalQuietWakingHrr(after(day)).present) day,
  ];

  /// Whether [bundle] (day [date], about to be persisted) MAY be owed a strain
  /// re-score — deliberately an OVER-approximation, with no counting.
  ///
  /// Owed when strain abstained ON THE QUIET LEVEL (the `need_baseline` rung,
  /// last in the gate order, so no other input was missing) and ANY earlier
  /// day could have changed that: one whose raw is not finalized yet (a sweep
  /// derives newest-first and concurrently, so it may simply not be done) or
  /// one with a stored level (which may have landed after this day's
  /// snapshot). Deciding it exactly — "will the prior days reach three?" —
  /// meant counting across reads that concurrent day commits interleave with,
  /// and a miscount there finalized and pruned a day still owed a score.
  ///
  /// Race-free as ordered: raw days are never pruned mid-sweep and levels are
  /// only ever added, and a day's level lands in the SAME transaction as its
  /// row (`putDayResult`). So an earlier day either still reads as unfinalized
  /// raw below, or its level is already visible to the read after it.
  ///
  /// Over-marking costs a held raw day (under the [_maxRawHoldDays] floor) and
  /// a cheap check per run — never a number.
  Future<bool> _quietRepassOwed(String date, Map<String, dynamic> bundle,
      [String? deviceFamily]) async {
    if (!quietBlocked(bundle)) return false;
    final finalized = await LocalDb.finalizedDayIds(kAlgoVersion);
    // Band AND active-wearable days: a wearable-only day is substrate too.
    final rawDays = await substrateDays();
    if (rawDays.any((d) => d.compareTo(date) < 0 && !finalized.contains(d))) {
      return true;
    }
    await debugQuietBetweenReads?.call();
    return (await quietHrrLevelsBefore(date, deviceFamily)).isNotEmpty;
  }

  /// PROOF that no pass can ever give [date] a quiet level from the data in
  /// hand — the one thing besides a scored derive that may clear a marker.
  /// Without it a day that can never reach [ana.quietHrrMinDays] (a cold
  /// start's days 2–3, or a user whose days are all too short to yield a
  /// level) stays owed until its raw ages out, and every later day is marked
  /// in turn because the one before it is still unfinalized.
  ///
  /// Counts, so it orders its reads where a concurrent commit cannot slip
  /// through: the DERIVED set first, then the levels. An earlier day that
  /// commits after the first read is counted as still pending; one that
  /// committed before it has its level (written in the same transaction as
  /// its row) visible to the second. Partial rows are not "derived" — they
  /// never wrote their series — so they count as pending too.
  Future<bool> _quietLevelUnreachable(String date,
      [String? deviceFamily]) async {
    final derived = await LocalDb.dayResultIds(kAlgoVersion);
    await debugQuietBetweenReads?.call();
    final prior = await quietHrrLevelsBefore(date, deviceFamily);
    final valid = prior
        .where((q) => q.isFinite && q > 0 && q <= ana.maxQuietHrr)
        .length;
    if (valid >= ana.quietHrrMinDays) return false;
    // Only days inside the same 28-calendar-day window can still add a level.
    final cutoff = dayLabelBefore(date, ana.quietHrrWindowDays);
    final pending = [
      for (final d in await substrateDays())
        if (d.compareTo(date) < 0 &&
            (cutoff == null || d.compareTo(cutoff) >= 0) &&
            !derived.contains(d))
          d,
    ].length;
    return valid + pending < ana.quietHrrMinDays;
  }

  /// Test seam onto [_quietLevelUnreachable].
  @visibleForTesting
  Future<bool> debugQuietLevelUnreachable(String date,
          [String? deviceFamily]) =>
      _quietLevelUnreachable(date, deviceFamily);

  /// Strain abstained for want of a quiet-waking level and nothing else.
  @visibleForTesting
  static bool quietBlocked(Map<String, dynamic> bundle) {
    if ((bundle['scalars'] as Map?)?['strain'] != null) return false;
    final note = (bundle['absent_notes'] as Map?)?['strain'];
    return note is String && note.startsWith('need_baseline:');
  }

  /// Test seam: awaited between the two reads of [_quietRepassOwed] and of
  /// [_quietLevelUnreachable], so a test can commit a concurrent earlier day
  /// exactly there.
  @visibleForTesting
  static Future<void> Function()? debugQuietBetweenReads;

  /// Test seam onto [_quietRepassOwed].
  @visibleForTesting
  Future<bool> debugQuietRepassOwed(
          String date, Map<String, dynamic> bundle,
          [String? deviceFamily]) =>
      _quietRepassOwed(date, bundle, deviceFamily);

  /// Days still owed a strain re-score, from their durable markers.
  static Future<Set<String>> _quietRepassOwedDays() async => {
    for (final k in await LocalDb.computeFreshnessKeys(kQuietRepassKeyPrefix))
      k.substring(kQuietRepassKeyPrefix.length),
  };

  /// The second pass behind [quietLevelRepassDays]: reload the history once
  /// and re-derive the owed days that have a level now, raw still on disk. One
  /// pass converges — a day's own `quiet_hrr` reads no history, so the
  /// reloaded snapshot holds every level the first pass produced. A day it
  /// scores clears its own marker ([_derivePreparedDay]); one it fails keeps
  /// it, stays unfinalized with its raw held, and is retried next run.
  /// [rawDays] (every day with substrate left) retires markers for days whose
  /// raw is gone, and so does a night the prune already cut into (the
  /// [_maxRawHoldDays] floor can): re-deriving it would replace a full-night
  /// result with a truncated one, exactly as [rescanDayIds] refuses to. Either
  /// way the day's raw has aged out and its abstention is final.
  ///
  /// Held, like [rescanRecent], while a timezone change is suspected: these
  /// days are bucketed in the CURRENT zone, so re-deriving them would relabel
  /// and overwrite the nights that hold protects. They stay owed (unfinalized,
  /// raw held) until "Re-analyze data" clears it.
  ///
  /// [rawDays] defaults to every day with substrate, read only when a marker
  /// exists. Returns how many days it re-derived, so the caller's cross-day
  /// refresh runs for them.
  Future<int> _quietLevelRepass(
    Profile profile,
    int dataNowSec, [
    Iterable<String>? rawDays,
  ]) async {
    var done = 0;
    try {
      final owed = await _quietRepassOwedDays();
      if (owed.isEmpty) return 0;
      if (await _timezoneTravelSuspected()) {
        _log('quiet repass: possible timezone change — held');
        return 0;
      }
      final prunedBeforeSec = await LocalDb.getCursorInt(_prunedBeforeCursor);
      final withRaw = {
        for (final d in rawDays ?? await substrateDays())
          if (!windowTruncatedByPrune(d, prunedBeforeSec)) d,
      };
      for (final d in owed.difference(withRaw)) {
        await LocalDb.deleteComputeFreshness('$kQuietRepassKeyPrefix$d');
      }
      await debugQuietRepassHook?.call(null);
      final after = await _BaselineHistoryCache.load();
      final days = quietLevelRepassDays(
        owed.intersection(withRaw),
        // The day's own method family, as its derive reads it.
        after: (d) => after.valuesBefore('quiet_hrr', d,
            family: after._families['quiet_hrr']?[d]),
      )..sort((a, b) => b.compareTo(a)); // newest first, like the sweep
      if (days.isEmpty) return 0;
      _log('derive: re-scoring ${days.length} day(s) owed a quiet level');
      await _runDayPool(days, (dayId) async {
        try {
          await debugQuietRepassHook?.call(dayId);
          final prepared = await _prepareTargetDay(dayId);
          if (prepared != null && !prepared.daySub.isEmpty) {
            await _derivePreparedDay(prepared, profile, dataNowSec, after);
            done++;
          }
        } catch (e) {
          _log('quiet repass day $dayId FAILED (kept owed, raw held): $e');
        }
      });
    } catch (e) {
      _log('quiet repass failed (days kept owed, raw held): $e');
    }
    return done;
  }

  // ── baseline-dirty recent rescan ─────────────────────────────────────────────

  /// Re-derive the recent (≤ raw-retention) window — INCLUDING finalized days —
  /// when the rolling baseline has actually shifted, so baseline-DEPENDENT
  /// scalars (readiness/recovery, illness/anomaly, stress) on already-finalized
  /// days refresh as later data moves their baseline.
  ///
  /// CHEAP BY DEFAULT: we gate on a baseline SIGNATURE — a stable hash of the
  /// current rolling baseline compared to the stored `baseline_sig` cursor. If unchanged
  /// we do ~one read and return 0 (no redundant writes). Only a real baseline
  /// change re-derives, and only the recent window (older raw is already pruned).
  ///
  /// Re-entrant calls are coalesced (shares the `_running` guard with run()).
  /// Best-effort: returns the number of days re-derived (0 on skip/empty/error).
  Future<int> rescanRecent(
    Profile profile, {
    void Function(String day, int index, int total)? onDayDone,
    void Function(int failedDays, Object? error)? onOutcome,
  }) async {
    if (_running) return 0;
    var failedDays = 0;
    Object? passError;
    _running = true;
    _beginRetentionPass();
    beginWearableDayIndexPass();
    try {
      await refreshSessionSensorSources(); // as [run] does
      // A changed sleep stages switch is owed to finalized nights too. Here it
      // survives a kill, a failed write or a restore that the re-derive after
      // the tap never saw. Empty with both off, so nothing else rescans.
      final stager = [
        if (await _hmmStagesOn()) 'hmm|',
        if (await _switchOn(kSleepStagesV2Pref)) 'stages2|',
      ].join();
      final sig = '$stager${await _baselineSignature()}';
      final prev = await LocalDb.getCursor('baseline_sig');
      // Older builds could stamp a failed signature at the retry cap.
      // A partial pass may also have rewritten days before the baseline
      // returned to its last saved value. Both need a full rescan.
      final failedSig = await LocalDb.getCursor(_failedRescanCursor);
      if (sig == prev && failedSig == null) {
        _log('baseline unchanged — rescan skipped');
        return 0;
      }
      final retries = failedSig == sig
          ? await LocalDb.getCursorInt(_rescanRetriesCursor) ?? 0
          : 0;
      if (retries >= _rescanMaxRetries) {
        passError = const RescanExhausted();
        return 0;
      }

      // Same hold `_deriveScope` installs, for the same reason. This re-derives
      // FINALIZED days by design, and `decodedRecTsMaxByDay` buckets them in
      // the CURRENT timezone — so after a real trip it relabels and overwrites
      // (ConflictAlgorithm.replace) exactly the nights the hold was protecting.
      // Wait for a settled-zone restage or an explicit re-analysis.
      //
      // Deliberately BEFORE the `baseline_sig` cursor is stored: the baseline
      // change is still pending, so the rescan runs once the hold lifts.
      if (await _timezoneTravelSuspected()) {
        _log(
          'rescan: possible timezone change — waiting for the zone to settle',
        );
        passError = const RescanTravelHeld();
        return 0;
      }

      // The active wearable's days are days with substrate too (none when no
      // wearable is on, so a band-only install rescans as before).
      final wearable = await activeWearable();
      final rawByDay = {
        if (wearable != null) ...await wearableRecTsMaxByDay(wearable),
        ...await LocalDb.decodedRecTsMaxByDay(),
      };
      if (rawByDay.isEmpty) {
        _log('rescan: no decoded data');
        return 0;
      }
      final dataNowSec =
          await _withWearableEdge(await LocalDb.lastDecodedRecTs()) ?? 0;
      if (dataNowSec <= 0) {
        _log('rescan: no data edge');
        return 0;
      }
      final todoDays = rescanDayIds(
        rawDayIds: rawByDay.keys,
        dataNowSec: dataNowSec,
        prunedBeforeSec: await LocalDb.getCursorInt(_prunedBeforeCursor),
      );
      if (todoDays.isEmpty) {
        _log('rescan: no recent decoded-backed days');
        // Quiet snapshot first: a kill between the two writes must leave the
        // signature stale (a cheap full rescan next tick), never a fresh
        // signature over an old quiet snapshot that narrows the next rescan
        // against the wrong levels.
        await _storeQuietEntries();
        await _saveRescanSignature(sig);
        return 0;
      }
      _log(
        'rescan: baseline changed — re-deriving ${todoDays.length} '
        'recent day(s) (incl. finalized; v$kAlgoVersion)',
      );

      final history = await _BaselineHistoryCache.load();
      // Only the quiet level moved: strain is priced on the quiet levels of
      // the days BEFORE each day, so only a day after a changed level can
      // score differently. The rest — finalized days included — keep their
      // rows, which a re-derive would rewrite unchanged.
      final prevQuiet = await LocalDb.getCursor(_baselineQuietCursor);
      var rescanDays = todoDays;
      if (failedSig == null &&
          prev != null &&
          prevQuiet != null &&
          _withoutQuietSignature(prev) == _withoutQuietSignature(sig)) {
        final changed = changedQuietDates(
            _decodeQuietEntries(prevQuiet), history.quietWindowEntries());
        if (changed != null) {
          rescanDays = [
            for (final d in todoDays)
              if (changed.any((c) => c.compareTo(d) < 0)) d,
          ];
          _log('rescan: quiet level moved on $changed — '
              '${rescanDays.length} of ${todoDays.length} day(s) priced on it');
        }
      }
      // Same bounded worker-pool pattern as run()/runDays — up to
      // _rescanWindowDays (21) days is exactly the kind of sweep that used
      // to run fully sequentially for no reason (independent day_id-keyed
      // writes + one frozen baseline snapshot shared read-only here).
      final orderedDays = rescanDays.reversed.toList();
      var done = 0;
      var completed = 0;
      var failed = 0;

      Future<void> processDay(String dayId) async {
        try {
          if (debugFailRescanDays.contains(dayId)) {
            throw StateError('debugFailRescanDays');
          }
          final prepared = await _prepareTargetDay(dayId);
          if (prepared != null) {
            final ok = await _derivePreparedDay(
                prepared, profile, dataNowSec, history);
            done++;
            // false also covers declines and a tonight hold, which are not
            // failures; a second half that did not run is, even when the
            // carried-forward row was filed non-partial.
            if (!ok &&
                (_secondHalfFailed.containsKey(dayId) ||
                    ((await LocalDb.dayResult(dayId))?['partial'] as num?)
                            ?.toInt() ==
                        1)) {
              failed++;
            }
          }
        } catch (e) {
          failed++;
          _log('rescan day $dayId FAILED/skipped: $e');
          // Do NOT mark-skipped here — a finalized day already has a good row;
          // overwriting it with a skip marker would DISCARD real structure.
        }
        completed++;
        onDayDone?.call(dayId, completed, orderedDays.length);
      }

      await _runDayPool(orderedDays, processDay);

      if (orderedDays.isNotEmpty) {
        // A throw here (the cross-day input build timing out on a loaded
        // phone) goes through the same retry cap as a failed day. Escaping to
        // the outer catch skipped it, and the artifact signature had already
        // moved, so every tick re-derived the whole window again.
        try {
          if (debugFailRescanRefresh) throw StateError('debugFailRescanRefresh');
          await _refreshBaselines();
          // A newer review or zone has its own refresh. Only a failed
          // build or write spends this baseline's retry budget.
          if (await _runCrossDay(profile) == _CrossDayOutcome.failed) failed++;
          await _runNotifications();
        } catch (e) {
          failed++;
          _log('rescan: post-derive refresh failed: $e');
        }
      }
      failedDays = failed;
      // A failed or partial day keeps scalars priced on the old baseline, and
      // a finalized day has no other path back. Leave the signature (and the
      // quiet snapshot) stale so the next tick rescans the same days, a few
      // times at most so a day that always fails can't rescan every tick.
      if (failed > 0) {
        final failures = retries + 1;
        final db = await LocalDb.instance;
        await db.transaction((txn) async {
          await LocalDb.setCursor(_failedRescanCursor, sig, txn: txn);
          await LocalDb.setCursor(_rescanRetriesCursor, '$failures', txn: txn);
        });
        if (failures >= _rescanMaxRetries) {
          passError = const RescanExhausted();
        } else {
          _log('rescan: $failed day(s) failed — signature left stale to retry');
        }
      } else {
        // Store the new signature so the next tick is a cheap no-op until it
        // moves. Quiet snapshot before the signature, for the reason above.
        // The levels this pass wrote can differ from the ones its later days
        // were priced on (they follow the resting-HR nights now). Keep the
        // pre-pass pair so the next tick narrows to the days after them; the
        // levels no longer depend on each other, so it settles in one more.
        // Same for the nights themselves: a night this pass revised was read
        // stale by the days after it.
        final post = await _BaselineHistoryCache.load();
        final moved = changedQuietDates(
            history.quietWindowEntries(), post.quietWindowEntries());
        final nightsMoved =
            history._datedFingerprint('rhr') != post._datedFingerprint('rhr');
        if ((moved != null && moved.isNotEmpty) || nightsMoved) {
          await LocalDb.setCursor(_baselineQuietCursor,
              jsonEncode(history.quietWindowEntries()));
          await _saveRescanSignature(sig);
        } else {
          await LocalDb.setCursor(_baselineQuietCursor,
              jsonEncode(post.quietWindowEntries()));
          await _saveRescanSignature(
              '$stager${await _baselineSignature()}');
        }
      }
      await LocalDb.refreshComputeFreshness();
      return done;
    } catch (e, st) {
      passError = e;
      _clearRetainedSubstrate();
      _log('rescan ERROR: $e\n$st');
      return 0;
    } finally {
      try {
        _endRetentionPass();
        await _runStorageHousekeeping();
      } finally {
        endWearableDayIndexPass();
        _running = false;
        onOutcome?.call(failedDays, passError);
      }
    }
  }

  // A restart must see either the outstanding failure or the saved baseline.
  Future<void> _saveRescanSignature(String signature) async {
    final db = await LocalDb.instance;
    await db.transaction((txn) async {
      await LocalDb.setCursor('baseline_sig', signature, txn: txn);
      await LocalDb.setCursor(_rescanRetriesCursor, '0', txn: txn);
      await LocalDb.deleteCursor(_failedRescanCursor, txn: txn);
    });
  }

  /// Cursor holding [_BaselineHistoryCache.quietWindowEntries] as of the
  /// last `baseline_sig`, so a quiet-only change can be narrowed to the days
  /// it reaches.
  static const String _baselineQuietCursor = 'baseline_quiet';

  Future<void> _storeQuietEntries() async => LocalDb.setCursor(
        _baselineQuietCursor,
        jsonEncode((await _BaselineHistoryCache.load()).quietWindowEntries()),
      );

  /// The baseline signature without its quiet-level part (`|q…`, last).
  static String _withoutQuietSignature(String sig) {
    final i = sig.lastIndexOf('|q');
    return i < 0 ? sig : sig.substring(0, i);
  }

  static List<List<Object>>? _decodeQuietEntries(String json) {
    try {
      return [
        for (final e in jsonDecode(json) as List)
          [(e as List)[0] as String, (e[1] as num).toDouble()],
      ];
    } catch (_) {
      return null;
    }
  }

  /// The dates whose quiet level differs between [before] and [after] (both
  /// `[date, value]`, ascending), over the dates both lists cover — an entry
  /// that merely slid out of the older end of one is not a change. Null when
  /// either is unreadable: the caller then rescans everything, as before.
  @visibleForTesting
  static Set<String>? changedQuietDates(
    List<List<Object>>? before,
    List<List<Object>> after,
  ) {
    if (before == null) return null;
    final a = {for (final e in before) e[0] as String: e[1]};
    final b = {for (final e in after) e[0] as String: e[1]};
    String? first(Map<String, Object> m) =>
        m.isEmpty ? null : (m.keys.toList()..sort()).first;
    final fa = first(a), fb = first(b);
    final cut = fa == null || fb == null
        ? ''
        : (fa.compareTo(fb) > 0 ? fa : fb);
    return {
      for (final d in {...a.keys, ...b.keys})
        if (d.compareTo(cut) >= 0 && a[d] != b[d]) d,
    };
  }

  /// The days [rescanRecent] re-derives: every day with substrate inside the
  /// rescan window, minus any whose derive window ([_targetDayWindow], from the
  /// previous noon) reaches below [prunedBeforeSec]. The prune cuts on local
  /// midnight, so the oldest kept day has its own rows but lost the evening
  /// half of its night; re-deriving it would REPLACE a full-night result with
  /// a truncated one that no empty-substrate guard catches. Its stored result
  /// was computed from the whole night, so it keeps that.
  @visibleForTesting
  static List<String> rescanDayIds({
    required Iterable<String> rawDayIds,
    required int dataNowSec,
    int? prunedBeforeSec,
  }) {
    final cutoffSec = dataNowSec - _rescanWindowDays * 86400;
    return [
      for (final dayId in rawDayIds)
        if (_localNextDayLabelToSec(dayId) >= cutoffSec &&
            !windowTruncatedByPrune(dayId, prunedBeforeSec))
          dayId,
    ]..sort();
  }

  /// Whether [dayId]'s derive window ([_targetDayWindow], from the previous
  /// noon) starts below [prunedBeforeSec], i.e. part of its night is gone.
  /// A user-set sleep window ([forcedOnsetSec]) only needs its own onset kept.
  @visibleForTesting
  static bool windowTruncatedByPrune(
    String dayId,
    int? prunedBeforeSec, {
    int? forcedOnsetSec,
  }) =>
      prunedBeforeSec != null &&
      (forcedOnsetSec ??
              _localDayLabelToSec(dayId) - kNocturnalSearchLookbackSec) <
          prunedBeforeSec;

  /// [windowTruncatedByPrune] as the derive's prune guard applies it to a day
  /// whose night came from [sleepSource]: a rejected night has nothing to
  /// protect, and a user-set window ('manual'/'confirmed') only needs its own
  /// onset ([sleepOnsetSec]) kept.
  static bool sleepWindowTruncatedByPrune(
    String dayId,
    int? prunedBeforeSec, {
    String? sleepSource,
    int? sleepOnsetSec,
  }) =>
      sleepSource != 'rejected' &&
      windowTruncatedByPrune(
        dayId,
        prunedBeforeSec,
        // A user window the segmenter abstained on carries onset 0 (no
        // staged window), and 0 is older than any prune cursor: fall back to
        // the day's own lookback rather than calling every such day cut.
        forcedOnsetSec: (sleepSource == 'manual' ||
                    sleepSource == 'confirmed') &&
                sleepOnsetSec != null &&
                sleepOnsetSec > 0
            ? sleepOnsetSec
            : null,
      );

  /// Whether a re-derive of [dayId] with its night from [sleepSource] (and
  /// [sleepOnsetSec] for a user-set window) would be declined by the prune
  /// guard in [_derivePreparedDay] and keep the stored row. Lets a sleep
  /// correction be refused up front instead of stored and never applied.
  static Future<bool> pruneDeclinesSleepRederive(
    String dayId, {
    required String sleepSource,
    int? sleepOnsetSec,
  }) async {
    if (!sleepWindowTruncatedByPrune(
      dayId,
      await LocalDb.getCursorInt(_prunedBeforeCursor),
      sleepSource: sleepSource,
      sleepOnsetSec: sleepOnsetSec,
    )) {
      return false;
    }
    final existing = await LocalDb.dayResult(dayId);
    return existing != null &&
        (existing['rhr'] != null ||
            existing['rmssd'] != null ||
            existing['readiness'] != null);
  }

  /// A stable, cheap signature of the CURRENT rolling baseline — the same inputs
  /// the readiness/illness baselines fold over. We take the trailing
  /// _baselineWindowDays derived rows and the median of each baseline series
  /// (RHR, RMSSD, skin-temp ADC mean, respiration), rounded to a stable
  /// precision, joined into a string. When new days land (or a recent day is
  /// re-derived) these medians shift and the signature changes → a rescan fires;
  /// when nothing moved the signature is byte-identical → the rescan is skipped.
  Future<String> _baselineSignature() async {
    final artifact = await LocalDb.baseline('rolling_artifact');
    final raw = artifact?['payload_json'];
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final sig = decoded['signature']?.toString();
          if (sig != null && sig.isNotEmpty) return sig;
        }
      } catch (_) {
        // Fall back to rebuilding the signature.
      }
    }
    final history = await _BaselineHistoryCache.load();
    return history.toArtifactJson()['signature']?.toString() ??
        'v$kAlgoVersion|na';
  }

  /// Foreground vs background pacing — lane count and per-day wall-clock
  /// budget. See [DerivePacing] for why the background numbers differ.
  DerivePacing get _pacing => DerivePacing(background: background);

  /// Max wall-clock for ONE day's off-isolate compute. On timeout the day is
  /// skipped so the sweep always makes progress. An import gets the longer
  /// [DerivePacing.importPerDayTimeout]: its skipped day cannot be retried.
  Duration get _perDayTimeout =>
      _importPass ? DerivePacing.importPerDayTimeout : _pacing.perDayTimeout;

  /// True while [deriveImportedDays] holds the run lock. Only ever set under
  /// that lock and cleared in its `finally`, so no live pass sees it.
  bool _importPass = false;

  /// The running import pass comes from a file that was only partly readable.
  bool _importIncomplete = false;

  /// The per-day budget in force right now, for tests.
  @visibleForTesting
  Duration get debugPerDayTimeout => _perDayTimeout;

  /// Test seam: make an import's off-isolate staging fail, as a timeout or a
  /// dead worker would.
  @visibleForTesting
  static bool debugFailImportStaging = false;

  /// Test seam: when set, every [_runIsolateCancellable] call records its
  /// label and the timeout it was actually given.
  @visibleForTesting
  static List<(String, Duration)>? debugIsolateTimeouts;

  /// Throttle for the readiness-absent diagnostic log — one per calendar day
  /// so repeated light-pass re-derives of today don't spam the outbox.
  String? _loggedReadinessAbsentFor;

  /// Bounded worker-pool size for concurrent per-day derivation. Days within
  /// a single run share ONE frozen baseline snapshot (`_BaselineHistoryCache`
  /// is loaded once before the loop, refreshed once after — see `run()`) and
  /// each writes to an independent, day_id-keyed `day_result` row — there is
  /// no cross-day ordering dependency within a run. A multi-day backlog sweep
  /// was previously fully sequential (one day's prepare-isolate + prepare
  /// substrate loads + compute-isolate all finishing before the next day even
  /// started), which wastes every core beyond the one doing the current day's
  /// work. Running several days' isolate work genuinely concurrently gets
  /// real wall-clock speedup from the device's other cores — in the FOREGROUND.
  /// A headless background slot has no spare cores to soak up, so it takes one
  /// lane; [DerivePacing] owns that decision and explains it.
  /// The days this pass's pool has not finished yet ([_runDayPool]).
  final Set<String> _passUnfinished = {};

  /// Test seam: days prepared as [PreparedDerivationDay.tonightPending]
  /// whatever the next day's state, so a hold can be exercised without
  /// racing two workers. Empty in production.
  @visibleForTesting
  static Set<String> debugHoldTonight = {};

  /// Test seam: days [rescanRecent] fails as if their derive threw.
  @visibleForTesting
  static Set<String> debugFailRescanDays = {};

  /// Test seam: throw from rescanRecent's post-derive refresh.
  @visibleForTesting
  static bool debugFailRescanRefresh = false;

  /// Test seam: days whose offloaded second half fails as if it timed out.
  @visibleForTesting
  static Set<String> debugFailSecondHalfDays = {};

  /// Days whose last derive's second half failed. A carried-forward row can
  /// be filed non-partial ([recoveryOutcome]), so [rescanRecent] reads this,
  /// not the row, to know the day still sits on the old baseline.
  final Map<String, Object> _secondHalfFailed = {};
  // Dates whose derive declined and kept the stored row (not a failure).
  final Set<String> _keptExistingDay = {};
  static const _failedRescanCursor = 'baseline_sig_failed';
  static const _rescanRetriesCursor = 'baseline_sig_retries';
  static const _rescanMaxRetries = 3;

  /// [runWithConcurrency] over [days], tracking which are still unfinished so
  /// a day can tell its next day is mid-derive ([_prepareTargetDay]).
  Future<void> _runDayPool(
      List<String> days, Future<void> Function(String dayId) body) async {
    _passUnfinished.addAll(days);
    try {
      await runWithConcurrency(days, _deriveConcurrency, (dayId) async {
        try {
          await body(dayId);
        } finally {
          _passUnfinished.remove(dayId);
        }
      });
    } finally {
      _passUnfinished.removeAll(days);
    }
  }

  int get _deriveConcurrency {
    try {
      return _pacing.concurrency(Platform.numberOfProcessors);
    } catch (_) {
      return 1; // Platform unavailable on this target — sequential fallback
    }
  }

  // ── imports (derive from a pre-built substrate, not from stored raw) ─────────

  /// Derive the named [dates] from a caller-supplied [sub] (e.g. a CSV import
  /// rebuilt into a Substrate), reusing the FULL per-day pipeline (sleep / HRV /
  /// strain / workouts / advanced_sleep) — so imported raw 1 Hz gets the exact
  /// same analytics as a live band sync. [sub] should span the requested dates
  /// PLUS the prior evening (a night's sleep starts before midnight, and the day
  /// model searches `prev 18:00 → noon`); the caller windows the stream so memory
  /// stays bounded. Each derived day is FORCE-FINALIZED (imports are immutable
  /// snapshots — there is no stored raw to recompute them from). Returns the
  /// number of days written. Does NOT prune raw or run the cross-day rollup —
  /// call [finalizeImport] once after all windows.
  Future<int> deriveImportedDays(
    Substrate sub,
    Profile profile,
    Set<String> dates, {
    void Function(String day)? onDayDone,
    // Why a date did NOT derive. The count alone made "already held",
    // "failed" and "no data" indistinguishable to the import screen, which then
    // told a user re-importing their own backup it had nothing usable in it.
    void Function(String day)? onDayKept,
    void Function(String day, Object error)? onDayFailed,
    int? resetGeneration,
    // Part of the file could not be read, so these days lack a channel. The
    // row says so, and a readable copy may replace it later.
    bool incomplete = false,
  }) async {
    if (sub.isEmpty || dates.isEmpty) return 0;
    // [resetGeneration] is [ResetGate.generation] when the import began. It
    // waits for the lock below, and a reset holds that lock through its wipe:
    // without this the buffered days were written into the emptied store the
    // moment the reset let go.
    bool resetSince() =>
        resetGeneration != null && ResetGate.changedSince(resetGeneration);
    // Under the SAME lock as run()/runDays(): this writes day_result rows, and
    // an import racing a background derive of the same day is exactly the
    // partial-overwrites-complete case the lock exists for.
    //
    // It WAITS for the lock instead of taking the busy skip: the substrate
    // lives only in the caller's buffer, which is evicted right after, so a
    // skipped import day is gone for good. No await between the loop's last
    // check and the lock taking it, so nothing can slip in between.
    while (_running) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return _withRunLock(0, () => _asImportPass(() async {
      // One date (every NoopIngest call): stage only that night, like the
      // live path. The full walk re-staged the buffered prior evening on the
      // UI isolate and then threw it away, so an import paid two nights per day.
      final target = dates.length == 1 ? dates.single : null;
      // OFF the UI isolate (invariant 10, §4.4): calendarDays stages the night,
      // and that ran here on the main isolate for every imported day. Measured
      // on a throttling phone it blocked the main thread long enough that a
      // screen lock (a focus event) hit the 5 s input-dispatch limit and
      // Android killed the backgrounded app mid-import ("bg anr").
      final List<PhysioDay> days;
      try {
        if (debugFailImportStaging) throw StateError('import staging failed');
        final (staged, segmented) = await _importCalendarDaysOffIsolate(
            sub, target, ana.cardioUserProfile,
            ana.cardioRecordObservations, _perDayTimeout);
        days = staged;
        // The walk counter lives in the worker; carry it home so the
        // one-night-per-import-day guarantee stays observable here.
        debugSegmentedDayCount += segmented;
      } catch (e) {
        // A staging timeout or a dead worker fails THESE dates, through the
        // same per-date report as a failed derive below. Thrown out of here,
        // it would end the whole file's import: the caller's row loop has no
        // handler, so later dates and the closing rollup would never run.
        for (final d in dates) {
          _log('import day $d FAILED/skipped: $e');
          onDayFailed?.call(d, e);
        }
        return 0;
      }
      final dataNowSec = sub.lastTs ?? 0;
      var done = 0;
      for (var i = 0; i < days.length; i++) {
        final day = days[i];
        if (!dates.contains(day.date)) continue;
        if (resetSince()) break;
        // NEVER clobber a day the band measured. `forceFinalize: true` below
        // both replaces the measured result and locks the day out of every
        // future re-derive, and the raw it came from is pruned within days —
        // so importing a file that overlaps real history destroyed it
        // silently and permanently. Same guard the WHOOP importer has always
        // had; it just was not shared.
        final existing = await LocalDb.dayResult(day.date);
        if (LocalDb.isMeasuredDayRow(existing) &&
            !importReachesFurther(existing, dataNowSec,
                incomplete: incomplete, hasProfile: profile.sex != null)) {
          _log('import day ${day.date} kept (already measured on this device)');
          onDayKept?.call(day.date);
          continue;
        }
        try {
          final ok = await _deriveDay(sub, day, profile, dataNowSec,
              forceFinalize: true,
              next: i + 1 < days.length ? days[i + 1] : null);
          if (!ok && _keptExistingDay.remove(day.date)) {
            // declined to blank a stored result: kept, not failed
            onDayKept?.call(day.date);
            continue;
          }
          if (!ok && _secondHalfFailed.containsKey(day.date)) {
            // partial row is on disk; not a calculated day
            // The cause goes along: a full disk is not the file's fault
            // (AppState._rescoreHeldImports).
            onDayFailed?.call(
                day.date,
                StateError('day did not finish; partial result kept: '
                    '${_secondHalfFailed[day.date]}'));
            continue;
          }
          done++;
          onDayDone?.call(day.date);
        } catch (e) {
          _log('import day ${day.date} FAILED/skipped: $e');
          onDayFailed?.call(day.date, e);
        }
      }
      return done;
    }, incomplete: incomplete));
  }

  /// Run [body] with the import per-day budget ([_perDayTimeout]). Called
  /// only under the run lock, so no live pass can observe the flags.
  Future<T> _asImportPass<T>(Future<T> Function() body,
      {bool incomplete = false}) async {
    _importPass = true;
    _importIncomplete = incomplete;
    try {
      return await body();
    } finally {
      _importPass = false;
      _importIncomplete = false;
    }
  }

  /// [calendarDays] for an import, on a worker isolate.
  ///
  /// STATIC on purpose: a closure built inside [deriveImportedDays] would ship
  /// that method's whole context, including the caller's callbacks, which are
  /// not sendable. The analytics ambient globals are isolate-local, so the
  /// values the main isolate holds are re-armed inside the worker — the same
  /// inputs the previous main-isolate call read.
  static Future<(List<PhysioDay>, int)> _importCalendarDaysOffIsolate(
    Substrate sub,
    String? target,
    ana.SleepUserProfile? profile,
    bool recordObservations,
    Duration timeout,
  ) =>
      _runIsolateCancellable(() {
        ana.cardioUserProfile = profile;
        ana.cardioRecordObservations = recordObservations;
        debugSegmentedDayCount = 0;
        final days = calendarDays(sub,
            targetDay: target, skipUnusedDays: target != null);
        return (days, debugSegmentedDayCount);
      }, timeout, label: 'import-stage ${target ?? 'all'}');

  /// Run the cross-day rollup + notifications + baseline refresh once after an
  /// import completes (reflects the freshly imported day history).
  /// NOT under [_withRunLock]: `_refreshBaselines` takes the lock itself, so
  /// holding it here would make this method skip its own first step. The rollup
  /// and notification passes below write one artifact each (last write wins,
  /// and the artifact is version/day stamped), so they are safe to interleave.
  Future<void> finalizeImport(Profile profile) async {
    // A false here is a failed rollup or a newer review revision racing it; the
    // imported rows have landed either way and queued review jobs retry on
    // their own, so the import must not report failure.
    if (!await rebuildRollup(profile)) _log('import: crossday rollup deferred');
    await _runNotifications();
    await LocalDb.refreshComputeFreshness();
  }

  /// Baselines and the cross-day rollup from the stored days. False when the
  /// rollup did not land.
  Future<bool> rebuildRollup(Profile profile) async {
    if (!await _refreshBaselines()) return false;
    return await _runCrossDay(profile) == _CrossDayOutcome.done;
  }

  /// Durable review jobs outlive a busy derive or a terminated process.
  /// true = reviews landed, false = retry later, null = nothing was pending.
  Future<bool?> refreshActivityReviews(Profile profile) async {
    if (_running) return false;
    _running = true;
    beginWearableDayIndexPass();
    try {
      // A batch is 25 days and the queue can hold many more (every day with an
      // auto-logged nap after an upgrade), so keep going while batches land: a
      // successful batch is progress, not a reason to wait for another trigger.
      var landed = false;
      int? left;
      while (true) {
        final revisions = await LocalDb.applyPendingActivityReviews();
        if (revisions.isEmpty) return landed ? true : null;
        // Rebuild from the accepted day rows, including when an input artifact
        // was already cached today. A failed rollup must leave the work durable.
        if (await _runCrossDay(profile) != _CrossDayOutcome.done) return false;
        await LocalDb.refreshComputeFreshness();
        await LocalDb.finishActivityReviews(revisions);
        landed = true;
        final remaining = Sqflite.firstIntValue(await (await LocalDb.instance)
                .rawQuery('SELECT COUNT(*) FROM activity_review_days')) ??
            0;
        if (remaining == 0) return true;
        // A batch that removed nothing is not progress; stop rather than spin.
        if (left != null && remaining >= left) return false;
        left = remaining;
      }
    } finally {
      endWearableDayIndexPass();
      _running = false;
    }
  }

  /// The HR dip's baseline window: the previous morning's stored wake to
  /// this sleep's onset.
  Future<(int, int)> _dipWindow(
      {required int dayStart, required int onsetSec}) async {
    final previousDay =
        localDateLabel(dayStart - 43200); // noon of the day before
    final span =
        storedWindowSpan(await LocalDb.sleepWindowJsonFor(previousDay));
    return dipBaselineWindow(
      previousWakeSec: span?.endSec,
      dayStartSec: dayStart,
      onsetSec: onsetSec,
    );
  }

  Future<List<(int, int)>> _workoutSpans((int, int) window) async => [
        // A day of slack: a session is found by its start.
        for (final r in await LocalDb.sessionsInRange(
            window.$1 - 86400, window.$2))
          if (r['start_ts'] is num && r['end_ts'] is num)
            ((r['start_ts'] as num).toInt(), (r['end_ts'] as num).toInt()),
      ];

  // ── derive one day ──────────────────────────────────────────────────────────

  /// False when the day did not complete: a kept existing row, or a second
  /// half that failed after a partial row was written.
  Future<bool> _deriveDay(
    Substrate sub,
    PhysioDay day,
    Profile profile,
    int dataNowSec, {
    bool forceFinalize = false,
    PhysioDay? next,
  }) async {
    final daySub = sub.slice(day.startSec, day.endSec);
    // Same buffered slice prepareDerivationPayload uses — without it, imported
    // days fall back to daySub and a nap straddling midnight is bisected again
    // on exactly the path this PR set out to fix.
    final napSub = sub.slice(day.startSec, day.endSec + napBoundaryBufferSec);
    final sleepSub = day.hasSleep
        ? sub.sliceIdx(day.sleepLoIdx, day.sleepHiIdx)
        : Substrate.empty;
    final hypno = day.sleep.stages4.isNotEmpty
        ? List<String>.from(day.sleep.stages4)
        : <String>[
            for (final s in day.sleep.stages)
              s == ana.SleepStage.wake
                  ? 'wake'
                  : (s == ana.SleepStage.rem ? 'rem' : 'light'),
          ];
    final win = day.sleep.window;
    final onsetSec = win == null
        ? 0
        : (win.onsetMs != null
              ? (win.onsetMs! / 1000).round()
              : (sleepSub.firstTs ?? 0));
    final offsetSec = win == null
        ? 0
        : (win.offsetMs != null
              ? (win.offsetMs! / 1000).round() + 1
              : ((sleepSub.lastTs ?? -1) + 1));
    var dipHr = const <int>[];
    if (win != null) {
      final window = await _dipWindow(
          dayStart: _localDayLabelToSec(day.date), onsetSec: onsetSec);
      dipHr = dipBaselineHr(sub, window, await _workoutSpans(window));
    }
    final nextWin = next?.sleep.window;
    final tonight = tonightSleep(
      nextWin?.onsetMs == null || nextWin?.offsetMs == null
          ? null
          : (
              startSec: (nextWin!.onsetMs! / 1000).round(),
              endSec: (nextWin.offsetMs! / 1000).round(),
            ),
      dayStartSec: _localDayLabelToSec(day.date),
      dayEndSec: _localNextDayLabelToSec(day.date),
      sleepOffsetSec: offsetSec,
    );
    return _derivePreparedDay(
      PreparedDerivationDay(
        useHmmStages: await _hmmStagesOn(),
        date: day.date,
        endSec: day.endSec,
        confidence: day.confidence,
        flags: List<String>.from(day.flags),
        sleepJson: day.sleep.toJson(),
        hypnoStages: hypno,
        sleepOnsetSec: onsetSec,
        sleepOffsetSec: offsetSec,
        daySub: daySub,
        napSub: napSub,
        sleepSub: sleepSub,
        dipBaselineHr: dipHr,
        tonightSleepOnsetSec: tonight?.startSec ?? 0,
        tonightSleepOffsetSec: tonight?.endSec ?? 0,
        tonightAsleepMinutes: tonight == null
            ? const {}
            : asleepMinutes(next!.sleep.stages4, tonight.startSec),
      ),
      profile,
      dataNowSec,
      await _BaselineHistoryCache.load(),
      forceFinalize: forceFinalize,
      suppliedSubstrate: true,
    );
  }

  /// True only when the whole derive ran and its result was stored: a
  /// decline that kept the existing row, or a second half that failed (a
  /// partial row, however much of it was carried forward), is false, so the
  /// caller never records that day as settled.
  Future<bool> _derivePreparedDay(
    PreparedDerivationDay day,
    Profile profile,
    int dataNowSec,
    _BaselineHistoryCache history, {
    bool forceFinalize = false,
    bool suppliedSubstrate = false,
    bool allowSessionReuse = false,
  }) async {
    try {
      return await _derivePreparedDayPayload(day, profile, dataNowSec, history,
          forceFinalize: forceFinalize, suppliedSubstrate: suppliedSubstrate,
          allowSessionReuse: allowSessionReuse);
    } catch (_) {
      _dropRetainedDay(day.date);
      rethrow;
    }
  }

  Future<bool> _derivePreparedDayPayload(
    PreparedDerivationDay day,
    Profile profile,
    int dataNowSec,
    _BaselineHistoryCache history, {
    bool forceFinalize = false,
    bool suppliedSubstrate = false,
    bool allowSessionReuse = false,
  }) async {
    _secondHalfFailed.remove(day.date);
    _keptExistingDay.remove(day.date);
    final daySub = day.daySub;
    final sleepSub = day.sleepSub;
    // Every edge this day is judged by (the wear window, aging, the stored
    // data_edge_sec, the overnight-settled freeze) is the edge of the device
    // that supplied it. The run's max over band and wearable is for scope
    // and pruning only: a band day judged on the ring's later edge counts
    // the band's unsynced hours as off-wrist and settles a half-drained night.
    // An import supplies its own substrate and edge (sub.lastTs): the live
    // band's DB edge never holds the imported rows.
    if (!suppliedSubstrate) {
      dataNowSec =
          await _agingEdgeFor(daySub.deviceFamily, dataNowSec, history);
    }
    // Per-second 4-class stage labels (the single source): 'wake'|'light'|
    // 'deep'|'rem'. analytics' segmentSleep exposes the 4-class stream directly
    // (NREM split into Light/Deep via the LOW-CONFIDENCE HR-depth overlay); we
    // pass it through verbatim so the UI can render Light vs Deep. Fall back to
    // the 3-class enum (light = plain NREM) only if stages4 is unexpectedly empty.
    // Resolved PER WINDOW, not per day: each span of the day goes to the best
    // source that actually covered it. Read HERE — before the pipeline input
    // is built — because BOTH energy passes price walking off these spans:
    // the pipeline's early-read mirror below and the second-half
    // `applyDayActivity`. One read, one span list, or the two figures drift.
    final liveSteps = await LocalDb.resolvedStepsForDay(day.date);
    // Step-counter calibration profile, keyed by (family, wearing). Wearing
    // is 0 (refused: no profile, no learning) when the stored code is one
    // this build does not know, or the day started before the last wearing
    // change and may have been worn at the old location.
    final devRow = await LocalDb.deviceRow();
    final rawWearing = (devRow?['wearing'] as num?)?.toInt();
    final wearingSetTs = (devRow?['wearing_set_ts'] as num?)?.toInt();
    final dayStartTs = daySub.tsSec.isEmpty ? null : daySub.tsSec.first;
    final counterWearing = rawWearing == null
        ? Wearing.wrist
        : (wearingSetTs != null &&
                dayStartTs != null &&
                dayStartTs < wearingSetTs)
            ? 0
            : (Wearing.parse(rawWearing) ?? 0);
    final counterProfile = counterWearing == 0 || daySub.deviceFamily == null
        ? null
        : await LocalDb.stepCalibrationProfile(
            daySub.deviceFamily!, counterWearing);
    final asleep = {
      ...asleepMinutes(day.hypnoStages, day.sleepOnsetSec),
      ...day.tonightAsleepMinutes,
    };
    final stepSpans = energyStepSpans(daySub, liveSteps,
        counterProfile: counterProfile, asleepMinutes: asleep);
    // PE-1: an admitted wearable's own RMSSD readings over the night the
    // prepare step chose (null for every other family and every band day).
    final deviceRmssd = await deviceNightRmssd(
      family: daySub.deviceFamily,
      deviceIds: daySub.deviceIds,
      onsetSec: day.sleepOnsetSec,
      offsetSec: day.sleepOffsetSec,
    );
    final input = DayBundleInput(
      date: day.date,
      dayTsSec: daySub.tsSec,
      dayHr: daySub.hr,
      stepSpans: stepSpans,
      dayRrTsMs: daySub.rrTsMs,
      dayRrMs: daySub.rrMs,
      sleepTsSec: sleepSub.tsSec,
      sleepHr: sleepSub.hr,
      sleepRrTsMs: sleepSub.rrTsMs,
      sleepRrMs: sleepSub.rrMs,
      sleepSkinTemp: sleepSub.skinTemp,
      // Per-second ENMO over the sleep window (gravity vector magnitude − 1 g),
      // for the hybrid HMM input. Absent accel (0,0,0 sentinel) -> 0.0, which
      // the classifier reads as "no motion evidence", never "still".
      sleepEnmo: [
        for (var i = 0; i < sleepSub.tsSec.length; i++)
          sleepSub.accelPresentAt(i)
              ? math.max(
                  0.0,
                  math.sqrt(
                        sleepSub.ax[i] * sleepSub.ax[i] +
                            sleepSub.ay[i] * sleepSub.ay[i] +
                            sleepSub.az[i] * sleepSub.az[i],
                      ) -
                      1.0,
                )
              : -1.0, // absent sentinel (CodeRabbit #756): measured zero motion is >= 0
      ],
      sleepAccel: [sleepSub.ax, sleepSub.ay, sleepSub.az],
      sleepJson: day.sleepJson,
      hypnoStages: day.hypnoStages,
      sleepOnsetSec: day.sleepOnsetSec,
      sleepOffsetSec: day.sleepOffsetSec,
      tonightSleepOnsetSec: day.tonightSleepOnsetSec,
      dipBaselineHr: day.dipBaselineHr,
      profile: profile.toMap(),
      dayConfidence: day.confidence,
      dayFlags: day.flags,
      // WHICH STRAP measured this day, so the pipeline can dispatch its
      // per-family constants (today: the HR ceiling) and REFUSE on an unknown
      // family instead of borrowing gen4's.
      deviceFamily: daySub.deviceFamily,
      // Whether the sleep window was the user's own assertion or the detector's
      // guess — sleep-onset latency only means what people think it means on a
      // forced window.
      sleepSource: day.sleepSource,
      useHmmStages: day.useHmmStages,
      useStagesV2: await _switchOn(kSleepStagesV2Pref),
      deviceLnRmssd: deviceRmssd?.lnRmssd,
      deviceRmssdRefusal: deviceRmssd?.refusal,
    );
    final withHistory = _attachHistory(input, history);

    // Cancellable: on timeout the isolate is KILLED, not merely abandoned to
    // keep burning a core behind the worker pool's back.
    final nightEpoch = _retentionEpoch;
    final retainNight = _canRetainSubstrate && !suppliedSubstrate;
    final diagnostics = debugNightStreams;
    final checkpointPlan = _checkpointPlans.remove(day.date);
    final checkpointEnabled = !debugCheckpoints.disabled && retainNight &&
        checkpointPlan?.context != null && checkpointPlan!.epoch == nightEpoch &&
        checkpointPlan.generation == LocalDb.storeGeneration &&
        day.sleepOnsetSec >= checkpointPlan.from &&
        day.sleepOffsetSec <= checkpointPlan.through + 1;
    var nightRevision = 0, nightGeneration = LocalDb.storeGeneration;
    var nightProvenance = false;
    // Keep DB reads and engine fields outside the shipped closure. A changed
    // revision rejects even a byte-identical replacement; raw prefix proofs in
    // the worker additionally detect moved windows and in-memory mutations.
    NightRrState? nightState;
    if ((retainNight && sleepSub.rrMs.isNotEmpty) || diagnostics != null) {
      nightState = _nightStates.remove(day.date) ?? NightRrState();
      try {
        final (revision, generation) =
            await _nightInputRevision(day.sleepOnsetSec, day.sleepOffsetSec);
        nightState.context(inputRevision: revision, generation: generation,
            algorithm: kAlgoVersion);
        nightState.window = (day.sleepOnsetSec, day.sleepOffsetSec);
        nightRevision = revision;
        nightGeneration = generation;
        nightProvenance = true;
      } catch (_) {
        nightState.clear(); // Unavailable provenance never certifies reuse.
      }
      diagnostics?.nightState = nightState;
    }
    final canCheckpoint = checkpointEnabled && nightProvenance &&
        nightEpoch == _retentionEpoch &&
        LocalDb.storeGeneration == checkpointPlan.generation;
    final restoredNight = canCheckpoint ? checkpointPlan.restored : null;
    final checkpointContext = checkpointEnabled ? checkpointPlan.context! : '';
    final checkpointBoundary = checkpointEnabled ? checkpointPlan.boundary : 0;
    final checkpointFrom = checkpointEnabled ? checkpointPlan.from : 0;
    final checkpointVector = checkpointEnabled ? checkpointRevisions(
        checkpointPlan.revisions, checkpointFrom, checkpointBoundary) : Uint8List(0);
    final checkpointRows = checkpointEnabled ? checkpointPlan.cardio : <Uint8List>[];
    final checkpointDay = day.date;
    final workerResult = await _runIsolateCancellable(() {
      var state = nightState;
      var resumed = false;
      if (restoredNight != null && restoredNight.acceptsPrefix(
          input.sleepRrMs, input.sleepRrTsMs, input.date,
          input.sleepOnsetSec)) {
        restoredNight.bindRestoredContext(nightRevision, nightGeneration, kAlgoVersion,
            previous: state);
        state = restoredNight;
        resumed = true;
        if (diagnostics != null) diagnostics.nightState = state;
      }
      final result = deriveDayBundle(withHistory, streamDiagnostics: diagnostics,
          nightState: state);
      Uint8List? checkpoint;
      if (canCheckpoint) {
        try {
          checkpoint = encodeNightCheckpoint(state, checkpointRows, checkpointDay,
              kAlgoVersion, checkpointContext, checkpointFrom, checkpointBoundary,
              checkpointVector);
        } catch (_) {
          // Scratch serialization cannot turn a successful derive into an error.
        }
      }
      return (result, state, diagnostics, resumed,
        restoredNight != null && !resumed, checkpoint);
    },
      _perDayTimeout,
      label: 'day-bundle ${day.date}',
    );
    final bundle = workerResult.$1;
    if (workerResult.$4) debugCheckpoints.hits++;
    if (workerResult.$5) {
      debugCheckpoints.reject('checkpoint night prefix/window');
      debugCheckpoints.misses++;
    }
    if (diagnostics != null) debugNightStreams = workerResult.$3;
    final returnedNight = workerResult.$2;
    if (returnedNight != null && retainNight && _canRetainSubstrate &&
        nightEpoch == _retentionEpoch) {
      _nightStates[day.date] = returnedNight;
      while (_nightStates.length > math.min(2, _retained.maxDays)) {
        _nightStates.remove(_nightStates.keys.first)?.clear();
      }
    } else {
      returnedNight?.clear();
    }
    debugOnNightBundle?.call(withHistory, bundle);
    // Inspect the complete worker output before consuming transient zone
    // edges. Only the priced rates belong in the persisted day.
    final plannerEdges = (bundle.remove('planner_edges') as List?)
        ?.cast<double>() ?? const <double>[];
    // Readiness came back absent for TODAY specifically (not a historical
    // backfill day, which would just be noise) — log why. This ran inside
    // Isolate.run so it couldn't call Firebase itself; it just returned the
    // per-input diagnostic (see onehz_pipeline.dart's readinessAbsentDiag).
    // Throttled to once/day so repeated light-pass re-derives of today don't
    // spam the outbox with the same finding.
    final absentDiag = bundle['readiness_absent_diag'];
    if (absentDiag != null &&
        day.date == todayLabel() &&
        _loggedReadinessAbsentFor != day.date) {
      _loggedReadinessAbsentFor = day.date;
      TelemetryService.instance.breadcrumb('readiness absent: $absentDiag');
      // Flattened, not the raw nested map: record()'s Analytics forwarding
      // only keeps num/String values as-is and stringifies everything else,
      // so passing {'hrv': {'value': ..., 'baseline_n': ...}, ...} directly
      // would turn each input into one unqueryable "{value: true, ...}"
      // string instead of separately filterable fields.
      final diag = (absentDiag as Map).cast<String, dynamic>();
      final flat = <String, dynamic>{};
      for (final key in ['hrv', 'rhr', 'resp', 'temp']) {
        final v = (diag[key] as Map?)?.cast<String, dynamic>();
        if (v == null) continue;
        flat['${key}_value'] = v['value'];
        flat['${key}_baseline_n'] = v['baseline_n'];
      }
      flat['note'] = diag['note'];
      TelemetryService.instance.record(
        kind: 'event',
        level: 'warn',
        message: 'readiness_absent',
        context: flat,
      );
      // Also surface the SURPRISING case — readiness absent when it should NOT
      // be (adequate inputs, not the honest cold-start `need_baseline` note) —
      // as a queryable Crashlytics non-fatal, so a residual "readiness '—' even
      // with sleep present" is diagnosable from the per-input flags WITHOUT GA4
      // access. Cold-start (need_baseline) absences stay Analytics-only so this
      // stays low-noise (and, post the MAD/SD-z fallback, rare).
      //
      // GATE: only fire the Crashlytics non-fatal when at least one input
      // actually HAD a value with an adequate baseline (`value == true` — the
      // "should have computed" case) — a day with literally no sleep session
      // and no day-HR (every input false) is an honest, unremarkable miss, not
      // a surprise, and was previously alarming here just as loudly as a real
      // regression (analytics-only note above still records it either way).
      final note = (diag['note'] as String?) ?? '';
      final anyValuePresent = ['hrv', 'rhr', 'resp', 'temp'].any((key) {
        final v = (diag[key] as Map?)?.cast<String, dynamic>();
        return v != null && v['value'] == true;
      });
      if (!note.startsWith('need_baseline') && anyValuePresent) {
        final summary = StringBuffer('readiness_absent');
        for (final key in ['hrv', 'rhr', 'resp', 'temp']) {
          final v = (diag[key] as Map?)?.cast<String, dynamic>();
          if (v == null) continue;
          summary.write(
              ' $key=${v['value'] == true ? 'Y' : 'n'}/${v['baseline_n']}');
        }
        summary.write(' | $note');
        TelemetryService.instance.recordNonFatal(
          StateError(summary.toString()),
          StackTrace.current,
          reason: 'readiness_absent',
        );
      }
    }

    // Where this day's sleep window came from (auto / auto_fallback / manual /
    // confirmed) — drives the Sleep screen's "is this right?" prompt + the
    // manual-edit affordance. Carried verbatim from the segmentation candidate.
    bundle['sleep_source'] = day.sleepSource;
    // What of a wearable's day came off its own raw seconds
    // (inputs/raw_inputs.dart). Never on a band's day.
    if (isWearableFamily(daySub.deviceFamily) && daySub.deviceIds.length == 1) {
      final raw = await rawNightBlock(
          daySub.deviceFamily!, daySub.deviceIds.single,
          sleepSource: day.sleepSource, window: day.sleepJson['window']);
      if (raw != null) bundle['raw_night'] = raw;
    }
    // A sparse watch's day (inputs/canonical.dart): our own HR-led night,
    // served beside the watch's. Never on a band's day.
    final hrNight = await sparseHrNight(daySub,
        _localDayLabelToSec(day.date), _localNextDayLabelToSec(day.date));
    if (hrNight != null) bundle['hr_sleep_window'] = hrNight;
    final ringDay = await ultrahumanDayBlock(daySub, day.sleepOnsetSec,
        day.sleepOffsetSec, _localNextDayLabelToSec(day.date),
        tonightOnsetSec: day.tonightSleepOnsetSec);
    if (ringDay != null) bundle['ring_day'] = ringDay;

    final scMap = (bundle['scalars'] as Map?)?.cast<String, dynamic>();

    // ── NEVER WRITE NOTHING OVER SOMETHING ───────────────────────────────────
    // Raw retention is `rawRetentionDays`, but derived history is forever — so
    // a day older than retention has a good `day_result` and NO raw.
    // Re-deriving it (which "Advanced data → Select all → Re-analyze" does for
    // EVERY listed day, via runDays(force: true) → _prepareTargetDay, whose
    // empty substrate yields an all-absent bundle) used to overwrite that good
    // row: `putDayResult` is ConflictAlgorithm.replace on BOTH `day_result` and
    // `metric_series`, so every scalar for the date was NULLed — and, because
    // an empty bundle's endSec was 0, the blank was written FINALIZED and could
    // never re-derive. Only `run()` had a pruned-raw guard, and only for
    // user-override days.
    //
    // Detect it BEFORE the offloaded second half so its own writes
    // (wake_day_features) can't clobber the early-read path either. With no day
    // substrate and no sleep substrate the second half has nothing to add — its
    // scalars are all derived from those two.
    final producedNothing = daySub.isEmpty &&
        sleepSub.isEmpty &&
        (scMap == null || !scMap.values.any((v) => v != null));
    if (producedNothing) {
      final existing = await LocalDb.dayResult(day.date);
      if (_isRealDayResult(existing)) {
        _log('derive ${day.date}: no substrate (raw pruned) — kept the '
            'existing result rather than blanking it');
        _dropRetainedDay(day.date);
        _keptExistingDay.add(day.date);
        return false;
      }
    }

    // ── NEVER WRITE NIGHT-NULL OVER NIGHT-REAL (edge#305) ───────────────────
    // The guard above only catches a day with literally NOTHING. A day at the
    // retention-cutoff EDGE can have plenty of daytime HR (daySub non-empty)
    // while its sleep window's own RR/HR substrate has aged out from under it
    // (sleepSub empty) — sleep STAGING survives regardless (it replays the
    // durable `sleep_session_candidates` row, not raw), so `daySub`/`sleepSub`/
    // `scMap` all look like "something" and `producedNothing` is false — but
    // every night-physiology scalar (rhr/rmssd/readiness) comes back null.
    // `putDayResult` replaces `metric_series` wholesale (it's UNVERSIONED), so
    // this null silently overwrites a good historical baseline point and
    // collapses every later night's readiness baseline out from under it.
    //
    // v85 (edge#305 fully closed): this no longer requires THIS pass to have
    // found a sleep window. A re-stage whose RR/HR substrate aged out can come
    // back with no window at all (`NO_SLEEP_DETECTED`), not just a truncated
    // one — that shape is exactly as much a regression against an existing
    // real result, and v83's `hasSleepWindow` requirement missed it (the exact
    // counterexample #305 named). What actually distinguishes this from an
    // honest "this day never had sleep" derive is the existingHadNight check
    // right below, not whether this pass sees a window — a day that never had
    // real sleep never had an existing result with real night scalars either.
    // Decline the same way: keep the existing (older-version) row being served
    // (`_servedDayJoin` already serves the highest version <= ceiling, so
    // nothing needs to change there) rather than writing a new, worse row. A
    // `partial` row was considered instead, but `partial` still gets written
    // to `day_result` and would still shadow the better older row for
    // day-detail reads; declining is what actually protects it.
    //
    // Same decline when the prune has cut into this day's window: the midnight
    // cut keeps the oldest kept day's own rows but drops the evening half of
    // its night, so sleepSub is non-empty and the scalars come back from a
    // partial night. Every path (algo bump, force, override, rescan) lands here.
    // A user-set window is staged from the override, not from a replayed
    // candidate, so an empty night substrate there means the window itself
    // had too little recording (or no sleep), not that raw aged out — the
    // prune leg below answers that against the override's own onset.
    final userSetWindow =
        day.sleepSource == 'manual' || day.sleepSource == 'confirmed';
    if (!producedNothing &&
        (nightSubstrateRegressed(
              sleepRejected: day.sleepSource == 'rejected',
              userSetWindow: userSetWindow,
              sleepSubEmpty: sleepSub.isEmpty,
              nightScalarsNull: scMap == null ||
                  (scMap['rhr'] == null &&
                      scMap['rmssd'] == null &&
                      scMap['readiness'] == null),
            ) &&
                !await _userWindowCleared(day.date) ||
            // An import brings its own substrate, the prune can't have cut it.
            // A rejected night has nothing to protect either.
            (!suppliedSubstrate &&
                sleepWindowTruncatedByPrune(
                  day.date,
                  await LocalDb.getCursorInt(_prunedBeforeCursor),
                  sleepSource: day.sleepSource,
                  sleepOnsetSec: day.sleepOnsetSec > 0 || !userSetWindow
                      ? day.sleepOnsetSec
                      : ((await LocalDb.getSleepOverride(day.date))?[
                              'onset_ts'] as num?)
                          ?.toInt(),
                )))) {
      final existingNight = await LocalDb.dayResult(day.date);
      final existingHadNight = existingNight != null &&
          (existingNight['rhr'] != null ||
              existingNight['rmssd'] != null ||
              existingNight['readiness'] != null);
      if (existingHadNight) {
        _log('derive ${day.date}: sleep-window substrate pruned out from '
            "under a day that already had real night scalars — kept the "
            'existing result rather than overwriting the readiness baseline '
            '(edge#305)');
        _dropRetainedDay(day.date);
        _keptExistingDay.add(day.date);
        return false;
      }
    }

    // ── SECOND HALF — OFFLOADED to a background isolate ──────────────────────
    // Everything that turns the isolate-1 bundle into the full day result (wake
    // features, hybrid steps + TDEE, all-day HRV/RSA/skin-temp Timeline lines,
    // naps, workout detection + HRR, wrist orientation, restlessness map, fit
    // quality) used to run on the CALLING isolate — the UI isolate for the
    // foreground light pass that fires on every sync — hanging the main thread
    // for seconds (the rolling-RSA Lomb-Scargle over the 24 h day + nap
    // re-staging + workout detection are the trig/CPU hogs). It is all PURE
    // compute over the two substrates + a few scalars, so it now runs in
    // Isolate.run. DB reads that it needs are done HERE (this is the DB-owning
    // isolate); the DB writes + notification it produces are returned as
    // descriptors and applied below. Same _perDayTimeout guard as isolate 1.
    // NON-FATAL: a failure OR timeout anywhere in the offloaded second half must
    // never skip the whole day. Isolate 1 already computed the headline scalars
    // (readiness / RHR / RMSSD) into bundle['scalars']; we persist those and just
    // drop the optional detail blocks. (Previously an exception here threw out of
    // _derivePreparedDay → the day was marked skipped → readiness rendered "-"
    // even though it had been computed fine — the "readiness randomly goes -" bug.)
    // `secondHalfOk` tracks whether this actually completed: a headline-only
    // row must be marked `partial` below so it never locks as finalized and
    // never counts as "derived" for the raw-pruning guard (see
    // LocalDb.dayResultIds) — otherwise a transient failure here permanently
    // loses the ability to ever back-fill naps/workouts/HRR/wear/curves for
    // this day once its raw substrate is pruned.
    var secondHalfOk = true;
    try {
      if (debugFailSecondHalfDays.contains(day.date)) {
        throw TimeoutException('debugFailSecondHalfDays');
      }
      final dayLo = daySub.length == 0 ? 0 : daySub.tsSec.first;
      final dayHi = daySub.length == 0 ? 0 : daySub.tsSec.last + 60;
      // `liveSteps`/`stepSpans` were read above, before the pipeline input —
      // one resolution serves both energy passes. `.strap` is carried
      // alongside the total so the bundle can name the sensor that counted.
      //
      // Sessions are queried over the FULL local calendar day, not
      // [dayLo, dayHi] — those bounds come from daySub's own first/last
      // sample, so a completed session the band's PPG lost contact for
      // entirely (zero HR samples at all, e.g. a wrist-gripping lift) can
      // fall outside them and never reach the zero-coverage credit below.
      final sessionRevision = await _sessionCeilingRevision();
      final savedSessions = await LocalDb.sessionsInRange(
        _localDayLabelToSec(day.date),
        localNextMidnightSecForDayLabel(day.date) - 1,
      );
      final ceilingSigs = debugDisableSessionReuse ? const <String, String>{}
          : await _ceilingSignatures(day, savedSessions, sessionRevision);
      final ceilingReuse = <String, _SessionCeiling>{};
      if (allowSessionReuse && !debugDisableSessionReuse) {
        for (final e in ceilingSigs.entries) {
          final hit = _ceilingCache[(day.date, e.key)];
          if (hit != null && hit.version == kAlgoVersion && hit.sig == e.value) {
            ceilingReuse[e.key] = hit.result;
          }
        }
      }
      // Removed, live or changed sessions cannot resurrect a former result.
      _ceilingCache.removeWhere((key, _) => key.$1 == day.date);

      // Off-wrist / charging spans over the NAP window (which runs past this
      // day's end), read here because the isolate has no DB handle. These are
      // the strap's own reports: a band on a table or a charger is perfectly
      // still and otherwise reads as deep rest to a motion-based detector.
      final napLo =
          day.napSub.length == 0 ? dayLo : day.napSub.tsSec.first;
      final napHi =
          day.napSub.length == 0 ? dayHi : day.napSub.tsSec.last + 60;
      // ...and back to SLEEP ONSET, which is routinely EARLIER than napLo. This
      // day's sleep is the night that ENDED this morning, so its onset sits at
      // ~23:00 YESTERDAY — before local midnight, before the day's first
      // record. `_toggleSpans` carries an already-open state in from before its
      // window, so a charge that straddles midnight was always covered; one
      // that opened AND closed at 23:20 was invisible. That is the shape of a
      // battery-pack top-up before bed, i.e. the exact case this feeds.
      final spanLo = day.sleepOnsetSec > 0
          ? math.min(napLo, day.sleepOnsetSec)
          : napLo;
      // M5: per-owner masking. A window owned by device A is masked by
      // device A's off-body and charging events, NEVER by device B's —
      // put B on the charger while A is worn and A's real night must not
      // be excluded. Spans from different owners cannot overlap (ownership
      // is exclusive) and `_toggleSpans` returns each owner's spans in time
      // order, so concatenating owners in span order needs no merge pass.
      //
      // NO RESOLVED OWNER ⇒ MASK AS A SINGLE-DEVICE INSTALL DOES. The `??`
      // alone covered only a MISSING key (the import path). A present key can
      // still hold nothing but `deviceId: null` — `resolveOwnership` returns
      // one null-owner span whenever no candidate device covers the window, so
      // a day with no `device_coverage` rows, or one whose only covering
      // device has no `signal_priority` rank, took the null branch below,
      // asked for no spans at all, and lost wrist-off and charger masking
      // outright. That is a derived-output change on a single-device install.
      final resolvedOneHz = day.ownership[InputSignal.hr1Hz] ?? const [];
      final oneHzOwnership = resolvedOneHz.any((s) => s.deviceId != null)
          ? resolvedOneHz
          : [(start: spanLo, end: napHi, deviceId: LocalDb.kPrimaryDeviceId)];
      final wristOffSpans = <List<int>>[];
      final chargingSpans = <List<int>>[];
      for (final s in oneHzOwnership) {
        final d = s.deviceId;
        if (d == null) continue; // nothing recording: nothing to mask
        final lo = math.max(spanLo, s.start);
        final hi = math.min(napHi, s.end);
        if (hi <= lo) continue;
        wristOffSpans.addAll(await LocalDb.wristOffSpans(lo, hi, deviceId: d));
        chargingSpans.addAll(await LocalDb.chargingSpans(lo, hi, deviceId: d));
      }

      // PERSONAL movement floor — ESTIMATED ONCE, THEN FROZEN.
      //
      // Freezing is the whole point and it is not an optimisation. This
      // threshold is derived from the same signal it thresholds, so a floor
      // that keeps tracking the user cancels the trend it exists to report.
      // Measured by scaling a real day's dynAmp and recomputing both ways:
      //
      //     activity x     FROZEN     recomputed
      //          1.00          23             37
      //          1.50          66             37
      //          2.00         128             37
      //          3.00         254             37
      //
      // A recomputed floor reports the SAME number whether the user tripled
      // their activity or did nothing at all. So: accumulate `dyn_p90` for an
      // enrollment window, commit the median, and keep using it. It re-freezes
      // only on events that genuinely change the signal's scale (see
      // `ana.shouldRefreezeFloor`) — never merely because time passed.
      //
      // Self-exclusion (days STRICTLY BEFORE this one) is retained for the
      // enrollment estimate: a day must not help set the threshold it is then
      // scored against. Below the minimum history the floor is null and the
      // estimator abstains rather than substituting a constant.
      final dynFloorG = await _frozenMovementFloor(history, day.date);
      final dynHistory = history.valuesBefore('dyn_p90', day.date);

      // Built on THIS isolate so the Isolate.run closure captures only this plain
      // sendable object (never `this`, `day`, or `bundle`).
      // Read HERE, on the main isolate — the worker has no database.
      final reviewDb = await LocalDb.instance;
      // Only the nap list is read (json_extract), not the whole bundle.
      final previousNaps = await LocalDb.storedNaps(day.date);
      if (previousNaps != null) {
        await reviewDb.transaction((tx) => ActivityStore.preserveLegacyNaps(tx, day.date,
          {'naps': {'value': previousNaps}}));
      }
      // WHOOP 4 ambient check: how closely the night's skin temp moves with
      // the band's ambient channel. Read here (the isolate has no DB) and
      // stored, so the illness watch can leave ambient-driven nights out.
      if (scMap != null &&
          scMap['skin_temp_z'] != null &&
          (daySub.deviceFamily == null || daySub.deviceFamily == 'gen4') &&
          day.sleepOffsetSec > day.sleepOnsetSec) {
        scMap['skin_temp_ambient_r'] = skinTempAmbientR(
            await LocalDb.skinTempAmbientMinutes(
                day.sleepOnsetSec, day.sleepOffsetSec));
      }
      final napEdits = await ActivityStore.napEdits(reviewDb, day.date);
      final blocksInput = _DayBlocksInput(
        plannerEdges: plannerEdges,
        ceilingReuse: ceilingReuse,
        daySub: daySub,
        napSub: day.napSub,
        napEdits: napEdits,
        sleepSub: sleepSub,
        profile: profile,
        onsetSec: day.sleepOnsetSec,
        offsetSec: day.sleepOffsetSec,
        napExcludeEndSec: day.sleepOffsetSec +
            ((day.sleepJson['band_offset_trim_sec'] as num?)?.toInt() ?? 0),
        // NOCTURNAL-ONLY. `scalars.rhr` is allowed to fall back to daytime HR
        // for the resting-HR card; feeding that into TRIMP charged a day
        // against an awake reference and published a strain the pure pipeline
        // had already refused to publish. `rhr_nocturnal` is null unless a
        // sleep session was detected — exactly the gate readiness uses.
        rhr: (scMap?['rhr_nocturnal'] as num?)?.toDouble(),
        // Same fallback, same order as the pure half: the typed value wins,
        // so this is only set when there is none.
        rhrFallback: profile.restingHrManual != null
            ? null
            : rhrFallbackFromHistory(history.valuesBefore('rhr', day.date,
                family: _baselineFamily('rhr', daySub.deviceFamily))),
        // Only a night's own value is smoothed; a typed or fallback one is
        // already steady.
        rhrHistory: (scMap?['rhr_nocturnal'] as num?) == null
            ? const []
            : history.valuesBefore('rhr', day.date,
                family: _baselineFamily('rhr', daySub.deviceFamily)),
        maxHrUsed: (bundle['max_hr_used'] as num?)?.round(),
        liveStepsReal: liveSteps.total,
        liveStepsFromStrap: liveSteps.strap,
        wearableSteps: await wearableDaySteps(daySub, day.date),
        counterProfile: counterProfile,
        counterWearing: counterWearing,
        asleepMinutes: asleep,
        // The spans of whichever source is the day's step answer, so the
        // walking-cadence term prices exactly the steps the day's total
        // already counted — never a raw row the ladder took back.
        stepSpans: stepSpans,
        dynFloorG: dynFloorG,
        dynHistoryDays: dynHistory.length,
        // Per method family like every other baseline: a wearable's day is
        // priced on its own resolution's levels (a band's: unchanged).
        quietHrrHistory: history.valuesBefore('quiet_hrr', day.date,
            family: _baselineFamily('quiet_hrr', daySub.deviceFamily)),
        savedSessions: savedSessions,
        wristOffSpans: wristOffSpans,
        chargingSpans: chargingSpans,
        mainTstMin: (scMap?['tst_min'] as num?)?.round(),
        // The scalar is a PERCENT (onehz_pipeline.dart:914); the period
        // contract and the card both want 0..1, the same normalization
        // `_daySleep` does on read.
        mainEfficiency: (scMap?['efficiency'] as num?) == null
            ? null
            : (scMap!['efficiency'] as num).toDouble() / 100.0,
        date: day.date,
        // Local midnight from the day LABEL, not from the substrate — this has
        // to be where `napSub`'s slice window opens (`_localDayLabelToSec`),
        // not where its first surviving sample happens to land, or the
        // contiguity test compares a timestamp against itself and is
        // vacuously true on every day with a gap at the boundary.
        dayStartSec: _localDayLabelToSec(day.date),
        dayEndSec: day.endSec,
        dataNowSec: dataNowSec,
        // An import never gets more data, so nothing is worth waiting for.
        napDataEdgeSec: forceFinalize ? null : dataNowSec,
        tonightSleepOnsetSec: day.tonightSleepOnsetSec,
        tonightSleepOffsetSec: day.tonightSleepOffsetSec,
        rejectedSleepSpans: await _rejectedSleepSpans(day.date),
      );
      await debugSecondHalfHook?.call(day.date);
      final blocks =
          await _runDayBlocksCancellable(blocksInput, _perDayTimeout);

      debugCeilingComputed += blocks.ceilingComputations;
      if (!debugDisableSessionReuse) {
        for (final e in {...ceilingReuse, ...blocks.ceilingComputed}.entries) {
          final sig = ceilingSigs[e.key];
          if (sig == null) continue;
          _ceilingCache[(day.date, e.key)] =
              (version: kAlgoVersion, sig: sig, result: e.value);
          while (_ceilingCache.length > _ceilingCacheMax) {
            _ceilingCache.remove(_ceilingCache.keys.first);
          }
        }
      }

      // Merge the computed blocks back into the isolate-1 bundle. scMap is the
      // CastMap view over bundle['scalars'], so addAll writes through — nap_min /
      // hrr_bpm reach the persisted series map below.
      // `addAll` REPLACES `absent_notes` wholesale, and the two halves own
      // different keys: `trimp` is only ever the pure pipeline's (nothing in the
      // second half recomputes it), while strain/calories/max_hr_used are
      // the recompute's. Keep the pipeline's trimp reason across the merge or
      // the Activity screen's "training load" goes absent with nothing to say.
      // `zones` is the pipeline's too (same set as `zone_timeline`); its
      // reason is present only when the zones are empty.
      final trimpNote = (bundle['absent_notes'] as Map?)?['trimp'] as String?;
      final zonesNote = (bundle['absent_notes'] as Map?)?['zones'] as String?;
      bundle.addAll(blocks.bundlePatch);
      if (trimpNote != null && (bundle['scalars'] as Map?)?['trimp'] == null) {
        (bundle['absent_notes'] as Map?)?['trimp'] = trimpNote;
      }
      if (zonesNote != null) {
        (bundle['absent_notes'] as Map?)?['zones'] = zonesNote;
      }
      (bundle['series'] as Map?)?.cast<String, dynamic>().addAll(
            blocks.seriesPatch,
          );
      scMap?.addAll(blocks.scalarPatch);

      // M5: COVERAGE. Same map, one key, written only when there is
      // something to attribute. `ownersOf` counts DISTINCT NON-NULL owners
      // across every anchor signal's spans: one owner means the day had one
      // contributor and the key is omitted entirely — not `{}` — because
      // `day_result` is permanent and nearly every install is single-device.
      //
      // REBUILT as a plain `Map<String, dynamic>`, not written through the
      // existing `series` map's cast view: every other value under `series`
      // is a curve (`List<Map<String, dynamic>>`), so Dart's map-literal
      // inference locked THAT map's value type to exactly that shape —
      // writing a differently-shaped value (this one is a `Map`) through a
      // `.cast<String, dynamic>()` VIEW checks the write against the
      // underlying (non-dynamic) value type and throws. Copying into a
      // fresh dynamic-valued map first sidesteps that entirely.
      final owners = ownersOf(day.ownership);
      if (owners.length > 1) {
        final seriesMap = Map<String, dynamic>.from(
          (bundle['series'] as Map?) ?? const {},
        );
        seriesMap['coverage'] = {
          for (final e in day.ownership.entries)
            e.key.name: coverageToJson(e.value),
        };
        bundle['series'] = seriesMap;
      }

      // ONE ANSWER FOR STRAIN. The second half just recomputed it from the same
      // nocturnal-or-user resting HR the pure pipeline gated on, and its scalar
      // is what every surface reads. When that recompute abstains, stamp
      // `clinical.strain` absent alongside the null scalar: the two were
      // written by different code paths off different resting HRs, and a stored
      // bundle could hold "—" in one and a confident 5.99 in the other.
      if (scMap != null && scMap['strain'] == null) {
        final strainEnv = (bundle['clinical'] as Map?)?['strain'];
        if (strainEnv is Map) {
          strainEnv['value'] = '—';
          strainEnv['confidence'] = 0;
          // The note is stamped even when the envelope was ALREADY absent. It
          // used to be gated on `value != '—'`, so on every day where both
          // halves abstained — which is every day this matters on — the reason
          // never landed and the envelope kept the scorer's "strain needs a
          // TRIMP", naming a sibling metric instead of the missing input.
          strainEnv['note'] =
              blocks.wake['strain_absent'] ?? kUnknownAbsenceNote;
        }
      }
      // A session floor raised the scalar above the HR-only envelope: the
      // envelope carries the same number and says why.
      final strainEnv = (bundle['clinical'] as Map?)?['strain'];
      final scStrain = scMap?['strain'];
      if (strainEnv is Map &&
          scStrain is num &&
          strainEnv['value'] is num &&
          scStrain > (strainEnv['value'] as num)) {
        final hrStrain = (strainEnv['value'] as num).toDouble();
        strainEnv['value'] = scStrain;
        strainEnv['note'] = 'the day\'s headline strain, which a workout '
            'logged this day can raise (heart-rate strain '
            '${hrStrain.toStringAsFixed(1)})';
      }
      // `series.strain_curve` is drawn right under that headline on the same
      // 0-21 axis. Left as the HR-only build-up it ended below a floored
      // headline — a flat line at 0 under "0.6" — so it gets the same floor
      // from each session's end onward. Copied into a fresh dynamic-valued map
      // for the same reason as `coverage` above: the pipeline's series map
      // literal has a narrower inferred value type.
      final seriesNow = bundle['series'];
      final curveNow = seriesNow is Map ? seriesNow['strain_curve'] : null;
      if (scStrain is num && curveNow is List && curveNow.isNotEmpty) {
        final seriesMap = Map<String, dynamic>.from(seriesNow as Map);
        seriesMap['strain_curve'] = strainCurveFlooredAtSessions(
          curveNow,
          savedSessions,
          capSec: localNextMidnightSecForDayLabel(day.date) - 1,
        );
        bundle['series'] = seriesMap;
      }
      // Method, family and class on each envelope of a wearable's day
      // (inputs/canonical.dart). A band's day is untouched.
      tagEnvelopes(bundle['clinical'] as Map?, daySub.deviceFamily,
          rawNight: bundle['raw_night']);

      // DB writes + notification the pure compute deferred to us (DB-owning isolate).
      for (final w in blocks.sessionHrrWrites) {
        await LocalDb.setSessionHrr(w.$1, w.$2);
      }
      if (blocks.suggestionHeld == true) {
        await LocalDb.holdSuggestion(day.date, dataNowSec);
      }
      final activityStore = ActivityStore(await LocalDb.instance);
      final newSuggestions = [
        ...await activityStore.reconcile(ActivityKind.workout, blocks.suggestionsToPersist),
        ...await activityStore.reconcile(ActivityKind.nap, blocks.napSuggestions),
      ];
      // Only once its suggestion is stored: a failure above tries again.
      if (blocks.suggestionHeld == false) {
        try {
          await LocalDb.releaseSuggestion(day.date, dataNowSec);
        } catch (e) {
          // Looked at once more than needed; the prompts below still go out.
          _log('held suggestion not released for ${day.date}: $e');
        }
      }
      // Opt-in (#625): a clear, settled nap is logged without asking. Never
      // on an import pass, which has no user at the other end of "just now".
      // Inside its own try, like the prompts below: an optional convenience
      // must not mark the day partial.
      if (!forceFinalize) {
        try {
          // reload(): a headless isolate caches its instance (see
          // _hmmStagesOn), so a switch flipped in the app would go unseen.
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          final since = prefs.getInt(Prefs.napAutoLogSinceSec);
          _autoLoggedNaps += await activityStore.autoLogNaps(
            // 0 is the switch turned back off.
            sinceSec: (since ?? 0) > 0 ? since : null,
            dataEdgeSec: dataNowSec,
            settleSec: ana.napBridgeSec,
            current: blocks.napSuggestions,
          );
        } catch (e) {
          _log('nap auto-log failed for ${day.date}: $e');
        }
      }
      for (final suggestion in newSuggestions) {
        // The rows are already banked; a failed prompt must not mark the day partial.
        try {
          // A nap logged just above is no longer pending, so [mayNotifyNew]
          // already declines it. One that could not be logged yet still asks.
          if (forceFinalize || !await activityStore.mayNotifyNew(suggestion)) continue;
          final (title, what) = suggestion.isSecondSleep
              ? ('Did you sleep again?', 'second sleep')
              : suggestion.kind == ActivityKind.nap
                  ? ('Did you nap?', 'nap')
                  : ('Did you work out?', 'workout');
          await NotificationCenter.instance.emit(NotificationEvent(
            dedupeKey: '${day.date}:activity:${suggestion.id}',
            category: NotifCategory.reminders, priority: NotifPriority.normal,
            title: title,
            body: 'A possible $what is ready to review.',
            date: day.date, route: activitySuggestionRoute(suggestion.id, suggestion.kind.name),
          ), allowPermissionPrompt: false,
              // Again right before presenting: a night stored in the meantime
              // can remove the nap. A read that fails says nothing new, and
              // the prompt is not sent again, so it goes ahead.
              stillWanted: () async {
                try {
                  return await activityStore.mayNotifyNew(suggestion);
                } catch (_) {
                  return true;
                }
              });
        } catch (e) {
          _log('activity prompt failed for ${suggestion.id}: $e');
        }
      }

      await _persistWakeDayFeatures(dayId: day.date, wake: blocks.wake);
    } catch (e, st) {
      secondHalfOk = false;
      _secondHalfFailed[day.date] = e;
      _dropRetainedDay(day.date);
      _log('day-blocks (offloaded second half) failed for ${day.date} — '
          'persisting headline day (partial): $e');
      TelemetryService.instance.recordNonFatal(e, st, reason: 'day_blocks_failed');
    }

    // Finalize once the DATA EDGE has moved >48 h past the day's last record — we
    // have continuous drained data well beyond it, so no more flash can land for
    // this day. (Anchored on the last record ts, NOT the wall clock.) Imports
    // force-finalize: there is no stored raw to ever recompute them from, so
    // forceFinalize wins even for a partial (headline-only) result — there's
    // nothing left to retry regardless. Outside of that, never let a partial
    // result lock in as finalized purely by age, or its missing naps/
    // workouts/HRR/wear/curves would never get a chance to be filled in by a
    // later retry.
    // Nor while the archive replay may still add to the day.
    final ageFinalized = (day.endSec + _finalizationSec) < dataNowSec &&
        !await LocalDb.archiveRedriveUnfinished();
    // A result with NOTHING in it is never finalized — not even by
    // forceFinalize. Locking an all-absent row is what made the destructive
    // re-analyze permanent; leaving it unlocked means a later pass (or a
    // restored/backfilled substrate) can still fill the day in.
    final finalized = !producedNothing &&
        (forceFinalize ||
            (ageFinalized && secondHalfOk && !day.tonightPending));

    // A failed/timed-out second half yields a headline-only bundle, and
    // putDayResult replaces the row wholesale — so re-deriving an already
    // complete day (rescanRecent deliberately revisits finalized days) destroyed
    // its naps, sleep periods, workouts, HRR, wear and curves. Carry the
    // previous result's detail forward instead of blanking it. Same principle as
    // the producedNothing guard above and the skip-marker guard in
    // _markDaySkipped: never let a thinner result overwrite a richer one.
    var effectiveFinalized = finalized;
    var effectivePartial = !secondHalfOk;
    var importIncomplete = _importIncomplete;
    var importNoProfile = profile.sex == null;
    if (!secondHalfOk) {
      // A late failure can leave a partially applied planner snapshot.
      bundle.remove('strain_basis');
      final existing = await LocalDb.dayResult(day.date);
      final prev =
          existing == null ? null : _decodeBundle(existing['payload_json']);
      // The repair of a damaged import did not finish, so the same file must
      // be able to try again.
      if (prev?['import_incomplete'] == true) importIncomplete = true;
      if (prev?['import_no_profile'] == true) importNoProfile = true;
      if (existing != null && _isRealDayResult(existing)) {
        if (prev != null) {
          final sleepMoved = sleepWindowChanged(prev, bundle);
          final recovered =
              carryForwardDetail(prev, bundle, carrySleep: !sleepMoved);
          final prevVersion = (existing['algo_version'] as num?)?.toInt();
          final outcome = recoveryOutcome(
            recovered: recovered,
            sleepMoved: sleepMoved,
            prevPartial: (existing['partial'] as num?)?.toInt() == 1,
            prevVersion: prevVersion,
            prevFinalized: (existing['finalized'] as num?)?.toInt() == 1,
            finalizedByAge: finalized,
          );
          effectivePartial = outcome.partial;
          // The tonight hold applies here too: carrying a finalized row
          // forward would otherwise lock a day the hold kept open.
          effectiveFinalized =
              outcome.finalized && (forceFinalize || !day.tonightPending);
          _log('derive ${day.date}: second half failed — carried the previous '
              "result's detail blocks forward (v$prevVersion -> v$kAlgoVersion, "
              'partial=$effectivePartial)');
        }
      }
    }

    // OWED A STRAIN SCORE ([kQuietRepassKeyPrefix]). Marked conservatively
    // ([_quietRepassOwed]), BEFORE the row, so no interruption can leave an
    // unmarked, prunable day still waiting on a score. CLEARED ONLY ON PROOF
    // (after the row, below): a derive that completed BOTH halves — no
    // timeout, no carried-forward previous row — and is either no longer
    // blocked on the quiet level or provably never can be
    // ([_quietLevelUnreachable]). A second half that failed leaves `trimp_net`/
    // `quiet_hrr` unwritten even when the pipeline's strain came back, so it
    // proves nothing. While marked the day is never locked, by age or by a
    // carried-forward row. An import force-finalizes regardless: it has no
    // raw to re-score from, and is never marked.
    final quietKey = '$kQuietRepassKeyPrefix${day.date}';
    final quietSettled = !forceFinalize &&
        secondHalfOk &&
        (!quietBlocked(bundle) || await _quietLevelUnreachable(day.date, daySub.deviceFamily));
    var quietMarked = false;
    if (!forceFinalize) {
      if (!quietSettled &&
          (await LocalDb.computeFreshness(quietKey) != null ||
              await _quietRepassOwed(
                  day.date, bundle, daySub.deviceFamily))) {
        quietMarked = true;
      }
      if (quietMarked) {
        await LocalDb.putComputeFreshness(quietKey, '{}');
        effectiveFinalized = false;
      }
    }

    // RE-DERIVING KEEPS THE NIGHT'S OWN CLOCK. The pipeline freezes
    // `sleep_onset_sec`/`midsleep_sec` with the phone's zone NOW, so re-deriving
    // a night lived before a trip (re-analyze, a rescan, a version bump) would
    // overwrite the only record of the zone it was lived in, and the cross-day
    // rollup would read it on the new clock. Carry the stored row's shift.
    //
    // Two numbers off the stored row, extracted in SQLite: decoding the whole
    // previous bundle here cost a full payload read and curve expansion on
    // this isolate for every derived day, to learn nothing for anyone who has
    // not changed zone.
    final prevClock = await LocalDb.storedNightClock(day.date);
    if (prevClock != null) {
      final onsetMs = prevClock.onsetMs;
      final shift = recordedClockShiftSec(
        onsetSec: onsetMs == null ? null : (onsetMs / 1000).round(),
        onsetClockSec: prevClock.onsetClockSec,
      );
      final s = bundle['scalars'];
      if (shift != 0 && s is Map) {
        for (final k in const ['sleep_onset_sec', 'midsleep_sec']) {
          final v = shiftRecordedClockSec(s[k] as num?, shift);
          if (v != null) s[k] = v;
        }
      }
    }

    final scalars =
        (bundle['scalars'] as Map?)?.cast<String, dynamic>() ?? const {};
    double? sc(String k) => (scalars[k] as num?)?.toDouble();
    final ring = daySub.deviceFamily == kOuraFamily
        ? (await activeWearable())?.$1
        : null;
    final strapNight = ring != null &&
        await ouraStrapOwnsNight(ring, day.sleepJson['window']);
    await LocalDb.putDayResult(
      dayId: day.date,
      algoVersion: kAlgoVersion,
      // The data edge this row was derived against. The cross-day settled
      // test compares the row's wake with THIS edge, not a fresher one read
      // later: ingest keeps committing during a pass, and a newer edge would
      // call a night settled whose wake came from a truncated substrate.
      payloadJson: jsonEncode({
        ...bundle,
        'data_edge_sec': dataNowSec,
        // An import's snapshot of however much its file held: a later import
        // reaching further into the day may replace it
        // ([importReachesFurther]). Only deriveImportedDays force-finalizes.
        if (forceFinalize && suppliedSubstrate) 'import_snapshot': true,
        if (forceFinalize && suppliedSubstrate && importIncomplete)
          'import_incomplete': true,
        if (forceFinalize && suppliedSubstrate && importNoProfile)
          'import_no_profile': true,
      }),
      windowJson: jsonEncode(
        ((day.sleepJson['window'] as Map?) ?? const {}).cast<String, dynamic>(),
      ),
      finalized: effectiveFinalized,
      partial: effectivePartial,
      rhr: sc('rhr'),
      rmssd: sc('rmssd'),
      readiness: sc('readiness'),
      // export-provenance: this day's scalars came out of the 1 Hz substrate
      // the strap recorded. An importer's day is a DIFFERENT vendor's derived
      // score and must carry its own tag; a day whose provenance is genuinely
      // unknown stays NULL and is never retro-filled with this.
      source: 'band',
      // WHICH BAND'S UNITS these scalars are in (B5). Already null when the
      // day's substrate spans two straps or carries no stamp — the same
      // "unknown, never guessed" value the column is documented with.
      deviceFamily: daySub.deviceFamily,
      // M5: the day's contributor set. Null exactly like `deviceFamily`
      // above when there is nothing to attribute (the import path, which
      // never populates `deviceIds`).
      coverageDevices: daySub.deviceIds.isEmpty
          ? null
          : (daySub.deviceIds.toList()..sort()).join(','),
      // M5: the priority order actually used to resolve this day — CARRIED
      // from `_prepareTargetDay` (`day.priority`, empty-table fallback
      // already applied there), not reconstructed from the resolved spans (a
      // span list only names OWNERS, not the full ranked candidate list) and
      // not re-read here. Re-reading could stamp an order the user changed
      // while the day was computing, i.e. one no output of this day used.
      // Null only when no resolve ran at all (the import path).
      priorityHash:
          day.priority.isEmpty ? null : priorityKey(day.priority),
      // Per key: the method, method family and class (inputs/canonical.dart).
      // Its own table, so no band row this already wrote moves.
      seriesMethod: seriesMethodFor(daySub.deviceFamily,
          vendorNight: day.sleepSource == 'vendor_staged',
          strapNight: strapNight,
          provisionalReadiness: ((bundle['clinical'] as Map?)?[
                  'readiness_composite'] as Map?)?['provisional'] ==
              true,
          deviceHrvNight: deviceHrvNight(bundle),
          rawNight: bundle['raw_night']),
      // Absent tonight means gone: an earlier pass's device night RMSSD
      // must not outlive the readings that made it.
      clearIfAbsent: const {'ln_rmssd_dev'},
      series: {
        'rhr': sc('rhr'),
        'rmssd': sc('rmssd'),
        'sdnn': sc('sdnn'),
        'readiness': sc('readiness'),
        'readiness_z': sc('readiness_z'),
        'ln_rmssd': sc('ln_rmssd'),
        // Only when the device's readings produced it; a day without it
        // has any earlier row removed by putDayResult.
        'ln_rmssd_dev': ?sc('ln_rmssd_dev'),
        'resp_rate': sc('resp_rate'),
        'skin_temp_z': sc('skin_temp_z'),
        // RAW nightly ADC mean — the baseline series for skin_temp_z. Written
        // EVERY day (even during the bootstrap window where skin_temp_z is null)
        // so the baseline fills and z begins computing from ~day 4.
        'skin_temp_adc': sc('skin_temp_adc'),
        // The night's stable-core ENMO median, only for HMM-restaged nights
        // (null otherwise -> no series row, history fills from HMM nights).
        if (((bundle['sleep'] as Map?)?['stager_enmo_median'] as num?)?.toDouble() case final v?)
          if (v >= 0) 'enmo_median_night': v,
        'dip_pct': sc('dip_pct'),
        // Headline 0–21 strain (for trend/sparkline); raw TRIMP kept too.
        // Written even when NULL: an abstaining day must overwrite a value a
        // previous version's daytime-RHR strain left behind, not keep it.
        'strain': sc('strain'),
        'trimp': sc('trimp'),
        // This day's own quiet-waking level: the series LATER days' strain is
        // priced against (median of the trailing 28, strictly before). Never
        // written for an imported day — imports carry no 1 Hz wake series.
        'quiet_hrr': sc('quiet_hrr'),
        // Banister TRIMP earned ABOVE the quiet level, exercise unoffset — the
        // per-day load a CTL/ATL training-load read takes, where gross `trimp`
        // would count being awake as training.
        'trimp_net': sc('trimp_net'),
        // `strain_effort`, `spo2` and `odi_per_hour` used to be listed here.
        // Nothing in the tree ever produced them (12 rows, 0 values per key on
        // a real install), so they were three permanently-null series with a
        // card-less key in the coach's contract. A metric this app does not
        // produce has no entry and no key — the same rule metric_detail.dart
        // states and the UI already followed.
        // New metrics → trends (day/week/month/3M).
        'stress': sc('stress'),
        'calories': sc('calories'),
        // Steps = REAL pedometer counts only (band 100 Hz / phone / NOOP
        // import, all via `live_coverage`). Absent — written as a NULL row, so
        // a previously fabricated value is overwritten rather than left
        // standing — on any day nothing gait-capable measured.
        'steps': sc('steps'),
        // Movement minutes: activity VOLUME, not locomotion. Steps are NOT
        // derived from this and never will be again (see the v55/v56 note).
        'active_min': sc('active_min'),
        // This day's high quantile of the calibration-invariant dynamic accel
        // amplitude. Not a user-facing metric: it is the per-day summary the
        // NEXT day's derive pools to anchor its personal ambulatory floor, so
        // the threshold never depends on a single day (see _BaselineHistoryCache).
        'dyn_p90': sc('dyn_p90'),
        'calories_total': sc('calories_total'),
        // Daytime nap minutes (principled van Hees + HR-dip) → trend + Sleep Coach.
        'nap_min': sc('nap_min'),
        // Sleep-stage minutes + HRV freq/stability trends.
        'rem_min': sc('rem_min'),
        'deep_min': sc('deep_min'),
        'light_min': sc('light_min'),
        'tst_min': sc('tst_min'),
        'lf_hf': sc('lf_hf'),
        'hrv_cv': sc('hrv_cv'),
        'efficiency': sc('efficiency'),
        'worn_min': sc('worn_min'),
        // v25: 24/7 irregular-rhythm screen flag, breathing-rate variability,
        // and mean heart-rate recovery across the day's detected bouts.
        'irregular_rhythm_flag': sc('irregular_rhythm_flag'),
        'brv_cv': sc('brv_cv'),
        'hrr_bpm': sc('hrr_bpm'),
        // Recovery time constant (s) from the same tail `hrr_bpm` comes off.
        // Alongside it, never instead of it — the fit gate abstains often.
        'hrr_tau_s': sc('hrr_tau_s'),
        // Deceleration capacity (ms), personal trend only — no reference range,
        // no colour, no threshold, ever.
        'prsa_dc': sc('prsa_dc'),
        // How much of the sleep window the temp channel actually covered.
        'skin_temp_coverage_frac': sc('skin_temp_coverage_frac'),
        // Sleep shape: hours nobody watched, sustained awakenings (a floor),
        // longest unbroken stretch, and forced-window sleep-onset latency.
        'unobserved_min': sc('unobserved_min'),
        'awakenings': sc('awakenings'),
        'longest_sleep_min': sc('longest_sleep_min'),
        'sol_min': sc('sol_min'),
        // SLP-09 / L10 — where on the clock the night sat, tz-corrected and
        // UNWRAPPED (signed seconds either side of 04:00 local; see
        // onehz_pipeline's sleepClockOffsetSec). Written so a schedule-shift
        // segmentation has a series to run on in six months. FORWARD-ONLY:
        // mid-sleep was never persisted, the 1 Hz substrate it comes from is
        // gone at `rawRetentionDays`, and days lock ~48 h after wake — so every
        // night before this shipped has no value and cannot be given one.
        'midsleep_sec': sc('midsleep_sec'),
        'sleep_onset_sec': sc('sleep_onset_sec'),
        // TS-03 — this day's observed HR ceiling (bpm), or NULL on the ordinary
        // day that held none. The app-wide "highest we've seen" is the max of
        // this series; the date/session behind it lives in that day's bundle.
        'hr_ceiling_bpm': sc('hr_ceiling_bpm'),
      },
    );
    if (effectiveFinalized || effectivePartial) _dropRetainedDay(day.date);
    if (!debugCheckpoints.disabled && !suppliedSubstrate) {
      try {
        final db = await LocalDb.instance;
        if (effectiveFinalized || effectivePartial) {
          await db.delete('day_checkpoint', where: 'day_id = ?', whereArgs: [day.date]);
        } else if (checkpointEnabled && workerResult.$6 != null &&
            _canRetainSubstrate && nightEpoch == _retentionEpoch &&
            LocalDb.storeGeneration == checkpointPlan.generation) {
          final checkpoint = workerResult.$6!;
          await db.transaction((txn) async {
            if (LocalDb.storeGeneration != checkpointPlan.generation ||
                await LocalDb.storeIdentity(executor: txn) != checkpointPlan.storeId) {
              return;
            }
            await txn.insert('day_checkpoint', {
              'day_id': day.date, 'algo_version': kAlgoVersion,
              'fmt': nightCheckpointFormat, 'ctx_sig': checkpointContext,
              'cp_rec_ts': checkpointBoundary, 'rev_vec': checkpointVector,
              'state': checkpoint, 'night_ref': null,
              'computed_at': DateTime.now().millisecondsSinceEpoch,
            }, conflictAlgorithm: ConflictAlgorithm.replace);
            await txn.rawDelete('DELETE FROM day_checkpoint WHERE day_id NOT IN '
              '(SELECT day_id FROM day_checkpoint GROUP BY day_id '
              'ORDER BY day_id DESC LIMIT 3) OR algo_version != ?', [kAlgoVersion]);
          });
          debugCheckpoints.writes++;
        }
      } catch (_) {
        // Disposable scratch is never required to commit a day result.
      }
    }
    // AFTER the row: retired only once the row that proves it is durable.
    if (quietSettled) await LocalDb.deleteComputeFreshness(quietKey);
    // NOTE: the sweep's `history` snapshot is deliberately NOT updated here.
    // See _BaselineHistoryCache — mutating the shared snapshot mid-sweep is the
    // duplicate-day pollution bug, and each day already derives its own
    // date-bounded window from the frozen snapshot.
    _log(
      'derived ${day.date} v$kAlgoVersion '
      '(sleep=${day.sleepOffsetSec > day.sleepOnsetSec}, final=$effectiveFinalized)',
    );
    await _maybeFreezeHeadlineReadiness(day, dataNowSec, sc('readiness'));
    // Learn the step-counter calibration from finalized days only (a partial
    // day has the phone running ahead of the last offload), and only from
    // phone-only days: on a mixed day the phone spans are what is left after
    // band spans claimed their windows, not an independent reference.
    if (finalized && counterWearing != 0 && !liveSteps.mixed) {
      await updateStepCalibration(
        day.date,
        daySub,
        counterWearing,
        phoneSpans: [
          for (final s in liveSteps.spans)
            if (!s.fromBand) s,
        ],
      );
    }
    // A held day is not settled either: it must derive again next pass to
    // read tonight's window, so it may not be recorded as unchanged.
    return secondHalfOk && !day.tonightPending;
  }

  /// Bank one day's (phone steps, counter ticks) pair for the (family,
  /// wearing) profile and refit it over the banked days. Never throws into
  /// the derive.
  @visibleForTesting
  Future<void> updateStepCalibration(
    String date,
    Substrate daySub,
    int wearing, {
    required List<CoverageSpan> phoneSpans,
  }) async {
    try {
      final family = daySub.deviceFamily;
      if (family == null) return;
      // Pair the two sensors over the same windows only. A whole-day ratio
      // reads a phone left on a desk, or the band off charging, as counter
      // error.
      final ticks = counterTicksPerWindow(
        daySub,
        [for (final s in phoneSpans) (s.startTs, s.endTs)],
        cumulativeCounterModulus:
            ana.calibrationFor(_stepCounterModulus, family),
      );
      // No counter on this family (gen4): nothing to learn, nothing to bank.
      if (ticks == null) return;
      var reference = 0;
      var counted = 0;
      for (var i = 0; i < ticks.length; i++) {
        final t = ticks[i];
        if (t == null) continue;
        reference += phoneSpans[i].steps;
        counted += t;
      }
      // Only bank a day the fit would admit. The refit reads the last 30
      // rows, so banking no-phone days would push the learned days out of
      // that window and reset the factor on exactly the days it is used.
      if (!stepCalibrationDayAdmissible(StepCalibrationDay(
        referenceSteps: reference,
        counterTicks: counted,
      ))) {
        return;
      }
      // Concurrent day workers each bank then refit; unserialized, a slower
      // refit over fewer rows can land last and replace a newer profile.
      await _stepCalibrationLock.run(() async {
        await LocalDb.putStepCalibrationDay(
          day: date,
          deviceFamily: family,
          wearing: wearing,
          referenceSteps: reference,
          counterTicks: counted,
        );
        final rows = await LocalDb.stepCalibrationDays(family, wearing);
        final profile = estimateStepCalibration(
          family,
          wearing,
          [
            for (final r in rows)
              StepCalibrationDay(
                referenceSteps: (r['reference_steps'] as num?)?.toInt() ?? 0,
                counterTicks: (r['counter_ticks'] as num?)?.toInt() ?? 0,
              ),
          ],
        );
        await LocalDb.putStepCalibrationProfile(profile);
      });
    } catch (e) {
      _log('step calibration update failed for $date: $e');
    }
  }

  /// Pin today's morning readiness headline once its overnight is genuinely
  /// COMPLETE, so the Today hero + recovery story stop drifting through the day
  /// (#128). Only the headline is pinned — this row's `day_result`, the
  /// baselines, trends and finalisation all keep updating on later re-derives.
  Future<void> _maybeFreezeHeadlineReadiness(
    PreparedDerivationDay day,
    int dataNowSec,
    double? readiness,
  ) async {
    // Only today's headline is pinned. Historical/backfill + imported days never
    // reach the Today hero, and imports are immutable snapshots anyway.
    if (day.date != todayLabel()) return;
    final hasSleep = day.sleepOffsetSec > day.sleepOnsetSec;
    if (!hasSleep) return;
    final overnightComplete = overnightSettled(
      sleepOffsetSec: day.sleepOffsetSec,
      dataEdgeSec: dataNowSec,
    );
    final current = await LocalDb.frozenHeadline();
    final next = nextFrozenHeadline(
      today: day.date,
      overnightComplete: overnightComplete,
      liveReadiness: readiness?.round(),
      current: current,
      wakeSec: day.sleepOffsetSec,
      onsetSec: day.sleepOnsetSec,
    );
    if (next == null) return;
    // Already pinned to this exact value → skip the redundant write.
    if (current != null &&
        current.day == next.day &&
        current.value == next.value &&
        current.wakeSec == next.wakeSec) {
      return;
    }
    await LocalDb.setFrozenHeadline(next.day, next.value, wakeSec: next.wakeSec);
    _log('froze headline readiness ${next.value} for ${next.day}');
  }

  /// Skip reasons that describe a TRANSIENT failure of this particular pass
  /// rather than a permanently pathological day. These must never finalize:
  /// finalizing locks the day out of every future pass at this algo version.
  static const Set<String> _transientSkipReasons = {'timeout', 'error'};

  /// edge#305 — whether THIS derive's night-physiology substrate has
  /// regressed to nothing even though [producedNothing] (in
  /// `_derivePreparedDay`) is false: plenty of daytime HR survives, but
  /// [sleepSubEmpty] (the night's own RR/HR substrate) is gone and every
  /// night-physiology scalar ([nightScalarsNull]) came back null. Deliberately
  /// NOT gated on this pass finding a sleep window: v83 required
  /// `hasSleepWindow` and missed the exact counterexample #305 named — a
  /// re-stage whose RR/HR substrate aged out can come back `NO_SLEEP_DETECTED`
  /// too, not just a truncated-but-present window, and that shape is just as
  /// much a regression against an existing real result. A genuinely-honest
  /// "this day never had sleep" case is still safe: it never had an existing
  /// result with real night scalars, so the caller's existing-result check is
  /// what actually distinguishes the two, not this shape test. Pure so the
  /// shape is unit-testable without the full pipeline; the caller still has to
  /// confirm an EXISTING result actually had real night scalars before
  /// declining to write over it.
  ///
  /// [sleepRejected] (the user said "not sleep") is never a regression: the
  /// null night is what they asked for, and the existing row is the very
  /// night they rejected.
  ///
  /// [userSetWindow] (a 'manual' or 'confirmed' override) is not one either:
  /// that window is staged from the override itself, so an empty night
  /// substrate means too little of it was recorded, and the existing row is
  /// usually the auto night being corrected — declining kept that night on
  /// screen and re-declined every later pass. Whether the prune cut the
  /// user's window is the prune check's job, on the override's own onset.
  static bool nightSubstrateRegressed({
    bool sleepRejected = false,
    bool userSetWindow = false,
    required bool sleepSubEmpty,
    required bool nightScalarsNull,
  }) =>
      !sleepRejected && !userSetWindow && sleepSubEmpty && nightScalarsNull;

  /// Whether [dayId]'s stored night came from a sleep window the user has since
  /// removed ("Back to automatic"). An automatic pass that then finds no sleep
  /// is the answer they asked for, not substrate lost from under the night.
  static Future<bool> _userWindowCleared(String dayId) async {
    final stored =
        _decodeBundle((await LocalDb.dayResult(dayId))?['payload_json']);
    final source = stored?['sleep_source'];
    return (source == 'manual' || source == 'confirmed') &&
        await LocalDb.getSleepOverride(dayId) == null;
  }

  /// Whether [row] is a REAL derived day result worth protecting — i.e. not a
  /// skip marker and not an all-absent shell.
  static bool _isRealDayResult(Map<String, dynamic>? row) {
    if (row == null) return false;
    if ((row['skipped'] as num?)?.toInt() == 1) return false;
    final payload = _decodeBundle(row['payload_json']);
    if (payload == null) return false;
    if (payload['skipped'] == true) return false;
    final scalars = payload['scalars'];
    if (scalars is Map && scalars.values.any((v) => v != null)) return true;
    return row['rhr'] != null || row['rmssd'] != null || row['readiness'] != null;
  }

  /// Fill [next]'s missing detail from [prev] when the second-half compute
  /// failed, so a headline-only pass never blanks a day that already had naps,
  /// workouts, HRR, wear and curves. Returns true if anything was carried over.
  ///
  /// Keyed on ABSENCE, not on null: isolate 1 writes its headline scalars
  /// explicitly and a null there is a real "we could not measure this today"
  /// that must survive. Only keys the failed second half never got to add are
  /// restored — a freshly computed value always wins.
  ///
  /// [carrySleep] false withholds the blocks the second half derives from the
  /// main sleep window ([kSleepOwnedDetailKeys], plus `nap_min`). When the
  /// night was retimed or rejected since [prev] was written, those blocks
  /// describe the OLD night: carried onto the new window they listed a rejected
  /// stretch as a sleep period, and put the old period times beside the new
  /// hypnogram.
  @visibleForTesting
  static bool carryForwardDetail(
    Map<String, dynamic> prev,
    Map<String, dynamic> next, {
    bool carrySleep = true,
  }) {
    var carried = false;
    var wearCarried = false;
    for (final e in prev.entries) {
      if (e.key == 'scalars' || e.key == 'series') continue;
      // Row metadata, not detail: the persist stamps the fresh edge, and the
      // wear edge is stamped below only when wear itself came across. The
      // import marker is stamped by the persist only for a real import, so a
      // live re-derive never inherits it.
      if (e.key == 'data_edge_sec' ||
          e.key == 'wear_edge_sec' ||
          e.key == 'import_snapshot' ||
          e.key == 'import_incomplete' ||
          // Planner rates and balance must come from the same pass as strain.
          e.key == 'strain_basis' ||
          e.key == 'import_no_profile' ||
          // Written beside `max_hr_used`, which is always fresh: absent there
          // says that one is the age estimate.
          e.key == 'max_hr_source') {
        continue;
      }
      if (!carrySleep && kSleepOwnedDetailKeys.contains(e.key)) continue;
      if (next.containsKey(e.key) || e.value == null) continue;
      next[e.key] = e.value;
      carried = true;
      if (e.key == 'wear') wearCarried = true;
    }
    // `scalars` and `series` are flat maps the second half patches INTO rather
    // than owning, so they merge per key instead of wholesale.
    for (final sub in const ['scalars', 'series']) {
      final p = prev[sub];
      if (p is! Map) continue;
      final n = next[sub];
      if (n is! Map) {
        next[sub] = Map<String, dynamic>.from(p.cast<String, dynamic>());
        carried = true;
        continue;
      }
      // Both maps come out of the pipeline as map LITERALS, so their inferred
      // value types are narrow — `series` holds curves, `scalars` doubles —
      // and what [prev] carries was read back from JSON: a curve is a
      // `List<dynamic>`, a whole-number scalar an `int`. Writing either into
      // the typed map threw, and the whole re-derive failed instead of
      // recovering. Merge into a plain dynamic-valued copy instead, the same
      // reason the coverage block copies `series`. (The only caller re-reads
      // `next['scalars']` after this, so replacing the map is safe — and it is
      // only replaced when something was actually carried into it.)
      Map<String, dynamic>? merged;
      for (final e in p.entries) {
        if (!carrySleep && sub == 'scalars' && e.key == 'nap_min') continue;
        // PE-1's device night RMSSD is a FIRST-half scalar whose absence
        // means the readings failed the gate tonight: carrying the previous
        // value back in would bank a refused night into the baseline.
        if (sub == 'scalars' && e.key == 'ln_rmssd_dev') continue;
        if (n.containsKey(e.key) || e.value == null) continue;
        (merged ??= Map<String, dynamic>.from(n))[e.key] = e.value;
        carried = true;
      }
      if (merged != null) next[sub] = merged;
    }
    // #450. A carried wear block was computed against the PREVIOUS row's
    // edge, not this one's, and a second half that keeps failing would
    // otherwise pass that morning off as the current day. Stamped only when
    // WEAR was carried: a second half can fail after writing fresh wear (a
    // later step throws) while other detail is carried, and fresh wear must
    // not be labelled old. A chain of failures keeps the oldest edge: that is
    // when wear was last actually computed.
    if (wearCarried) {
      final edge = prev['wear_edge_sec'] ?? prev['data_edge_sec'];
      if (edge is num) next['wear_edge_sec'] = edge.toInt();
    }
    return carried;
  }

  /// Second-half bundle keys computed against the main sleep window. Only the
  /// offloaded second half writes them, so a failed pass has none of its own.
  @visibleForTesting
  static const kSleepOwnedDetailKeys = {
    'sleep_periods',
    'sleep_charging',
    'naps',
    'restlessness',
    'restlessness_map',
    'wrist_orientation',
    'advanced_sleep',
    'daytime_hrv',
    'daytime_beats',
  };

  /// Whether the main sleep window in [next] (isolate 1's, always present)
  /// differs from the one [prev] was derived against — a retimed night, a
  /// rejected one, or a cleared override. Both absent is no change.
  @visibleForTesting
  static bool sleepWindowChanged(
    Map<String, dynamic> prev,
    Map<String, dynamic> next,
  ) {
    (Object?, Object?) edges(Map<String, dynamic> b) {
      final v = ((b['sleep'] as Map?)?['window'] as Map?)?['value'];
      // An absent envelope stores '—', not a window object.
      if (v is! Map) return (null, null);
      return (v['onset_ms'], v['offset_ms']);
    }

    return edges(prev) != edges(next);
  }

  /// A night staged off a paired device's records (its hypnogram, or our
  /// window over its HR), not off the primary band's own rows. Not
  /// 'auto_fallback' by itself: the band's own HR-led night carries it too.
  static bool _deviceStaged(SleepSessionCandidate c) =>
      c.sleepSource == 'vendor_staged' || c.deviceNight;

  /// Whether the banked [prev] stays over the fresh [next]: [isRicherSleep],
  /// except that the ring's own night outranks ours even when ours ran longer
  /// — but only the SAME night. A ring night whose edges do not agree with the
  /// banked window (a partly-synced one) never replaces it.
  @visibleForTesting
  static bool keepsBankedNight(
    SleepSessionCandidate prev,
    SleepSessionCandidate next,
  ) {
    // One device's night staged off its raw seconds, against its own hypnogram:
    // ours either way round, whichever is longer.
    if (prev.deviceId != null && prev.deviceId == next.deviceId) {
      final had = prev.flags.contains(kRawNightFlag);
      if (had != next.flags.contains(kRawNightFlag)) return had;
    }
    final vendorWins = next.sleepSource == 'vendor_staged' &&
        prev.sleepSource != 'vendor_staged' &&
        vendorEdgesAgree(next.sleepOnsetSec, next.sleepOffsetSec,
            prev.sleepOnsetSec, prev.sleepOffsetSec);
    return !vendorWins && isRicherSleep(prev, next);
  }

  /// The night's measured total sleep, seconds. Null when this candidate has no
  /// night in it at all.
  static num? _tstSec(SleepSessionCandidate c) =>
      c.sleepJson['tst_sec'] as num?;

  /// Whether the already-banked [prev] night is RICHER than the freshly staged
  /// [next] one, measured by total sleep time (#242).
  ///
  /// TST, not confidence and not the window: it is the quantity the user sees
  /// change, and the failure mode this guards is a re-stage over a pruned
  /// substrate seeing less of the same night. A night that grows is a night the
  /// band handed over more of, and it wins.
  ///
  /// A candidate with no night at all is never richer than one that has one, and
  /// EQUAL is not richer — a pass that reproduces the same night writes, so an
  /// otherwise-identical candidate still refreshes.
  ///
  /// An [SleepSessionCandidate.openEnded] guess never outranks a night that
  /// ends at or after it: that pass saw more of the record, not less. Without
  /// this a sync in the middle of the night banked a quiet evening, and the
  /// shorter real sleep after it could never replace it.
  ///
  /// One bounded exception: a candidate whose end the band corroborated
  /// (`band_offset_trim_sec` set), with the same onset (±60 s), whose UNTRIMMED
  /// end covers the banked end, and whose TST loss does not exceed what was
  /// removed from the banked window (+60 s), replaces the banked night — that is
  /// a corrected wake time, not less substrate.
  @visibleForTesting
  static bool isRicherSleep(
    SleepSessionCandidate prev,
    SleepSessionCandidate next,
  ) {
    final p = _tstSec(prev);
    if (p == null) return false;
    final n = _tstSec(next);
    if (n == null) return true;
    if (prev.openEnded && next.sleepOffsetSec >= prev.sleepOffsetSec) {
      return false;
    }
    int? trimOf(SleepSessionCandidate c) =>
        (c.sleepJson['band_offset_trim_sec'] as num?)?.toInt();
    final sameOnset = (next.sleepOnsetSec - prev.sleepOnsetSec).abs() <= 60;
    final nextTrim = trimOf(next);
    // A band END correction is not "less substrate" — but only for the part of
    // the banked night that lies inside the tail the band corroborated as
    // awake: the banked end must fall WITHIN (next end, next untrimmed end],
    // and the TST lost may not exceed what was removed from the banked window.
    // "Within", not "equal to", because the morning record GROWS: an early
    // pass banks a night whose awake tail is still < 10 min; a later pass trims.
    if (sameOnset &&
        nextTrim != null &&
        next.sleepOffsetSec < prev.sleepOffsetSec &&
        prev.sleepOffsetSec <= next.sleepOffsetSec + nextTrim + 60 &&
        p - n <= (prev.sleepOffsetSec - next.sleepOffsetSec) + 60) {
      return false;
    }
    // NO mirror rule (deliberately — review round 3): the trim is a
    // deterministic function of the stored rows, and rows are only added or
    // replaced by the same record, so a later pass with no trim means the band
    // now shows SLEEP later (e.g. a backfilled gap) — new evidence, which must
    // be allowed to win through the ordinary comparison.
    return p > n;
  }

  /// How a day should be filed after its second half failed and the previous
  /// result's detail was carried forward.
  ///
  /// The version check is the subtle part. `LocalDb.dayResult` returns the
  /// HIGHEST algo_version stored for the day, so immediately after a bump the
  /// row it hands back belongs to the previous version. Carrying that detail
  /// forward still beats blanking the day — but it must not be filed as a
  /// finished CURRENT-version result, because the reason a bump exists is that
  /// those blocks are computed differently now. A cross-version carry therefore
  /// stays partial and unfinalized, so a later pass recomputes it for real
  /// instead of locking last version's curves in under this version's number.
  ///
  /// [sleepMoved]: the night changed since [prevPartial]'s row, so its sleep
  /// blocks were withheld and the new night has none yet. That row is thinner
  /// than the one it replaces and must stay open for a pass that completes.
  @visibleForTesting
  static ({bool partial, bool finalized}) recoveryOutcome({
    required bool recovered,
    required bool prevPartial,
    required int? prevVersion,
    required bool prevFinalized,
    required bool finalizedByAge,
    bool sleepMoved = false,
  }) {
    final sameVersion = prevVersion == kAlgoVersion;
    if (!recovered || prevPartial || !sameVersion || sleepMoved) {
      // Stays partial, but keep whatever the caller had already decided about
      // finalizing: an IMPORT force-finalizes even a partial day, because there
      // is no stored raw to ever recompute it from.
      return (partial: true, finalized: finalizedByAge);
    }
    // As complete as it was before this pass, so it keeps what it had earned.
    return (partial: false, finalized: finalizedByAge || prevFinalized);
  }

  /// Test seam for [_markDaySkipped] — the "a skip marker must never destroy a
  /// real result" guarantee is the whole point of the method, so it is pinned
  /// directly rather than through a full derive pass.
  @visibleForTesting
  Future<void> debugMarkDaySkipped(
    String dayId,
    int dayEndSec,
    int dataNowSec, {
    required String reason,
    String? detail,
  }) =>
      _markDaySkipped(dayId, dayEndSec, dataNowSec,
          reason: reason, detail: detail);

  /// Persist a minimal skip marker so a pathological day isn't retried forever.
  ///
  /// A SKIP MARKER MUST NEVER OVERWRITE A REAL RESULT. `putDayResult` is
  /// ConflictAlgorithm.replace on both `day_result` AND `metric_series`, so this
  /// used to blank a good day's every scalar on a single [_perDayTimeout]
  /// overrun — and, once the day sat >48 h behind the data edge, wrote the
  /// blank FINALIZED, making it permanent (raw is pruned at `rawRetentionDays`,
  /// so there is nothing left to re-derive from). It hit TODAY too: a good
  /// 08:00 result replaced by a skip marker after one transient 09:00 timeout
  /// on a loaded phone. `rescanRecent` explicitly refuses to do this for
  /// exactly this reason; `run()` did it anyway. Now: write the marker only
  /// when there is no good row to lose, and never lock a transient failure.
  Future<void> _markDaySkipped(
    String dayId,
    int dayEndSec,
    int dataNowSec, {
    required String reason,
    String? detail,
  }) async {
    try {
      final existing = await LocalDb.dayResult(dayId);
      if (_isRealDayResult(existing)) {
        _log('derive $dayId $reason — existing result kept (not overwritten '
            'with a skip marker)');
        return;
      }
      await LocalDb.putDayResult(
        dayId: dayId,
        algoVersion: kAlgoVersion,
        // `detail` is the exception text: a bare "error" hid the cause of #912.
        payloadJson: jsonEncode({
          'skipped': true,
          'reason': reason,
          'detail': ?detail,
        }),
        windowJson: '{}',
        // Structural failures (a day that can never be prepared / blows the
        // prepare budget) still finalize once aged out, so they aren't retried
        // forever. A timeout or a one-off error does not — that day gets
        // another chance while it still has raw.
        finalized: !_transientSkipReasons.contains(reason) &&
            (dayEndSec + _finalizationSec) < dataNowSec &&
            !await LocalDb.archiveRedriveUnfinished(),
        skipped: true,
      );
    } catch (_) {
      /* best-effort */
    }
  }

  /// The family [key]'s baseline is split by for a day of [deviceFamily]:
  /// its method family, except a wearable's skin temperature, which is that
  /// device family's own nights (see [_BaselineHistoryCache.load]).
  static String? _baselineFamily(String key, String? deviceFamily) =>
      (key == 'skin_temp_adc' && isWearableFamily(deviceFamily)) ||
              (kDeviceSeriesFamilyKeys.contains(key) &&
                  kDeviceRmssdFamilies.contains(deviceFamily))
          ? deviceFamily
          : methodFamily(deviceFamily);

  /// Attach trailing personal history (from metric_series) for the readiness
  /// pass — the trailing window of days STRICTLY BEFORE the day being derived.
  ///
  /// The self-exclusion (`date < input.date`) is load-bearing, not cosmetic: see
  /// [_BaselineHistoryCache.valuesBefore]. Every one of these series is a
  /// BASELINE the day's own value is scored against, so the day's own row (which
  /// a previous derive of the same day already persisted) must not be in it.
  Map<String, dynamic> _attachHistory(
    DayBundleInput input,
    _BaselineHistoryCache history,
  ) {
    final m = input.toJson();
    final date = input.date;
    // Per method family (see [_BaselineHistoryCache._families]).
    final fam = methodFamily(input.deviceFamily);
    List<double> before(String key) => history.valuesBefore(key, date,
        family: _baselineFamily(key, input.deviceFamily));
    m['ln_rmssd_history'] = before('ln_rmssd');
    m['ln_rmssd_dates'] = history.datesBefore('ln_rmssd', date,
        family: _baselineFamily('ln_rmssd', input.deviceFamily));
    m['rhr_history'] = before('rhr');
    m['resp_history'] = before('resp_rate');
    // Robust nocturnal RMSSD history (the `rmssd` series) — feeds the EWMA hrv
    // baseline so its center matches today's headline RMSSD (same metric).
    m['rmssd_history'] = before('rmssd');
    // BASELINE for skin_temp_z is the RAW nightly ADC-mean series (`skin_temp_adc`),
    // NOT the z-score series. Feeding z-scores back as the baseline was a unit
    // mismatch that left z permanently null. The raw mean is stored every day so
    // this series fills and z starts computing once ≥3 days exist.
    m['skin_temp_adc_history'] = before('skin_temp_adc');
    // Per-night stable-core ENMO medians (written only for HMM-staged nights).
    m['enmo_history'] = before('enmo_median_night');
    // TS-03/TS-04 — the observed ceiling this day's ZONES are banded on. A max,
    // not a window (see [maxBefore]), and strictly before today so a day is
    // never banded on a ceiling its own session set.
    m['observed_hr_ceiling_bpm'] =
        history.maxBefore('hr_ceiling_bpm', date, family: fam);
    // The quiet-waking levels strain is priced against — the SAME window the
    // second half's recompute gets (`_DayBlocksInput.quietHrrHistory`), so the
    // two cannot score the day on different levels.
    m['quiet_hrr_history'] = before('quiet_hrr');
    m['readiness_z_history'] = before('readiness_z');
    m['device_ln_rmssd_history'] = before('ln_rmssd_dev');
    return m;
  }

  // ── cross-day rollup ─────────────────────────────────────────────────────────

  static const Duration _crossDayTimeout = Duration(seconds: 30);
  static const int _crossDayWindow = 90;

  /// Whether a persisted `crossday_input` artifact may be reused AS-IS today.
  ///
  /// Pure, so it is unit-testable without a database.
  ///
  /// The artifact stamps `is_today: true` on the row that was today WHEN IT WAS
  /// BUILT. That is a fact about a day stored as a bare boolean, in a DURABLE
  /// row, so a cached artifact served on a later day hands `_todayNum` a record
  /// that still claims to be today — and yesterday's strain and nap minutes land
  /// inside tonight's `need_sec`. That is the exact imputation the stamp exists
  /// to prevent (§3.3), arriving through the cache instead of through `_lastNum`.
  ///
  /// An artifact with no `built_for_day` (written before this field existed)
  /// cannot be SHOWN to be fresh, so it is rebuilt rather than assumed fresh.
  static bool crossDayArtifactUsableToday(Object? decoded, String today) {
    if (decoded is! Map) return false;
    if (decoded['days'] is! List) return false;
    // The artifact stamps `algo_version` and this gate used to ignore it, so a
    // version bump that CHANGES THE ROW SHAPE (a new per-day field, e.g.
    // `hourly_hr`) was served from the pre-bump artifact for the rest of the
    // day — the new cross-day family silently saw nothing on the very pass the
    // bump existed to trigger. A shape the current code did not write is not
    // reusable, whatever day it was built for.
    if ((decoded['algo_version'] as num?)?.toInt() != kAlgoVersion) return false;
    final builtFor = decoded['built_for_day'];
    return builtFor is String && builtFor.isNotEmpty && builtFor == today;
  }

  Future<_CrossDayOutcome> _runCrossDay(Profile profile) async {
    // Read first: a "delete everything" during the build must not get its
    // rollup written back into the emptied database.
    final resetGen = ResetGate.generation;
    if (ResetGate.active) return _CrossDayOutcome.deferred;
    try {
      final reviewRevision = await LocalDb.activityReviewRevision();
      // The zone the inputs are read in, taken BEFORE they are read: a change
      // during the build must not stamp old-zone shifts with the new zone.
      final zone = crossDayZoneStamp();
      // Built once here and used as returned. Reading the artifact back just
      // after writing it cost a main-isolate jsonDecode of 90 days of curves.
      // ponytail: still reads 90 full payloads per pass; key records by
      // computed_at and refetch only changed days if this shows up again.
      final days = await _refreshCrossDayInputArtifact();
      if (days.length < 3) {
        _log('crossday: only ${days.length} usable day(s) — skip');
        return _CrossDayOutcome.done;
      }
      final profileMap = profile.toMap();
      // Her own logged cycle starts. Read on the DB-owning isolate (sqflite),
      // passed in as plain strings so the bundle stays pure. Only `start`
      // markers — the other kinds are not what a cycle is counted from.
      final cycleStarts = <String>[
        for (final r in await LocalDb.cycleLogs())
          if (r['kind'] == 'start' && r['date'] is String) r['date'] as String,
      ];
      // TS-11's grouping key. Read here (sqflite is main-isolate only) and
      // handed in as plain strings so the bundle stays pure.
      final sessionTypes = await _sessionTypesByDate(days);
      // Encode INSIDE the isolate too — a real ~3.5-4.7s main-isolate hang was
      // caught in production (Crashlytics jank_watchdog, correlated with a
      // heavy derive pass) coming from jsonEncode-ing this bundle back on the
      // main isolate after Isolate.run returned it. Returning the already-
      // encoded string avoids both the main-isolate encode cost AND transfers
      // a flat string across the isolate boundary instead of a large nested Map.
      // Stamped so the READER can fail closed. Without these the bundle was
      // indistinguishable from a current one: after a version bump — or on any
      // path that leaves the stored artifact untouched (the `< 3 days` return
      // above, or the catch below) — VO₂max, fitness age, sleep need, strain
      // target, glass-box readiness and the illness flags all kept serving the
      // PREVIOUS version's answers with nothing on screen to say so. Same
      // defect as `crossDayArtifactUsableToday` guards on the INPUT artifact,
      // one layer up on the output.
      final builtForDay = LocalDb.localDayLabelNow();
      final builtAtEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final (bundleJson, dropped, needMin) = await _runIsolateCancellable(
        () {
          final bundle =
              buildCrossDayBundle(
                  days,
                  profileMap,
                  cycleStartDates: cycleStarts,
                  sessionTypesByDate: sessionTypes,
                  methodFamilies: kMethodFamily,
                  asOfDay: builtForDay,
                )
                ..['algo_version'] = kAlgoVersion
                ..['built_for_day'] = builtForDay
                ..['built_at_epoch'] = builtAtEpoch
                ..['zone'] = zone;
          // Encode-safety BEFORE jsonEncode, never a try/catch around it: one
          // non-finite leaf must cost that leaf, not the whole artifact.
          final paths = <String>[];
          final safe = sanitizeForJson(bundle, paths) as Map<String, dynamic>;
          if (paths.isNotEmpty) safe['encode_dropped_fields'] = paths;
          // Read here, not by re-decoding bundleJson on the main isolate (the
          // hang the comment above is about).
          return (jsonEncode(safe), paths, crossDayNeedMin(safe));
        },
        _crossDayTimeout,
        label: 'crossday',
      );
      if (crossDayZoneStamp() != zone) {
        // The zone moved while this was built: drop it; the stale check
        // rebuilds it on the next pass in the new zone.
        _log('crossday: zone changed during the build; not stored');
        return _CrossDayOutcome.deferred;
      }
      // `series`: the need this build computed, kept per day: the artifact
      // only ever holds the latest one, so without this every past night was
      // read against TODAY's need (#619). Same transaction as the artifact,
      // so the day's row always matches the artifact that day last served; a
      // later build the same day replaces both. null when the need abstained,
      // so a past day reads "—", never a stale value. No backfill: an earlier
      // day's need was never stored anywhere.
      if (ResetGate.changedSince(resetGen)) return _CrossDayOutcome.deferred;
      if (!await LocalDb.putReviewedBaseline('crossday', bundleJson, reviewRevision,
          series: (date: builtForDay, key: 'sleep_need_min', value: needMin))) {
        _log('crossday: newer activity review; leaving its refresh queued');
        return _CrossDayOutcome.deferred;
      }
      if (dropped.isNotEmpty) {
        // Loud, not debug-only: a dropped field is a metric the user will see
        // as absent, and the reason lives here and nowhere else.
        debugPrint('[derive] crossday: ${dropped.length} field(s) were not '
            'JSON-encodable and were stored as absent: ${dropped.join(", ")}');
      }
      _log('crossday: stored over ${days.length} day(s)');
      return _CrossDayOutcome.done;
    } catch (e, st) {
      // NOT a debug line. A failure here means the stored bundle is now STALE
      // — the reader's version/day stamp will reject it and the whole
      // cross-day family goes absent — so it has to be visible in a release
      // build, with the stack, or the cause is unrecoverable after the fact.
      debugPrint('[derive] crossday BUNDLE DROPPED — the stored artifact is '
          'now stale and every cross-day metric will read absent: $e\n$st');
      _log('crossday FAILED/skipped: $e');
      return _CrossDayOutcome.failed;
    }
  }

  /// Every FINISHED saved session, grouped by the local day it started on
  /// (TS-11's `sessionTypesByDate`).
  ///
  /// A live session is excluded — it has no end and no next morning yet, and
  /// including it would make today look like a single-session day that it may
  /// not turn out to be.
  ///
  /// The key is the CALENDAR-local day label, the same alphabet the day rows
  /// use. It is not the wake-to-wake physiological boundary, so a session
  /// started between midnight and wake is filed under the calendar day it
  /// began rather than the physiological day it ends inside. That costs at most
  /// the attribution of a 1 a.m. workout; the analytics drops multi-session
  /// days and refuses under ten mornings per type either way.
  static Future<Map<String, List<String>>> _sessionTypesByDate(
    List<Map<String, dynamic>> days,
  ) async {
    if (days.isEmpty) return const {};
    final first = days.first['date'];
    if (first is! String || first.isEmpty) return const {};
    final fromSec = _localDayLabelToSec(first);
    final toSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final out = <String, List<String>>{};
    // Only the three columns read here: no trace blobs, and no flag-off mask
    // (it blanks scores, never status, start or type).
    final rows = await (await LocalDb.instance).query(
      'sessions',
      columns: ['status', 'start_ts', 'type'],
      where: 'start_ts >= ? AND start_ts <= ?',
      whereArgs: [fromSec, toSec],
      orderBy: 'start_ts DESC',
    );
    for (final r in rows) {
      if (r['status'] == 'live') continue;
      final start = (r['start_ts'] as num?)?.toInt();
      final type = r['type']?.toString();
      if (start == null || type == null || type.isEmpty) continue;
      out
          .putIfAbsent(
            dayLabelOf(DateTime.fromMillisecondsSinceEpoch(start * 1000)),
            () => <String>[],
          )
          .add(type);
    }
    return out;
  }

  /// The learned sleep need in a crossday bundle, in whole minutes, or null
  /// when `sleep_coach.need` abstained or is missing — the same field and
  /// rounding `LocalRepositoryImpl._sleepNeedMin` reads.
  static double? crossDayNeedMin(Map<String, dynamic> bundle) =>
      switch (bundle['sleep_coach']) {
        {'need': {'value': {'need_sec': final num s}}} =>
          (s / 60).roundToDouble(),
        _ => null,
      };

  /// The phone zone a `crossday_input` artifact was built in. Its records are
  /// zone-RELATIVE (`clock_shift_sec` is "this night's clock minus the zone the
  /// record was built in"), so an artifact built before a flight, served after
  /// it on the same day, would re-read every past night on the new clock — the
  /// "Target bedtime 4:00 PM" bug again, until the next rebuild. A mismatch
  /// (or an artifact without the stamp) rebuilds. Name AND offset: a DST change
  /// alone rebuilds too, which is one cheap rebuild twice a year.
  ///
  /// The abbreviation alone collides (Denver and Phoenix are both "MST" in
  /// winter), so the stamp also carries the zone's offsets mid-January and
  /// mid-July: two zones that agree on all three keep every night on the same
  /// clock anyway.
  static String crossDayZoneStamp() {
    final now = DateTime.now();
    int offsetAt(int month) => DateTime.fromMillisecondsSinceEpoch(
            DateTime.utc(now.year, month, 15, 12).millisecondsSinceEpoch)
        .timeZoneOffset
        .inMinutes;
    return zoneStampOf(now.timeZoneName, now.timeZoneOffset.inMinutes,
        offsetAt(1), offsetAt(7));
  }

  @visibleForTesting
  static String zoneStampOf(
          String name, int nowOffsetMin, int janOffsetMin, int julOffsetMin) =>
      '$name|$nowOffsetMin|$janOffsetMin|$julOffsetMin';

  /// Whether the stored cross-day ROLLUP was built in another zone or by
  /// another algorithm version. The
  /// rollup, not its inputs: [_refreshBaselines] re-stamps the inputs before
  /// the rollup is written, so a rollup that then timed out would read as
  /// current on the inputs' stamp and never be retried.
  Future<bool> _crossDayZoneStale() async {
    final raw = (await LocalDb.baseline('crossday'))?['payload_json'];
    if (raw is! String || raw.isEmpty) return false;
    try {
      final decoded = jsonDecode(raw);
      // A rollup from another algorithm version is rejected by its readers
      // (`getInsights`), so it is as stale as one from another zone: rebuild it
      // from stored days even when nothing else in the pass has work.
      return decoded is Map &&
          (decoded['zone'] != crossDayZoneStamp() ||
              (decoded['algo_version'] as num?)?.toInt() != kAlgoVersion);
    } catch (_) {
      return false;
    }
  }

  Future<List<Map<String, dynamic>>> _refreshCrossDayInputArtifact() async {
    final resetGen = ResetGate.generation;
    // The DB read itself must stay on the main isolate (sqflite), but
    // decoding up to _crossDayWindow (90) full day payloads + re-encoding
    // them was previously ALL synchronous main-isolate work with zero
    // offloading — this is the confirmed source of the ~3.5-4.7s production
    // hang (Crashlytics jank_watchdog). _decodeBundle/_crossDayRecord are
    // both static, so this whole transform+encode step is isolate-safe.
    //
    // INCREMENTAL. This runs on every pass that derived anything, light ones
    // included, and a light pass rewrites only today. The artifact keeps a
    // per-day row signature (`row_sigs`); a day whose served row has the same
    // signature as when its record was built reuses that record, so only the
    // changed rows' payloads are read and decoded. Any envelope this build
    // cannot reuse (another day, revision, zone or version, or no signatures)
    // rebuilds everything, as before.
    final reviewRevision = await LocalDb.activityReviewRevision();
    final today = LocalDb.localDayLabelNow();
    final imported = await LocalDb.importedDates();
    final zone = crossDayZoneStamp();
    final meta = await LocalDb.recentDayResultsMeta(_crossDayWindow);
    String rowSig(Map<String, dynamic> r) =>
        '${r['algo_version']}:${r['computed_at']}:${r['skipped']}:'
        '${imported.contains(r['day_id']) ? 1 : 0}';

    var prevSigs = const <String, dynamic>{};
    final prevRecords = <String, Map<String, dynamic>>{};
    try {
      final raw = (await LocalDb.baseline('crossday_input'))?['payload_json'];
      if (raw is String && raw.isNotEmpty) {
        final prev = await _decodePrevCrossDayInput(
            raw, today: today, reviewRevision: reviewRevision, zone: zone);
        if (prev != null) {
          prevSigs = prev.$1;
          prevRecords.addAll(prev.$2);
        }
      }
    } catch (_) {
      prevSigs = const {};
      prevRecords.clear();
    }

    final changed = <String>{
      for (final m in meta)
        if (prevSigs[m['day_id']] != rowSig(m)) m['day_id'] as String,
    };
    // Nothing reusable: one ranged read, as before. Otherwise only the
    // changed days' rows.
    final rows = prevSigs.isEmpty
        ? await LocalDb.recentDayResults(_crossDayWindow)
        : [
            for (final d in changed) ?await LocalDb.dayResult(d),
          ];
    final sigs = <String, String>{
      for (final m in meta) m['day_id'] as String: rowSig(m),
      // The fetched row is what the record is built from: its own signature
      // wins over the meta read, should the day have been rewritten between.
      for (final r in rows) r['day_id'] as String: rowSig(r),
    };
    final order = [for (final m in meta.reversed) m['day_id'] as String];
    final (days, json) = await _runIsolateCancellable(() {
      final fresh = <String, Map<String, dynamic>?>{};
      for (final row in rows) {
        final payload = _decodeBundle(row['payload_json']);
        fresh[row['day_id'] as String] = payload == null ||
                payload['skipped'] == true
            ? null
            : crossDayInputRecord(
                row,
                payload,
                today: today,
                imported: imported,
              );
      }
      final days = <Map<String, dynamic>>[
        for (final d in order) ?(changed.contains(d) ? fresh[d] : prevRecords[d]),
      ];
      // `built_for_day` is what makes the `is_today` stamps inside `days`
      // interpretable later. Without it the envelope carries day-relative facts
      // with no day attached, and any reader has to assume freshness.
      return (
        days,
        jsonEncode({
          'algo_version': kAlgoVersion,
          'built_for_day': today,
          'review_revision': reviewRevision,
          'zone': zone,
          'row_sigs': sigs,
          'days': days,
        })
      );
    }, _crossDayTimeout, label: 'crossday-input');
    if (!ResetGate.changedSince(resetGen)) {
      await LocalDb.putReviewedBaseline('crossday_input', json, reviewRevision);
    }
    return days;
  }

  /// The stored `crossday_input`'s row signatures and records by date, or null
  /// when this build cannot reuse it. Decoded off this isolate: it holds up to
  /// 90 days and is read on every pass that derived anything.
  static Future<(Map<String, dynamic>, Map<String, Map<String, dynamic>>)?>
      _decodePrevCrossDayInput(
    String raw, {
    required String today,
    required int reviewRevision,
    required String zone,
  }) =>
          _runIsolateCancellable(() {
            final decoded = jsonDecode(raw);
            if (!crossDayArtifactUsableToday(decoded, today) ||
                (decoded as Map)['review_revision'] != reviewRevision ||
                decoded['zone'] != zone ||
                decoded['row_sigs'] is! Map) {
              return null;
            }
            return (
              (decoded['row_sigs'] as Map).cast<String, dynamic>(),
              <String, Map<String, dynamic>>{
                for (final rec in decoded['days'] as List)
                  if (rec is Map && rec['date'] is String)
                    rec['date'] as String: rec.cast<String, dynamic>(),
              },
            );
          }, _crossDayTimeout, label: 'crossday-input-prev');

  // ── notifications generator ─────────────────────────────────────────────────

  @visibleForTesting
  /// [today] pins the day the pass runs on, so a test's seed and the pass
  /// agree even across a real midnight.
  Future<void> runNotificationsForTest({String? today}) =>
      _runNotifications(today: today);

  Future<void> _runNotifications({String? today}) async {
    try {
      final cdRow = await LocalDb.baseline('crossday');
      final cd = _decodeBundle(cdRow?['payload_json']);
      if (cd == null) return;
      // The whole decision is `planExceptionNotices` (findings.dart), pure
      // and tested; this only reads its inputs and emits what it returns.
      final day = today ?? LocalDb.localDayLabelNow();
      final anchor = exceptionAnchor(cd);
      // Only a pin taken on the anchor day's own night (LocalDb.headlinePinFor).
      final pinValue =
          anchor == null ? null : await LocalDb.headlinePinFor(anchor.date);
      Future<List<ExceptionNotice>> plan(bool scores) async => planExceptionNotices(
        cd,
        today: day,
        irregularFlag: anchor == null
            ? null
            : await LocalDb.metricValueOn(anchor.date, 'irregular_rhythm_flag'),
        irregularFlagPrev: anchor == null || dayLabelBefore(anchor.date, 1) == null
            ? null
            : await LocalDb.metricValueOn(
                dayLabelBefore(anchor.date, 1)!, 'irregular_rhythm_flag'),
        pin: pinValue == null ? null : (day: anchor!.date, value: pinValue),
        storedReadiness: anchor == null
            ? null
            : await LocalDb.metricValueOn(anchor.date, 'readiness'),
        scores: scores,
      );
      var scores = !await VitalsOnlyMode.stored();
      var notices = await plan(scores);

      // One notice per day the findings are ABOUT. The key's date is that
      // day, so a night fires at most once however many passes see it.
      //
      // The key carries the day's HIGHEST severity class, not just the day.
      //
      // With a bare '$date:exception' the first pass of the day claimed the
      // slot whatever it found, so a day that opened with nothing but "low
      // readiness" and then turned an illness flag RED in the evening
      // discarded the illness flag — the one class of notification the design
      // does sanction, suppressed by a low-priority sibling of the same day.
      // Keyed this way an ESCALATION still gets through exactly once, while a
      // re-derive that finds the same class again (or merely adds another
      // finding of a class already announced) stays silent.
      // The other direction needs saying too: a day that opens RED and then
      // DE-escalates (the illness flag clears by evening, "low readiness"
      // remains) used to buzz a second time under the still-unclaimed plain
      // key, about a finding the morning's aggregate already carried. So a
      // presented medical exception burns the day's plain slot as well —
      // only on a real present, or a medical one lost to quiet hours would
      // take the plain one down with it.
      for (var i = 0; i < notices.length; i++) {
        // Vitals only may have gone on since the plan: rebuild without the
        // readiness finding (medical ones stay) and carry on from the start.
        if (scores && await VitalsOnlyMode.stored()) {
          scores = false;
          notices = await plan(false);
          i = -1;
          continue;
        }
        final notice = notices[i];
        // The corroborated notice already names the night's raised resting
        // heart rate, so a one-signal medical notice for the same night (a
        // pass that read an older rollup) must not follow it. Take that slot
        // BEFORE presenting, not after: a concurrent one-signal emit claims
        // it atomically too, so whichever claims first wins and nothing slips
        // in between this present and the record. Given back if this notice
        // did not present (quiet hours, permission), so a later pass can tell.
        // Already taken (the one-signal notice came first) is the escalation
        // case: the corroborated notice still claims its own key below.
        final medicalSlot = '${notice.date}:exception:medical';
        final heldMedical = notice.corroborated &&
            await const FiredKeyStore().claim(medicalSlot);
        final fired = await NotificationCenter.instance.emit(
          NotificationEvent(
            dedupeKey: notice.dedupeKey,
            category: NotifCategory.health,
            priority: NotifPriority.critical,
            title: notice.title,
            body: notice.body,
            date: notice.date,
            route: '/heart',
          ),
          // A headless pass has no foreground scene to ask from.
          allowPermissionPrompt: !background,
        );
        if (heldMedical && !fired) {
          await const FiredKeyStore().release(medicalSlot);
        }
        if (notice.medical && fired) {
          await const FiredKeyStore().recordFired('${notice.date}:exception');
        }
      }
    } catch (e) {
      _log('notifications FAILED/skipped: $e');
    }
  }

  /// Decode a stored day bundle, normalizing the compact curve format back to
  /// plain [{t,v}] lists.
  ///
  /// The normalization is LOAD-BEARING on the re-derive path, not just hygiene:
  /// `_deriveOneDay` reads the previous row through here and merges its series
  /// into the fresh bundle. Without normalizing, an encoded `prev` would be
  /// merged beside newly-computed legacy lists and the day would carry two
  /// different shapes for the same curve.
  static Map<String, dynamic>? _decodeBundle(Object? json) =>
      SeriesCodec.decodePayloadJson(json);

  /// True when [row] was written by an earlier [deriveImportedDays] and the
  /// new import's [edgeSec] reaches past the edge that row was derived
  /// against. An export taken mid-day force-finalizes that day from the
  /// morning only; a later, longer export of the same range must be able to
  /// finish it. The same file again, or an older shorter one, reaches no
  /// further and keeps the row. A band-derived row never carries the marker.
  ///
  /// A row from a damaged file (`import_incomplete`) also yields to a readable
  /// one reaching at least as far, but not to another [incomplete] one. One
  /// scored before the profile was set (`import_no_profile`) yields to an
  /// import that [hasProfile], unless that one is the more damaged copy.
  @visibleForTesting
  static bool importReachesFurther(Map<String, dynamic>? row, int edgeSec,
      {bool incomplete = false, bool hasProfile = false}) {
    if (row == null) return false;
    final p = _decodeBundle(row['payload_json']);
    if (p == null || p['import_snapshot'] != true) return false;
    final prevEdge = (p['data_edge_sec'] as num?)?.toInt();
    if (prevEdge == null) return false;
    if (edgeSec > prevEdge) return true;
    if (edgeSec < prevEdge) return false;
    final wasIncomplete = p['import_incomplete'] == true;
    return (!incomplete && wasIncomplete) ||
        (hasProfile &&
            p['import_no_profile'] == true &&
            (!incomplete || wasIncomplete));
  }

  /// One `day_result` row as a cross-day input record, with the per-day
  /// masks the rollup needs. Static and pure so it runs in the isolate.
  @visibleForTesting
  static Map<String, dynamic>? crossDayInputRecord(
    Map<String, dynamic> row,
    Map<String, dynamic> payload, {
    required String today,
    required Set<String> imported,
  }) {
    final rec = _crossDayRecord(row, payload);
    if (rec == null) return null;
    // An imported day's scores are another vendor's maths. The baseline
    // cache already masks them; the cross-day families (illness CUSUM,
    // anomaly, glass-box, percentiles) need the same mask or tonight's
    // reading is scored against that vendor's history. Sleep timing and
    // load stay, they are not an algorithm's opinion of the night.
    if (imported.contains(row['day_id'])) {
      for (final k in _crossDayVendorScoreKeys) {
        rec[k] = null;
      }
    }
    // Today's own row updates on every derive pass while the night is
    // still syncing/settling — feeding that partial reading into the
    // illness/anomaly CUSUM can fire a false "possible illness onset" on
    // data that's really just a truncated/mid-drain night. Only exclude
    // TODAY specifically; older days already had their 48h to settle.
    //
    // FLAG it rather than DROP it: `days` is the single input list for the
    // whole cross-day bundle, so dropping today also silently removed it
    // from readiness/glass-box, the resting-HR trend-shift CUSUM, load,
    // sleep debt and `recent` (whose last row dates every notification).
    // buildCrossDayBundle nulls only the alert inputs for a flagged day.
    //
    // Today is never finalized (that waits 48 h behind the data edge), so
    // "not finalized" alone held the alerts off all day, every day. The night
    // is done once the data edge is [_headlineFreezeMarginSec] past its wake,
    // the same test the headline pin uses; no wake yet is no complete night.
    // The edge is the one the row was derived against (`data_edge_sec`), so
    // the wake and the edge come from the same substrate; a row without one
    // stays unsettled.
    final wakeSec = (rec['wake_sec'] as num?)?.toInt();
    final dataEdgeSec = (payload['data_edge_sec'] as num?)?.toInt();
    if (row['day_id'] == today &&
        (row['finalized'] as num?) != 1 &&
        (wakeSec == null ||
            dataEdgeSec == null ||
            dataEdgeSec < wakeSec + _headlineFreezeMarginSec)) {
      rec['unsettled'] = true;
    }
    // Explicit identity for TODAY-scoped reads. `unsettled` cannot serve
    // this purpose — it is only set while today's night is unsettled. Without a
    // flag, a today-scoped consumer can only take the LAST record
    // positionally, which on a day with no derived row is YESTERDAY's.
    if (row['day_id'] == today) rec['is_today'] = true;
    return rec;
  }

  /// Build the cross-day record from a day_result row + its payload bundle.
  static Map<String, dynamic>? _crossDayRecord(
    Map<String, dynamic> row,
    Map<String, dynamic> payload,
  ) {
    final date = row['day_id'] as String?;
    if (date == null || date.isEmpty) return null;
    final scalars =
        (payload['scalars'] as Map?)?.cast<String, dynamic>() ?? const {};
    num? sc(String k) => scalars[k] is num ? scalars[k] as num : null;
    num? col(String k) => row[k] is num ? row[k] as num : null;

    // Safe map cast: a metric envelope's `value` is the string '—' when the
    // metric is ABSENT (e.g. a no-sleep day), so a blind `as Map?` throws. Only
    // treat it as a map when it really is one.
    Map<String, dynamic>? asMap(Object? v) =>
        v is Map ? v.cast<String, dynamic>() : null;

    final sleep = asMap(payload['sleep']);
    final win = asMap(sleep?['window']);
    final winVal = asMap(win?['value']);
    final acct = asMap(sleep?['accounting']);
    final acctVal = asMap(acct?['value']);
    final series = asMap(payload['series']);
    final oldGen4Temp = isLegacyGen4Temp(
        row['algo_version'] as num?, payload['device_family']);
    // Whether the readiness composite used the temperature driver tonight: it
    // lists `temp` in `inputs_used` only when the driver passed every gate
    // (settled fraction, baseline, dispersion). An ABSENT composite (value '—')
    // can still list its inputs, but produced no score, so that is false. Null
    // when no composite block was stored.
    final rc = asMap(asMap(payload['clinical'])?['readiness_composite']);
    final rcInputs = rc?['inputs_used'];
    final bool? tempInReadiness = rc == null || rcInputs is! List
        ? null
        : asMap(rc['value']) != null && rcInputs.contains('temp');

    final onsetMs = (winVal?['onset_ms'] as num?)?.toDouble();
    final offsetMs = (winVal?['offset_ms'] as num?)?.toDouble();
    final tstSec = (acctVal?['tst_sec'] as num?)?.toDouble();
    final inBedSec = (acctVal?['in_bed_sec'] as num?)?.toDouble();
    final observedSec = (acctVal?['observed_in_bed_sec'] as num?)?.toDouble();
    final clockShift = recordedClockShiftSec(
      onsetSec: onsetMs == null ? null : (onsetMs / 1000).round(),
      onsetClockSec: sc('sleep_onset_sec'),
    );

    return {
      'date': date,
      'rhr': col('rhr') ?? sc('rhr'),
      'rmssd': col('rmssd') ?? sc('rmssd'),
      // PE-1: the device's own night RMSSD (ms), for the breakdown's HRV row
      // on a night with no beats. Only admitted families ever bank it.
      if (sc('ln_rmssd_dev') case final ln?) 'rmssd_dev': math.exp(ln),
      'readiness': col('readiness') ?? sc('readiness'),
      'resp_rate': sc('resp_rate'),
      // The RAW nightly mean and the family whose unit it is in, for the
      // temperature illness flag: it standardises its input itself, and a
      // z-score handed to it is standardised twice against a baseline that
      // already holds the earlier fever nights, so a multi-night rise fades
      // below its threshold before the persistence rule can fire.
      // A gen4 night stored before the channel moved to u16@72 holds u16@68
      // counts (and a z against them), a different quantity, so both are left
      // out of the cross-day series.
      'skin_temp_z': oldGen4Temp ? null : sc('skin_temp_z'),
      'skin_temp_adc': oldGen4Temp ? null : sc('skin_temp_adc'),
      'skin_temp_family': payload['device_family'] as String?,
      // The readiness breakdown shows its temperature row only when this is
      // true, so it never lists a driver the headline refused.
      'skin_temp_in_readiness': tempInReadiness,
      // Only the refusal is written: an eligible night reads as before.
      if (!skinTempIllnessEligible(
          payload['device_family'] as String?, sc('skin_temp_ambient_r')))
        'skin_temp_illness_ok': false,
      'trimp': sc('trimp'),
      // Headline 0–21 strain, daily steps, nap minutes — feed Sleep/Strain Coach
      // + VO₂max/Fitness Age in the cross-day rollup.
      'strain': sc('strain'),
      'steps': sc('steps'),
      'nap_min': sc('nap_min'),
      'efficiency': sc('efficiency'),
      'onset_sec': onsetMs == null ? null : (onsetMs / 1000).round(),
      'wake_sec': offsetMs == null ? null : (offsetMs / 1000).round(),
      // Which clock the night was LIVED on, relative to the phone's zone now.
      // `onset_sec`/`wake_sec` are absolute instants with no zone attached;
      // SLP-09's `sleep_onset_sec` scalar froze the onset's LOCAL clock in the
      // zone the phone was in when the day was derived, and the gap between
      // the two readings is the zone change. Without it a flight slid every
      // past wake by the shift and the Sleep Coach printed "Target bedtime
      // 4:00 PM / Target wake 1:31 AM" after 7 h west.
      //
      // Only the shift is written: a night recorded in this zone (the shift
      // is 0) carries no new key and reads exactly as before.
      if (clockShift != 0) 'clock_shift_sec': clockShift,
      'tst_min': tstSec == null ? null : (tstSec / 60).round(),
      // Fraction of the night we actually watched — wall-clock in-bed minus the
      // seconds nobody observed, over in-bed. TS-11 drops a morning whose night
      // is under half observed: a resting HR from two hours of contact is not a
      // morning, and it would otherwise be attributed to whatever session the
      // day before happened to hold.
      // Unknown stays NULL, never 0: a night whose segmentation did not report
      // what it watched is not a night we watched none of, and 0 would read as
      // a confident "no coverage".
      'sleep_coverage': (inBedSec == null || inBedSec <= 0 || observedSec == null)
          ? null
          : observedSec / inBedSec,
      'hypnogram': series?['hypnogram'],
      // 24 local-hour means of this day's HR curve — the ONLY intraday series
      // that survives long enough to support cross-day circadian analysis.
      // `day_result` is never pruned; the 1 Hz substrate is gone at
      // `rawRetentionDays`, so accelerometry (the textbook ENMO input) simply
      // does not exist far enough back. `circadianNonparametric` documents HR
      // as an accepted input alongside activity. 24 numbers a day, so the
      // artifact stays small.
      // Binned on the clock the day was lived on, like onset and wake: after a
      // flight the phone's hours are not the hours that day's HR was lived in.
      'hourly_hr':
          hourlyHrProfile(series?['hr_curve'], clockShiftSec: clockShift),
    };
  }

  /// Mean HR per LOCAL hour-of-day (24 entries, `null` where the hour is not
  /// covered) from a stored `series.hr_curve` (`[{t: epochSec, v: bpm}]`).
  ///
  /// An hour counts as covered only with [minMinutes] real minute-samples in
  /// it, so a bin is always a mean over genuine readings — never an average of
  /// one stray second, and never an imputed value. Gaps stay null and the
  /// consumer excludes the day; nothing is filled in.
  ///
  /// [clockShiftSec] moves each sample onto the day's own clock (see
  /// [recordedClockShiftSec]); 0 bins on the phone's current local hour.
  static List<double?> hourlyHrProfile(Object? hrCurve,
      {int minMinutes = 5, int clockShiftSec = 0}) {
    final sums = List<double>.filled(24, 0);
    final counts = List<int>.filled(24, 0);
    if (hrCurve is List) {
      for (final e in hrCurve) {
        if (e is! Map) continue;
        final t = (e['t'] as num?)?.toInt();
        final v = (e['v'] as num?)?.toDouble();
        if (t == null || v == null || v <= 0) continue;
        // LOCAL hour. The day model is local-midnight-to-midnight, so the UTC
        // hour would smear a user's evening into the next bin (and, for a
        // non-integral-offset zone, into the wrong one entirely).
        final lt = DateTime.fromMillisecondsSinceEpoch(t * 1000);
        final sod = lt.hour * 3600 + lt.minute * 60 + lt.second;
        final h = ((sod + clockShiftSec) % 86400) ~/ 3600;
        if (h < 0 || h > 23) continue;
        sums[h] += v;
        counts[h] += 1;
      }
    }
    return [
      for (var h = 0; h < 24; h++)
        counts[h] >= minMinutes ? sums[h] / counts[h] : null,
    ];
  }

  /// Refresh the persisted rolling-baseline artifact + signature caches.
  ///
  /// Rebuilds from the de-duplicated `metric_series` store (see
  /// [_BaselineHistoryCache.load]) rather than persisting the in-memory cache
  /// the sweep mutated via [_BaselineHistoryCache.appendScalars] — that list is
  /// correct for intra-sweep freshness but is append-only with no day identity,
  /// so persisting it let repeated same-day re-derives stack duplicate copies of
  /// today into the window (the blank-readiness root cause). The read path
  /// ([_BaselineHistoryCache.load]) no longer trusts this artifact for history,
  /// but it still backs the cheap `signature` rescan gate, so keep it fresh.
  /// False when a "delete everything" ran over it and nothing was written.
  Future<bool> _refreshBaselines() async {
    final resetGen = ResetGate.generation;
    if (ResetGate.active) return false;
    final history = await _BaselineHistoryCache.load();
    final artifact = history.toArtifactJson();
    final rolling = ((artifact['rolling'] as Map?) ?? const {})
        .cast<String, dynamic>();
    // Averages of history a reset has since deleted must not outlive it.
    if (ResetGate.changedSince(resetGen)) return false;
    await LocalDb.putBaseline('rolling_artifact', jsonEncode(artifact));
    if (ResetGate.changedSince(resetGen)) return false;
    await LocalDb.putBaseline('rolling', jsonEncode(rolling));
    return true;
  }

  // ── raw pruning (raw-first invariant) ──────────────────────────────────────

  /// Longest the raw-first hold below may keep substrate past
  /// [rawRetentionDays] for a day that still hasn't finalized.
  ///
  /// The hold has to be bounded or it is not a hold, it is an off switch. A
  /// `partial` day is DELIBERATELY never finalized by age (see
  /// `_derivePreparedDay` — a headline-only row must keep its chance to be
  /// filled in), and a transient skip never finalizes, so a day whose second
  /// half fails every single time never becomes finalized. One such day used
  /// to latch pruning off for the whole install, forever, at ~12 MB/day.
  ///
  /// Seven days behind the data edge, not fourteen. Nothing that can still
  /// finalize needs longer: a day locks once the edge is [_finalizationSec]
  /// past it, and a strain score it is owed comes from the days BEFORE it,
  /// which [_quietLevelUnreachable] settles as soon as those have derived. A
  /// day still unlocked a week on is one whose derive keeps failing, and the
  /// second week of retries only cost another week of substrate (~12 MB a
  /// day on a WHOOP 4, several times that on an MG).
  static const int _maxRawHoldDays = 7;

  /// Cursor holding the highest `rec_ts` cutoff the raw prune has applied.
  static const String _prunedBeforeCursor =
      LocalDb.kDecodedPrunedBeforeCursor;

  /// The `rec_ts` below which decoded substrate may be deleted, or null when
  /// nothing may be. PURE — the decision the raw prune is, separated from the
  /// two DB calls that surround it. See [_pruneOldDecoded] for the contract.
  @visibleForTesting
  static int? rawPruneCutoffSec({
    required int dataNowSec,
    required List<String> rawDayIds,
    required Set<String> finalizedDayIds,
    int? bandEdgeSec,
  }) {
    final cutoffSec = dataNowSec - rawRetentionDays * 86400;
    if (cutoffSec <= 0) return null;
    // Pending = not FINALIZED, not merely "has a result": an unlocked day is
    // still re-derived, and a re-derive from a cut night overwrites the good
    // row and then locks it.
    final pending =
        rawDayIds.where((d) => !finalizedDayIds.contains(d)).toList()..sort();
    if (pending.isEmpty) return _localDayStartOf(cutoffSec);
    // Hold at the start of the oldest pending day's derive window (the
    // previous noon, where its night search begins, see [_targetDayWindow]),
    // floored so a permanently stuck day cannot hold the whole install (see
    // [_maxRawHoldDays]).
    final barrier = math.max(
      _localDayLabelToSec(pending.first) - kNocturnalSearchLookbackSec,
      // A band day ages on the band's own edge, so a band draining a backlog
      // behind the wearable's edge keeps its hold window on that edge.
      // Never more than another [_maxRawHoldDays] behind the DATA edge, or a
      // band that stopped syncing would pin its edge (and the prune) forever.
      math.max(
            math.min(dataNowSec, bandEdgeSec ?? dataNowSec),
            dataNowSec - _maxRawHoldDays * 86400,
          ) -
          _maxRawHoldDays * 86400,
    );
    return _localDayStartOf(barrier < cutoffSec ? barrier : cutoffSec);
  }

  /// Local midnight of the day [sec] falls in. The prune deletes WHOLE days:
  /// a cutoff mid-day left that day half-pruned, still in `decodedRecTsMaxByDay`,
  /// so the next rescan re-derived it from the surviving afternoon and replaced
  /// its full curve/wear with one starting wherever the cutoff happened to sit
  /// (#450). A fully-pruned day drops out of the rescan and keeps its result.
  static int _localDayStartOf(int sec) => _localDayLabelToSec(
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(sec * 1000)),
      );

  /// Prune raw older than [rawRetentionDays] BEHIND THE DATA EDGE. Retention is
  /// measured against the last record timestamp we actually drained
  /// ([dataNowSec]), never the wall clock, and rows are deleted by their record
  /// time (`rec_ts`), never receive time (`captured_at`) — a multi-day flash
  /// backfill received in one sync must not be pruned just because it landed
  /// "now".
  ///
  /// RAW-FIRST, DAY-SCOPED. A day in [rawDayIds] not yet finalized at the
  /// current algo version pulls the cutoff back to its derive window instead of
  /// aborting the whole prune — the old all-or-nothing guard meant a single
  /// stuck day kept every older day's substrate too. Bounded by
  /// [_maxRawHoldDays] so a permanently-stuck day cannot wedge it.
  ///
  /// [rawDayIds] must be every day that still HAS substrate (`scope.rawDays`),
  /// not the days this pass targeted: the day at risk is precisely the one that
  /// fell out of the scope while still un-derived.
  ///
  /// WHY THIS CANNOT RACE A COMPUTATION THAT STILL NEEDS THE ROWS:
  ///   * Both call sites are inside `run()`, which holds the process-wide
  ///     `_running` latch across its entire body — no other derive, restage,
  ///     rescan or import pass can be reading substrate while this runs.
  ///   * Within this run it is reached only after `runWithConcurrency` has
  ///     awaited every day's `processDay` (prepare + compute + persist) and
  ///     after the cross-day rollup, so nothing in flight still holds a claim.
  ///   * It does not move the retention window — that is still
  ///     `rawRetentionDays` behind the data edge, exactly as documented. This
  ///     change only makes the documented window actually apply. Anything that
  ///     must outlive it has to be PERSISTED into `day_result` when the day is
  ///     derived rather than re-read from `decoded_onehz` on demand — which is
  ///     why a workout's average HR is written into the bundle (it was once
  ///     re-derived lazily and vanished the moment its substrate aged out).
  Future<void> _pruneOldDecoded(List<String> rawDayIds, int dataNowSec) async {
    // Replayed seconds sit behind the window by nature: cutting now would drop
    // the days [run] holds back until the replay is done.
    if (await LocalDb.archiveRedriveUnfinished()) return;
    final cutoffSec = rawPruneCutoffSec(
      dataNowSec: dataNowSec,
      rawDayIds: rawDayIds,
      finalizedDayIds: await LocalDb.finalizedDayIds(kAlgoVersion),
      bandEdgeSec: await LocalDb.lastDecodedRecTs(),
    );
    if (cutoffSec == null) return;
    // Highest cutoff ever applied: a held-back pass can cut lower, but rows
    // below an earlier cut are still gone. See [rescanDayIds]. Advanced inside
    // the delete's own transaction, so a kill can't split the two and a
    // concurrent lower-cutoff run can't write it backwards.
    //
    // ARCHIVED, NOT LOST: the rows go to `substrate_archive` first (see
    // LocalDb.pruneDecodedBeforeRecTs). The cut stays a local midnight; an
    // archive bucket it splits (buckets are UTC days) merges on the next pass.
    final deleted = await LocalDb.pruneDecodedBeforeRecTs(
      cutoffSec,
      cursorName: _prunedBeforeCursor,
      log: _log,
      shouldYield: offloadActive,
      // A background engine runs on a short, throttled budget in its own
      // isolate, where the foreground offload flag is not visible: one bucket
      // per pass bounds how long it can hold the write lock.
      maxArchiveBuckets: background ? 1 : null,
    );
    if (deleted > 0) {
      _log('pruned $deleted decoded rows with rec_ts < $cutoffSec');
    }
    // Superseded generations of the recomputable per-day intermediates. Runs
    // here rather than inside the decoded prune so it stays off the path to a
    // durable commit.
    final stale = await LocalDb.pruneSupersededIntermediates();
    if (stale > 0) {
      _log('pruned $stale superseded intermediate rows');
    }
  }

  /// Storage housekeeping that must run on EVERY derive.
  ///
  /// Deliberately NOT inside [_pruneOldDecoded]. Both of that method's call
  /// sites used to sit behind `if (scope.fullHistory)` (they now run on every
  /// derive, but only inside `run()`, past its early returns), and ordinary
  /// light/heavy derives ran with `fullHistory: false`. Putting the
  /// back-catalogue rewrite there made it resumable but effectively
  /// unreachable — a normal install would have converted nothing.
  ///
  /// CALLED FROM THE `finally` OF EVERY ENTRY PATH, and it swallows its own
  /// errors, for two reasons that were both live:
  ///
  ///   • Reach. Called from the body, it sat below `if (dataNowSec <= 0)
  ///     return 0` and below two other early returns — so the install that most
  ///     needs it, one restored from a backup with years of derived history and
  ///     no decoded rows at all (they are capped at `rawRetentionDays`, so a
  ///     backup carries almost none), converted nothing, ever. runDays and
  ///     rescanRecent never reached it at all.
  ///   • Blast radius. Called unguarded from the body, a throw — SQLITE_BUSY
  ///     from the other derivation isolate, a full disk — skipped the raw prune
  ///     that enforces `rawRetentionDays`, skipped the timezone re-baseline, and
  ///     landed in the run-wide catch, so a derive that had actually completed
  ///     every day reported 0 back to `reanalyzeAll`. This work is a storage
  ///     optimization; nothing it does may change what the derive returns.
  ///
  /// Bounded and resumable: a light pass gives it about three seconds (a page
  /// of the archive move can run past that, never by more than one page), a
  /// heavy or forced pass and an explicit compaction about fifteen.
  /// Off the path to a durable commit, and never inside a migration: `onUpgrade`
  /// runs under iOS's CPU watchdog (invariant 11).
  Future<void> _runStorageHousekeeping({bool long = false}) async {
    try {
      // A one-time build over the whole archive, not interruptible once
      // started: never in a background window (a kill rolls it back and it
      // retries on every wake), never while an offload needs the write lock
      // for its pre-ACK commit.
      if (!background && !(offloadActive?.call() ?? false)) {
        await LocalDb.ensureRawArchiveTimeIndex();
      }
    } catch (e) {
      _log('raw archive index skipped (will retry): $e');
    }
    try {
      // The pre-conversion undecodable archive, moved into the frame store a
      // bounded slice at a time (see LocalDb.migrateLegacyRawArchive). A
      // WHOOP MG's is ~500 MB of hex, so a background or light pass takes
      // little.
      final moved = await LocalDb.migrateLegacyRawArchive(
        budget: Duration(seconds: long && !background ? 15 : 3),
        shouldStop: offloadActive,
      );
      if (moved > 0) _log('moved $moved archived frame(s) to the frame store');
    } catch (e) {
      _log('raw archive move skipped (will retry): $e');
    }
    try {
      final reencoded = await LocalDb.reencodeLegacyDayResults();
      if (reencoded > 0) {
        _log('re-encoded $reencoded legacy day bundles');
      }
      // Substrate archive retention, measured against the data edge like the
      // live prune. Off the commit path; vacuumIfBloated reclaims the pages.
      final edge = await LocalDb.substrateArchiveEdge();
      if (edge != null) {
        final evicted = await LocalDb.evictSubstrateArchive(
          await LocalDb.substrateArchivePolicy(),
          edge,
        );
        if (evicted > 0) _log('evicted $evicted substrate archive buckets');
      }
    } catch (e) {
      _log('storage housekeeping skipped: $e');
    }
  }

  /// The wake-minute series WITH its bucket keys (epoch-seconds ~/ 60), so a
  /// per-minute companion series (the measured cadence) can be aligned to the
  /// same minutes instead of guessed from array position.
  static ({List<int> keys, List<double> hr}) _perMinuteMeanWake(
    Substrate s,
    int sleepOnsetSec,
    int sleepOffsetSec, {
    int tonightSleepOnsetSec = 0,
  }) =>
      wakeMinuteHr(s.tsSec, s.hr, s.deviceFamily, sleepOnsetSec,
          sleepOffsetSec, tonightSleepOnsetSec);

  /// Test seam for [_perMinuteMeanWake] on a day with no sleep in it.
  @visibleForTesting
  static ({List<int> keys, List<double> hr}) debugPerMinuteMeanWake(
          Substrate s) =>
      _perMinuteMeanWake(s, 0, 0);

  /// Whether `daySub` has AT LEAST ONE real HR sample (`hr > 0`) inside
  /// `[fromSec, toSec)` — the gate for the workout-gap credit in
  /// [applyDayActivity]. Same "real sample" test as [_perMinuteMeanWake]'s own
  /// bucketing, so "covered" here means exactly what would have priced a
  /// minute there.
  static bool _hasHrCoverage(Substrate s, int fromSec, int toSec) {
    for (var i = 0; i < s.hr.length && i < s.tsSec.length; i++) {
      if (s.hr[i] <= 0) continue;
      final t = s.tsSec[i];
      if (t >= fromSec && t < toSec) return true;
    }
    return false;
  }

  /// ONE HR-flex pass, returning the day's active, basal and total figures
  /// TOGETHER so they cannot disagree. THE canonical day calorie computation —
  /// every other day-level site mirrors this one, never re-derives it.
  ///
  /// [wakeHrPerMin] is the per-minute mean HR over the WAKE span only, and
  /// [dayMinutes] is how many minutes of the whole calendar day the substrate
  /// actually covers. That split is deliberate and is the whole semantic:
  ///
  ///   * active = Keytel surplus over the wake minutes. Sleep is not exercise.
  ///     Passing the whole-day series here bills the night as active energy:
  ///     `dailyEnergy`'s flex gate is 0.50*HRmax = 104 - 0.35*age bpm, which is
  ///     79.5 bpm at age 70, so an older sleeper whose nocturnal HR sits above
  ///     it gains thousands of fabricated active kcal per night.
  ///   * basal = Mifflin BMR pro-rated over [dayMinutes] — the WHOLE day,
  ///     sleep included, because basal metabolism does not stop overnight.
  ///   * total = basal + active, i.e. TDEE.
  ///
  /// This replaces a derivation-local Keytel sum (`_keytelCaloriesWake`) that
  /// billed the full Keytel rate on every active minute while `calories_total`
  /// came from a SECOND, separately-gated `ana.Calories.dailyEnergy` call whose
  /// active component nets out the basal minute already counted inside the
  /// total. The same minute was paid for twice, so `calories` read high by
  /// basalPerMin x active-minutes and the basal the Health export derives as
  /// `total - active` read low by the same amount. Active and total now come
  /// from a single call, and `total - active == basal` holds by construction.
  ///
  /// Returns null when the profile lacks an anchor Keytel actually reads
  /// ([Profile.hasCalorieAnchors]), when it carries no HEIGHT, or when no wake
  /// heart rate was recorded — absent beats fabricated, and "no HR at all" is
  /// not the same claim as "this day burned exactly your BMR".
  ///
  /// HEIGHT IS REQUIRED even though Keytel does not read it, and all three
  /// figures go absent without it. That is not the shape I wanted: height only
  /// enters through the Mifflin basal floor, so in principle the ACTIVE figure
  /// could still be published for a height-less profile. It cannot, because of
  /// how `dailyEnergy` defines active — the SURPLUS of the Keytel rate over the
  /// basal minute, `Σ max(0, keytel(HR) − bmrDay/1440)`. The Mifflin term is
  /// inside active, not just inside total, so standing a height in moves the
  /// active scalar too: 35 y / 80 kg male, 600 wake minutes at 130 bpm, gives
  /// active 6500 kcal at 150 cm against 6383 at 195 cm, and total 8068 against
  /// 8232. Both are persisted to `day_result` and both are exported to Apple
  /// Health / Health Connect, so a 170 cm stand-in silently writes someone
  /// else's body into the user's health record — larger than the double-count
  /// this pass exists to remove, and against the rule that an absent input
  /// makes the dependent metric absent rather than imputed. Recovering an
  /// active figure with no height would mean not netting the basal minute out,
  /// which is precisely the double-count. So: real height, or no calories.
  ///
  /// The 1 Hz pipeline's early-read `calories` gates on height for the same
  /// reason, so Today does not show a figure the derived day then withdraws.
  @visibleForTesting
  static ({double active, double basal, double total, double walking})?
      wakeDayEnergy(
    List<double> wakeHrPerMin, {
    required Profile profile,
    required double? restingHr,
    int? dayMinutes,
    String? deviceFamily,
    List<double?>? cadenceSpmPerMin,
  }) {
    if (!profile.hasCalorieAnchors) return null;
    // The active gate is a %HRR flex point, so it needs BOTH ends of the
    // reserve. No resting HR, no gate — and no gate means every wake minute
    // bills as active. Abstain, same as an absent ceiling below.
    if (restingHr == null) return null;
    // `dailyEnergy`'s flex gate is a fraction of HRmax, so an absent ceiling is
    // an absent gate — the whole triple abstains rather than bill a day against
    // some other strap's number. See hr_max.dart.
    final hrmax = estimatedMaxHr(profile.ageYears, deviceFamily,
        entered: profile.enteredMaxHr);
    if (hrmax == null) return null;
    final heightCm = profile.heightCm;
    if (heightCm == null) return null;
    // Off-skin samples are the package's 0 sentinel; billing them would credit
    // lost contact at the resting rate. The cadence series is filtered in the
    // SAME pass: `dailyEnergy` aligns the two by index, so dropping an HR
    // entry without dropping its cadence would price every later cadence
    // against the wrong minute.
    if (cadenceSpmPerMin != null &&
        cadenceSpmPerMin.length != wakeHrPerMin.length) {
      // A caller bug, but a derive pass is not the place to throw: no cadence
      // beats a misaligned one, and the HR half of the figure is still real.
      cadenceSpmPerMin = null;
    }
    final hr = <double>[];
    final cadence = cadenceSpmPerMin == null ? null : <double?>[];
    for (var i = 0; i < wakeHrPerMin.length; i++) {
      if (wakeHrPerMin[i] <= 0) continue;
      hr.add(wakeHrPerMin[i]);
      cadence?.add(cadenceSpmPerMin?[i]);
    }
    if (hr.isEmpty) return null;
    final e = ana.Calories.dailyEnergy(
      hr,
      profile: ana.WorkoutUserProfile(
        weightKg: profile.weightKg!,
        heightCm: heightCm,
        age: profile.ageYears!.toDouble(),
        sex: _workoutSex(profile.sex),
      ),
      hrmax: hrmax,
      restingHr: restingHr,
      dayMinutes: dayMinutes ?? 1440,
      cadenceSpmPerMin: cadence,
    );
    // Anchors that cannot define an active gate are an ABSENT day's energy,
    // not a day billed entirely as active. `dailyEnergy` abstains; so does the
    // day, which is what every other caller of this method already expects.
    if (e == null) return null;
    return (
      active: e.active,
      basal: e.basal,
      total: e.total,
      walking: e.walking,
    );
  }

  /// Every whole clock minute (`epochSec ~/ 60`) of a night whose per-second
  /// [stages], starting at [onsetSec], are all sleep. A minute with any wake or
  /// unobserved second is not in it, so a walk to the bathroom keeps its steps.
  @visibleForTesting
  static Set<int> asleepMinutes(List<String> stages, int onsetSec) {
    if (onsetSec <= 0) return const {};
    final seconds = <int, int>{};
    for (var i = 0; i < stages.length; i++) {
      if (stages[i] == 'wake' || stages[i] == 'unobserved') continue;
      final k = (onsetSec + i) ~/ 60;
      seconds[k] = (seconds[k] ?? 0) + 1;
    }
    return {
      for (final e in seconds.entries)
        if (e.value == 60) e.key,
    };
  }

  /// [asleepMinutes] of a stored day's night: the `series.hypnogram` segments
  /// in its [payloadJson], inside its own window [span]. A second no segment
  /// covers is unobserved.
  @visibleForTesting
  static Set<int> storedAsleepMinutes(
      Object? payloadJson, ({int startSec, int endSec}) span) {
    final n = span.endSec - span.startSec;
    final stages = List.filled(n, 'unobserved');
    for (final seg in hypnogramRowsOf('', payloadJson)) {
      final start = seg['start_ts'], end = seg['end_ts'], stage = seg['stage'];
      if (start is! num || end is! num || stage is! String) continue;
      final from = (start.toInt() - span.startSec).clamp(0, n);
      final to = (end.toInt() - span.startSec).clamp(0, n);
      if (to > from) stages.fillRange(from, to, stage);
    }
    return asleepMinutes(stages, span.startSec);
  }

  /// The `[startSec, endSec, steps]` spans both energy passes price walking
  /// off: the on-chip counter's own ticks per minute when it is the day's step
  /// answer (the same "counted more wins" as [_writeSteps]), else the windowed
  /// [live] ones. One source or the other, never both, and never added to the
  /// day's steps: that would count a walk twice.
  @visibleForTesting
  static List<List<int>> energyStepSpans(
    Substrate daySub,
    ResolvedDaySteps live, {
    StepCalibrationProfile? counterProfile,
    Set<int> asleepMinutes = const {},
  }) {
    final ticks = hardwareStepSpansFromCounter(
          daySub,
          cumulativeCounterModulus:
              ana.calibrationFor(_stepCounterModulus, daySub.deviceFamily),
          asleepMinutes: asleepMinutes,
          perMinute: true,
        ) ??
        const [];
    final raw = ticks.fold<int>(0, (a, s) => a + s.steps);
    final counted = applyStepCalibration(raw, counterProfile);
    if (counted > live.total) {
      return [
        for (final s in _scaleSpans(ticks, raw, counted))
          [s['start_ts']!, s['end_ts']!, s['steps']!],
      ];
    }
    return [
      for (final s in live.spans) [s.startTs, s.endTs, s.steps],
    ];
  }

  /// The whole activity half of a day: wake features, then the real-pedometer
  /// step and movement overrides, applied to [bundle] and [scalars] in the
  /// order production applies them. Returns the wake-features payload with the
  /// measured step count copied back in.
  ///
  /// Exists as one named method rather than three calls inline in
  /// [_computeDayBlocks] so a test can assert on the SCALAR PAIR a persisted
  /// day actually carries. The calorie invariant held in `wakeDayEnergy` and
  /// broke on the way out of it — a second `dailyEnergy` further down the
  /// sequence overwrote `calories_total` — and a test that only exercised the
  /// helper could not see that.
  @visibleForTesting
  static Map<String, dynamic> applyDayActivity({
    required Map<String, dynamic> bundle,
    required Map<String, dynamic> scalars,
    required Substrate daySub,
    required Profile profile,
    required int sleepOnsetSec,
    required int sleepOffsetSec,
    /// Local midnight opening this day, and the start of the NEXT local day —
    /// both from the day LABEL. `_DayBlocksInput.dayEndSec` is NOT this: it is
    /// the data edge (`daySub.lastTs + 1`), which is exactly the span-shaped
    /// denominator `_wearBlock` had to stop using. Passing it here would
    /// reinstate the bug under a different name.
    required int dayStartSec,
    required int dayCalendarEndSec,
    required int dataNowSec,
    List<double> plannerEdges = const [],
    double? restingHr,
    List<double> rhrHistory = const [],
    double? dynFloorG,
    int liveStepsReal = 0,
    int liveStepsFromStrap = 0,
    int? wearableSteps,
    int dynHistoryDays = 0,
    List<List<int>> stepSpans = const [],
    /// This day's `sessions` rows (`LocalDb.sessionsInRange`), for the
    /// zero-coverage credit below. Defaults to none — every existing caller
    /// keeps its old behaviour until it is threaded through.
    List<Map<String, dynamic>> sessions = const [],
    /// Step-counter calibration, read by the caller; null = uncalibrated.
    StepCalibrationProfile? counterProfile,
    int counterWearing = Wearing.wrist,
    /// Minutes the night scored as sleep, whose counter ticks are not steps.
    Set<int> asleepMinutes = const {},
    /// Onset of tonight's sleep when it began before midnight, 0 = none. See
    /// `PreparedDerivationDay.tonightSleepOnsetSec`.
    int tonightSleepOnsetSec = 0,
    /// Prior days' `quiet_hrr`, strictly before this one (see
    /// [_BaselineHistoryCache.valuesBefore]). Fewer than three valid values
    /// and strain abstains.
    List<double> quietHrrHistory = const [],
  }) {
    final motion = _motionMinutes(daySub);
    final wake = _buildWakeDayFeatures(
      daySub,
      profile,
      plannerEdges: plannerEdges,
      motion: motion,
      sleepOnsetSec: sleepOnsetSec,
      sleepOffsetSec: sleepOffsetSec,
      tonightSleepOnsetSec: tonightSleepOnsetSec,
      dayStartSec: dayStartSec,
      dayCalendarEndSec: dayCalendarEndSec,
      dataNowSec: dataNowSec,
      restingHr: restingHr,
      rhrHistory: rhrHistory,
      dynFloorG: dynFloorG,
      stepSpans: stepSpans,
      quietHrrHistory: quietHrrHistory,
    );
    // ACTIVE ENERGY WORKOUT-GAP CREDIT. `wake['calories']` above is built
    // ENTIRELY from `daySub.hr` — the day's own continuous 1 Hz trace — and
    // never once reads `sessions`. A workout scores its OWN calorie figure
    // through a completely separate pipeline (`computeManualSessionStats` /
    // the live-tick accumulator, reconciled in `reconcileSessionScore`), so a
    // session whose window the band's PPG lost contact for — commonly a
    // wrist-gripping or arm-swinging one, e.g. lifting or a brisk walk, next
    // to a low-motion one like Pilates that keeps contact — can be fully
    // scored on its own summary card while contributing exactly nothing to
    // Active Energy, because that window is a real, total gap in `daySub.hr`.
    //
    // Credited ONLY when a session's window has ZERO real HR samples in
    // `daySub` — never a partial one — which is what makes this safe: a
    // window `daySub.hr` already priced any of is left alone, so this can
    // never double-bill a minute the trace already counted. A day the trace
    // produced no figure for at all is left absent, same as always — this
    // fills a gap in an existing number, it does not fabricate one.
    if (wake['calories'] != null && sessions.isNotEmpty) {
      var credited = 0.0;
      for (final s in sessions) {
        if (s['status'] != 'done') continue;
        if ((s['private'] as num?)?.toInt() == 1) continue;
        final sStart = (s['start_ts'] as num?)?.toInt();
        final sEnd = (s['end_ts'] as num?)?.toInt();
        final sCal = (s['calories'] as num?)?.toDouble();
        if (sStart == null ||
            sEnd == null ||
            sEnd <= sStart ||
            sCal == null ||
            sCal <= 0) {
          continue;
        }
        if (_hasHrCoverage(daySub, sStart, sEnd)) continue;
        credited += sCal;
      }
      if (credited > 0) {
        wake['calories'] = (wake['calories'] as num).toDouble() + credited;
        final total = wake['calories_total'];
        if (total != null) {
          wake['calories_total'] = (total as num).toDouble() + credited;
        }
        // Provenance for the envelope built in `_applyWakeDayFeatures` below —
        // without this, `calories_total`'s `inputs_used`/note would keep
        // claiming an hr_1hz-only figure while the emitted value silently
        // includes session-sourced kcal.
        wake['calories_session_credit'] = credited;
      }
    }
    // A day can't have less strain than a workout inside it. The two are
    // priced on different windows and baselines, and a logged strain-8 run
    // under a strain-3 day reads as a bug. Only a scored day is floored; an
    // abstaining one stays absent.
    wake['strain'] =
        strainFlooredAtSessions((wake['strain'] as num?)?.toDouble(), sessions);
    // The same "counted more wins" that picked [stepSpans] (energyStepSpans).
    final counterTicks = counterDeltasFromSubstrate(
      daySub,
      cumulativeCounterModulus:
          ana.calibrationFor(_stepCounterModulus, daySub.deviceFamily),
      asleepMinutes: asleepMinutes,
    );
    _applyWakeDayFeatures(
      bundle,
      scalars,
      wake,
      walkingFromCounter: counterTicks != null &&
          applyStepCalibration(counterTicks.total, counterProfile) >
              liveStepsReal,
    );
    _stepsAndEnergy(
      bundle,
      scalars,
      daySub,
      motion,
      profile,
      liveStepsReal,
      liveStepsFromStrap,
      dynFloorG,
      dynHistoryDays,
      counterProfile: counterProfile,
      counterWearing: counterWearing,
      asleepMinutes: asleepMinutes,
      wearableSteps: wearableSteps,
    );
    // `_stepsAndEnergy` just wrote `steps` — REAL pedometer counts from
    // `live_coverage`, band 100 Hz or phone, never an estimate. `wake` was
    // built before that ran and deliberately leaves `steps` null: the
    // early-read path has no gait-capable source of its own and must not invent
    // one. `wake` is what `_persistWakeDayFeatures` stores and what the Today
    // repository reads until the full day result exists, so copy the measured
    // count back in — otherwise Today shows no steps on a day that really was
    // measured. `calories_total` is NOT in this list any more: it is written
    // once, by `_applyWakeDayFeatures`, and is already in `wake`.
    final measuredSteps = scalars['steps'];
    if (measuredSteps != null) wake['steps'] = measuredSteps;
    return wake;
  }

  /// [strain], raised to the highest strain of a finished, non-private
  /// session in [sessions]. Null stays null.
  @visibleForTesting
  static double? strainFlooredAtSessions(
    double? strain,
    List<Map<String, dynamic>> sessions,
  ) {
    if (strain == null) return null;
    var best = strain;
    for (final s in sessions) {
      if (s['status'] != 'done') continue;
      if ((s['private'] as num?)?.toInt() == 1) continue;
      final v = (s['strain'] as num?)?.toDouble();
      if (v != null && v.isFinite && v > best) best = v;
    }
    return best;
  }

  /// [curve] (`series.strain_curve`, `{t, v}` points) with each point raised
  /// to the strain of every finished, non-private session that had ENDED by
  /// then — the same sessions [strainFlooredAtSessions] lifts the headline to.
  /// Without this the headline could read 0.6 above a line pinned at 0 all
  /// day. A session ending after the last point adds one point at its end
  /// (capped at [capSec]) so the line still finishes on the headline. An
  /// empty curve stays empty: there is no HR build-up to draw.
  @visibleForTesting
  static List<Map<String, dynamic>> strainCurveFlooredAtSessions(
    List curve,
    List<Map<String, dynamic>> sessions, {
    int? capSec,
  }) {
    final points = <Map<String, dynamic>>[
      for (final p in curve.whereType<Map>())
        if (p['t'] is num && p['v'] is num)
          <String, dynamic>{'t': p['t'], 'v': p['v']},
    ];
    if (points.isEmpty) return points;
    final floors = <(int, double)>[];
    for (final s in sessions) {
      if (s['status'] != 'done') continue;
      if ((s['private'] as num?)?.toInt() == 1) continue;
      final v = (s['strain'] as num?)?.toDouble();
      final end = (s['end_ts'] as num?)?.toInt();
      if (v == null || !v.isFinite || end == null) continue;
      floors.add((end, v));
    }
    if (floors.isEmpty) return points;
    floors.sort((a, b) => a.$1.compareTo(b.$1));
    var fi = 0;
    var floor = double.negativeInfinity;
    for (final p in points) {
      final t = (p['t'] as num).toInt();
      while (fi < floors.length && floors[fi].$1 <= t) {
        if (floors[fi].$2 > floor) floor = floors[fi].$2;
        fi++;
      }
      if (floor > (p['v'] as num)) p['v'] = floor;
    }
    var lastT = (points.last['t'] as num).toInt();
    var lastV = (points.last['v'] as num).toDouble();
    for (; fi < floors.length; fi++) {
      final (end, v) = floors[fi];
      if (v <= lastV) continue;
      final t = capSec != null && end > capSec ? capSec : end;
      if (t <= lastT) {
        points.last['v'] = v;
      } else {
        points.add(<String, dynamic>{'t': t, 'v': v});
        lastT = t;
      }
      lastV = v;
    }
    return points;
  }

  static void _applyWakeDayFeatures(
    Map<String, dynamic> bundle,
    Map<String, dynamic>? scMap,
    Map<String, dynamic> wake, {
    bool walkingFromCounter = false,
  }) {
    final activeMin = (wake['active_min'] as num?)?.toDouble();
    if (activeMin != null) scMap?['active_min'] = activeMin;
    // STRAIN IS WRITTEN EVEN WHEN NULL — same rule as `steps`. This is the
    // recompute every surface reads (home tile, strain detail, metric_series,
    // the coach), so an abstaining day must ERASE what a previous derive wrote,
    // not leave it standing: days built before v68 carry a strain computed off
    // a daytime "resting" HR, and `if (strain != null)` kept exactly those.
    final strain = (wake['strain'] as num?)?.toDouble();
    scMap?['strain'] = strain;
    // Same rule for the two figures that ride with it: a re-derive that now
    // abstains must erase what the last one wrote. `quiet_hrr` is this day's
    // own quiet level — it feeds LATER days' strain baselines, never this
    // day's — and `trimp_net` is the load earned above it, the per-day input
    // a training-load (CTL/ATL) read wants instead of gross TRIMP.
    scMap?['quiet_hrr'] = (wake['quiet_hrr'] as num?)?.toDouble();
    scMap?['trimp_net'] = (wake['trimp_net'] as num?)?.toDouble();
    final basis = wake['strain_basis'];
    if (basis == null) {
      bundle.remove('strain_basis');
    } else {
      bundle['strain_basis'] = basis;
    }
    final calories = (wake['calories'] as num?)?.toDouble();
    if (calories != null) scMap?['calories'] = calories;
    final steps = (wake['steps'] as num?)?.toDouble();
    if (steps != null) scMap?['steps'] = steps;
    final caloriesTotal = (wake['calories_total'] as num?)?.toDouble();
    if (caloriesTotal != null) scMap?['calories_total'] = caloriesTotal;
    // The TDEE block is published HERE, from the same `wakeDayEnergy` result
    // that produced the two scalars above. `_stepsAndEnergy` used to emit it
    // from a SECOND `ana.Calories.dailyEnergy` call of its own — differently
    // gated, and over the whole 1440-minute day rather than the covered span —
    // so it silently overwrote `calories_total` with a figure that did not
    // belong to the same estimate as `calories`. `total - active` then handed
    // the Health export a basal that was wrong by tens of kcal/day in either
    // direction. One pass, one block.
    //
    // `calories_basal` is the third component of that one pass, and its
    // consumer is the `basal` field just below: publishing the figure the pass
    // actually produced, rather than re-deriving it as `total - active`, is
    // what makes the Health export's subtraction and this block agree by
    // construction instead of by arithmetic luck. It is deliberately NOT copied
    // into `scMap` — `day_result` carries the two scalars the app and the
    // export read, and a third one with no reader is a thing to keep in sync
    // for nothing.
    final caloriesBasal = (wake['calories_basal'] as num?)?.toDouble();
    if (caloriesTotal != null && calories != null && caloriesBasal != null) {
      // Disclosed only when it actually priced something: an input listed on a
      // day it contributed nothing to would claim pedometer coverage the day
      // may not have.
      final walking = (wake['calories_walking'] as num?)?.toDouble() ?? 0.0;
      final sessionCredit =
          (wake['calories_session_credit'] as num?)?.toDouble() ?? 0.0;
      bundle['calories_total'] = <String, dynamic>{
        'value': caloriesTotal.round(),
        'active': calories.round(),
        'basal': caloriesBasal.round(),
        'confidence': 0.5,
        'tier': 'ESTIMATE',
        'inputs_used': [
          'hr_1hz',
          'profile',
          if (walking > 0)
            walkingFromCounter
                ? 'band_step_counter'
                : 'live_coverage_pedometer',
          if (sessionCredit > 0) 'saved_session_calories',
        ],
        'note': 'total daily energy: Mifflin BMR floor over the covered day + '
            'active Keytel surplus over the wake span (HR-flex)'
            '${walking > 0 ? ' + measured-cadence walking term '
                '(Moore 2021, ${walking.round()} kcal)' : ''}'
            '${sessionCredit > 0 ? ' + workout-gap session calories '
                '(PPG lost the window, ${sessionCredit.round()} kcal)' : ''}',
      };
    }
    // WHY each of the above is absent, per figure. This recompute is the answer
    // every surface reads for the figures it owns, so its reasons win. NOTE
    // `bundle` here is the isolate's PATCH map, not the pure pipeline's bundle
    // — the two are merged at the `bundle.addAll(blocks.bundlePatch)` call
    // site, and that merge is where `trimp` and `zones` (the pipeline's alone;
    // nothing here recomputes them) are carried across.
    bundle['absent_notes'] = <String, String>{
      for (final e in ((wake['absent_notes'] as Map?) ?? const {}).entries)
        e.key.toString(): e.value.toString(),
    };
    bundle['activity'] = wake['activity'];
    bundle['activity_curve'] = wake['activity_curve'];
    bundle['hr_stats'] = wake['hr_stats'];
    bundle['wear'] = wake['wear'];
  }

  /// The personal movement floor, estimated ONCE and then frozen.
  ///
  /// Returns the persisted value if one exists. Otherwise, once enough trailing
  /// `dyn_p90` days have accumulated, commits the median and returns it. Below
  /// that it returns null and the estimator abstains — deliberately, since a
  /// constant fallback is the exact failure this design removes.
  ///
  /// Why frozen: the floor is derived from the same signal it thresholds, so a
  /// continuously-recomputed floor tracks the user and reports a near-constant
  /// number regardless of behaviour (measured: 37 active minutes at 1x, 1.5x,
  /// 2x AND 3x activity, versus 23 -> 254 with a frozen floor).
  ///
  /// ORDER-INDEPENDENCE. The floor is ONE persisted scalar shared by every day,
  /// but `run()` dispatches days NEWEST-FIRST through a concurrent worker pool,
  /// so this read-modify-write is reached by several days at once. Four things
  /// keep the outcome from depending on which worker finishes last:
  ///
  ///   1. `_floorLock` serializes the whole read/decide/write, so two days can
  ///      never both observe "nothing stored" and both commit.
  ///   2. `daysSinceFrozen` is clamped at 0 (see [mfp.daysSinceFrozen]), so a
  ///      backfill day never reads as a stale floor and never triggers a
  ///      re-freeze just for being old.
  ///   3. `mayCommitFloorOn` stops an older day overwriting a newer freeze.
  ///   4. The first freeze ignores dayId: it is built from the enrollment days
  ///      themselves, so the lock order cannot pick its history or frozenOn.
  ///
  /// Without these, a `kAlgoVersion` bump — which this very change forces —
  /// would re-derive the whole retained window and let sweep order decide every
  /// day's `active_min`. That is precisely what `_BaselineHistoryCache`'s own
  /// contract forbids for baselines.
  static Future<double?> _frozenMovementFloor(
    _BaselineHistoryCache history,
    String dayId,
  ) =>
      _floorLock.run(() => _resolveMovementFloor(history, dayId));

  /// Serializes the shared-floor read-modify-write across concurrent day
  /// workers. See [_frozenMovementFloor].
  static final _AsyncLock _floorLock = _AsyncLock();

  /// Serializes [updateStepCalibration]'s bank-then-refit across day workers.
  static final _AsyncLock _stepCalibrationLock = _AsyncLock();

  static Future<double?> _resolveMovementFloor(
    _BaselineHistoryCache history,
    String dayId,
  ) async {
    final stored = await LocalDb.getMovementFloor();
    final hist = history.valuesBefore('dyn_p90', dayId);

    if (stored != null) {
      // Re-freeze only on a real change of scale, never on elapsed time alone.
      //
      // NOTE on the unwired signals: `shouldRefreezeFloor` also accepts
      // `deviceChanged` and `wristChanged`, and edge has no reliable source for
      // either yet (no persisted device identity, no wrist-selection history),
      // so they are deliberately NOT passed rather than passed as a fabricated
      // `false` that reads like a checked condition. `wearGapDays` IS
      // derivable — a run of days with no `dyn_p90` row means the band was not
      // worn — so it is computed and passed.
      final refreeze = ana.shouldRefreezeFloor(
        daysSinceFrozen: mfp.daysSinceFrozen(
          frozenOn: stored.frozenOn,
          dayId: dayId,
        ),
        wearGapDays: mfp.wearGapDays(
          have: history.datesFor('dyn_p90'),
          dayId: dayId,
        ),
      );
      if (!refreeze) return stored.floorG;

      // A re-freeze that CANNOT be satisfied must not destroy what we have.
      // Falling through to enrollment with thin history would return null and
      // make `active_min` vanish for the day — and that is reachable exactly
      // when re-freezing matters most (an old floor on a user whose recent
      // `dyn_p90` history was pruned or is sparse). Keep serving the existing
      // floor until a replacement can actually be computed.
      if (hist.length < ana.enrollmentDaysForFrozenFloor) return stored.floorG;

      // REACHABLE, and this is the case it exists for: an OLD backfill day that
      // trips the re-freeze rule (a 30-day wear gap before it is the common
      // one) and has enough prior history to recompute. Without this it would
      // overwrite the freeze a NEWER day just established, and since the sweep
      // runs newest-first and concurrently, sweep order would decide the floor.
      // A backfill day may CONSUME the shared floor; it may never move it.
      if (!mfp.mayCommitFloorOn(frozenOn: stored.frozenOn, dayId: dayId)) {
        return stored.floorG;
      }
    } else if (hist.length < ana.enrollmentDaysForFrozenFloor) {
      // Still enrolling, and nothing stored to fall back on. Return null so the
      // metric abstains and says so, rather than shipping a threshold we have
      // already proven will be re-derived.
      return null;
    }

    // The FIRST freeze is built from the enrollment days themselves — the
    // first `enrollmentDaysForFrozenFloor` stored values, frozen on the day
    // after the last of them — not from whichever day's worker got the lock
    // first. That is the floor a day-by-day install freezes, and it does not
    // depend on dayId, so a concurrent backlog lands on the same one.
    var basis = hist;
    var frozenOn = dayId;
    if (stored == null) {
      final first =
          history.leading('dyn_p90', ana.enrollmentDaysForFrozenFloor);
      basis = [for (final v in first) v.value];
      frozenOn = dayLabelBefore(first.last.date, -1) ?? dayId;
    }
    final floor = ana.personalDynFloorFromDailySummaries(basis);
    if (floor == null) return stored?.floorG;
    await LocalDb.putMovementFloor(
      floorG: floor,
      frozenOn: frozenOn,
      days: basis.length,
    );
    if (kDebugMode) {
      debugPrint('[derive] movement floor FROZEN at '
          '${floor.toStringAsFixed(4)} g from ${basis.length} days ($frozenOn)');
    }
    return floor;
  }

  /// Write the day's step count. REAL PEDOMETER MEASUREMENTS ONLY.
  ///
  /// The 1 Hz substrate contributes NOTHING here and must never do so again.
  /// The removed estimate multiplied 1 Hz "active minutes" by a walking cadence
  /// band; on a real user day it reported 2,645 steps against a true count
  /// under 400. Both halves of that conversion are invalid at 1 Hz:
  ///   * cadence is not identifiable (gait 1.4-2.3 Hz is sub-Nyquist; 80/100/
  ///     140/160 spm all alias to the same 0.333 Hz), and
  ///   * the minutes counted were never specifically ambulation — at the wrist,
  ///     arm work out-accelerates walking (stirring ~104 mg, chopping ~139 mg
  ///     vs walking ~66 mg ENMO), which is why wrist devices are documented
  ///     emitting 22-27 false steps/min during dishes and driving (O'Connell
  ///     2017) while missing slow walking at sensitivity 0.05.
  /// Two errors of OPPOSITE sign: no gain constant fixes both.
  ///
  /// So `steps` is absent unless something that can actually see gait measured
  /// it: the Tier A 100 Hz pedometer, or the phone's own pedometer (both land
  /// in `live_coverage`). No real source -> no number.
  ///
  /// Called BEFORE the movement-substrate guards, because it depends on none of
  /// them — see the call site.
  ///
  /// [bandSteps] is the gen5 strap's OWN pedometer total for the day (see
  /// [hardwareStepsFromCounter]) — a genuine on-wrist gait counter, not a 1 Hz
  /// inference, so it outranks the phone. Null on every gen4 day, and on a gen5
  /// day whose records predate schema v34; that is the absent case, not zero.
  ///
  /// [profile] scales the counter total (null/uncalibrated = raw); [wearing]
  /// is the placement it was learned for, 0 when refused for this day.
  static void _writeSteps(
    Map<String, dynamic> bundle,
    Map<String, dynamic>? scMap,
    int liveStepsReal, {
    int liveStepsFromStrap = 0,
    int? wearableSteps,
    CounterDeltas? counter,
    StepCalibrationProfile? profile,
    int wearing = Wearing.wrist,
    List<({int startTs, int endTs, int steps})>? bandSpans,
  }) {
    // THE SOURCE LADDER, and where each rung is actually decided.
    //
    // Rungs 1 (band 100 Hz) and 3 (phone) are WINDOWED and were already settled
    // before this ran: `LocalDb.resolvedStepsForDay` walked the day's spans and
    // gave each one to the best source that covered it, so `liveStepsReal` is
    // already a sum of resolved spans and `liveStepsFromStrap` is the band's
    // share of it. Nothing here re-decides that.
    //
    // Rung 2, the gen5 ON-CHIP COUNTER, cannot join that sum honestly. It is a
    // cumulative u16 with no midnight reset (`hardwareStepsFromCounter`
    // differences it across the day's records). Its deltas do carry times, one
    // per record, so the day screen gets hourly `spans` off them; but adding
    // it to the windowed spans would double-count every walk the other two
    // already counted. So it stays a
    // WHOLE-DAY ALTERNATIVE: whichever of the two whole-day answers counted
    // MORE wins. Unconditional counter precedence is the old bug (622 steps
    // published over the phone's 18,856 on a day the strap synced for part
    // of); "counter only when nothing else counted" was the next one: a
    // 53-step manual walk hid the chip's 6,164 for the whole day. Neither
    // answer adds to the other, so nothing is double-counted.
    // ponytail: max undercounts a day split between disjoint sources; the
    // upgrade is windowed total + counter ticks outside those windows
    // (`counterTicksPerWindow`).
    final strap = liveStepsFromStrap.clamp(0, liveStepsReal);
    final phone = liveStepsReal - strap;
    final rawBand = counter?.total;
    final calibratedBand =
        rawBand == null ? null : applyStepCalibration(rawBand, profile);
    final useBand = calibratedBand != null &&
        calibratedBand > 0 &&
        calibratedBand > liveStepsReal;
    // Rung 2b, the active wearable's OWN pedometer total for the day (a
    // count it measured, served as the day's steps by owner decision
    // 2026-11-22): a whole-day answer like the chip counter, so it joins the
    // same max rather than the windowed sum (adding it would count every walk
    // the phone also counted twice).
    final wearable = wearableSteps != null && wearableSteps > 0
        ? wearableSteps
        : null;
    final useWearable = wearable != null &&
        wearable > (useBand ? calibratedBand : liveStepsReal);
    final steps = useWearable
        ? wearable
        : useBand
            ? calibratedBand
            : liveStepsReal;
    final calibrated =
        useBand && !useWearable && profile != null && profile.isCalibrated;
    final haveRealSteps = steps > 0;
    if (haveRealSteps) {
      scMap?['steps'] = steps.toDouble();
    } else {
      scMap?.remove('steps');
    }
    bundle['steps'] = <String, dynamic>{
      'value': haveRealSteps ? steps : null,
      'real_measured': liveStepsReal,
      // What the strap's own pedometer counted, independent of which source
      // won. Null (never 0) when this generation has no counter at all. Raw
      // ticks; `counter_calibration` carries the factor applied to `value`.
      'band_measured': rawBand,
      // The active wearable's own daily count, and whether it won.
      'wearable_measured': ?wearable,
      if (counter != null && wearing != 0)
        'counter_wearing': wearingName(wearing),
      if (calibrated)
        'counter_calibration': <String, dynamic>{
          'factor': profile.factor,
          'n_days': profile.nDays,
        },
      if (counter != null)
        'counter_coverage': <String, dynamic>{
          'samples': counter.sampleCount,
          'gap_seconds': counter.gapSeconds,
          'dropped_boundaries': counter.droppedBoundaries,
        },
      // When the on-chip counter is the day's answer, WHEN it counted: hourly
      // spans off the counter's own per-record times, scaled by the same
      // factor as `value` and summing to it exactly.
      if (useBand && !useWearable && bandSpans != null)
        'spans': _scaleSpans(bandSpans, rawBand!, calibratedBand),
      // WHICH SENSOR COUNTED WHAT, so a screen can say so instead of implying
      // the phone's count came off the wrist or the other way round. Only the
      // keys that contributed are present — a zero here would read as "that
      // sensor was there and counted nothing", which is a different claim.
      'by_source': haveRealSteps
          ? <String, int>{
              // What the chip counted, not the scaled value: the factor is
              // in `counter_calibration`.
              if (useWearable)
                'wearable': wearable
              else if (useBand)
                'strap_counter': rawBand!
              else ...{
                if (strap > 0) 'strap': strap,
                if (phone > 0) 'phone': phone,
              },
            }
          : const <String, int>{},
      'source': !haveRealSteps
          ? null
          : useWearable
              ? 'wearable'
              : useBand
              ? 'strap_counter'
              : (strap > 0 && phone > 0)
                  ? 'mixed'
                  : (strap > 0 ? 'strap' : 'phone'),
      'confidence': haveRealSteps
          ? (useBand && !useWearable ? stepCounterConfidence(profile) : 0.9)
          : 0.0,
      // NO TIER ON AN ABSENT METRIC. `ESTIMATE` here was actively wrong in two
      // ways: this code path never estimates anything (that is the whole point
      // of the change), and `Metric.parse` turns tier == ESTIMATE into
      // `beta: true`, which paints the estimate/beta badge onto a card that has
      // no number on it at all. `null` parses to `MetricTier.unknown`, which is
      // what "we did not measure this" actually is. `ABSENT` is deliberately
      // NOT invented: `Tier.all` in analytics is a closed set of four published
      // grades and the edge must not widen it from here.
      'tier': haveRealSteps ? 'HIGH' : null,
      // Likewise, nothing was used when nothing was measured.
      // NAMES THE SENSOR, not the table it came out of. `live_coverage_pedometer`
      // was the storage location and covered both the wrist and the pocket,
      // which is the one distinction the ladder exists to preserve. The UI
      // reads these to label the card.
      'inputs_used': !haveRealSteps
          ? const <String>[]
          : useWearable
              ? const ['wearable_pedometer']
          : useBand
              ? const ['band_step_counter']
              : <String>[
                  if (strap > 0) 'band_pedometer_100hz',
                  if (phone > 0) 'phone_pedometer',
                ],
      'note': haveRealSteps
          ? (useWearable
              ? 'the wearable\'s own daily step count, as it counted it; used '
                  'whole when it counted more than the other sensors, never '
                  'added to them'
              : useBand
              ? 'the strap\'s own on-chip pedometer, summed from its cumulative '
                  'counter; wrapped and reset boundaries contribute nothing '
                  'rather than a guess'
                  '${calibrated ? '; scaled by ${profile.factor.toStringAsFixed(2)} '
                      'from ${profile.nDays} days your phone counted alongside '
                      'it' : ''}'
              : (strap > 0 && phone > 0)
                  ? 'counted over measured windows only, each window by the '
                      'better sensor that was actually recording it — the '
                      'strap while it streamed, your phone the rest of the '
                      'time. Overlaps are counted once, and time no sensor '
                      'covered is not counted rather than estimated'
                  : 'real pedometer count over measured windows only; time '
                      'outside those windows is not counted rather than '
                      'estimated')
          : 'no step count: nothing that can resolve gait measured this day. '
              'A 1 Hz wrist stream cannot count steps, so no number is shown '
              'instead of an invented one',
    };
  }

  /// [spans] (raw counter ticks summing to [raw]) as bundle maps rescaled to
  /// sum to exactly [target]: cumulative rounding, so no step is lost or added.
  static List<Map<String, int>> _scaleSpans(
      List<({int startTs, int endTs, int steps})> spans, int raw, int target) {
    var cum = 0;
    var placed = 0;
    return [
      for (final s in spans)
        () {
          cum += s.steps;
          final upTo = raw <= 0 ? 0 : (cum * target / raw).round();
          final n = upTo - placed;
          placed = upTo;
          return {'start_ts': s.startTs, 'end_ts': s.endTs, 'steps': n};
        }(),
    ];
  }

  /// STEPS (real pedometer counts ONLY) + movement minutes + total daily energy
  /// (TDEE), written into the bundle's `steps`/`movement` blocks + `scalars`.
  ///
  /// Steps = [liveStepsReal] and nothing else — the pedometer counts banked in
  /// `live_coverage` by a source that can actually resolve gait (the band's
  /// 100 Hz AN-2554 stream, or the phone's own pedometer). Time outside those
  /// windows is NOT counted and NOT estimated: with no real count the day has
  /// no step number at all. See the long note at the call site for why the old
  /// 1 Hz estimate was removed rather than recalibrated.
  ///
  /// Movement minutes are a separate, explicitly non-locomotion activity index
  /// computed over the whole day. Best-effort. Calories are NOT computed here —
  /// `_applyWakeDayFeatures` owns them, from one `wakeDayEnergy` pass.
  static void _stepsAndEnergy(
    Map<String, dynamic> bundle,
    Map<String, dynamic>? scMap,
    Substrate daySub,
    List<ana.MotionMinute> motion,
    Profile profile,
    int liveStepsReal,
    int liveStepsFromStrap,
    double? dynFloorG,
    int dynHistoryDays, {
    StepCalibrationProfile? counterProfile,
    int counterWearing = Wearing.wrist,
    Set<int> asleepMinutes = const {},
    int? wearableSteps,
  }) {
    try {
      // STEPS FIRST — they depend on NOTHING from the band substrate.
      //
      // `liveStepsReal` comes from `live_coverage`, i.e. the phone pedometer or
      // a live 100 Hz session. Both of the guards below protect the 1 Hz
      // MOVEMENT computation, and if the step assignment sat after them a day
      // with real measured phone steps but a thin band substrate (a day the
      // band barely synced, or a fresh install) would silently report no steps
      // at all — discarding a real measurement because an unrelated signal was
      // missing. Assign steps before anything can return early.
      // The strap's own pedometer, when this strap has one (gen5). Read off
      // `daySub` — already sliced to this calendar day — so the first record's
      // delta against yesterday's last is not carried across the boundary.
      final counter = counterDeltasFromSubstrate(
        daySub,
        cumulativeCounterModulus:
            ana.calibrationFor(_stepCounterModulus, daySub.deviceFamily),
        asleepMinutes: asleepMinutes,
      );
      _writeSteps(
        bundle,
        scMap,
        liveStepsReal,
        liveStepsFromStrap: liveStepsFromStrap,
        wearableSteps: wearableSteps,
        counter: counter,
        profile: counterProfile,
        wearing: counterWearing,
        bandSpans: hardwareStepSpansFromCounter(
          daySub,
          cumulativeCounterModulus:
              ana.calibrationFor(_stepCounterModulus, daySub.deviceFamily),
          asleepMinutes: asleepMinutes,
        ),
      );

      if (daySub.length < 60) return;
      if (motion.isEmpty) return;

      // This day's own contribution to the personal floor, persisted to
      // metric_series so tomorrow's derive can anchor on it. Null for a day too
      // thin to summarise — we store nothing rather than a fabricated level.
      final dynSummary = ana.dailyDynSummary(motion);
      if (dynSummary != null) scMap?['dyn_p90'] = dynSummary;

      // MOVEMENT MINUTES run over the WHOLE day — no coverage exclusion.
      //
      // Minutes covered by a pedometer window used to be dropped here, because
      // steps were "real count over covered time + 1 Hz estimate over the rest"
      // and including both would double-count. That hybrid is gone: steps are
      // real-measured only and movement minutes are a separate quantity in a
      // different unit, so there is nothing to double-count. Excluding covered
      // minutes now would just silently under-report movement for exactly the
      // periods we know the user was active.
      final est = ana.dailyActiveMinutes(
        motion,
        personalDynFloorG: dynFloorG,
        // DAYS, and the parameter now says so. This used to be
        // `pooledMinutesAvailable`, a MINUTE count compared against a
        // 2000-minute floor, while every caller passed a day count — the
        // cold-start note read "have=3, need=2000" for a user three days in.
        // Analytics renamed it and now counts it against the 5-day floor it
        // was always describing.
        historyDaysAvailable: dynHistoryDays,
        // A CALENDAR DAY, as `enmoSeries` is given below. Without it the
        // coverage denominator is the worn SPAN, which excludes the unworn
        // ends: a day worn 4 h out of 24 published coverage 1.0.
        expectedMinutes: 1440,
      );
      final v = est.present ? est.value : null;

      // Movement minutes stay, as an explicitly non-locomotion activity index.
      //
      // IT DOES NOT WRITE `active_min`. That key is `_activeMinutes` — minutes
      // over the WAKE span where >20% of seconds showed a >5° z-angle change —
      // and this is ENMO bouts (≥3 min) over the FULL calendar day against a
      // personal g floor. Two algorithms, two windows, one key: `dailyActiveMinutes`
      // abstains until the floor freezes (~day 5), so the day it starts
      // answering, the user's 'active' trend stepped to a different quantity
      // with no change in behaviour — and stepped again on every re-freeze.
      // This figure is published under its own names, `movement` below and
      // `activity.movement_min`, and `active_min` has exactly one producer.
      bundle['movement'] = <String, dynamic>{
        'active_min': v?.activeMinutes,
        'bout_count': v?.boutCount,
        'dyn_floor_g': v?.dynFloorG,
        'coverage': v?.coverage,
        'confidence': est.present ? est.confidence : 0.0,
        'tier': 'ESTIMATE',
        // HR is NOT an input any more — the resting-HR gate was deleted in v56
        // after it changed active minutes by exactly zero on every day tested.
        'inputs_used': const ['dyn_amp_1hz', 'personal_dyn_floor'],
        'note': v == null
            ? (est.note ?? 'need_baseline')
            : 'minutes of sustained wrist movement — activity volume, NOT '
                'walking, and deliberately not converted to steps',
      };
      // ENERGY IS NOT COMPUTED HERE. `_applyWakeDayFeatures` has already
      // published `calories`, `calories_total` and the TDEE block from the
      // single `wakeDayEnergy` pass, and this method must not touch any of
      // them. It used to run a second, differently-gated `dailyEnergy` of its
      // own and overwrite `calories_total` with it, which broke the one thing
      // the pair is supposed to guarantee: that `calories_total - calories` is
      // the day's basal. See the note in `_applyWakeDayFeatures`.
    } catch (e) {
      if (kDebugMode) debugPrint('[derive] steps/energy skipped: $e');
    }
  }

  Future<void> _persistWakeDayFeatures({
    required String dayId,
    required Map<String, dynamic> wake,
  }) async {
    final payload = <String, dynamic>{'day_id': dayId, ...wake};
    await LocalDb.putWakeDayFeatures(
      dayId: dayId,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode(payload),
    );
  }

  static Map<String, dynamic> _buildWakeDayFeatures(
    Substrate daySub,
    Profile profile, {
    required List<double> plannerEdges,
    required List<ana.MotionMinute> motion,
    required int sleepOnsetSec,
    required int sleepOffsetSec,
    required int dayStartSec,
    required int dayCalendarEndSec,
    required int dataNowSec,
    double? restingHr,
    List<double> rhrHistory = const [],
    double? dynFloorG,
    List<List<int>> stepSpans = const [],
    int tonightSleepOnsetSec = 0,
    List<double> quietHrrHistory = const [],
  }) {
    final activeMin = _activeMinutes(daySub, sleepOnsetSec, sleepOffsetSec,
        tonightSleepOnsetSec: tonightSleepOnsetSec);
    final wear = _wearBlock(
      daySub,
      dayStartSec: dayStartSec,
      dayCalendarEndSec: dayCalendarEndSec,
      dataNowSec: dataNowSec,
    );
    final wakeSeries = _perMinuteMeanWake(
        daySub, sleepOnsetSec, sleepOffsetSec,
        tonightSleepOnsetSec: tonightSleepOnsetSec);
    final perMin = wakeSeries.hr;
    // The day's MEASURED walking cadence, minute-aligned to the same wake
    // buckets — from [energyStepSpans], so band/phone/counter overlap is
    // already settled and a step is never priced twice. Null minutes are
    // exactly the minutes nobody's pedometer covered.
    final wakeCadence = stepSpans.isEmpty
        ? null
        : cadenceSpmForMinutes(wakeSeries.keys, stepSpans);
    final dayHrValid = <double>[
      for (final h in daySub.hr)
        if (h > 0) h.toDouble(),
    ];
    // What each valid sample stands for, for the peak/trough below: a
    // wearable's reading is already a minute (or five) of averaged HR, while
    // 1 Hz seconds laid over its day stand for themselves. Null on a 1 Hz day.
    final hrCadence = ana.calibrationFor(kHrCadenceSec, daySub.deviceFamily);
    List<int>? dayHrCaps;
    if (hrCadence != null) {
      final ts = [
        for (var i = 0; i < daySub.hr.length && i < daySub.tsSec.length; i++)
          if (daySub.hr[i] > 0) daySub.tsSec[i],
      ];
      bool near(int a, int b) => (a - b).abs() <= kOneHzRunGapSec;
      dayHrCaps = [
        for (var i = 0; i < ts.length; i++)
          (i > 0 && near(ts[i], ts[i - 1])) ||
                  (i + 1 < ts.length && near(ts[i], ts[i + 1]))
              ? 1
              : hrCadence,
      ];
      if (dayHrCaps.length != dayHrValid.length) dayHrCaps = null;
    }
    // NEVER IMPUTE A PROFILE. These used to default to age 30 / 70 kg / sex 'm'
    // / RHR 60 "so new users still get Strain" — and the results were then
    // persisted as REAL scalars (strain, calories, calories_total, steps) into
    // day_result AND metric_series for someone who never entered a profile.
    // That is a fabricated number wearing a real number's clothes, and it
    // contradicts the never-impute contract the rest of this layer (and
    // `Profile`'s own doc, and the pure `onehz_pipeline` which already gates on
    // exactly these fields) enforces. A missing input now makes the DEPENDENT
    // metric absent — the UI already renders "—" correctly.
    // age/weight are read by `wakeDayEnergy` straight off the profile now, so
    // they are no longer unpacked here — TRIMP only needs the sex constant.
    final sex = profile.sex?.toLowerCase();
    // ONE definition (hr_max.dart): null when the age is unknown or not a
    // plausible age.
    final hrMax = estimatedMaxHr(profile.ageYears, daySub.deviceFamily,
        entered: profile.enteredMaxHr);
    final rhrForTrimp = restingHr ?? profile.restingHrManual?.toDouble();
    // THIS user's quiet-waking level, from PRIOR days only — the same list the
    // pure pipeline got, through the same analytics call, so both halves price
    // the day identically.
    final quiet = ana.personalQuietWakingHrr(quietHrrHistory);
    // TODAY's own quiet level — persisted for LATER days' baselines only. It
    // never scores today (that would subtract today's own living from itself).
    // Below `quietHrrTraitMinMinutes` wake minutes the day measured that
    // window, not ordinary living, and contributes nothing.
    // The level and the day are priced on the SAME slow resting HR, not this
    // morning's: a raised night would otherwise shrink every minute against a
    // level stored on calmer ones and score an ordinary day 0 (#471).
    final rhrStrain = ana.steadyRestingHr(rhrForTrimp, rhrHistory);
    final quietToday = (rhrStrain == null || hrMax == null)
        ? null
        : ana.dailyQuietWakingHrr(perMin,
            restingHr: rhrStrain,
            maxHr: hrMax,
            minMinutes: ana.quietHrrTraitMinMinutes);
    double? strain;
    ana.NetTrimp? net;
    // Why each absent activity figure is absent, in the order the gates below
    // apply. Absence is never a bare nothing here: the day carries its own
    // reason PER FIGURE so every caller can say what is missing instead of
    // showing a dash — or, worse, guessing (the Strain screen used to blame a
    // missing resting HR on a day that had one, because the only reason written
    // down was attached to a metric it does not read).
    //
    // Same order and same vocabulary as `deriveDayBundle`'s pure half, which
    // gates on exactly these inputs; the two must not disagree about WHY.
    final ceilingAbsent = hrMax != null
        ? null
        // An age stored before the profile forms checked it (a birth year, 0)
        // has no ceiling either, and it is the age that needs fixing, not the
        // strap.
        : profile.ageYears == null || !plausibleAgeYears(profile.ageYears!)
        ? needInputNote('age')
        // We know the age; we do not know what measured the HR, so we
        // have no ceiling to band it against.
        : ana.unknownFamilyNote(daySub.deviceFamily);
    String? strainAbsent = perMin.isEmpty
        ? needInputNote('wake_hr')
        : hrMax == null
        ? ceilingAbsent
            : dayHrValid.isEmpty
        ? needInputNote('hr_samples')
                : rhrForTrimp == null
        ? needInputNote('resting_hr')
                    : sex == null
        ? needInputNote('sex')
        : !quiet.present
        ? (quiet.note ?? kUnknownAbsenceNote)
        : null;
    // `wakeDayEnergy`'s own gates, named. It returns a bare null, so the reason
    // has to be reconstructed from the same inputs it reads — in its order.
    final caloriesAbsent = perMin.isEmpty
        ? needInputNote('wake_hr')
        // The whole energy pass is gated on having motion minutes to pro-rate
        // the basal floor over; a day with no accel never reaches it.
        : motion.isEmpty
        ? needInputNote('accel_1hz')
        : profile.ageYears == null
        ? needInputNote('age')
        : profile.weightKg == null
        ? needInputNote('weight_kg')
        : sex == null
        ? needInputNote('sex')
        // The %HRR flex gate needs a resting end too (nocturnal or entered).
        : rhrForTrimp == null
        ? needInputNote('resting_hr')
        : hrMax == null
        ? ceilingAbsent
        // Keytel does not read height; `dailyEnergy`'s ACTIVE
        // term nets out a Mifflin basal minute, which does.
        : profile.heightCm == null
        ? needInputNote('height_cm')
        // activeGateHr also refuses a resting HR outside (0, hrMax); a typed
        // one is not range-checked, so name it rather than blame the HR signal
        // or say none exists.
        : (!rhrForTrimp.isFinite || rhrForTrimp <= 0 || rhrForTrimp >= hrMax)
        ? needInputNote('resting_hr_range')
        // Past that the only refusal left is the 5x ceiling (no on-skin HR is the
        // wake_hr case above; perMin only holds on-skin minutes).
        : kEnergyCeilingNote;
    double? calories;
    double? steps; // stays null here — real counts only, see below
    double? movementMin;
    double? caloriesTotal;
    double? caloriesWalking;
    double? caloriesBasal;
    if (perMin.isNotEmpty && hrMax != null) {
      // TRIMP needs a resting HR that is actually RESTING — a NOCTURNAL reading
      // (`scalars.rhr_nocturnal`, sleep-window only) or one the user entered —
      // and a real sex constant. Both are in the Banister formula itself.
      // `restingHr` used to arrive as `scalars.rhr`, which falls back to
      // daytime HR when no sleep was detected: ~20 bpm high on the days it
      // fired, which shrinks the HR reserve and manufactures strain out of
      // sitting still. No resting HR of either kind now means NO STRAIN.
      if (dayHrValid.isNotEmpty &&
          rhrForTrimp != null &&
          sex != null &&
          quiet.present) {
        // Same sex normalisation the calorie path uses. This read `sex == 'f'`
        // alone, so a profile stored as 'female' (which the profile screen can
        // write) got female calorie coefficients and MALE TRIMP off the same
        // field. Banister publishes only two constants, so `nonbinary` has
        // nowhere else to go here.
        final sexEnum =
            _workoutSex(sex) == 'female' ? ana.Sex.female : ana.Sex.male;
        // Banister TRIMP ABOVE this user's quiet level over `perMin`, the wake
        // window. Exercise minutes (≥ 40 % HRR) are never offset by quiet ones,
        // so a quiet afternoon cannot cancel a morning run.
        net = ana.netTrimpAboveQuiet(
          perMin,
          restingHr: rhrStrain,
          maxHr: hrMax,
          quietHrr: quiet.value!.hrr,
          sex: sexEnum,
        );
        // The same map `strainScoreFromSeries` applies to the same NetTrimp —
        // one pass, and the persisted `trimp_net` and `strain` cannot come
        // from two different accumulations. (The calibrating confidence lives
        // on the pipeline's envelope; this half writes a bare scalar.)
        if (net != null) strain = ana.strainFromNetTrimp(net.net);
        // Every named input was there and the scorer still abstained. We do not
        // know why; saying so is the honest floor, and it is what the rule
        // "never a guessed cause" leaves when there is no cause to name.
        strainAbsent ??= strain == null ? kUnknownAbsenceNote : null;
      }
      // NO ZONES HERE. The day's `zones` are the pure pipeline's, binned on
      // the same `trainingZones` set as `zone_timeline`/`zone_source` beside
      // them. Recomputing them here off `estimatedMaxHr` alone drew
      // age-estimate bars under a footnote naming the measured ceiling.
      // Calories are NOT computed here any more. Active and total both come
      // from the single `wakeDayEnergy` pass below, off this same wake series —
      // scoring active separately here, without the basal netting, is exactly
      // how the two figures drifted apart.
    }
    if (motion.isNotEmpty) {
      // STEPS ARE NOT COMPUTED HERE. This is the EARLY-READ path (what Today
      // shows before the full day result exists), and there is no gait-capable
      // source available to it — the real pedometer counts live in
      // `live_coverage` and are summed by `_stepsAndEnergy`, which overwrites
      // this artifact moments later via the copy-back below.
      //
      // It used to seed `steps` from the 1 Hz estimate so Today had something
      // to show immediately. That is exactly the fabrication being removed:
      // "something to show" is not a reason to invent a measurement. `steps`
      // stays null here and Today renders no step figure until a real count
      // exists.
      //
      // Movement minutes ARE computable from 1 Hz and are emitted below.
      final movementMetric = ana.dailyActiveMinutes(
        motion,
        personalDynFloorG: dynFloorG,
        // Same calendar-day denominator as the other call site; `motion` is
        // built from the whole day substrate here too.
        expectedMinutes: 1440,
      );
      if (movementMetric.present && movementMetric.value != null) {
        movementMin = movementMetric.value!.activeMinutes.toDouble();
      }
      // Mifflin BMR floor + Keytel active surplus, in ONE pass, so `calories`
      // and `calories_total` are two components of the same estimate rather
      // than two separate ones.
      //
      // ACTIVE reads the WAKE series and TOTAL's basal floor reads the whole
      // covered day. Feeding the whole-day series to the active term bills
      // sleep as exercise: `dailyEnergy`'s flex gate is 0.50*HRmax, i.e. only
      // 79.5 bpm at age 70, so an older sleeper spends the night above it.
      // `dayMinutes` pro-rates the basal floor over the span actually covered,
      // so a partial day is not billed a full 24 h BMR.
      final energy = wakeDayEnergy(
        perMin,
        profile: profile,
        // The same anchor the TRIMP above is scored against — a nocturnal RHR
        // or the one the user entered, never a daytime fallback.
        restingHr: rhrForTrimp,
        dayMinutes: motion.length,
        deviceFamily: daySub.deviceFamily,
        cadenceSpmPerMin: wakeCadence,
      );
      if (energy != null) {
        calories = energy.active;
        caloriesTotal = energy.total;
        caloriesBasal = energy.basal;
        caloriesWalking = energy.walking;
      }
    }
    // Same peak, same smoothing as the pipeline's copy and as every workout
    // producer — see `hr_max.dart` and the note beside the pipeline's `hrStats`.
    // A bare max over raw 1 Hz let one PPG transient be the day's "Peak HR"
    // (#127).
    final dayHrInt = [for (final h in dayHrValid) h.round()];
    final age = profile.ageYears?.round();
    final hrStats = dayHrValid.isEmpty
        ? null
        : {
            'max': cadenceAwareMaxHrAt(dayHrInt, dayHrCaps, age: age)?.$1 ??
                dayHrValid.reduce(math.max).round(),
            'min': cadenceAwareMinHrAt(dayHrInt, dayHrCaps, age: age)?.$1 ??
                dayHrValid.reduce(math.min).round(),
            'avg': ana.mean(dayHrValid)?.round(),
          };
    return {
      'active_min': activeMin,
      'movement_min': movementMin,
      'strain': strain,
      'quiet_hrr': quietToday,
      'trimp_net': net?.net,
      // Publish one consistent snapshot for both interim and settled days.
      if (net != null && quiet.present && sex != null)
        'strain_basis': ?strainBasis(
          observed: perMin,
          scored: net,
          restingHr: rhrStrain,
          maxHr: hrMax,
          quietHrr: quiet.value!.hrr,
          sex: _workoutSex(sex) == 'female' ? ana.Sex.female : ana.Sex.male,
          lower: plannerEdges,
          asOf: wakeSeries.keys.last * 60,
          settled: quiet.value!.settled,
        ),
      if (plannerEdges.isEmpty) 'planner_no_zones': true,
      // Machine-readable reason `strain` is null (see `strainAbsent`). Null
      // when a strain WAS produced.
      'strain_absent': strain == null ? strainAbsent : null,
      // …and the same, per figure, for the rest of the activity family. A key
      // is present ONLY when that figure is absent. `_applyWakeDayFeatures`
      // merges this onto the bundle's `absent_notes`, which is what the serve
      // seam attaches to the value it hands a screen — see the note there.
      'absent_notes': <String, String>{
        if (strain == null) 'strain': strainAbsent ?? kUnknownAbsenceNote,
        if (hrMax == null && ceilingAbsent != null)
          'max_hr_used': ceilingAbsent,
        if (calories == null) 'calories': caloriesAbsent ?? kUnknownAbsenceNote,
        if (caloriesTotal == null)
          'calories_total': caloriesAbsent ?? kUnknownAbsenceNote,
      },
      'calories': calories,
      'steps': steps,
      'calories_total': caloriesTotal,
      // Carried alongside so the TDEE block can be published from the same pass
      // instead of being re-derived (or, as it once was, recomputed by a second
      // caller with different gating). Not a user-facing scalar: the Health
      // export derives basal as `calories_total - calories`, and this is here to
      // make sure that subtraction and this figure are the same number.
      'calories_basal': caloriesBasal,
      // How much of `calories` came from the measured-cadence walking term
      // rather than HR (0 when no pedometer coverage priced anything). Carried
      // for the TDEE block's disclosure — a figure whose provenance changed
      // must say so in `inputs_used`.
      'calories_walking': caloriesWalking,
      'wear_min': (wear['worn_min'] as num?)?.toDouble(),
      'activity': {
        'value': activeMin,
        'active_min': activeMin,
        'movement_min': movementMin,
        'confidence': 0.6,
        'tier': 'ESTIMATE',
        'inputs_used': const ['accel_1hz'],
        'note': 'minutes of wrist movement over wake (1 Hz). This is activity '
            'volume, NOT walking, and is never converted to steps: at the '
            'wrist, arm work registers as strongly as ambulation. Real step '
            'counts come only from the 100 Hz or phone pedometer',
      },
      'activity_curve': _activityCurve(daySub),
      'hr_stats': hrStats,
      'wear': wear,
    };
  }

  /// Active minutes over the WAKE span — a coarse 1 Hz movement proxy.
  ///
  /// NULL, not 0, when nothing was countable. A gen5 day (or a gen4
  /// R10-historical one) decodes 1 Hz records with no usable accel, so every
  /// second is skipped below and the loop falls out with `active == 0` — which
  /// published "0 active minutes" as a measurement for a fully-worn band.
  @visibleForTesting
  static int? debugActiveMinutes(
          Substrate s, int sleepOnsetSec, int sleepOffsetSec,
          {int tonightSleepOnsetSec = 0}) =>
      _activeMinutes(s, sleepOnsetSec, sleepOffsetSec,
          tonightSleepOnsetSec: tonightSleepOnsetSec);

  static int? _activeMinutes(
      Substrate s, int sleepOnsetSec, int sleepOffsetSec,
      {int tonightSleepOnsetSec = 0}) {
    if (s.length < 60) return null;
    return s
        .movingMinutes(
          skip: (t) =>
              (sleepOffsetSec > sleepOnsetSec &&
                  t >= sleepOnsetSec &&
                  t < sleepOffsetSec) ||
              // Tonight's sleep, begun before midnight: asleep, not waking.
              (tonightSleepOnsetSec > 0 && t >= tonightSleepOnsetSec),
        )
        ?.length;
  }

  static List<ana.MotionMinute> _motionMinutes(Substrate s) {
    final samples = <ana.AccelSample>[
      for (var i = 0; i < s.length; i++)
        ana.AccelSample(
          s.tsSec[i] * 1000.0,
          s.ax[i],
          s.ay[i],
          s.az[i],
          // Wear (HR locked) AND a real gravity vector — either missing makes
          // the second unusable for ENMO, not a still one.
          valid: s.hr[i] > 0 && s.accelPresentAt(i),
        ),
    ];
    // 1440 = a calendar day. Both callers pass the day substrate, and without
    // it `EnmoResult.coverage` divides by the SPAN of minutes that had a
    // sample — so a day worn 4 h out of 24 reported coverage 1.0. Only
    // `.minutes` is read here today; passing it keeps the result honest if
    // coverage is ever surfaced.
    //
    // gRef only feeds `enmo`, which nothing reads off these rows, so skip the
    // two day-length calibration sorts. Remove this before reading `.enmo`.
    return ana.enmoSeries(samples, gRef: 1.0, expectedMinutes: 1440).minutes;
  }

  /// See `workoutSex` in profile.dart — the one definition, shared with the
  /// pure pipeline, the live tick and manually logged sessions.
  static String _workoutSex(String? sex) => workoutSex(sex);

  // NOTE: `advanced_sleep` (`{present:false}`) is a constant stub emitted
  // inside [_computeDayBlocks] (the offloaded second half). If a real
  // AdvancedSleepStager pass is ever re-homed, put it back there so it stays
  // OFF the calling isolate. `detected_workouts` used to be listed here too and
  // is gone — see the note at its old site in [_computeDayBlocks].

  /// Per-5-min movement-level curve over the whole day ([{t, v}], v = fraction
  /// of seconds in the bucket with a ≥5° wrist-orientation change, 0..1). The
  /// honest 1 Hz movement signal (same basis as active-minutes) for the "Your
  /// day" Movement view. Sleep is NOT excluded — the curve naturally dips there.
  static List<Map<String, dynamic>> _activityCurve(Substrate s) {
    final n = s.length;
    if (n < 60) return const [];
    final ang = List<double>.filled(n, 0);
    for (var i = 0; i < n; i++) {
      ang[i] = ana.zAngle(s.ax[i], s.ay[i], s.az[i]);
    }
    const bucketSec = 300; // 5 min
    final move = <int, int>{}, tot = <int, int>{};
    for (var i = 1; i < n; i++) {
      // Absent accel is not stillness — see _activeMinutes.
      if (!s.accelPresentAt(i) || !s.accelPresentAt(i - 1)) continue;
      final b = s.tsSec[i] ~/ bucketSec;
      tot[b] = (tot[b] ?? 0) + 1;
      if ((ang[i] - ang[i - 1]).abs() > 5.0) move[b] = (move[b] ?? 0) + 1;
    }
    final out = <Map<String, dynamic>>[];
    final keys = tot.keys.toList()..sort();
    for (final b in keys) {
      out.add({
        't': b * bucketSec,
        'v': double.parse(((move[b] ?? 0) / tot[b]!).toStringAsFixed(3)),
      });
    }
    return out;
  }

  /// On/off-wrist segments over the day from RECORD PRESENCE — the runs,
  /// first/last on, longest off gap, worn minutes + time-coverage.
  ///
  /// Wear is whether a 1 Hz record EXISTS, not whether HR locked. The band logs
  /// to flash only while on-wrist (off-wrist it stops and emits WRIST_OFF), so a
  /// record means worn. The old `hr>0` rule misread normal daytime PPG drop-out
  /// (HR only locks on a still wrist with good optical contact — mostly SLEEP)
  /// as off-wrist, collapsing a 24 h-worn day to ~the sleep window (~7-8 h). Off
  /// periods are now GAPS in the record stream longer than [offGapSec].
  ///
  /// CAVEAT: this assumes the band does NOT keep logging while off-wrist. If a
  /// future firmware streams off-wrist records, add a skin-temp/motion on-body
  /// gate here (the substrate carries accel + skinTemp).
  ///
  /// THE DENOMINATOR IS THE DAY, NOT THE DATA. `coverage_pct` used to divide
  /// worn seconds by `last sample - first sample`, so a band worn 9-11am and
  /// nowhere else reported 100% — and `day_strain` renders that number as the
  /// sentence "The band saw N% of this day", which was then false. The span
  /// between the first and last record cannot answer a question about the day;
  /// only the day can.
  ///
  /// WHICH day, for a day still in progress: the ELAPSED part of it, not all 24
  /// hours. A day that is 40% over must not read as 60% missing — that would
  /// make every morning open on "the band saw 30% of this day" and re-teach the
  /// user to ignore the one number that is supposed to mean something. So the
  /// window is [dayStartSec, min(dataNowSec, dayCalendarEndSec)): for a finished
  /// past day that is the whole local day (23 h / 25 h on the two DST days,
  /// because both bounds come from the day LABEL, never from `+86400`), and for
  /// today it is midnight-to-now.
  ///
  /// [dataNowSec] is the DATA edge, not the wall clock, for the same reason
  /// finalization is: a day whose sync stopped at 14:00 has not been observed
  /// since, and charging the phone against wall-clock time would invent hours of
  /// "not worn" out of hours we simply have not received yet.
  ///
  /// The segments follow the same window. They used to start at the first
  /// record and stop at the last, so the hole from midnight to the first record
  /// was invisible — which would now contradict the coverage number sitting
  /// beside it. Leading and trailing holes are emitted as off-segments, so
  /// `sum(on segments) / observable == coverage_pct` exactly.
  static Map<String, dynamic> _wearBlock(
    Substrate s, {
    required int dayStartSec,
    required int dayCalendarEndSec,
    required int dataNowSec,
  }) {
    final observableEnd = math.min(
      math.max(dataNowSec, dayStartSec),
      math.max(dayCalendarEndSec, dayStartSec),
    );
    final observableSec = observableEnd - dayStartSec;
    final n = s.length;
    if (n == 0) {
      return {
        'segments': const [],
        'first_on': null,
        'last_on': null,
        'longest_off_min': 0,
        'worn_min': 0,
        // Zero here is a measurement — the day was derived and held no record.
        // Null only when there is no day to divide by at all (an unparseable
        // label), where a percentage would be division by nothing.
        'coverage_pct': observableSec > 0 ? 0 : null,
      };
    }
    // A >2-min hole in the 1 Hz stream = off / not worn. A wearable stores one
    // reading every [kHrCadenceSec] seconds: each stands for its cadence, and
    // only a hole longer than one missed reading is off.
    final cadence = ana.calibrationFor(kHrCadenceSec, s.deviceFamily) ?? 1;
    final offGapSec = math.max(120, 2 * cadence);
    final firstOn = s.tsSec.first;
    final lastOn = s.tsSec.last + 1;

    // On-runs first: contiguous stretches of record presence. The off-segments
    // are then everything else inside the observable window, which is what puts
    // the leading/trailing holes on the list.
    final runs = <List<int>>[];
    var runStart = s.tsSec.first;
    var prev = s.tsSec.first;
    // A reading's cadence never reaches past the observable window: a 23:58
    // five-minute reading must not count worn time after midnight or the data
    // edge. A 1 Hz second keeps its own second, as before.
    int runEnd(int last) =>
        math.min(last + cadence, math.max(observableEnd, last + 1));
    for (var i = 1; i < n; i++) {
      final ts = s.tsSec[i];
      if (ts - prev > offGapSec) {
        runs.add([runStart, runEnd(prev)]);
        runStart = ts;
      }
      prev = ts;
    }
    runs.add([runStart, runEnd(prev)]);

    final segments = <Map<String, dynamic>>[];
    var longestOff = 0, wornSec = 0;
    void addOff(int start, int end) {
      if (end <= start) return;
      segments.add({
        'on': false,
        'start': start,
        'end': end,
        'len_min': ((end - start) / 60).round(),
      });
      if (end - start > longestOff) longestOff = end - start;
    }

    var cursor = dayStartSec;
    for (final r in runs) {
      addOff(cursor, r[0]);
      segments.add({
        'on': true,
        'start': r[0],
        'end': r[1],
        'len_min': ((r[1] - r[0]) / 60).round(),
      });
      wornSec += r[1] - r[0];
      cursor = r[1];
    }
    addOff(cursor, observableEnd);

    return {
      'segments': segments,
      'first_on': firstOn,
      'last_on': lastOn,
      'longest_off_min': (longestOff / 60).round(),
      'worn_min': (wornSec / 60).round(),
      // Clamped only against a substrate that reaches outside its own day —
      // production slices `daySub` to the day, so this is a guard, not a
      // correction, and it must never be the thing that makes the number look
      // sane.
      'coverage_pct': observableSec > 0
          ? (100 * wornSec / observableSec).round().clamp(0, 100).toInt()
          : null,
    };
  }

  /// Waking ultradian HRV: RMSSD over 5-min buckets of the DAY's RR that falls
  /// OUTSIDE the sleep window (the daytime autonomic rhythm). Timeline + mean.
  /// All-day rolling-RMSSD curve over the 24/7 RR (epoch-stamped {t,v}), for the
  /// Timeline graph. 5-min sliding window, emitted ~each minute. Inline artifact
  /// gate (plausible RR 300–2000 ms) — daytime RR is noisier/motion-confounded,
  /// so this is a context line, not the nocturnal recovery RMSSD.
  /// Test seam: counts window evaluations, for the same reason as
  /// [debugRespAttempts] — the fix is about how often the O(window) sum runs.
  @visibleForTesting
  static int debugHrvAttempts = 0;

  @visibleForTesting
  static List<Map<String, num>> dayHrvCurve(Substrate s) {
    final ts = <double>[], rr = <double>[];
    for (var i = 0; i < s.rrMs.length; i++) {
      final v = s.rrMs[i];
      if (v >= 300 && v <= 2000) {
        ts.add(s.rrTsMs[i]);
        rr.add(v);
      }
    }
    if (rr.length < 10) return const [];
    const winMs = 300000.0; // 5 min
    final out = <Map<String, num>>[];
    var lo = 0;
    var lastEmit = -1e18;
    for (var i = 0; i < rr.length; i++) {
      while (ts[i] - ts[lo] > winMs) {
        lo++;
      }
      // Cadence gate FIRST: the sum-of-squared-differences below is O(window),
      // and running it for every beat only to discard the result on the 60 s
      // check was the whole window's work wasted per sample.
      if (i - lo >= 10 && ts[i] - lastEmit > 60000) {
        debugHrvAttempts++;
        var ssd = 0.0;
        var nd = 0;
        for (var k = lo + 1; k <= i; k++) {
          // Successive in TIME, not just in the list: beats more than half a
          // beat further apart than the interval itself sit either side of a
          // gap or a dropped beat, and their difference is not beat-to-beat.
          // Half a beat of slack, because placed beat chains run a few
          // percent short across record seams.
          if (ts[k] - ts[k - 1] > 1.5 * rr[k]) continue;
          final d = rr[k] - rr[k - 1];
          // Malik 20% rule: a real beat-to-beat change is small; a successive
          // jump >20% (or >200 ms) is an ectopic/missed beat — skip that pair so
          // one artifact doesn't blow RMSSD up to non-physiological 400+ ms.
          if (d.abs() > 0.20 * rr[k - 1] || d.abs() > 200) continue;
          ssd += d * d;
          nd++;
        }
        // Advance on the ATTEMPT, before either quality check. The window holds
        // ~300-600 beats, and leaving the cursor behind when a stretch is too
        // artifact-heavy to yield 8 usable pairs re-runs that whole sum on every
        // subsequent beat until one finally does.
        lastEmit = ts[i];
        if (nd >= 8) {
          final rmssd = math.sqrt(ssd / nd);
          if (rmssd <= 220) {
            out.add({
              't': (ts[i] / 1000).round(),
              'v': double.parse(rmssd.toStringAsFixed(1)),
            });
          }
        }
      }
    }
    return out;
  }

  /// The day's RESTING breathing-rate floor (epoch {t,v} br/min) via rolling
  /// RSA on the 24/7 RR. 3-min window emitted ~every 5 min; absent windows (too
  /// few/too noisy beats) are skipped — never fabricated.
  ///
  /// RESP-05 — every window is MOTION-GATED before the estimator runs (see
  /// [_respQuietFraction]). This is not "your breathing rate today" and it is
  /// never a value during activity: RSA amplitude collapses under motion, so a
  /// moving window cannot resolve a breathing rate at all. **Most days produce
  /// nothing, and that is the correct output.**
  ///
  /// Test seam: replaces the RSA estimator, so the ABSENT branch — the one that
  /// used to strand the cadence cursor and re-run a triple Lomb-Scargle per beat
  /// — can be exercised deterministically. It needs a seam because no synthetic
  /// RR reliably makes the real estimator abstain: the behaviour comes from real
  /// movement-confounded daytime data, which is exactly what is hard to fake.
  @visibleForTesting
  static double? Function(List<double> nn, List<double> nnt)?
      debugRespEstimator;

  /// Test seam: counts estimator ATTEMPTS. The cost fix is about how often the
  /// estimator runs, not about what it returns, so the attempt count is the only
  /// thing that actually distinguishes the fixed code from the broken code.
  @visibleForTesting
  static int debugRespAttempts = 0;

  /// Fraction of a candidate resp window's seconds that must be PRESENT AND
  /// STILL before the estimator is allowed to run (RESP-05).
  ///
  /// RSA amplitude collapses under motion and the tachogram's Nyquist falls
  /// with heart rate, so a window with movement in it physically cannot resolve
  /// a normal breathing rate — the estimator does not fail loudly there, it
  /// returns a confident wrong number or abstains at random. 0.9 of 180 s is
  /// 162 still seconds: it tolerates the odd re-orientation and rejects
  /// anything that is a walk. It also subsumes coverage — a second with no
  /// gravity vector cannot be counted still (absence is not stillness), so a
  /// half-observed window fails the same test.
  static const double _respQuietFraction = 0.9;

  /// Test seam: counts windows REJECTED by the stillness gate above.
  @visibleForTesting
  static int debugRespGateRejects = 0;

  @visibleForTesting
  static List<Map<String, num>> dayRespCurve(Substrate s,
      {int sleepOnsetSec = 0,
      int sleepOffsetSec = 0,
      int tonightSleepOnsetSec = 0,
      List<bool>? still}) {
    // RESP-05 — the gate is per-FAMILY, and an unknown strap gets no cut rather
    // than gen4's (device.dart contract). Refusing the whole curve is the
    // correct output for every pre-schema-41 day and every import: we cannot
    // say those seconds were still, and an ungated daytime RSA number is the
    // thing this item exists to stop publishing.
    final cut = ana.calibrationFor(_quietEnmoCutG, s.deviceFamily);
    if (cut == null) return const [];
    // Running count of still seconds, over substrate index. Prefix-summed so a
    // window's stillness is two array reads instead of a rescan.
    still ??= _stillSeconds(s, cut);
    final quietPrefix = List<int>.filled(s.length + 1, 0);
    for (var i = 0; i < s.length; i++) {
      quietPrefix[i + 1] = quietPrefix[i] + (still[i] ? 1 : 0);
    }

    final ts = <double>[], rr = <double>[];
    for (var i = 0; i < s.rrMs.length; i++) {
      final v = s.rrMs[i];
      if (v >= 300 && v <= 2000) {
        ts.add(s.rrTsMs[i]);
        rr.add(v);
      }
    }
    if (rr.length < 60) return const [];
    const winMs = 180000.0; // 3 min
    const sleepWinMs = 600000.0;
    final sleepLoMs = sleepOnsetSec * 1000.0;
    final sleepHiMs = sleepOffsetSec * 1000.0;
    final tonightMs = tonightSleepOnsetSec * 1000.0;
    final out = <Map<String, num>>[];
    var dayLo = 0, sleepLo = 0;
    var lastEmit = -1e18;
    // Cursors into s.tsSec for the window bounds. Both `ts[lo]` and `ts[i]` are
    // non-decreasing across the loop, so these only ever move forward.
    var qLo = 0, qHi = 0;
    for (var i = 0; i < rr.length; i++) {
      while (ts[i] - ts[dayLo] > winMs) {
        dayLo++;
      }
      final inMain =
          sleepLoMs < sleepHiMs && ts[i] >= sleepLoMs && ts[i] < sleepHiMs;
      final inTonight = tonightMs > 0 && ts[i] >= tonightMs;
      final asleep = inMain || inTonight;
      final sleepStartMs = inTonight ? tonightMs : sleepLoMs;
      while (sleepLo < i &&
          (ts[i] - ts[sleepLo] > sleepWinMs ||
              (asleep && ts[sleepLo] < sleepStartMs))) {
        sleepLo++;
      }
      final lo = asleep ? sleepLo : dayLo;
      if (i - lo >= 30 && ts[i] - lastEmit > 300000) {
        // 5-min cadence
        // STILLNESS GATE, BEFORE the estimator. Rejecting here is also where
        // the perf win lives: the triple Lomb-Scargle never runs on a window
        // that could not have produced a resting rate anyway.
        final loSec = (ts[lo] / 1000).floor();
        final hiSec = (ts[i] / 1000).ceil();
        while (!asleep && qLo < s.length && s.tsSec[qLo] < loSec) {
          qLo++;
        }
        if (qHi < qLo) qHi = qLo;
        while (!asleep && qHi < s.length && s.tsSec[qHi] < hiSec) {
          qHi++;
        }
        final spanSec = hiSec - loSec;
        final stillSec = quietPrefix[qHi] - quietPrefix[qLo];
        if (!asleep &&
            (spanSec <= 0 || stillSec < _respQuietFraction * spanSec)) {
          // Advance the cadence cursor on a rejection too — otherwise a moving
          // stretch re-tests (and re-scans) once per beat, which is the same
          // shape as the v60 bug this loop already carries a fix for.
          debugRespGateRejects++;
          lastEmit = ts[i];
          continue;
        }
        final nn = rr.sublist(lo, i + 1);
        final t0 = ts[lo];
        final nnt = [for (var k = lo; k <= i; k++) ts[k] - t0];
        debugRespAttempts++;
        final seam = debugRespEstimator;
        final double? brpm;
        if (seam != null) {
          brpm = seam(nn, nnt);
        } else {
          final est = ana.rsaRespRate(nn, nnt, artifactFraction: 0.15);
          brpm = est.present ? est.value!.brpm : null;
        }
        // Advance the cadence cursor on every ATTEMPT, not just on a successful
        // estimate. Daytime RSA is movement-confounded (see above), so absent is
        // the common case — and while lastEmit sat inside the success branch a
        // confounded stretch re-ran the triple Lomb-Scargle once per BEAT
        // instead of once per 5 min. That is what blew the day-blocks budget.
        lastEmit = ts[i];
        if (brpm != null) {
          out.add({
            't': (ts[i] / 1000).round(),
            'v': double.parse(brpm.toStringAsFixed(1)),
          });
        }
      }
    }
    return out;
  }

  /// All-day RELATIVE skin-temperature trend (epoch {t,v}). Per-5-min mean ADC
  /// expressed as a delta from the day's median — RELATIVE only, no absolute °C
  /// (the band has no calibrated temperature). A slow context line.
  static List<Map<String, num>> _daySkinTempCurve(Substrate s) {
    final bins = <int, List<double>>{};
    for (var i = 0; i < s.skinTemp.length && i < s.tsSec.length; i++) {
      final v = s.skinTemp[i];
      if (v > 0) (bins[s.tsSec[i] ~/ 300] ??= []).add(v.toDouble());
    }
    if (bins.length < 3) return const [];
    final keys = bins.keys.toList()..sort();
    final means = {
      for (final k in keys)
        k: bins[k]!.reduce((a, b) => a + b) / bins[k]!.length,
    };
    final sorted = means.values.toList()..sort();
    final med = sorted[sorted.length ~/ 2];
    return [
      for (final k in keys)
        {'t': k * 300, 'v': double.parse((means[k]! - med).toStringAsFixed(1))},
    ];
  }

  /// Quiet-second ENMO cut (g), per sensor package.
  ///
  /// Compared against the gravity-removed amplitude of [_stillSeconds]. A sedentary/still wrist sits at ~0.01-0.02 g and
  /// walking at ~0.066 g, so 0.02 g separates sitting from moving without
  /// pretending to separate postures. Listed per family because the cut is only
  /// meaningful against that family's accel scale; an unknown strap gets no cut
  /// and the whole block refuses.
  /// On-chip step counters whose BEHAVIOUR we have established, by the family
  /// stamped on the row: the modulus it wraps at, and — the part that actually
  /// matters — that it is cumulative and does NOT reset at midnight. Both are
  /// verified for gen5 (see `Substrate.stepCount`). A stamp that is not a key
  /// here, including no stamp at all, gets no band-step number: summing deltas
  /// off a resetting counter loses the day's whole pre-sync prefix, and it
  /// cannot be told apart from a wrap afterwards. See
  /// [hardwareStepsFromCounter].
  ///
  /// gen4 has no counter and is deliberately absent.
  static const Map<String, int> _stepCounterModulus = {'gen5': 65536};

  static const Map<String, double> _quietEnmoCutG = {
    'gen4': 0.02,
    'gen5': 0.02,
  };

  /// Per substrate index: is the wrist still that second. The 1 Hz accel is a
  /// near-constant-norm gravity vector (|a| sits around 1.03 g on gen4 whether
  /// sitting or walking), so `||a| - 1 g|` reads the posture's calibration
  /// offset, not movement. Stillness is the gravity-removed vector instead:
  /// `a - trailingMean(a)` over the analytics high-pass window, the same
  /// construction as `dynAmp`, so a per-axis offset cancels. Absent seconds
  /// are never still and never enter the mean.
  static List<bool> _stillSeconds(Substrate s, double cut) => [
        for (final a in _dynAmplitude(s)) a != null && a <= cut,
      ];

  /// Per substrate index: the gravity-removed accel magnitude (g) described
  /// on [_stillSeconds], null where accel is absent.
  static List<double?> _dynAmplitude(Substrate s) {
    final out = List<double?>.filled(s.length, null);
    final idx = <int>[
      for (var i = 0; i < s.length; i++)
        if (s.accelPresentAt(i)) i,
    ];
    var lo = 0;
    var sx = 0.0, sy = 0.0, sz = 0.0;
    for (var k = 0; k < idx.length; k++) {
      final i = idx[k];
      sx += s.ax[i];
      sy += s.ay[i];
      sz += s.az[i];
      while (lo < k &&
          s.tsSec[i] - s.tsSec[idx[lo]] >= ana.defaultGravityWindowS) {
        final j = idx[lo++];
        sx -= s.ax[j];
        sy -= s.ay[j];
        sz -= s.az[j];
      }
      final n = k - lo + 1;
      final dx = s.ax[i] - sx / n, dy = s.ay[i] - sy / n, dz = s.az[i] - sz / n;
      out[i] = math.sqrt(dx * dx + dy * dy + dz * dz);
    }
    return out;
  }

  @visibleForTesting
  static Map<String, dynamic> daytimeHrv(
          Substrate s, int onsetSec, int offsetSec) =>
      _daytimeHrv(s, onsetSec, offsetSec);

  @visibleForTesting
  static Map<String, dynamic> restlessness(Substrate s) => _restlessness(s);

  /// Daytime HRV, MOTION-GATED. The gate is the feature, not a refinement: an
  /// RR series filtered only on plausibility lets a bin of walking into the
  /// average as low HRV, and the number then reads as stress when it is
  /// posture. Only beats whose own second was still — a real gravity vector,
  /// ENMO under the family's quiet cut — are paired.
  ///
  /// Absent accel is NOT stillness (see [Substrate.accelPresentAt]), and an
  /// unknown device family has no cut we can stand behind. Both refuse.
  ///
  /// WHAT MAY BE BUILT ON DAYTIME BEATS, AND WHAT MAY NOT. This series is raw
  /// variability and stays labelled as that. The daytime stress reading does not
  /// come from it: it uses [_daytimeBeats] and analytics' `daytimeStress`, which
  /// takes the beat-timing error out and compares a person only with their own
  /// last days on the same strap. The limits that go with it:
  ///   * three levels (stressed, steady, calm), never a 0-100 and never a
  ///     battery that drains. No vendor composite of that kind has independent
  ///     validation.
  ///   * moving, asleep, napping or in a workout is a GAP, not a low reading:
  ///     wrist beat timing falls apart under motion.
  ///   * never gate it on gen5's own signal quality. gen4 has none, and one
  ///     person on two straps would then get two answers.
  static Map<String, dynamic> _daytimeHrv(Substrate s, int onsetSec, int offsetSec,
      {int tonightSleepOnsetSec = 0, List<bool>? still}) {
    const binSec = 300;
    final cut = ana.calibrationFor(_quietEnmoCutG, s.deviceFamily);
    if (cut == null) {
      return {
        'timeline': const <Map<String, dynamic>>[],
        'mean_rmssd': null,
        'n_buckets': 0,
        'note': ana.unknownFamilyNote(s.deviceFamily),
      };
    }
    // The seconds we can call still. Built once over the day substrate; a
    // second with no gravity vector never lands here, so it can only break a
    // pair, never join one.
    still ??= _stillSeconds(s, cut);
    // Cursor over the sorted `tsSec`: is any record at second [t] still?
    var j = 0;
    bool quietAt(int t) {
      while (j < s.length && s.tsSec[j] < t) {
        j++;
      }
      while (j > 0 && s.tsSec[j - 1] >= t) {
        j--; // a beat slightly out of order
      }
      for (var m = j; m < s.length && s.tsSec[m] == t; m++) {
        if (still![m]) return true;
      }
      return false;
    }

    final bins = <int, List<double>>{};
    double? prev;
    var prevTs = 0.0;
    for (var k = 0; k < s.rrMs.length; k++) {
      final tSec = s.rrTsMs[k] ~/ 1000;
      if ((offsetSec > onsetSec && tSec >= onsetSec && tSec < offsetSec) ||
          (tonightSleepOnsetSec > 0 && tSec >= tonightSleepOnsetSec)) {
        prev = null;
        continue; // skip the sleep window (and tonight's, begun before midnight)
      }
      if (!quietAt(tSec)) {
        prev = null; // moving, or no accel to say otherwise — break the pair
        continue;
      }
      final v = s.rrMs[k];
      if (v < 300 || v > 2000) {
        prev = null;
        continue;
      }
      // Successive in TIME, not just in the list: daytime RR is sparse, and a
      // beat a minute after the last one is not its neighbour (same half-beat
      // slack as [dayHrvCurve]).
      if (prev != null && s.rrTsMs[k] - prevTs <= 1.5 * v) {
        final d = v - prev;
        if (d.abs() <= 200) (bins[tSec ~/ binSec] ??= <double>[]).add(d * d);
      }
      prev = v;
      prevTs = s.rrTsMs[k];
    }
    final timeline = <Map<String, dynamic>>[];
    final means = <double>[];
    final keys = bins.keys.toList()..sort();
    for (final b in keys) {
      final sq = bins[b]!;
      if (sq.length < 5) continue;
      final rmssd = math.sqrt(sq.reduce((a, c) => a + c) / sq.length);
      // `n` is how many quiet beat-pairs this bin is built from — an hour built
      // from three of them is not a reading and the card has to be able to say
      // so (or drop the hour).
      timeline.add({
        't': b * binSec,
        'rmssd': (rmssd * 10).round() / 10.0,
        'n': sq.length,
      });
      means.add(rmssd);
    }
    final mean = means.isEmpty
        ? null
        : means.reduce((a, c) => a + c) / means.length;
    return {
      'timeline': timeline,
      'mean_rmssd': mean == null ? null : (mean * 10).round() / 10.0,
      'n_buckets': timeline.length,
    };
  }

  /// The day's still, awake beats as 5-min sums, what `daytimeStress` reads.
  /// Stored per day so later days can be compared with this one after its beats
  /// are pruned. [away] is every `[start, end)` of night sleep. Naps and workouts
  /// are taken out when it is read (`stressDays`): they can be logged or edited
  /// long after these beats are gone. Null for a strap with no quiet cut.
  static Map<String, dynamic>? _daytimeBeats(
      Substrate s, List<(int, int)> away, List<bool>? still) {
    if (still == null) return null;
    final quiet = <int>{
      for (var i = 0; i < s.length; i++)
        if (still[i]) s.tsSec[i],
    };
    final beats = <(double, double)>[
      for (var k = 0; k < s.rrMs.length; k++)
        if (quiet.contains(s.rrTsMs[k] ~/ 1000) &&
            !away.any((w) =>
                s.rrTsMs[k] >= w.$1 * 1000 && s.rrTsMs[k] < w.$2 * 1000))
          (s.rrTsMs[k], s.rrMs[k]),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    return {
      'family': s.deviceFamily,
      'blocks': [
        for (final b in ana.daytimeBeatBlocks(
            [for (final b in beats) b.$2], [for (final b in beats) b.$1]))
          b.toJson(),
      ],
    };
  }

  /// [_daytimeBeats] for a day read back from the archive.
  static Map<String, dynamic>? archivedDaytimeBeats(
      Substrate s, List<(int, int)> away) {
    final cut = ana.calibrationFor(_quietEnmoCutG, s.deviceFamily);
    return _daytimeBeats(s, away, cut == null ? null : _stillSeconds(s, cut));
  }

  @visibleForTesting
  static Map<String, dynamic>? daytimeBeats(
          Substrate s, List<(int, int)> away, List<bool>? still) =>
      _daytimeBeats(s, away, still);

  /// 5-min movement density over [s] (the sleep window), 0..1 per bucket.
  @visibleForTesting
  static List<Map<String, dynamic>> restlessnessMap(Substrate s) {
    const bucketSec = 300; // 5 min
    final moveSum = <int, double>{};
    final moveCount = <int, int>{};
    // Gravity-removed amplitude, not `||a| - 1 g|`: that reads the posture's
    // calibration offset (~0.03 g on a still gen4 wrist), so a motionless
    // night painted a flat ~0.3 everywhere. See [_stillSeconds].
    final amp = _dynAmplitude(s);
    for (var i = 0; i < s.length; i++) {
      // Absent accel is no data, not movement; a bucket with no present
      // second is omitted.
      final enmo = amp[i];
      if (enmo == null) continue;
      final b = s.tsSec[i] ~/ bucketSec;
      moveSum[b] = (moveSum[b] ?? 0.0) + enmo;
      moveCount[b] = (moveCount[b] ?? 0) + 1;
    }
    final out = <Map<String, dynamic>>[];
    final keys = moveSum.keys.toList()..sort();
    for (final b in keys) {
      final avgEnmo = moveSum[b]! / moveCount[b]!;
      final density = math.min(1.0, avgEnmo * 10.0);
      out.add({
        't': b * bucketSec,
        'density': double.parse(density.toStringAsFixed(3)),
      });
    }
    return out;
  }

  /// Nocturnal restlessness from sleep-window orientation change: minutes with
  /// movement, number of distinct movement bouts, longest still stretch (min).
  static Map<String, dynamic> _restlessness(Substrate s) {
    final n = s.length;
    if (n < 60) {
      return {
        'restless_min': null,
        'movement_bouts': null,
        'longest_still_min': null,
      };
    }
    const moveDeg = 5.0;
    final byMinMove = <int, int>{}, byMinTot = <int, int>{};
    for (var i = 1; i < n; i++) {
      // Absent accel is not stillness — see _activeMinutes.
      if (!s.accelPresentAt(i) || !s.accelPresentAt(i - 1)) continue;
      final m = s.tsSec[i] ~/ 60;
      byMinTot[m] = (byMinTot[m] ?? 0) + 1;
      final d =
          (ana.zAngle(s.ax[i], s.ay[i], s.az[i]) -
                  ana.zAngle(s.ax[i - 1], s.ay[i - 1], s.az[i - 1]))
              .abs();
      if (d > moveDeg) byMinMove[m] = (byMinMove[m] ?? 0) + 1;
    }
    final keys = byMinTot.keys.toList()..sort();
    // Nothing countable — a night whose records carry no gravity vector clears
    // the `n < 60` gate above and then skips every second, and returning the
    // zeros below claims a perfectly still, unbroken night measured from
    // nothing. Same answer as the thin-data branch: absent.
    if (keys.isEmpty) {
      return {
        'restless_min': null,
        'movement_bouts': null,
        'longest_still_min': null,
      };
    }
    var restless = 0, bouts = 0, longestStill = 0, curStill = 0;
    var prevMoved = false;
    int? prevMin;
    for (final m in keys) {
      // A minute with no accel is unobserved, not still: a hole ends the
      // still stretch and the bout on either side of it.
      if (prevMin != null && m != prevMin + 1) {
        curStill = 0;
        prevMoved = false;
      }
      prevMin = m;
      final moved = (byMinMove[m] ?? 0) / (byMinTot[m] ?? 1) >= 0.20;
      if (moved) {
        restless++;
        if (!prevMoved) bouts++;
        curStill = 0;
      } else {
        curStill++;
        if (curStill > longestStill) longestStill = curStill;
      }
      prevMoved = moved;
    }
    return {
      'restless_min': restless,
      'movement_bouts': bouts,
      'longest_still_min': longestStill,
    };
  }

  /// Sleep periods: the main sleep plus the naps [_attachNaps] already found.
  ///
  /// This used to run its OWN nap detector — 20-min runs of still, on-wrist
  /// minutes — in parallel with `detectNaps`. Two detectors, two answers, two
  /// screens: `payload.json` shipped a 21-minute period here on the very day
  /// `naps` reported `count: 0`. One source per concern (AGENTS §3.8), so the
  /// naps are now passed in rather than re-derived.
  ///
  /// Every period speaks the SAME contract the Sleep-periods screen reads
  /// (`onset_ts`/`wake_ts`/`duration_min`/`efficiency`/`confidence`), and
  /// `duration_min` is minutes ASLEEP for both the main sleep and naps — they
  /// were previously different units under one label, then summed.
  ///
  /// [naps] is NULL when the nap detector could not judge the day at all (as
  /// opposed to an empty list, which means "judged, and there were none"). An
  /// unjudged day has an unknown NUMBER of periods, not just unknown durations,
  /// so the total is unknown for exactly the same reason a null `duration_min`
  /// makes it unknown — and `nap_min` is already left unwritten in that case.
  /// Publishing `total_asleep_min = mainTstMin` there would state a complete
  /// day total while `naps.value` is null, which is internally inconsistent.
  /// The strap's own CHARGING_ON/OFF spans that fall INSIDE the scored sleep
  /// window — published as a caveat on the night, never as a reason to drop it.
  ///
  /// Why `wear` cannot see this: a battery-pack swap is not a wrist-off event.
  /// The pack clips onto the strap while the strap stays on the wrist, so the
  /// band keeps logging 1 Hz records the whole time and every wear signal we
  /// have — record presence, and the band's own WRIST_ON/OFF, which `wear`
  /// matches to the minute — correctly says "worn". Measured on a real 9-day
  /// export, 2 of 9 nights contained CHARGING_ON + BATTERY_PACK_CONNECTED +
  /// BATTERY_PACK_REMOVED inside the sleep window and were scored, staged and
  /// fed into baselines with nothing attached.
  ///
  /// NO CONFIDENCE PENALTY, deliberately. A confidence number here is a claim
  /// about how well we measured THIS NIGHT'S SLEEP, and the mechanism does not
  /// support that claim: the band is on the wrist, the PPG is against skin, and
  /// beat timing — which is what the stager and every HRV metric actually run
  /// on — has no pathway to degrade because a battery is sitting on the strap.
  /// Multiplying the night's confidence down would be inventing a measured
  /// degradation to express a suspicion, which is the same fabrication as any
  /// other confident wrong number, only pointing the safe way. What the
  /// mechanism DOES support is named in the note and left to the reader:
  ///   * SKIN TEMPERATURE. A charging pack is a heat source bonded to the strap
  ///     and the channel is relative-ADC with no absolute reference, so this
  ///     night's skin temp is not comparable to a night without one. That is a
  ///     per-CHANNEL caveat, and the honest fix is to withhold the night from
  ///     the skin-temp baseline rather than to fuzz the whole night's sleep —
  ///     which is a baseline-layer change, not this one.
  ///   * A MOTION BURST at each end. Clipping and unclipping the pack is a hand
  ///     movement on the instrumented wrist, so the stager will read wake there.
  ///     It is bounded, it is at a known timestamp, and it is real movement, so
  ///     it is reported rather than smoothed away.
  @visibleForTesting
  static Map<String, dynamic> sleepChargingBlock(
    List<List<int>> chargingSpans,
    int onsetSec,
    int offsetSec,
  ) {
    if (offsetSec <= onsetSec) return const {'present': false};
    final spans = <List<int>>[];
    var sec = 0;
    for (final c in chargingSpans) {
      if (c.length < 2) continue;
      final lo = math.max(c[0], onsetSec);
      final hi = math.min(c[1], offsetSec);
      if (hi <= lo) continue;
      spans.add([lo, hi]);
      sec += hi - lo;
    }
    if (spans.isEmpty) return const {'present': false};
    return {
      'present': true,
      'minutes': (sec / 60).round(),
      'spans': spans,
      'note':
          'the strap was charging for part of this night. it stayed on your '
          'wrist and kept recording, so heart rate and beat timing are '
          'measured as usual — but the pack warms the strap, so this night\'s '
          'skin temperature is not comparable to a night without it, and '
          'clipping the pack on and off registers as wrist movement.',
    };
  }

  static Map<String, dynamic> _sleepPeriods(
    int onsetSec,
    int offsetSec,
    List<Map<String, dynamic>>? naps, {
    int? mainTstMin,
    double? mainEfficiency,
  }) {
    final periods = <Map<String, dynamic>>[];
    // Null-if-any-component-unknown. Summing a null duration as 0 would print a
    // confident total that is short by exactly the part we could not measure —
    // and the hero tile divides it by need, so the "% of need" arc understates
    // too. An unknown component makes the SUM unknown.
    var totalAsleep = 0;
    var totalKnown = true;
    if (offsetSec > onsetSec) {
      periods.add({
        'is_main': true,
        'onset_ts': onsetSec,
        'wake_ts': offsetSec,
        // Null when staging did not produce a TST. The screen renders "—";
        // substituting the in-bed span would silently relabel time in bed as
        // time asleep, which is the same conflation this change removes.
        'duration_min': mainTstMin,
        'in_bed_min': (offsetSec - onsetSec) ~/ 60,
        'efficiency': ?mainEfficiency,
        // No hypnogram here on purpose: it lives in the isolate-1 bundle's
        // `series.hypnogram`, which this isolate does not receive. The read
        // seam attaches it (see `_daySleep`), where the whole bundle is in
        // hand. Passing it from here would only ever have written null.
      });
      if (mainTstMin != null) {
        totalAsleep += mainTstMin;
      } else {
        totalKnown = false;
      }
    }
    if (naps == null) {
      // Not judged. The day may hold any number of unmeasured naps, so no
      // total can be stated — the screen renders "—" rather than a confident
      // figure that silently omits them.
      totalKnown = false;
    } else {
      for (final nap in naps) {
        periods.add(nap);
        final d = (nap['duration_min'] as num?)?.toInt();
        if (d != null) {
          totalAsleep += d;
        } else {
          totalKnown = false;
        }
      }
    }
    return {
      'periods': periods,
      'total_asleep_min': totalKnown ? totalAsleep : null,
    };
  }

  /// Daytime naps via the analytics `detectNaps` — the ONLY nap source.
  ///
  /// Writes the `naps` block (per-nap epoch bounds + TST/TIB + confidence) and
  /// the `nap_min` scalar (total minutes ASLEEP) used by the Sleep Coach and
  /// Timeline, and returns period maps for [_sleepPeriods] so the Sleep-periods
  /// screen lists exactly the same naps the Timeline draws. There used to be a
  /// second, coarser nap notion in `_sleepPeriods` built from 20-min stillness
  /// runs; the two disagreed on real days (`payload.json` shipped a 21-min
  /// period alongside `naps.count: 0`) and fed two different screens.
  ///
  /// ABSENT is not ZERO. When the detector cannot judge the day, `nap_min` is
  /// left UNWRITTEN rather than set to 0 — a written 0 is a claim that there
  /// were no naps, and it would also be picked up as a real value downstream.
  /// Returns NULL for that unjudged case and a (possibly empty) list when the
  /// day really was judged, so [_sleepPeriods] can make the same distinction
  /// instead of reading "no naps returned" as "no naps happened".
  /// The explicit "nap assessment unknown" envelope.
  ///
  /// Every abstention path must publish this, not just the detector's own
  /// `!m.present` branch. `_computeDayBlocks` starts from an EMPTY bundlePatch
  /// and `_attachNaps` is the only writer of `naps`, so a path that returns
  /// without writing leaves the key missing entirely — and "key absent" and
  /// "judged, value null" are then two different encodings of the same fact,
  /// distinguishable only by HOW the abstention happened. A reader that checks
  /// `bundle['naps']?['value'] == null` and one that checks
  /// `bundle.containsKey('naps')` would disagree.
  /// Abstention path that still honours what the USER logged.
  ///
  /// The detector abstains on exactly the days this feature exists for — strap
  /// off for part of the afternoon, a short record, a failure. Returning early
  /// there dropped every logged nap on the floor: no card to see, no minutes
  /// credited, and no way to delete the row the user had just created, while
  /// the edit kept force-re-deriving that day forever.
  ///
  /// A logged nap needs nothing from the detector — it carries its own absolute
  /// bounds — so it is published on its own. The day is still reported as
  /// unjudged when the user logged nothing, because that is what it is.
  static List<Map<String, dynamic>>? _napsWhenUnjudged(
    Map<String, dynamic> bundle,
    Map<String, dynamic>? scMap,
    List<NapEdit> napEdits,
    String note,
  ) {
    // Cap stored edits too: a manual nap logged before the 3 h cap must not
    // survive a re-derive as a counted nap.
    final merged = dropOversizedNaps(applyNapEdits(const [], napEdits));
    if (merged.isEmpty) {
      _writeUnknownNaps(bundle, note);
      return null;
    }
    bundle['naps'] = <String, dynamic>{
      'value': merged,
      'count': merged.length,
      // No detection confidence, because there was no detection.
      'confidence': null,
      // AUTH is the closed vocabulary's "directly measured / definitional",
      // which is what a self-report is: the user is not estimating that they
      // napped, they are stating it. An invented fifth tier would be a string
      // no reader knows how to rank.
      'tier': ana.Tier.auth,
      'inputs_used': const ['user'],
      'note': '$note — showing what you logged',
      'assessment_complete': false,
    };
    scMap?['nap_min'] = napMinutes(merged).toDouble();
    return [
      for (final nap in merged)
        {
          'is_main': false,
          'onset_ts': nap['start'],
          'wake_ts': nap['end'],
          'duration_min': nap['duration_min'],
          'in_bed_min': nap['in_bed_min'],
          'efficiency': null,
          'confidence': null,
          if (nap['source'] != null) 'source': nap['source'],
        },
    ];
  }

  static void _writeUnknownNaps(
    Map<String, dynamic> bundle,
    String note,
  ) {
    bundle['naps'] = <String, dynamic>{
      'value': null,
      'count': null,
      'confidence': 0,
      'tier': 'ESTIMATE',
      'inputs_used': const <String>[],
      'note': note,
      'assessment_complete': false,
    };
  }

  /// The stretch `[from, to)` whose sleep bouts may still turn out to be the
  /// night, or null when the night is over.
  ///
  /// The night detector joins sleep that resumes within
  /// [ana.napNightContinuationSec] of waking, so a bout that close to the night
  /// (or to a bout already chained to it) is not known to be a nap until the
  /// data runs that long past its end without the night taking it in. With no
  /// night found yet, the first bouts of the day may be the night itself.
  /// Asking earlier is what listed pieces of the night as naps (#1431).
  ///
  // ponytail: sleep resumed just before the edge is not looked at, so a bout can
  // be asked about shortly before the night absorbs it; storing that night
  // retires the question (ActivityStore.queueNapsCoveredBy).
  static (int, int)? _openNightFrom(
    Iterable<(int, int)> bouts, {
    required int? nightEndSec,
    required int dataEdgeSec,
  }) {
    int? from, end = nightEndSec;
    for (final (s, e) in bouts) {
      if (nightEndSec != null && s < nightEndSec) continue;
      if (end != null && s - end > ana.napNightContinuationSec) break;
      from ??= s;
      end = e;
    }
    if (from == null || dataEdgeSec - end! >= ana.napNightContinuationSec) {
      return null;
    }
    return (from, end);
  }

  static List<Map<String, dynamic>>? _attachNaps(
    Map<String, dynamic> bundle,
    Map<String, dynamic>? scMap,
    Substrate s,
    int onsetSec,
    int offsetSec, {
    int? attributionStartSec,
    int? attributionEndSec,
    List<List<int>> wristOff = const [],
    List<List<int>> charging = const [],
    // Read on the main isolate and carried in, like every other DB-sourced
    // input here — this runs inside the compute worker, which has no database.
    List<NapEdit> napEdits = const [],
    List<Map<String, dynamic>>? candidates,
    // Where the main-sleep exclusion ENDS — the night's UNTRIMMED end when the
    // band cut the auto window short (`sleep.band_offset_trim_sec`), so the
    // lie-in the band rule removed from the night cannot be reclaimed as a
    // nap. Null = [offsetSec].
    int? napExcludeEndSec,
    int tonightSleepOnsetSec = 0,
    int tonightSleepOffsetSec = 0,
    List<List<int>> rejectedSleep = const [],
    // How far the band's data reaches. A candidate that may still be part of
    // the night is held back until it does; null holds nothing.
    int? dataEdgeSec,
  }) {
    try {
      final n = s.length;
      if (n < 60) {
        return _napsWhenUnjudged(
          bundle,
          scMap,
          napEdits,
          'too little 1 Hz data to assess naps',
        );
      }
      final accel = <ana.AccelSample>[
        for (var i = 0; i < n; i++)
          ana.AccelSample(s.tsSec[i] * 1000.0, s.ax[i], s.ay[i], s.az[i],
              valid: s.accelPresentAt(i)),
      ];
      final hr = [for (final h in s.hr) h.toDouble()];
      // Map the main-sleep epoch-second window to indices into the day arrays.
      ana.SleepWindowSpan? main;
      final excludeEndSec = napExcludeEndSec ?? offsetSec;
      if (excludeEndSec > onsetSec) {
        var lo = -1, hi = -1;
        for (var i = 0; i < n; i++) {
          if (lo < 0 && s.tsSec[i] >= onsetSec) lo = i;
          if (s.tsSec[i] < excludeEndSec) hi = i + 1;
        }
        if (lo >= 0 && hi > lo) main = ana.SleepWindowSpan(lo, hi);
      }
      final m = ana.detectNaps(
        accel,
        hr,
        mainSleep: main,
        wristOff: wristOff,
        exclude: charging,
      );

      if (!m.present) {
        return _napsWhenUnjudged(
          bundle,
          scMap,
          napEdits,
          m.note ?? 'naps could not be assessed for this day',
        );
      }

      final t0 = s.tsSec.first;
      // The window opens AT local midnight and is contiguous into it, so a
      // bout [NapWindow.startsAtRecordEdge] flags — already in progress when
      // we started looking — is the tail of something that started
      // YESTERDAY, and yesterday's buffered window (which runs
      // `napBoundaryBufferSec` past its own midnight) saw it whole and
      // emitted it whole.
      //
      // analytics#40 (closing edge#204's workaround): this used to be
      // guessed from `nap.startSec == 0`, which only ever caught the FIRST
      // bout of the window — a bout chained onto it within `napChainGapSec`
      // (a brief arousal right at midnight) has `startSec > 0` but is just as
      // edge-anchored, and the old check let it through uncounted. Analytics
      // now propagates the flag through the whole chain (nap.dart), so
      // testing it directly instead of re-deriving it from the index catches
      // those fragments too.
      //
      // Still gated on contiguity, NOT on the flag alone: if the record only
      // STARTS hours into the day (band off overnight), yesterday's detector
      // broke on that same discontinuity and dropped the bout too, so
      // dropping it here as well would lose a real nap rather than
      // de-duplicate one.
      final leadingEdgeOwnedByYesterday = attributionStartSec != null &&
          t0 <= attributionStartSec + napLeadingEdgeContiguitySec;
      // A nap STARTING at/after the real day boundary is tomorrow's — its own
      // (unbuffered) window finds it independently, so keeping it here too
      // would double-count it.
      final naps = m.value!.where((nap) {
        if (leadingEdgeOwnedByYesterday && nap.startsAtRecordEdge) {
          return false;
        }
        // Tonight's sleep, begun before midnight, is TOMORROW's main sleep.
        // A night that ends inside the buffer (up at 02:00) is not deferred as
        // unfinished, so without this it was booked here as a nap too.
        if (tonightSleepOffsetSec > tonightSleepOnsetSec &&
            t0 + nap.startSec < tonightSleepOffsetSec &&
            t0 + nap.endSec > tonightSleepOnsetSec) {
          return false;
        }
        // A night the user marked 'Not sleep' leaves no main window behind,
        // so the detector finds the same still, low-HR stretch again and
        // would ask "did you nap?" about the time they just said was not
        // sleep.
        for (final r in rejectedSleep) {
          if (t0 + nap.startSec < r[1] && t0 + nap.endSec > r[0]) {
            return false;
          }
        }
        if (attributionEndSec == null) return true;
        return t0 + nap.startSec < attributionEndSec;
      }).toList();

      // The detector's answer is a PROPOSAL. The user's edits — a nap it
      // missed, or one it invented — are stored separately and replayed over
      // it here on every derivation, so a better detector later still respects
      // "there was no nap here" instead of the edit being baked into a stale
      // detection.
      final detected = <Map<String, dynamic>>[
        for (final nap in naps)
          {
            'start': t0 + nap.startSec,
            'end': t0 + nap.endSec,
            // Minutes ASLEEP. `duration_min` kept as the asleep figure so
            // existing readers do not silently switch to in-bed minutes.
            'duration_min': (nap.tstSec / 60).round(),
            'in_bed_min': (nap.tibSec / 60).round(),
            'efficiency': nap.efficiency,
            'confidence': nap.confidence,
          },
      ];
      final openFrom = dataEdgeSec == null
          ? null
          // Every bout, not only this day's: one after midnight still chains.
          : _openNightFrom(
              [for (final b in m.value!) (t0 + b.startSec, t0 + b.endSec)],
              nightEndSec: excludeEndSec > onsetSec ? excludeEndSec : null,
              dataEdgeSec: dataEdgeSec);
      candidates?.addAll(detected.where((n) =>
        (openFrom == null ||
            (n['start'] as int) < openFrom.$1 ||
            (n['start'] as int) >= openFrom.$2) &&
        !napEdits.any((e) =>
        e.overlaps(n['start'] as int, n['end'] as int))));
      // Cap stored edits too: a manual nap logged before the 3 h cap must not
      // survive a re-derive as a counted nap.
      final merged = dropOversizedNaps(applyNapEdits(const [], napEdits));

      bundle['naps'] = <String, dynamic>{
        'value': merged,
        'count': merged.length,
        'confidence': m.confidence,
        'tier': m.tier,
        'inputs_used': m.inputs_used,
        'note': napEdits.isEmpty ? m.note : '${m.note} (edited)',
        'assessment_complete': true,
      };

      // TST, never TIB. Crediting in-bed minutes against sleep need
      // over-credits every nap by its awake time and always errs toward
      // recommending LESS sleep than the user needs.
      // Rounded, matching the two display paths exactly. Truncating here while
      // the cards round made the credit disagree with the sum of the minutes
      // shown — up to a minute per nap, in a number the user can add up.
      // Summed over the MERGED list, so a logged nap counts toward sleep need
      // and sleep debt exactly as a detected one does.
      scMap?['nap_min'] = napMinutes(merged).toDouble();

      return [
        for (final nap in merged)
          {
            'is_main': false,
            'onset_ts': nap['start'],
            'wake_ts': nap['end'],
            'duration_min': nap['duration_min'],
            'in_bed_min': nap['in_bed_min'],
            'efficiency': nap['efficiency'],
            'confidence': nap['confidence'],
            if (nap['source'] != null) 'source': nap['source'],
          },
      ];
    } catch (e) {
      if (kDebugMode) debugPrint('[derive] naps FAILED/skipped: $e');
      return _napsWhenUnjudged(
        bundle,
        scMap,
        napEdits,
        'nap detection failed for this day',
      );
    }
  }

  /// Runs [_computeDayBlocks] in an explicitly spawned, killable isolate and
  /// enforces [timeout] on the isolate itself — not just on the caller's wait.
  ///
  /// `Isolate.run(...).timeout(...)` (the previous approach) only stops the
  /// CALLER from awaiting the result; the spawned isolate keeps executing to
  /// completion in the background regardless. Under a multi-day backlog with
  /// a bounded worker pool ([_deriveConcurrency]), a slow/hung day's abandoned
  /// isolate can keep burning CPU well after its caller moved on to the next
  /// day — silently exceeding the intended concurrency budget. Spawning the
  /// isolate ourselves gives us a handle to actually `kill()` it on timeout.
  static Future<_DayBlocksOutput> _runDayBlocksCancellable(
    _DayBlocksInput input,
    Duration timeout,
  ) async {
    debugIsolateTimeouts?.add(('day-blocks', timeout));
    final port = ReceivePort();
    final isolate = await Isolate.spawn(
      _dayBlocksIsolateEntry,
      (port.sendPort, input),
      onError: port.sendPort,
      onExit: port.sendPort,
    );
    final completer = Completer<_DayBlocksOutput>();
    late final StreamSubscription<dynamic> sub;
    sub = port.listen((message) {
      if (completer.isCompleted) return;
      if (message is _DayBlocksOutput) {
        completer.complete(message);
      } else if (message is List) {
        // Either our own caught-exception report (`[error, stack]`) or the
        // `onError` port's uncaught-error format — both are 2-element lists
        // of strings. `onExit` fires with `null`, which we treat as "the
        // isolate ended without ever sending a result" below.
        completer.completeError(
          StateError(
            message.isNotEmpty
                ? 'day-blocks isolate failed: ${message.first}'
                : 'day-blocks isolate failed with no error detail',
          ),
        );
      } else if (message == null) {
        if (!completer.isCompleted) {
          completer.completeError(
            StateError('day-blocks isolate exited without a result'),
          );
        }
      }
    });
    try {
      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          isolate.kill(priority: Isolate.immediate);
          throw TimeoutException(
            'day-blocks computation timed out after $timeout',
          );
        },
      );
    } finally {
      await sub.cancel();
      port.close();
      // No-op if the isolate already exited normally; guarantees a hung or
      // still-running isolate never outlives this call.
      isolate.kill(priority: Isolate.immediate);
    }
  }

  /// Run [compute] in an explicitly spawned isolate and enforce [timeout] ON THE
  /// ISOLATE — the general-purpose form of [_runDayBlocksCancellable].
  ///
  /// `Isolate.run(...).timeout(...)` only stops the CALLER awaiting; the spawned
  /// isolate keeps burning CPU to completion in the background. With a bounded
  /// per-day worker pool that silently blows the concurrency budget during a
  /// backlog sweep — which is exactly why [_runDayBlocksCancellable] exists, and
  /// it had been applied to only one of the file's isolate sites. Worse, some
  /// sites (the sleep-staging pass) had NO timeout at all, so a hung isolate
  /// wedged the engine with `_running == true` forever.
  ///
  /// Also wires `onError`/`onExit` so an uncaught throw or a silent death
  /// FAILS the future instead of hanging it.
  static Future<R> _runIsolateCancellable<R>(
    FutureOr<R> Function() compute,
    Duration timeout, {
    required String label,
  }) async {
    debugIsolateTimeouts?.add((label, timeout));
    final port = ReceivePort();
    final (SendPort, FutureOr<Object?> Function()) message =
        (port.sendPort, compute);
    final isolate = await Isolate.spawn(
      _cancellableIsolateEntry,
      message,
      onError: port.sendPort,
      onExit: port.sendPort,
    );
    final completer = Completer<R>();
    late final StreamSubscription<dynamic> sub;
    sub = port.listen((msg) {
      if (completer.isCompleted) return;
      if (msg is _IsolateValue) {
        completer.complete(msg.value as R);
      } else if (msg is List) {
        // Our caught-exception report or the `onError` port's uncaught-error
        // format — both 2-element lists of strings.
        completer.completeError(
          StateError(
            msg.isNotEmpty
                ? '$label isolate failed: ${msg.first}'
                : '$label isolate failed with no error detail',
          ),
        );
      } else if (msg == null) {
        // `onExit` — the isolate ended without ever sending a result.
        completer.completeError(
          StateError('$label isolate exited without a result'),
        );
      }
    });
    try {
      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          isolate.kill(priority: Isolate.immediate);
          throw TimeoutException('$label timed out after $timeout');
        },
      );
    } finally {
      await sub.cancel();
      port.close();
      // No-op if it already exited; guarantees a hung isolate never outlives
      // this call.
      isolate.kill(priority: Isolate.immediate);
    }
  }

  /// `Isolate.spawn` entry point for [_runIsolateCancellable].
  static Future<void> _cancellableIsolateEntry(
    (SendPort, FutureOr<Object?> Function()) args,
  ) async {
    final (sendPort, compute) = args;
    try {
      sendPort.send(_IsolateValue(await compute()));
    } catch (e, st) {
      sendPort.send([e.toString(), st.toString()]);
    }
  }

  /// `Isolate.spawn` entry point for [_runDayBlocksCancellable]. Must be a
  /// static/top-level function taking exactly one (sendable) argument.
  static void _dayBlocksIsolateEntry((SendPort, _DayBlocksInput) args) {
    final (sendPort, input) = args;
    try {
      sendPort.send(_computeDayBlocks(input));
    } catch (e, st) {
      sendPort.send([e.toString(), st.toString()]);
    }
  }

  /// The full PURE second half of per-day derivation, run OFF the calling
  /// isolate via a cancellable spawned isolate (see [_runDayBlocksCancellable],
  /// [_derivePreparedDay]). Previously ALL of this ran on whatever isolate
  /// drove the engine — the UI isolate for the foreground light pass fired on
  /// every sync — producing multi-second main-thread hangs (rolling RSA
  /// Lomb-Scargle over the 24 h day, nap re-staging, workout detection, wake
  /// features, steps/energy). DB reads are performed by the caller and passed
  /// in; DB writes + notifications are returned as descriptors for the caller
  /// to apply.
  static _DayBlocksOutput _computeDayBlocks(_DayBlocksInput inp) {
    final daySub = inp.daySub;
    final sleepSub = inp.sleepSub;
    final onset = inp.onsetSec;
    final offset = inp.offsetSec;
    final bundlePatch = <String, dynamic>{};
    final seriesPatch = <String, dynamic>{};
    // Working scalars — everything computed below is written here and merged
    // back by the caller. It used to be seeded with `{'rhr': inp.rhr}` under a
    // comment claiming the pure helpers read it; nothing does (they take
    // `restingHr` as an argument), and the seed then had to be deleted again
    // before returning. `inp.rhr` is the NOCTURNAL resting HR, never the
    // daytime fallback — see `_DayBlocksInput.rhr`.
    final scMap = <String, dynamic>{};

    final wake = applyDayActivity(
      bundle: bundlePatch,
      scalars: scMap,
      daySub: daySub,
      profile: inp.profile,
      sleepOnsetSec: onset,
      sleepOffsetSec: offset,
      dayStartSec: inp.dayStartSec,
      // NOT `inp.dayEndSec` — that is the data edge. See `applyDayActivity`.
      dayCalendarEndSec: localNextMidnightSecForDayLabel(inp.date),
      dataNowSec: inp.dataNowSec,
      plannerEdges: inp.plannerEdges,
      restingHr: inp.rhr ?? inp.rhrFallback,
      rhrHistory: inp.rhrHistory,
      dynFloorG: inp.dynFloorG,
      liveStepsReal: inp.liveStepsReal,
      liveStepsFromStrap: inp.liveStepsFromStrap,
      wearableSteps: inp.wearableSteps,
      counterProfile: inp.counterProfile,
      counterWearing: inp.counterWearing,
      asleepMinutes: inp.asleepMinutes,
      dynHistoryDays: inp.dynHistoryDays,
      stepSpans: inp.stepSpans,
      sessions: inp.savedSessions,
      tonightSleepOnsetSec: inp.tonightSleepOnsetSec,
      quietHrrHistory: inp.quietHrrHistory,
    );

    // One stillness pass for the two daytime series that gate on it.
    final cut = ana.calibrationFor(_quietEnmoCutG, daySub.deviceFamily);
    final still = cut == null ? null : _stillSeconds(daySub, cut);
    bundlePatch['daytime_hrv'] = _daytimeHrv(daySub, onset, offset,
        tonightSleepOnsetSec: inp.tonightSleepOnsetSec, still: still);
    seriesPatch['hrv_day'] = dayHrvCurve(daySub);
    seriesPatch['resp_day'] = dayRespCurve(daySub,
        sleepOnsetSec: onset,
        sleepOffsetSec: offset,
        tonightSleepOnsetSec: inp.tonightSleepOnsetSec,
        still: still);
    seriesPatch['skin_temp_day'] = _daySkinTempCurve(daySub);
    bundlePatch['restlessness'] = _restlessness(sleepSub);
    // napSub extends a few hours past this day's calendar end so a nap/
    // secondary-sleep block spanning midnight isn't bisected — but a run that
    // actually STARTS in that borrowed buffer belongs to tomorrow (which sees
    // it in its own regular window), so both helpers drop anything starting
    // at/after dayEndSec to avoid double-counting.
    // Naps FIRST — `_sleepPeriods` lists exactly these, so the Timeline bands
    // and the Sleep-periods cards can never disagree again.
    final napSuggestions = <Map<String, dynamic>>[];
    final napPeriods = _attachNaps(
      bundlePatch,
      scMap,
      inp.napSub,
      onset,
      offset,
      attributionStartSec: inp.dayStartSec,
      attributionEndSec: inp.dayEndSec,
      wristOff: inp.wristOffSpans,
      charging: inp.chargingSpans,
      napEdits: inp.napEdits,
      candidates: napSuggestions,
      napExcludeEndSec: inp.napExcludeEndSec ?? offset,
      tonightSleepOnsetSec: inp.tonightSleepOnsetSec,
      tonightSleepOffsetSec: inp.tonightSleepOffsetSec,
      rejectedSleep: inp.rejectedSleepSpans,
      dataEdgeSec: inp.napDataEdgeSec,
    );
    bundlePatch['sleep_periods'] = _sleepPeriods(
      onset,
      offset,
      napPeriods,
      mainTstMin: inp.mainTstMin,
      mainEfficiency: inp.mainEfficiency,
    );
    bundlePatch['daytime_beats'] = _daytimeBeats(
      daySub,
      [
        if (offset > onset) (onset, offset),
        if (inp.tonightSleepOnsetSec > 0)
          (inp.tonightSleepOnsetSec, inp.dayEndSec + 1),
      ],
      still,
    );
    bundlePatch['sleep_charging'] = sleepChargingBlock(
      inp.chargingSpans,
      onset,
      offset,
    );
    // `detected_workouts` is NOT written. It was a permanently-empty stub kept
    // for a WorkoutDetector pass that was going to be re-homed here; analytics
    // has since deleted `workout_detect.dart`, so there is no pass to re-home
    // and no reason to write an empty list every day. The repository's reader
    // already skips a missing key, and auto-detected bouts reach the UI through
    // `workout_suggestions` below.

    final wc = _computeWorkouts(
      s: daySub,
      maxHr: inp.maxHrUsed,
      // Same resting HR, same order as the day's strain (`applyDayActivity`):
      // the night's own, else the typed value, else the median of the user's
      // prior nights. Detection used to take the night's own only, so a day
      // whose night was under 3 h (`kRhrMinSleepSec`) suggested nothing until
      // a later sleep was booked to it, days after the workout (edge#1382).
      // With none of the three it still abstains.
      rhrScalar: inp.rhr ??
          inp.profile.restingHrManual?.toDouble() ??
          inp.rhrFallback,
      saved: inp.savedSessions,
      date: inp.date,
      dayEndSec: inp.dayEndSec,
      dataNowSec: inp.dataNowSec,
      askEdgeSec: inp.napDataEdgeSec,
      counterProfile: inp.counterProfile,
    );
    // [] means "ran, found nothing" (the 1-min columns read it as a measured
    // 0). When detection was skipped write an explicit null, not an absent key:
    // carryForwardDetail restores absent keys from the previous row, which
    // would bring back a stale list as today's count.
    bundlePatch['workout_suggestions'] = wc.detectionRan ? wc.boutJson : null;
    if (wc.hrrBpm != null) scMap['hrr_bpm'] = wc.hrrBpm;
    if (wc.hrrTauS != null) scMap['hrr_tau_s'] = wc.hrrTauS;
    var ceilingComputations = 0;
    final ceilingComputed = <String, _SessionCeiling>{};
    final ceiling = _dayHrCeiling(daySub, inp.savedSessions,
        reuse: inp.ceilingReuse, computed: ceilingComputed,
        onCompute: () => ceilingComputations++);
    bundlePatch['hr_ceiling'] = ceiling;
    // TS-03 — the day's observed ceiling as a SCALAR too, so the app-wide
    // "highest we've seen" is a max over `metric_series` (one small query the
    // baseline cache already loads) instead of a scan of every stored bundle.
    // The envelope above keeps the date/session/hold the copy needs; this is
    // just the number, and only when the day actually held one.
    // `Metric.toJson` writes the STRING '—' for an absent value, not null, so
    // this must type-test rather than cast.
    final ceilingValue = ceiling['value'];
    if (ceilingValue is Map && ceilingValue['bpm'] is num) {
      scMap['hr_ceiling_bpm'] = (ceilingValue['bpm'] as num).toDouble();
    }

    _attachWristOrientation(bundlePatch, daySub, onset, offset);
    bundlePatch['advanced_sleep'] = const {'present': false};

    // Feature 6: Restlessness Map (5-min movement heatmap of the sleep window).
    if (sleepSub.length > 0) {
      bundlePatch['restlessness_map'] = restlessnessMap(sleepSub);
    }

    // Feature 2 (fit-quality diagnostic) is GONE, not disabled. It scored band
    // tightness from `skinContact`, and there is no contact-quality field to
    // score: the byte is the sign+exponent half of a float32, which is why its
    // only observed values are {0, 63-70, 194-198}. On the decoded path it was
    // additionally a hardcoded 0 (`decoded_onehz` has no such column), so the
    // gate could never fire. A diagnostic built on a non-measurement is worse
    // than no diagnostic.

    return _DayBlocksOutput(
      ceilingComputations: ceilingComputations,
      ceilingComputed: ceilingComputed,
      bundlePatch: bundlePatch,
      seriesPatch: seriesPatch,
      scalarPatch: scMap,
      wake: wake,
      suggestionsToPersist: wc.suggestionsToPersist,
      suggestionHeld: wc.detectionRan ? wc.suggestionHeld : null,
      napSuggestions: napSuggestions,
      sessionHrrWrites: wc.sessionHrrWrites,
    );
  }

  @visibleForTesting
  static bool workoutDetectionRanForTest({
    required Substrate s,
    required double? rhr,
  }) =>
      _computeWorkouts(
        s: s,
        maxHr: 190,
        rhrScalar: rhr,
        saved: const [],
        date: '2026-10-04',
        dayEndSec: 0,
        dataNowSec: 0,
      ).detectionRan;

  /// PURE compute half of workout SUGGESTIONS (`autoDetectWorkouts`) + HRR.
  ///
  /// Runs inside the day-blocks isolate: one detector pass over the day's 1 Hz HR
  /// (+ gravity motion) yields the detected bouts (excluding any already-saved
  /// manual/live session, passed in via [saved] which the caller read from the DB
  /// on the DB-owning isolate) and each bout's HR-tail HRR-60s drop. Returns the
  /// bout JSON, the mean `hrr_bpm`, the retrospective per-session HRR writes, the
  /// recent-day suggestions to persist, and the freshly-ended notif candidate —
  /// the DB writes + notification are performed by the caller on the main isolate.
  static _WorkoutCompute _computeWorkouts({
    required Substrate s,
    required int? maxHr,
    required double? rhrScalar,
    required List<Map<String, dynamic>> saved,
    required String date,
    required int dayEndSec,
    required int dataNowSec,
    // How far the data reaches while more can still arrive; null holds nothing.
    int? askEdgeSec,
    StepCalibrationProfile? counterProfile,
  }) {
    try {
      final n = s.length;
      if (n < 60) return const _WorkoutCompute.empty();
      final hrTs = <int>[];
      final hrBpm = <int>[];
      for (var i = 0; i < n; i++) {
        if (s.hr[i] > 0) {
          hrTs.add(s.tsSec[i]);
          hrBpm.add(s.hr[i]);
        }
      }
      if (hrBpm.length < 60) return const _WorkoutCompute.empty();
      // Feed the detector only the seconds that carry a real gravity vector.
      // Absent accel reads as a motionless wrist, which is exactly the shape
      // that suppresses a workout candidate — a missed workout, silently.
      final mTs = <int>[], mAx = <double>[], mAy = <double>[], mAz = <double>[];
      for (var i = 0; i < n; i++) {
        if (!s.accelPresentAt(i)) continue;
        mTs.add(s.tsSec[i]);
        mAx.add(s.ax[i]);
        mAy.add(s.ay[i]);
        mAz.add(s.az[i]);
      }
      final motion = ana.AutoWorkoutDetector.motionPoints(mTs, mAx, mAy, mAz);
      // Exclude windows the user has already logged (manual/live wins).
      // A still-running session (status='live') has a null end_ts — treat it
      // as open through "now" rather than dropping it, or its own live
      // minutes get mistaken for an undiscovered bout.
      final savedSpans = <ana.SavedWorkoutSpan>[
        for (final r in saved)
          if (r['start_ts'] is int)
            ana.SavedWorkoutSpan(
              r['start_ts'] as int,
              r['end_ts'] is int ? r['end_ts'] as int : dataNowSec,
            ),
      ];
      final rhr = rhrScalar?.round();
      // Auto-detection needs a real resting-HR baseline. Without one the detector
      // can't compute a trustworthy %HRR floor and ordinary daytime HR reads as a
      // workout. With no resting HR for this day (see the caller for which ones
      // count), skip detection entirely (HRR for already-saved sessions below
      // still runs).
      final bouts = rhr == null
          ? const <ana.DetectedWorkout>[]
          : (ana.autoDetectWorkouts(
                hrTs: hrTs,
                hrBpm: hrBpm,
                restingBpm: rhr,
                maxBpm: maxHr,
                motion: motion,
                savedSpans: savedSpans,
              ).value ??
              const <ana.DetectedWorkout>[]);

      // HRR per bout from the per-second HR tail bracketing each bout end.
      final drops = <double>[];
      final taus = <double>[];
      final boutJson = <Map<String, dynamic>>[];
      for (final b in bouts) {
        final r = _hrrForBout(s, b.endSec);
        final m = r.hrrBpm;
        if (m != null) drops.add(m);
        if (r.tauSec != null) taus.add(r.tauSec!);
        boutJson.add({
          'start': b.startSec,
          'end': b.endSec,
          'avg_bpm': b.avgBpm,
          'peak_bpm': b.peakBpm,
          'duration_min': b.durationMin,
          'sport': b.sport,
          if (m != null) 'hrr_bpm': double.parse(m.toStringAsFixed(1)),
          if (r.tauSec != null) 'hrr_tau_s': r.tauSec!.round(),
        });
      }
      // Brisk walks stay under the detector's heart-rate gate; the band's own
      // step counter sees them. No HRR here: once saved, a walk gets it like any
      // session.
      if (rhr != null) {
        final from = s.tsSec.first ~/ 60, to = s.tsSec.last ~/ 60;
        final minuteTs = [for (var m = from; m <= to; m++) m * 60];
        final ticks = counterTicksPerWindow(
          s,
          [for (final t in minuteTs) (t, t + 60)],
          cumulativeCounterModulus:
              ana.calibrationFor(_stepCounterModulus, s.deviceFamily),
          // Steps per minute: a minute read across a missing record holds the
          // steps of more than 60 s.
          perSeconds: 60,
        );
        if (ticks != null) {
          final walks = ana.autoDetectWalks(
            minuteTs: minuteTs,
            minuteSteps: [
              for (final t in ticks)
                t == null ? null : applyStepCalibration(t, counterProfile),
            ],
            hrTs: hrTs,
            hrBpm: hrBpm,
            excludeSpans: [
              ...savedSpans,
              for (final b in bouts)
                ana.SavedWorkoutSpan(b.startSec, b.endSec),
            ],
          ).value;
          for (final w in walks ?? const <ana.DetectedWorkout>[]) {
            boutJson.add({
              'start': w.startSec,
              'end': w.endSec,
              'avg_bpm': w.avgBpm,
              'peak_bpm': w.peakBpm,
              'duration_min': w.durationMin,
              'sport': w.sport,
            });
          }
          boutJson.sort((a, b) => (a['start'] as int).compareTo(b['start'] as int));
        }
      }
      // Also fill HRR for already-saved sessions (manual/live) retrospectively
      // from the substrate around each session's end — so the workout detail
      // screen shows HRR without buffering 60 s after a live stop.
      final sessionHrr = <(String, double)>[];
      for (final r in saved) {
        final id = r['id'];
        final endTs = r['end_ts'];
        if (id is! String || endTs is! int) continue;
        final rec = _hrrForBout(s, endTs);
        final m = rec.hrrBpm;
        if (rec.tauSec != null) taus.add(rec.tauSec!);
        if (m != null) {
          drops.add(m);
          sessionHrr.add((id, double.parse(m.toStringAsFixed(1))));
        }
      }
      final hrrBpm = drops.isEmpty
          ? null
          : double.parse(
              (drops.reduce((a, c) => a + c) / drops.length).toStringAsFixed(1));
      // Mean tau over the bouts that SURVIVED the residual gate — deliberately
      // a different denominator from `hrrBpm`'s, because the gate abstains
      // often and pretending otherwise would average a fit never made.
      final hrrTauS = taus.isEmpty
          ? null
          : double.parse(
              (taus.reduce((a, c) => a + c) / taus.length).toStringAsFixed(1));

      // The DB-owning layer applies the activation cutoff and alert policy.
      final toPersist = <Map<String, dynamic>>[];
      var held = false;
      // ONE definition of the row id. The notification checks the table by it
      // and opens the screen on it, so a second copy of the format here would
      // drift into a prompt that silently never fires again.
      String sugId(int startSec) => '$date:$startSec';
      if (boutJson.isNotEmpty) {
        for (final b in boutJson) {
          // The detector joins effort that resumes within restBridgeMaxS, so a
          // bout this fresh may still be going. Asked now, "yes" saves a cut
          // workout and the rest of it is never offered.
          if (askEdgeSec != null &&
              askEdgeSec - (b['end'] as int) <= ana.AutoWorkoutDetector.restBridgeMaxS) {
            held = true;
            continue;
          }
          toPersist.add({
            'id': sugId(b['start'] as int),
            'date': date,
            'start_ts': b['start'],
            'end_ts': b['end'],
            'avg_bpm': b['avg_bpm'],
            'peak_bpm': b['peak_bpm'],
            'duration_min': b['duration_min'],
            'sport': b['sport'],
            'dismissed': 0,
          });
        }

      }
      return _WorkoutCompute(
        detectionRan: rhr != null,
        boutJson: boutJson,
        hrrBpm: hrrBpm,
        hrrTauS: hrrTauS,
        sessionHrrWrites: sessionHrr,
        suggestionsToPersist: toPersist,
        suggestionHeld: held,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('[derive] auto-workout/HRR FAILED/skipped: $e');
      return const _WorkoutCompute.empty();
    }
  }

  /// TS-03 — the day's OBSERVED heart-rate ceiling: the highest bpm any of this
  /// day's SAVED sessions held for ≥15 continuous seconds with corroborating
  /// motion, tagged with the session it came from.
  ///
  /// NOT a physiological HRmax and not a substitute for one. Whoever renders it
  /// says "highest we've seen: 184, on 3 Aug" with the date and the session,
  /// never "your max HR is 184", and never invites a max-effort test. The
  /// app-wide ceiling is the max over days of the PRESENT values — a one-line
  /// reduce for the reader, deliberately not a second function here, so the
  /// hold+motion guard cannot be bypassed by reducing over un-guarded numbers.
  ///
  /// Absent is the common case and it is correct: most sessions do not test
  /// your ceiling. So is an unknown device family — the motion gate is a
  /// property of the sensor package and gen4's floor is not a default (see
  /// `observed_max_hr.dart`).
  ///
  /// Sessions are scored ONE AT A TIME, never as a concatenated day: a hold
  /// must be continuous inside one session, and stitching two sessions would
  /// invent a hold across the gap between them.
  @visibleForTesting
  static Map<String, dynamic> dayHrCeiling(
    Substrate s,
    List<Map<String, dynamic>> saved,
  ) =>
      _dayHrCeiling(s, saved);

  // Reuse carries the full Metric JSON, including absence, and its unrounded
  // bpm. Comparing serialized/rounded values could choose a different session.
  static Map<String, dynamic> _dayHrCeiling(
    Substrate s,
    List<Map<String, dynamic>> saved, {
    Map<String, _SessionCeiling> reuse = const {},
    Map<String, _SessionCeiling>? computed,
    void Function()? onCompute,
  }) {
    Map<String, dynamic>? bestJson;
    double? bestBpm;
    String? bestId;
    String? bestType;
    Map<String, dynamic>? lastAbsentJson;
    for (final row in saved) {
      final start = (row['start_ts'] as num?)?.toInt();
      final end = (row['end_ts'] as num?)?.toInt();
      if (start == null || end == null || end <= start) continue;
      final id = row['id']?.toString();
      var result = row['status'] == 'done' ? reuse[id] : null;
      if (result == null) {
        final hr = <ana.HrSample>[];
        final accel = <ana.AccelSample>[];
        for (var i = 0; i < s.length; i++) {
          final t = s.tsSec[i];
          if (t < start) continue;
          if (t >= end) break;
          final tsMs = t * 1000.0;
          hr.add(ana.HrSample(tsMs, s.hr[i].toDouble()));
          accel.add(ana.AccelSample(tsMs, s.ax[i], s.ay[i], s.az[i],
              valid: s.accelPresentAt(i)));
        }
        if (hr.isEmpty) continue;
        onCompute?.call();
        final m = ana.sessionHrCeiling(hr, accel, deviceFamily: s.deviceFamily);
        result = (json: m.toJson((v) => v.toJson()),
            bpm: m.present ? m.value!.bpm : null);
        if (id != null && row['status'] == 'done') computed?[id] = result;
      }
      final bpm = result.bpm;
      if (bpm == null) {
        lastAbsentJson = result.json;
        continue;
      }
      if (bestBpm == null || bpm > bestBpm) {
        bestJson = result.json;
        bestBpm = bpm;
        bestId = id;
        bestType = row['type']?.toString();
      }
    }
    final json = bestJson ??
        lastAbsentJson ??
        const ana.Metric<ana.HrCeiling>.absent(
          tier: ana.Tier.high,
          inputs_used: ['hr_1hz', 'accel_1hz', 'device_family'],
          note: 'no saved session on this day to observe a ceiling in',
        ).toJson((v) => v.toJson());
    return {
      ...json,
      'session_id': ?bestId,
      'session_type': ?bestType,
    };
  }

  /// HRR-60s + the recovery time constant for a bout ending at [endSec]: build
  /// the per-second HR tail around the end index, delegate the drop to
  /// [ana.hrRecovery] and fit tau over the same tail. Either half may be null.
  static ({double? hrrBpm, double? tauSec}) _hrrForBout(
      Substrate s, int endSec) {
    const none = (hrrBpm: null, tauSec: null);
    final n = s.length;
    if (n == 0) return none;
    // Find the index nearest the bout end.
    var endIdx = -1;
    for (var i = 0; i < n; i++) {
      if (s.tsSec[i] >= endSec) {
        endIdx = i;
        break;
      }
    }
    if (endIdx < 0) endIdx = n - 1;
    // A hole across the bout end (strap back on, sync gap) makes the first
    // sample after it a moment the band only started recording again: its HR
    // is not the exercise peak and the drop from it is not a recovery.
    // hrRecovery's own 30 s gap tolerance, measured from the bout end.
    if (s.tsSec[endIdx] - endSec > 30) return none;
    // SLICE BY TIME, not by array position. The substrate is one row per
    // DECODED RECORD, not a dense 1 Hz grid, so `endIdx ± 30/75` used to cut a
    // window whose real duration depended on how gappy the tail was: on a sparse
    // day it stopped well short of +60 s (no recovery sample — HRR silently
    // absent), on a dense one it reached far past it. The comment below already
    // said this about `hrRecovery`'s own +60 s; the slice feeding it never
    // followed. ±30/+75 SECONDS around the bout end, so the 60-second sample is
    // always inside the window when the data exists at all.
    // +180 s, not +75: HRR-60 only ever needed to reach the 60-second sample,
    // but tau is fitted over the whole decay and a 75-second tail is one time
    // constant of curve. Widening does NOT move `hrr_bpm` — `hrRecovery` locates
    // its recovery point on the CLOCK and stops at the first sample past +60 s.
    const preSec = 30, postSec = 180;
    var lo = endIdx;
    while (lo > 0 && s.tsSec[lo - 1] >= endSec - preSec) {
      lo--;
    }
    var hi = endIdx;
    while (hi + 1 < n && s.tsSec[hi + 1] <= endSec + postSec) {
      hi++;
    }
    final tail = <int>[for (var i = lo; i <= hi; i++) s.hr[i]];
    // `hrRecovery` reads "+60 s" off `tsSec`, not off the array index — on a
    // gappy tail the recovery sample would otherwise be many minutes
    // post-exercise and the drop is overstated, read by the user as a fitness
    // marker.
    final tailTs = <int>[for (var i = lo; i <= hi; i++) s.tsSec[i]];
    final m = ana.hrRecovery(
      tail,
      endIndex: endIdx - lo,
      recoverySec: 60,
      tsSec: tailTs,
    );
    return (
      hrrBpm: m.present ? m.value!.dropBpm : null,
      tauSec: _recoveryTau(tail, tailTs, endIdx - lo),
    );
  }

  /// Recovery time constant (s) from a monoexponential fit of the post-exercise
  /// HR decay: `hr(t) = C + A*exp(-t/tau)` over 0…180 s after the bout end.
  ///
  /// Grid-search tau; A and C fall out of a linear least squares once tau is
  /// fixed, so there is no optimiser here and no starting point to get wrong.
  ///
  /// PUBLISHED ALONGSIDE HRR-60, NEVER INSTEAD OF IT. tau is not
  /// intensity-invariant — HR recovery is biphasic and the fast-phase constant
  /// is itself intensity-dependent, so one exponential over 0-180 s conflates
  /// the two phases. The gate below abstains rather than fit a shape that is not
  /// there: it needs a clean stop (enough samples, a real fall, no long hole)
  /// and a residual small against the decay it claims to describe.
  @visibleForTesting
  static double? recoveryTau(List<int> hr, List<int> tsSec, int endIdx) =>
      _recoveryTau(hr, tsSec, endIdx);

  static double? _recoveryTau(List<int> hr, List<int> tsSec, int endIdx) {
    if (endIdx < 0 || endIdx >= hr.length) return null;
    final t = <double>[], y = <double>[];
    final t0 = tsSec[endIdx];
    var lastTs = t0;
    for (var i = endIdx; i < hr.length; i++) {
      if (tsSec[i] - lastTs > 30) break; // hole — the tail stops here
      lastTs = tsSec[i];
      if (hr[i] < kHrFloorBpm) continue;
      t.add((tsSec[i] - t0).toDouble());
      y.add(hr[i].toDouble());
    }
    // Need most of the 180 s and a real fall to fit at all.
    if (t.length < 60 || t.last < 120) return null;
    final peak = y.reduce(math.max);
    final floor = y.reduce(math.min);
    if (peak - floor < 15) return null; // no fall — not a recovery

    double? bestTau;
    var bestSse = double.infinity;
    for (var tau = 15.0; tau <= 240.0; tau += 2.5) {
      // Linear LS of y ~ C + A*x where x = exp(-t/tau).
      var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0;
      final n = t.length;
      for (var i = 0; i < n; i++) {
        final x = math.exp(-t[i] / tau);
        sx += x;
        sy += y[i];
        sxx += x * x;
        sxy += x * y[i];
      }
      final den = n * sxx - sx * sx;
      if (den.abs() < 1e-9) continue;
      final a = (n * sxy - sx * sy) / den;
      final c = (sy - a * sx) / n;
      if (a <= 0) continue; // rising, not decaying
      var sse = 0.0;
      for (var i = 0; i < n; i++) {
        final r = y[i] - (c + a * math.exp(-t[i] / tau));
        sse += r * r;
      }
      if (sse < bestSse) {
        bestSse = sse;
        bestTau = tau;
      }
    }
    if (bestTau == null) return null;
    // Residual gate. An RMSE over 3 bpm means the tail is not the single decay
    // we just claimed it was — abstain rather than loosen it.
    final rmse = math.sqrt(bestSse / t.length);
    if (rmse > 3.0) return null;
    // A tau pinned to either end of the grid is the search running out of room,
    // not a measurement.
    if (bestTau <= 15.0 || bestTau >= 240.0) return null;
    return bestTau;
  }

  /// Low-confidence WRIST ORIENTATION during the sleep window (`positionSeries`).
  /// Explicitly a WRIST measure (body-position PROXY), never claimed as the
  /// sleeper's supine/side/prone body position. Emits a dominant-orientation
  /// summary + per-position minutes + an orientation-change count. Best-effort.
  static void _attachWristOrientation(
    Map<String, dynamic> bundle,
    Substrate s,
    int onsetSec,
    int offsetSec,
  ) {
    try {
      if (offsetSec <= onsetSec) return;
      final epoch = <ana.AccelSample>[
        for (var i = 0; i < s.length; i++)
          if (s.tsSec[i] >= onsetSec && s.tsSec[i] < offsetSec)
            ana.AccelSample(s.tsSec[i] * 1000.0, s.ax[i], s.ay[i], s.az[i],
                valid: s.accelPresentAt(i))
      ];
      if (epoch.length < 60) return;
      final tilts = ana.positionSeries(epoch, epochSec: 30);
      if (tilts.isEmpty) return;
      // Per-position minutes (each epoch ≈ 30 s) + orientation-change count.
      final mins = <String, double>{};
      var changes = 0;
      String? prev;
      for (final t in tilts) {
        mins[t.position] = (mins[t.position] ?? 0) + 0.5; // 30 s
        if (prev != null && prev != t.position) changes++;
        prev = t.position;
      }
      String dominant = 'unknown';
      var best = -1.0;
      mins.forEach((k, v) {
        if (v > best) {
          best = v;
          dominant = k;
        }
      });
      bundle['wrist_orientation'] = <String, dynamic>{
        'dominant': dominant,
        'minutes': mins,
        'changes': changes,
        'epochs': tilts.length,
        'confidence': 'low',
        'tier': ana.Tier.relative,
        'note': 'WRIST orientation during sleep (gravity-tilt). A body-position '
            'PROXY, NOT supine/side/prone body position — the wrist moves '
            'independently of the torso.',
      };
    } catch (e) {
      if (kDebugMode) debugPrint('[derive] wrist-orientation FAILED/skipped: $e');
    }
  }

  // static: pure day-label arithmetic, and `rawPruneCutoffSec` /
  // `rescanDayIds` need them.
  static int _localDayLabelToSec(String day) {
    final d = DateTime.tryParse(day);
    if (d == null) return 0;
    return DateTime(d.year, d.month, d.day).millisecondsSinceEpoch ~/ 1000;
  }

  // was `_localDayLabelToSec(day) + 86400` at every call site - assumes every
  // local day is exactly 24h, which is wrong on the two DST-transition days a
  // year (23h/25h). DateTime normalizes the day+1 overflow itself and
  // .millisecondsSinceEpoch already respects local DST rules, so just asking
  // for the START of the NEXT day gets this right without hardcoding a
  // day length.
  static int _localNextDayLabelToSec(String day) {
    final d = DateTime.tryParse(day);
    if (d == null) return 0;
    return DateTime(d.year, d.month, d.day + 1).millisecondsSinceEpoch ~/ 1000;
  }

  /// The exception, trimmed to what fits in a skip marker.
  static String _skipDetail(Object error) {
    final s = error.toString();
    return s.length <= 240 ? s : s.substring(0, 240);
  }

  String _skipReasonForError(Object error) {
    final msg = error.toString();
    if (msg.contains('day_prepare_budget_exceeded')) {
      return 'day_prepare_budget_exceeded';
    }
    if (msg.contains('TimeoutException')) {
      return 'timeout';
    }
    return 'error';
  }

  /// The substrate range to LOAD so [calendarDays] can actually run its
  /// documented nocturnal search for [dayId].
  ///
  /// `calendarDays` searches from the previous local NOON
  /// (`dayStart − kNocturnalSearchLookbackSec`), and its comment records that
  /// widening from the old prev-18:00 window as deliberate — "the old
  /// prev-18:00 → noon window missed late wakes and forced the detector to act
  /// like there was only one candidate sleep". But this loader only fetched
  /// `dayStart − 6 h` (= 18:00), and `searchStart = math.max(dataStart, …)`
  /// clipped the search right back to the slice start, so the widening was a
  /// no-op and any sleep onset before 18:00 was truncated. Load the whole
  /// window the day model asks for, from the one shared constant.
  (int, int) _targetDayWindow(String dayId) {
    final startSec = _localDayLabelToSec(dayId);
    final endSec = _localNextDayLabelToSec(dayId);
    return (math.max(0, startSec - kNocturnalSearchLookbackSec), endSec - 1);
  }

  /// Test seam for [_targetDayWindow] — the bug was that this loader and
  /// [calendarDays]' search window silently disagreed, so the agreement is
  /// pinned directly.
  @visibleForTesting
  (int, int) debugTargetDayWindow(String dayId) => _targetDayWindow(dayId);

  /// Test seam for [_sleepPeriods] — "an unjudged day publishes no total" is a
  /// one-line invariant guarding a user-visible number, so it is pinned
  /// directly rather than through a full derive pass.
  @visibleForTesting
  static Map<String, dynamic> debugSleepPeriods(
    int onsetSec,
    int offsetSec,
    List<Map<String, dynamic>>? naps, {
    int? mainTstMin,
    double? mainEfficiency,
  }) =>
      _sleepPeriods(
        onsetSec,
        offsetSec,
        naps,
        mainTstMin: mainTstMin,
        mainEfficiency: mainEfficiency,
      );
  @visibleForTesting
  static ({double? hrrBpm, double? tauSec}) debugHrrForBout(
          Substrate s, int endSec) =>
      _hrrForBout(s, endSec);

  @visibleForTesting
  static Future<List<List<int>>> debugRejectedSleepSpans(String date) =>
      _rejectedSleepSpans(date);

  /// Main-sleep windows the user rejected for this day's night and for
  /// tonight's (the next label's, which can begin inside this day's nap
  /// window). Read on the main isolate; the worker has no database.
  static Future<List<List<int>>> _rejectedSleepSpans(String date) async {
    final out = <List<int>>[];
    // The next CALENDAR label, not the label of the day's last sample: on a
    // day whose data stops before midnight that is `date` again, and a reject
    // stored under tomorrow would never be read.
    for (final label in {date, dayLabelBefore(date, -1) ?? date}) {
      final ov = await LocalDb.getSleepOverride(label);
      if (ov == null || ov['source'] != 'rejected') continue;
      final on = (ov['onset_ts'] as num).toInt();
      final off = (ov['offset_ts'] as num).toInt();
      // A reject with no detected window stores a one-second placeholder at
      // midnight; it marks nothing and must not knock out a nap spanning it.
      if (off - on > 60) out.add([on, off]);
    }
    return out;
  }

  /// Test seam for [_attachNaps] — the day-boundary attribution rules (drop
  /// tomorrow's leading nap, drop yesterday's trailing one) decide which day a
  /// nap's minutes are credited to, and are cheap to state directly.
  @visibleForTesting
  static List<Map<String, dynamic>>? debugAttachNaps(
    Map<String, dynamic> bundle,
    Map<String, dynamic>? scMap,
    Substrate s,
    int onsetSec,
    int offsetSec, {
    int? attributionStartSec,
    int? attributionEndSec,
    List<List<int>> wristOff = const [],
    List<List<int>> charging = const [],
    List<NapEdit> napEdits = const [],
    List<Map<String, dynamic>>? candidates,
    int? napExcludeEndSec,
    int tonightSleepOnsetSec = 0,
    int tonightSleepOffsetSec = 0,
    List<List<int>> rejectedSleep = const [],
    int? dataEdgeSec,
  }) =>
      _attachNaps(
        bundle,
        scMap,
        s,
        onsetSec,
        offsetSec,
        attributionStartSec: attributionStartSec,
        attributionEndSec: attributionEndSec,
        wristOff: wristOff,
        charging: charging,
        napEdits: napEdits,
        candidates: candidates,
        napExcludeEndSec: napExcludeEndSec,
        tonightSleepOnsetSec: tonightSleepOnsetSec,
        tonightSleepOffsetSec: tonightSleepOffsetSec,
        rejectedSleep: rejectedSleep,
        dataEdgeSec: dataEdgeSec,
      );

  void _log(String m) {
    if (kDebugMode) debugPrint('[derive] $m');
    log?.call('[derive] $m');
  }
}

/// Wrapper for a cancellable-isolate result, so a computation whose OWN result
/// happens to be a `List` (the uncaught-error wire format) or `null` (the
/// `onExit` signal) can never be misread as a failure.
class _IsolateValue {
  final Object? value;
  const _IsolateValue(this.value);
}

/// Test seam for [DerivationEngine._runIsolateCancellable] — the isolate
/// lifecycle guarantees (value / error / killed-on-timeout) are what the engine
/// depends on to never hang, so they're pinned directly.
/// Also used by wearable and session-window preparation in production.
Future<R> runCancellableIsolate<R>(
  FutureOr<R> Function() compute,
  Duration timeout, {
  String label = 'test',
}) =>
    DerivationEngine._runIsolateCancellable(compute, timeout, label: label);

typedef _SessionCeiling = ({Map<String, dynamic> json, double? bpm});
typedef _CeilingInput = ({int generation, Map<int, int> revisions});

/// Sendable input for [DerivationEngine._computeDayBlocks] — crosses the
/// `Isolate.run` boundary, so every field is plain data (Substrate is int/double
/// lists; Profile is a primitive data class). DB reads that the
/// pure compute needs are performed by the caller and passed in here.
class _DayBlocksInput {
  final Map<String, _SessionCeiling> ceilingReuse;
  final Substrate daySub;
  final Substrate napSub;
  final Substrate sleepSub;
  final Profile profile;
  final int onsetSec;
  final int offsetSec;

  /// Where nap detection's main-sleep exclusion ends: [offsetSec] plus the
  /// band trim (`sleep.band_offset_trim_sec`), i.e. the UNTRIMMED auto end, so
  /// a lie-in the band rule cut off the night is not reclaimed as a nap. Null
  /// = [offsetSec].
  final int? napExcludeEndSec;

  /// NOCTURNAL resting HR for this day (`scalars.rhr_nocturnal`) — null unless a
  /// sleep session was detected. NOT `scalars.rhr`, which is allowed to fall
  /// back to daytime HR for the resting-HR card and is not a TRIMP reference.
  final double? rhr;

  /// Prior nights' median resting HR, for strain, energy and workout detection
  /// on a day with no night of its own ([rhrFallbackFromHistory]).
  final double? rhrFallback;
  final List<double> plannerEdges;

  /// Prior nights' resting HR, so strain is scored against the same slow
  /// reference the quiet level was measured on ([ana.steadyRestingHr]). Empty
  /// when the user typed their own resting HR.
  final List<double> rhrHistory;
  final int? maxHrUsed;
  final int liveStepsReal;
  /// Step-counter calibration read on the main isolate; null = uncalibrated.
  final StepCalibrationProfile? counterProfile;
  /// `Wearing` code the profile is keyed to, 0 when refused for this day.
  final int counterWearing;

  /// Minutes (`epochSec ~/ 60`) this night and tonight's scored as sleep.
  final Set<int> asleepMinutes;

  /// How much of [liveStepsReal] the BAND's own 100 Hz pedometer was credited
  /// with after the per-window resolution; the rest is the phone's. Carried so
  /// the bundle can say which sensor counted without re-reading the DB from the
  /// isolate, which has no handle.
  final int liveStepsFromStrap;

  /// The active wearable's own step count for the day (its pedometer), or
  /// null: a whole-day alternative to the windowed sum, like the gen5 chip
  /// counter (`_writeSteps`). Read before the isolate, which has no handle.
  final int? wearableSteps;

  /// The day's step answer as `[startSec, endSec, steps]` spans
  /// ([DerivationEngine.energyStepSpans]) — the walking-cadence energy term
  /// prices wake minutes off these (see `cadenceSpmForMinutes`). Credited,
  /// never raw rows, so a step the ladder
  /// took back off a span cannot be priced here either.
  final List<List<int>> stepSpans;

  /// PERSONAL ambulatory floor (g, dynAmp units) from trailing days, or null
  /// when there isn't enough history yet — in which case the 1 Hz estimator
  /// abstains rather than falling back to a constant. Computed on the main
  /// isolate (it needs metric_series) and carried in, like the other history.
  final double? dynFloorG;

  /// How many trailing days backed [dynFloorG] — only for the cold-start note.
  final int dynHistoryDays;

  /// Prior days' `quiet_hrr` (strictly before [date]) — the same window the
  /// pure pipeline was handed, so both halves price strain on one level.
  final List<double> quietHrrHistory;

  final List<Map<String, dynamic>> savedSessions;

  /// The user's nap edits for this day, replayed over the detector's output.
  final List<NapEdit> napEdits;

  /// Strap-reported off-wrist spans ([startSec, endSec]) over the nap window.
  /// A band on a table is motionless and reads as deep rest — this is the
  /// dominant nap false positive, and the strap already tells us about it.
  final List<List<int>> wristOffSpans;

  /// Strap-reported charging spans — off-wrist by definition, and motionless.
  final List<List<int>> chargingSpans;

  /// Main-sleep TST (minutes) and efficiency (0..1) from ISOLATE 1.
  ///
  /// Carried explicitly because `_computeDayBlocks` builds its own fresh
  /// `scMap` seeded with `rhr` alone — reading `scMap['tst_min']` in there
  /// silently yields null forever, which is how the main sleep period came to
  /// report "—" for its duration.
  final int? mainTstMin;
  final double? mainEfficiency;

  final String date;

  /// Local midnight opening this calendar day — where `napSub` starts. Nap
  /// attribution needs BOTH boundaries: [dayEndSec] pushes a nap starting in
  /// the borrowed buffer onto tomorrow, and this one drops the tail of a nap
  /// yesterday already owns. See `_attachNaps`.
  final int dayStartSec;
  final int dayEndSec;
  final int dataNowSec;

  /// [dataNowSec] while more data can still arrive, else null. See `_attachNaps`
  /// and `_computeWorkouts`.
  final int? napDataEdgeSec;

  /// See `PreparedDerivationDay.tonightSleepOnsetSec`. 0 = none.
  final int tonightSleepOnsetSec;
  final int tonightSleepOffsetSec;

  /// Windows the user marked 'Not sleep' (this night and tonight's), as
  /// `[startSec, endSec]`. Nap suggestions overlapping one are dropped.
  final List<List<int>> rejectedSleepSpans;
  const _DayBlocksInput({
    this.ceilingReuse = const {},
    required this.daySub,
    required this.napSub,
    required this.sleepSub,
    required this.profile,
    required this.onsetSec,
    required this.offsetSec,
    this.napExcludeEndSec,
    required this.rhr,
    this.rhrFallback,
    required this.plannerEdges,
    this.rhrHistory = const [],
    required this.maxHrUsed,
    required this.liveStepsReal,
    this.counterProfile,
    this.counterWearing = Wearing.wrist,
    this.asleepMinutes = const {},
    this.liveStepsFromStrap = 0,
    this.wearableSteps,
    this.stepSpans = const [],
    required this.dynFloorG,
    required this.dynHistoryDays,
    this.quietHrrHistory = const [],
    required this.savedSessions,
    this.napEdits = const [],
    this.rejectedSleepSpans = const [],
    required this.wristOffSpans,
    required this.chargingSpans,
    required this.mainTstMin,
    required this.mainEfficiency,
    required this.date,
    required this.dayStartSec,
    required this.dayEndSec,
    required this.dataNowSec,
    this.napDataEdgeSec,
    this.tonightSleepOnsetSec = 0,
    this.tonightSleepOffsetSec = 0,
  });
}

/// Sendable output of [DerivationEngine._computeDayBlocks]. [bundlePatch] /
/// [seriesPatch] / [scalarPatch] are merged into the isolate-1 bundle on the main
/// isolate; [wake] is persisted; candidates are reconciled and session HRR
/// writes are applied by the database-owning caller.
class _DayBlocksOutput {
  final Map<String, _SessionCeiling> ceilingComputed;
  final int ceilingComputations;
  final List<Map<String, dynamic>> napSuggestions;
  final Map<String, dynamic> bundlePatch;
  final Map<String, dynamic> seriesPatch;
  final Map<String, dynamic> scalarPatch;
  final Map<String, dynamic> wake;
  final List<Map<String, dynamic>> suggestionsToPersist;

  /// A bout was found that may still be going, so it is not asked about yet.
  /// Null when detection did not run.
  final bool? suggestionHeld;
  final List<(String, double)> sessionHrrWrites;
  const _DayBlocksOutput({
    this.ceilingComputed = const {},
    this.ceilingComputations = 0,
    required this.bundlePatch,
    this.napSuggestions = const [],
    required this.seriesPatch,
    required this.scalarPatch,
    required this.wake,
    required this.suggestionsToPersist,
    required this.suggestionHeld,
    required this.sessionHrrWrites,
  });
}

/// Result of the pure workout compute ([DerivationEngine._computeWorkouts]).
class _WorkoutCompute {
  final List<Map<String, dynamic>> boutJson;
  final double? hrrBpm;
  final double? hrrTauS;
  final List<(String, double)> sessionHrrWrites;
  final List<Map<String, dynamic>> suggestionsToPersist;

  /// A bout was found that may still be going, so it is not asked about yet.
  final bool suggestionHeld;
  final bool detectionRan;
  const _WorkoutCompute({
    required this.detectionRan,
    required this.boutJson,
    required this.hrrBpm,
    required this.hrrTauS,
    required this.sessionHrrWrites,
    required this.suggestionsToPersist,
    required this.suggestionHeld,
  });
  const _WorkoutCompute.empty()
      : boutJson = const [],
        hrrBpm = null,
      hrrTauS = null,
        sessionHrrWrites = const [],
        suggestionsToPersist = const [],
        suggestionHeld = false,
        detectionRan = false;
}

double? _median(List<double> xs) {
  if (xs.isEmpty) return null;
  final vs = List<double>.from(xs)..sort();
  final mid = vs.length ~/ 2;
  return vs.length.isOdd ? vs[mid] : (vs[mid - 1] + vs[mid]) / 2;
}

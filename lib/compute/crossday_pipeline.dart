// CROSS-DAY PIPELINE — the cross-day analytics rollup (PURE, ISOLATE-SAFE).
//
// The per-day pipeline (onehz_pipeline.dart / deriveDayBundle) writes ONE
// derived bundle per physiological day. A whole family of tested analytics
// (illness CUSUM, multivariate anomaly, CTL/ATL/TSB load, skin-temp illness,
// the true Phillips SRI across days, social jetlag, chronotype, sleep debt,
// percentile-of-you, glass-box readiness, breathing-rate-variability) operate
// on a SERIES of days and were never wired in. This module gathers the recent
// day series and runs those families ONCE per derivation pass.
//
// PURITY: this file does NO DB/IO, no Flutter, no DateTime.now(), no Random —
// every input is supplied by the caller. The ONLY DateTime use is
// DateTime.parse(date) to read the calendar weekday for the free/work split,
// which is a deterministic function of the input string. Safe for Isolate.run
// and directly unit-testable.

import 'dart:math' as math;

import 'package:openstrap_analytics/onehz.dart' as ana;

import '../data/day_label.dart';

// Pure string helper only (the `need_input:name=…` note grammar) — no DB, no
// IO, no Flutter binding, so importing it does not compromise this file's
// isolate safety. One grammar for "a required input was missing" across both
// pipelines rather than a second one here.
import 'onehz_pipeline.dart' show kSleepClockAnchorSec, needInputNote;

/// Build the cross-day analytics bundle from a time-ordered (OLDEST FIRST) list
/// of per-day records and the user profile.
///
/// Each [daysOldestFirst] element is one day shaped like:
///   {'date': 'YYYY-MM-DD', 'rhr': num?, 'rmssd': num?, 'readiness': num?,
///    'resp_rate': num?, 'skin_temp_z': num?, 'skin_temp_adc': num?,
///    'skin_temp_family': String?, 'skin_temp_in_readiness': bool?,
///    'trimp': num?,
///    'onset_sec': int?, 'wake_sec': int?, 'tst_min': int?,
///    'clock_shift_sec': int? (present only for a night recorded in another
///      zone than the phone's current one — see [recordedClockShiftSec]),
///    'hypnogram': [{start,end,stage}]?}
///
/// Returns a JSON-safe map of the latest/aggregate cross-day results. Every
/// absent family serializes its honest `Metric.absent` envelope (value "—",
/// confidence 0) or null — never a fabricated number. `illness`, `anomaly` and
/// `temp_illness` are each the newest SETTLED night that family could score
/// (its inputs present), carrying that night's own `date` (null when none).
/// [cycleStartDates] are the user's own logged cycle-start days (`YYYY-MM-DD`,
/// any order). They are a CALENDAR log, never a detection: everything derived
/// from them says "the second half of your logged cycle", never "your luteal
/// phase". Empty ⇒ every cycle-aware family behaves exactly as it did before.
///
/// [sessionTypesByDate] maps a day label to every SAVED session that started
/// that day (TS-11). A day with more than one is dropped by the analytics, not
/// split — it belongs to no single type. Empty ⇒ `session_cost` is absent,
/// which is also its state for the first ten sessions of any type.
///
/// [methodFamilies] maps a device family to its method family (the
/// engine's `kMethodFamily`). The illness, anomaly and overreaching flags and
/// the breakdown's HRV, resting HR and breathing rate compare a night only with
/// nights of its own method family.
/// Empty ⇒ nights compare by their raw device family.
///
/// [asOfDay] (`YYYY-MM-DD`) is the day the bundle is built for. The training
/// load decays across the days between the newest row and it, as 0 impulses.
/// Null ⇒ the load is as of the newest row.
Map<String, dynamic> buildCrossDayBundle(
  List<Map<String, dynamic>> daysOldestFirst,
  Map<String, dynamic> profile, {
  List<String> cycleStartDates = const [],
  Map<String, List<String>> sessionTypesByDate = const {},
  Map<String, String> methodFamilies = const {},
  String? asOfDay,
}) {
  final days = daysOldestFirst;
  final n = days.length;

  // ── per-series arrays (preserve order, parallel to `days`) ─────────────────
  final dates = <String>[for (final d in days) (d['date'] as String?) ?? ''];
  // Calendar age of row i against the newest row (0 = newest). Unparseable
  // dates read as infinitely old so they never land in a recent window.
  final lastDay = n == 0 ? null : DateTime.tryParse(dates[n - 1]);
  int ageDays(int i) {
    final t = DateTime.tryParse(dates[i]);
    if (t == null || lastDay == null) return 1 << 30;
    return DateTime.utc(lastDay.year, lastDay.month, lastDay.day)
        .difference(DateTime.utc(t.year, t.month, t.day))
        .inDays;
  }
  final rhrList = <double?>[for (final d in days) _numOrNull(d['rhr'])];
  final rmssdList = <double?>[for (final d in days) _numOrNull(d['rmssd'])];
  final readyList = <double?>[for (final d in days) _numOrNull(d['readiness'])];
  final respList = <double?>[for (final d in days) _numOrNull(d['resp_rate'])];
  final tempList = <double?>[
    for (final d in days) _numOrNull(d['skin_temp_z']),
  ];
  // The temperature illness flag standardises its input once, itself, so it
  // takes the RAW nightly mean — never `skin_temp_z`. That z is already scored
  // against a mean/SD that holds the earlier fever nights, so it decays night
  // over night, and standardising it again let a real multi-night rise fall
  // under the flag's two-night persistence threshold.
  //
  // Raw values are in their device family's unit (gen4 ADC counts, gen5
  // centi-°C, a wearable's own scale), which the z-score had been hiding. Only
  // nights in the newest stamped scored night's family are kept; the rest are
  // null rather than mixed into one baseline.
  //
  // An unstamped night (written before the stamp existed, or a day spanning
  // two straps) is a band's, as `methodOf` below and the per-day baseline
  // cache already treat it. Comparing the raw stamp instead made the first
  // stamped night after an upgrade drop the whole unstamped history, and a
  // mixed-strap newest night drop every stamped one, leaving the watch on
  // `need_baseline` for a week either way. A wearable's nights still never
  // take an unstamped one.
  final rawTemp = <double?>[
    for (final d in days) _numOrNull(d['skin_temp_adc']),
  ];
  final tempFamily = <String?>[
    for (final d in days) d['skin_temp_family'] as String?,
  ];
  String? latestTempFamily;
  for (var i = n - 1; i >= 0; i--) {
    if (rawTemp[i] != null && tempFamily[i] != null) {
      latestTempFamily = tempFamily[i];
      break;
    }
  }
  final unstampedFits = latestTempFamily == null ||
      latestTempFamily == 'gen4' ||
      latestTempFamily == 'gen5';
  final tempRawList = <double?>[
    for (var i = 0; i < n; i++)
      tempFamily[i] == latestTempFamily ||
              (tempFamily[i] == null && unstampedFits)
          ? rawTemp[i]
          : null,
  ];

  // A day flagged `unsettled` (today, until it was derived from a complete
  // overnight: the data edge at least an hour past wake) is a truncated
  // reading, not a physiological signal — it must not drive an
  // illness/anomaly/temperature ALERT. It stays in `days` for everything else
  // (readiness, RHR trend, load, sleep debt, `recent`), which is why this is a
  // per-input null rather than dropping the row from the list.
  final unsettled = <bool>[for (final d in days) d['unsettled'] == true];
  T? settled<T>(int i, T? v) => unsettled[i] ? null : v;

  // The skin-temp input both temperature-reading alerts take: the raw nightly
  // mean in the newest family, minus any WHOOP 4 night whose skin temp moved
  // with the band's ambient channel (`skin_temp_illness_ok`, see
  // `skinTempIllnessEligible`) — a warm bedroom is not a fever. A record
  // without the key (built by an older caller) keeps the old behaviour.
  // Withholding `settled()` is applied at each use.
  final tempAlertList = <double?>[
    for (var i = 0; i < n; i++)
      days[i]['skin_temp_illness_ok'] == false ? null : tempRawList[i],
  ];

  // A ring's vendor RMSSD or a 1-min watch's resting HR is not the same
  // quantity as a band's 1 Hz one, and the headline readiness keeps a separate
  // baseline per method family for exactly that reason. The alerts and the
  // breakdown below have to split history the same way, or the first weeks on
  // a new wearable read as illness, or "held you back", against the old one's
  // numbers while the headline calls them normal.
  // `skin_temp_family` is the day's device family (it is not temperature-
  // specific); an unstamped day is a band's, as in the baseline cache.
  String methodOf(int i) {
    final device = (days[i]['skin_temp_family'] as String?) ?? 'gen4';
    return methodFamilies[device] ?? device;
  }

  final methods = <String>[for (var i = 0; i < n; i++) methodOf(i)];
  // One detector run per method family; each day takes its own family's
  // output, so earlier nights keep their flags after a switch.
  List<T> perMethod<T>(List<T> Function(bool Function(int i) own) run) {
    final runs = {
      for (final m in methods.toSet()) m: run((i) => methods[i] == m),
    };
    return [for (var i = 0; i < n; i++) runs[methods[i]]![i]];
  }

  // ── illness CUSUM (NightSignal) on nightly RHR ─────────────────────────────
  final illness = perMethod((own) => ana.illnessCusum(dates, [
        for (var i = 0; i < n; i++) own(i) ? settled(i, rhrList[i]) : null,
      ]));

  // ── multivariate anomaly {RHR↑,HRV↓,temp↑,resp↑} ───────────────────────────
  // Build one AnomalyFeatures per day (same length as dates). Days with all
  // features null still occupy a slot — the detector handles the nulls
  // internally (needs ≥2 present features tonight to compute a distance).
  //
  // temp is the raw nightly mean, not `skin_temp_z`, for the same reason as
  // the temperature flag: the detector standardises every column itself, and
  // the z had already been scored against a baseline holding the earlier fever
  // nights, so the temp term shrank night over night and a sustained rise
  // could fall out of the two-night persistence run.
  List<ana.AnomalyFeatures> features(bool Function(int i) own) => [
        for (var i = 0; i < n; i++)
          own(i)
              ? ana.AnomalyFeatures(
                  rhr: settled(i, rhrList[i]),
                  hrv: settled(i, rmssdList[i]),
                  temp: settled(i, tempAlertList[i]),
                  resp: settled(i, respList[i]),
                )
              : const ana.AnomalyFeatures(),
      ];
  final anomaly =
      perMethod((own) => ana.multivariateAnomaly(dates, features(own)));

  // ── CTL/ATL/TSB training load from the daily-TRIMP series ──────────────────
  // `ctlAtlTsb` is an EWMA that treats its input as ONE SAMPLE PER CALENDAR DAY
  // (λ = 1 − e^(−1/τ) per element) and documents "a missing day contributes a
  // 0-load impulse (rest day) — the EWMA decays". Filtering to only the days
  // that carry a TRIMP handed it a COMPRESSED calendar instead: a user who
  // trains sporadically (say 10 loaded days across 90) got 10 consecutive
  // "days" of load with no decay between them, so fitness/fatigue never fell
  // across the gaps and TSB was systematically wrong. Build a DENSE per-day
  // series over the observed date span instead — a day with no TRIMP, and a
  // calendar day with no derived row at all, are both 0-load impulses.
  final dailyTrimp = _denseDailyTrimp(dates, [
    for (final d in days) _numOrNull(d['trimp']),
  ], asOfDay: asOfDay);
  final load = ana.ctlAtlTsb(dailyTrimp);

  // ── skin-temp illness flag (Smarr, cycle-aware) ────────────────────────────
  // WH-01 — the `luteal` argument was written, typed and never passed, so the
  // `lutealConfound` branch has never once executed and the flag has been
  // crying "elevated" for the two weeks a month when a sustained rise is the
  // most ordinary thing in the world. It ANNOTATES, never silences: the day
  // exception still fires, with the confound named. Suppressing a real illness
  // is worse than the false alarm.
  final luteal = ana.lutealFlags(dates, cycleStartDates);
  final tempIllness = ana.tempIllnessFlag(dates, [
    for (var i = 0; i < n; i++) settled(i, tempAlertList[i]),
  ], luteal: luteal);

  // ── first-night illness watch: temp up WITH resting HR or breathing ────────
  // The ones above wait for more nights; this one answers on the night itself.
  final illnessWatch = perMethod(
      (own) => ana.illnessWatch(dates, features(own), luteal: luteal));

  // ── circadian: mid-sleep, free/work split, jetlag, chronotype, sleep debt ──
  // mid-sleep epoch = (onset+wake)/2; local clock-hours in [0,24) via mod-day.
  // durationH = tst_min/60. APPROXIMATION: we lack a real work/free calendar,
  // so we split free (Sat/Sun) vs work (Mon–Fri) purely by the calendar
  // weekday of `date` (DateTime.parse(date).weekday: 6,7 => free).
  final freeMidH = <double>[];
  final workMidH = <double>[];
  final freeDurH = <double>[];
  // chronotype pairs each free night's mid-sleep with its duration, so a free
  // night with a window but no TST (vendor-staged or manual) must sit out of
  // BOTH lists, or one bad night leaves them unequal for the whole window.
  final chronoMidH = <double>[];
  final allDurH = <double>[];
  final recentDurH = <double>[];
  for (var i = 0; i < n; i++) {
    final d = days[i];
    final onset = (d['onset_sec'] as num?)?.toDouble();
    final wake = (d['wake_sec'] as num?)?.toDouble();
    final tstMin = (d['tst_min'] as num?)?.toDouble();
    final dur = tstMin == null ? null : tstMin / 60.0;
    if (dur != null) {
      allDurH.add(dur);
      if (ageDays(i) < 7) recentDurH.add(dur);
    }
    if (onset == null || wake == null) continue;
    final midSec = (onset + wake) / 2.0;
    // LOCAL clock-hours [0,24). onset/wake are epoch SECONDS (UTC); `% 86400`
    // would give the UTC time-of-day, not the user's wall clock — convert via a
    // local DateTime so a UTC+5:30 user's 08:00 wake reads as 08:00, not 02:30.
    // …and on the clock the night was LIVED on, not the phone's current one:
    // after a flight every past night would otherwise move by the zone change
    // and chronotype/social jetlag would read the trip as a schedule shift.
    final midH = _nightClockMin(midSec.round(), d) / 60.0;
    final free = _isFreeDay(d['date'] as String?);
    if (free) {
      freeMidH.add(midH);
      if (dur != null) {
        freeDurH.add(dur);
        chronoMidH.add(midH);
      }
    } else {
      workMidH.add(midH);
    }
  }
  final avgWeekDurH = ana.mean(allDurH) ?? 0.0;

  final socialJetlag = ana.socialJetlag(freeMidH, workMidH);
  final chronotype = ana.chronotype(
    chronoMidH,
    freeDurH,
    avgWeekSleepDurH: avgWeekDurH,
    totalDaysObserved: allDurH.length,
  );

  // sleep debt: recent = durations from the last 7 CALENDAR days (collected
  // above); free = free-day durations.
  final sleepDebt = ana.sleepDebt(recentDurH, freeDurH);

  // The breakdown ranks tonight against its own method family (`methodOf`).
  final tonightMethod = n == 0 ? null : methodOf(n - 1);
  List<double?> sameMethod(List<double?> series) => [
        for (var i = 0; i < n; i++)
          i == n - 1 || methodOf(i) == tonightMethod ? series[i] : null,
      ];
  final rmssdOwn = sameMethod(rmssdList);
  final rhrOwn = sameMethod(rhrList);
  final respOwn = sameMethod(respList);

  // ── percentile-of-you for today vs history (history = all-but-last) ────────
  // rhr is LOWER-is-better — the same orientation `_glassInput` ten lines below
  // has always passed for this exact list. Unoriented, a night with the user's
  // lowest resting HR in a month came back labelled "among your worst".
  //
  // Both this and the breakdown below rank `series.last` as tonight, which is
  // only true when the last row is stamped `is_today` (see `_todayNum`). With
  // no row for today yet, the last row is yesterday, and ranking it as today
  // is the same imputation; an empty series makes both honestly absent.
  final hasToday = n > 0 && days[n - 1]['is_today'] == true;
  List<double?> tonight(List<double?> s) => hasToday ? s : const [];
  final percentiles = <String, dynamic>{
    'rmssd': _pctOfYou(tonight(rmssdOwn), ana.Better.higher),
    'rhr': _pctOfYou(tonight(rhrOwn), ana.Better.lower),
    'readiness': _pctOfYou(tonight(readyList), ana.Better.higher),
  };

  // ── glass-box readiness from today's value + history per input ─────────────
  // rmssd higher-better; rhr/resp lower-better; skin_temp_z lower-ABS better
  // (so we orient temp by its absolute deviation, lower=better).
  final gbInputs = <ana.GlassBoxInput>[];
  // PE-1: a night with no beat RMSSD but the device's own readings (the
  // readiness headline's HRV input then) ranks that night value against the
  // same DEVICE family's earlier nights only: two wearables can share a
  // method family, and their RMSSD figures are not one quantity.
  final family = n == 0 ? null : days[n - 1]['skin_temp_family'];
  final rmssdDevOwn = <double?>[
    for (final d in days)
      d['skin_temp_family'] == family ? _numOrNull(d['rmssd_dev']) : null,
  ];
  final gbRmssd = _glassInput('hrv', tonight(rmssdOwn), ana.wHrv, lowerIsBetter: false);
  final gbRmssdDev = gbRmssd == null
      ? _glassInput('hrv', tonight(rmssdDevOwn), ana.wHrv, lowerIsBetter: false)
      : null;
  if (gbRmssd ?? gbRmssdDev case final hrv?) gbInputs.add(hrv);
  final gbRhr =
      _glassInput('rhr', tonight(rhrOwn), ana.wRhr, lowerIsBetter: true, quantum: 1);
  if (gbRhr != null) gbInputs.add(gbRhr);
  final gbResp = _glassInput('resp', tonight(respOwn), ana.wResp, lowerIsBetter: true);
  if (gbResp != null) gbInputs.add(gbResp);
  // temp: use absolute z so "further from your baseline" is worse. `tempList`
  // here is `skin_temp_z` — already a z-score against the raw-ADC baseline
  // (onehz_pipeline.dart's `skinTempZ`, which has its OWN quantum:1 guard on
  // the raw-ADC dispersion before the z is computed at all). It's continuous,
  // not integer-quantized, so no quantum here (unlike readiness_composite's
  // `tempInput`, which is fed the raw ADC mean and genuinely needs quantum:1).
  // The breakdown shows temperature only when tonight's readiness composite
  // used it (`skin_temp_in_readiness`, from its `inputs_used`). The composite
  // refuses the driver on an unsettled or short night, on a short baseline,
  // and for a family with no settle band (an unstamped night; gen5), and the
  // breakdown must not show a driver the headline refused. gen4 is handed to
  // analytics as `gen4_u16_72`, which has a settle band (analytics#123), so a
  // settled gen4 night shows it.
  final gbTemp = n == 0 || days[n - 1]['skin_temp_in_readiness'] != true
      ? null
      : _glassInput(
          'temp',
          tonight(_absList(tempList)),
          ana.wTemp,
          lowerIsBetter: true,
        );
  if (gbTemp != null) gbInputs.add(gbTemp);
  // NOT the headline score — `readinessComposite` is, and it is computed
  // elsewhere. This call is kept only for glassBoxReadiness's percentile-of-you
  // breakdown and deterministic narrative, which readinessComposite does not
  // produce, and for back-compat with the stored "readiness_glassbox" key.
  // It feeds no notification: the low-readiness push reads the ring's own
  // composite.
  //
  // Migrating this to readinessComposite is a deliberate open decision, not an
  // oversight: it changes user-visible numbers, so it needs a kAlgoVersion bump
  // and a release note. Suppressed rather than silently switched.
  // ignore: deprecated_member_use
  final glassBox = ana.glassBoxReadiness(gbInputs);

  // ── breathing-rate variability across the resp-rate series ─────────────────
  final brpm = <double>[for (final v in respList) ?v];
  final brv = ana.breathingRateVariability(brpm);

  // ── true Phillips SRI across days on a 1440-epoch (1-min) clock grid ───────
  final (sri, sriDates) = _crossDaySri(days);
  // SLP-08 — which two nights. `SriPair.dayIndex` indexes the SRI grid (one
  // per day row, plus one pad per gap) and nothing else (the analytics never
  // sees a date), so here is the only place
  // it can be resolved into the two nights it compared. Pairs the mask left too
  // thin were already dropped upstream, so a half-unobserved weekend cannot top
  // the list for having no data.
  //
  // It is arithmetic, not a verdict: a decomposition of a number already on
  // screen. It does not license telling anyone their weekend is harming them.
  final sriJson = sri.toJson((v) => v.toJson());
  final sriValue = sriJson['value'];
  if (sriValue is Map) {
    for (final p in ((sriValue['pairs'] as List?) ?? const []).whereType<Map>()) {
      final d = (p['day_index'] as num?)?.toInt();
      if (d == null || d <= 0 || d >= sriDates.length) continue;
      p['prev_date'] = sriDates[d - 1];
      p['date'] = sriDates[d];
    }
  }

  // ── TS-12 — overreaching as TWO FACTS, not a score ────────────────────────
  // A coincidence detector over two outputs that already run every day. The
  // recent nights and the baseline they are judged against must not overlap, or
  // the elevation is compared against itself — hence the split below.
  //
  // IN-APP FEED ONLY. No new notification class: `_runNotifications` reads
  // `illness`/`anomaly`/`temp_illness` and this key is deliberately not one of
  // them. Illness, travel, altitude, alcohol and a run of poor sleep all
  // produce the identical pair, and the copy has to name them.
  const recentNights = 5;
  // Calendar windows (a wear gap must not pull weeks-old rows into "recent").
  // Only the method family of the newest settled night with a resting HR.
  String? loadMethod;
  for (var i = n - 1; i >= 0; i--) {
    if (!unsettled[i] && rhrList[i] != null) {
      loadMethod = methods[i];
      break;
    }
  }
  final overreaching = ana.overreachingConjunction(
    load: load,
    rhrRecent: [
      for (var i = 0; i < n; i++)
        if (ageDays(i) < recentNights && methods[i] == loadMethod)
          settled(i, rhrList[i]),
    ],
    rhrBaselineWindow: [
      for (var i = 0; i < n; i++)
        if (ageDays(i) >= recentNights &&
            ageDays(i) < recentNights + 28 &&
            methods[i] == loadMethod)
          ?rhrList[i],
    ],
  );

  // ── TS-11 — what each session type cost you the next morning ──────────────
  // Reuses the daily series and the robust baseline; nothing new is measured.
  // The refusals ARE the feature (multi-session days dropped, thin nights
  // dropped, under 10 mornings refused outright), because the confounding is
  // total: hard sessions cluster with late nights, alcohol, stress and travel.
  // Association only, with n printed beside every row.
  final sleepCoverage = <double?>[
    for (final d in days) _numOrNull(d['sleep_coverage']),
  ];
  Map<String, dynamic> morningEffects(String metric, List<double?> series) =>
      ana
          .sessionMorningEffects(
            dates: dates,
            values: series,
            metric: metric,
            sessionTypesByDate: sessionTypesByDate,
            coverage: sleepCoverage,
          )
          .toJson((v) => [for (final e in v) e.toJson()]);

  // ── circadian rhythm: nonparametric battery + 24 h cosinor ────────────────
  final circadian = _crossDayCircadian(days);

  // ── SLEEP COACH: need (baseline + strain − naps) + performance +
  //    recommended bedtime + cycle-aligned wake (all forward-looking for tonight).
  // baseline need = the personal OSD (from sleepDebt) when known, else 8 h.
  final osdH = sleepDebt.present ? sleepDebt.value!.osdHours : null;
  // Personal optimal sleep duration, floored/capped to a physiological band:
  // the OSD estimate is noisy with few nights and can read implausibly low
  // (e.g. 5.6 h), which would push the recommended bedtime far too late. Adults
  // need ~7-9.5 h, so clamp into that range.
  //
  // NO 8 h DEFAULT. It used to substitute the population mean when there was no
  // personal estimate, and every number built on it — tonight's need, the
  // recommended bedtime, the cycle-aligned wake time and sleep performance —
  // was then a population figure presented as the user's own, with nothing on
  // screen saying so. Absent input yields an absent metric; the coach fills in
  // once enough nights exist to estimate an OSD.
  final double? baselineNeedSec =
      osdH == null ? null : (osdH.clamp(7.0, 9.5)) * 3600.0;
  // The debt's own count when it is the one waiting: it needs three weekend
  // nights before it takes a p75, and "need=1" would promise the coach after
  // the first.
  final debtWaiting = sleepDebt.note;
  final noOsd = ana.Metric<ana.SleepNeed>.absent(
    tier: ana.Tier.estimate,
    inputs_used: const ['osd_hours'],
    note: debtWaiting != null && debtWaiting.startsWith('need_baseline:')
        ? debtWaiting
        : 'need_baseline:have=0,need=1',
  );
  ana.Metric<ana.SleepNeed> needAt({
    required double dayStrain,
    required double napCreditSec,
  }) =>
      baselineNeedSec == null
          ? noOsd
          : ana.sleepNeed(
              baselineNeedSec: baselineNeedSec,
              // 0: the debt is osd - habitual and the baseline IS osd, so adding it
              // counted the long-night gap twice (7 h weekdays + 9 h weekends read
              // as an 11 h need). The debt itself is still reported under
              // `sleep_debt`.
              sleepDebtSec: 0.0,
              dayStrain: dayStrain,
              napCreditSec: napCreditSec,
            );
  // TODAY's strain only. `_lastNum` walked backward to the last non-null, so a
  // day whose strain compute abstained built tonight's bonus out of an EARLIER
  // day's workout — imputation (AGENTS §3.3), and invisible, since the number
  // lands inside `need_sec` with nothing surfacing it.
  //
  // Unlike the nap credit below, 0 here is NOT the cautious direction: strain is
  // ADDED (up to 45 min via sleepNeed's strainBonusSec), so abstaining removes
  // sleep from the recommendation rather than adding it. It is still right, on
  // two grounds that are not "it's safe":
  //   - Carrying yesterday forward is not a safety margin either. It inflates
  //     need only when yesterday happened to be harder than today, and deflates
  //     it when yesterday was a rest day — noise around the true value, not a
  //     conservative bound, and forbidden regardless.
  //   - Strain is a same-day ACCUMULATING quantity that starts at 0 and only
  //     rises. Before today logs anything, 0 is where it genuinely sits, not a
  //     substituted default. The bonus grows as the day's real strain arrives.
  // Because that direction is not the cautious one, the substitution is not
  // allowed to be silent: `strain_bonus_min` below reports what the bonus
  // actually added, and stays NULL (never 0) when today produced no reading —
  // which is the case where up to 45 min of need went missing.
  final todayStrainNum = _todayNum(days, 'strain');
  final todayStrain = todayStrainNum ?? 0.0;
  // TODAY's naps only, and minutes ASLEEP (the analytics detector reports TST
  // and in-bed separately now). No reading means NO credit — that leaves the
  // recommendation slightly high, which is the safe direction; reaching back a
  // day to find a number would be the unsafe one.
  final todayNapMin = _todayNum(days, 'nap_min');
  final todayNapSec = (todayNapMin ?? 0.0) * 60.0;
  final need = needAt(dayStrain: todayStrain, napCreditSec: todayNapSec);
  // What the credit ACTUALLY changed. `sleepNeed` clamps to [6 h, 11 h] AFTER
  // subtracting, so a large credit against a low baseline is only partly
  // realized — a 3 h nap does not remove 3 h of need. Disclosing the raw nap
  // minutes would state a reduction the number above never took.
  final needNoNap = needAt(dayStrain: todayStrain, napCreditSec: 0.0);
  final appliedNapCreditMin = (todayNapMin == null ||
          !need.present ||
          !needNoNap.present)
      ? null
      : ((needNoNap.value!.needSec - need.value!.needSec) / 60).round();
  // What the strain bonus ACTUALLY added, measured the same way `nap_credit_min`
  // measures the nap: re-run at the real operating point with the strain zeroed
  // and diff. The [6 h, 11 h] clamp applies AFTER adding, so against a high
  // baseline + debt the bonus is only partly realized — disclosing the raw
  // (strain/21)*45 would state an increase `need_sec` never took.
  //
  // Null when today produced no strain reading. That is the ONE case that
  // matters most here: a confident 0 says "you rested today", while null says
  // "we could not measure today's strain, so tonight's need is short by up to
  // 45 min". Collapsing the two would re-hide exactly what the today-scoping
  // fix above exposed.
  final needNoStrain = needAt(dayStrain: 0.0, napCreditSec: todayNapSec);
  final appliedStrainBonusMin = (todayStrainNum == null ||
          !need.present ||
          !needNoStrain.present)
      ? null
      : ((need.value!.needSec - needNoStrain.value!.needSec) / 60).round();
  // last night's TST (sec) for performance. Today's row carries the main sleep
  // that ended this morning; `_lastNum` reached back to an older night when
  // last night had none, and scored that as last night's performance.
  final lastTstMin = _todayNum(days, 'tst_min');
  final perf = (need.present && lastTstMin != null)
      ? ana.sleepPerformance(lastTstMin * 60.0, need.value!.needSec)
      : ana.Metric<ana.SleepPerformance>.absent(
          tier: ana.Tier.estimate,
          inputs_used: const ['tst', 'sleep_need'],
          // Name the input that is actually missing. When it is the need
          // itself, carry the need's own reason forward rather than restating
          // it as "no sleep need" — that would name a sibling metric, which is
          // the failure this whole convention exists to stop.
          note: need.present ? needInputNote('tst_min') : need.note,
        );
  // typical wake clock-minute + efficiency from recent days (medians).
  //
  // The wake is read on the clock of the zone each night was LIVED in, not the
  // phone's current zone. Converting the absolute instants with today's zone
  // is what printed "Target bedtime 4:00 PM / Target wake 1:31 AM" to a user
  // who had flown 7 h west: 08:31 wakes recorded at UTC+2 re-read as 01:31
  // in the new zone, and the bedtime backed off them landed mid-afternoon.
  //
  // DESIGN: the targets are a LOCAL CLOCK schedule (wake ~07:45, bed ~23:30),
  // carried into whatever zone the phone is in now — the social schedule moves
  // with the traveller, the absolute instants do not. Nothing here models the
  // body clock catching up across the trip; the median over up to 90 nights
  // absorbs the first jet-lagged nights in the new zone, and as nights are
  // lived there it simply keeps reading their local clock too. See
  // [recordedClockShiftSec] for how a stored night's own clock is recovered.
  final wakeMins = <double>[
    for (final d in days)
      if (d['wake_sec'] != null)
        _nightClockMin((d['wake_sec'] as num).toInt(), d),
  ];
  final effs = <double>[for (final d in days) ?_numOrNull(d['efficiency'])];
  final typicalWakeMin = _median(wakeMins);
  // NO INVENTED 88 %. Bedtime is "wake − need ÷ efficiency", so a substituted
  // efficiency moves the recommendation by real minutes (at a need of 8 h, 88 %
  // vs a true 95 % is 36 min of bedtime the user did not need to give up). A
  // user with no measured efficiency yet gets no recommendation — the same rule
  // that already makes `need` itself absent without a personal OSD.
  final typicalEff = _median(effs);
  final bedtime = (need.present && typicalWakeMin != null && typicalEff != null)
      ? ana.recommendedBedtime(
          needSec: need.value!.needSec,
          typicalWakeMinOfDay: typicalWakeMin,
          typicalEfficiencyPct: typicalEff,
        )
      : ana.Metric<ana.BedtimeRec>.absent(
          tier: ana.Tier.estimate,
          inputs_used: const ['sleep_need', 'wake_time', 'efficiency'],
          note: !need.present
              ? need.note
              : typicalWakeMin == null
              ? needInputNote('wake_time')
              : needInputNote('efficiency'),
        );
  // Same efficiency as the bedtime above, by construction — the two ends of one
  // night must be backed off the same time-in-bed. `bedtime.present` already
  // implies `typicalEff != null`; the check is here so the compiler agrees.
  final wakeRec = (need.present && bedtime.present && typicalEff != null)
      ? ana.recommendedWake(
          bedtimeMinOfDay: bedtime.value!.bedtimeMinOfDay,
          needSec: need.value!.needSec,
          typicalEfficiencyPct: typicalEff,
        )
      : ana.Metric<ana.WakeRec>.absent(
          tier: ana.Tier.estimate,
          inputs_used: const ['sleep_need', 'bedtime', 'efficiency'],
          note: !need.present
              ? need.note
              : !bedtime.present
              ? bedtime.note
              : needInputNote('efficiency'),
        );

  // ── STRAIN COACH: recovery-gated target for today (uses today's recovery +
  //    the CTL/ATL/TSB load). Absent until we have a recovery value today.
  // `readyList.last` is POSITIONAL, and `days` only contains rows that exist —
  // so on a day whose derive has not run yet the "today" it read was
  // yesterday's readiness, and the target below was built from it. `_todayNum`
  // is the stamped read this comment already promised; when today has no row,
  // recovery is null and `strainTarget` returns absent, which is the honest
  // outcome and the one the screens already render.
  final recToday = _todayNum(days, 'readiness');
  final ls = load.present ? load.value : null;
  final strainTgt = ana.strainTarget(
    recovery0to100: recToday,
    ctl: ls?.ctl,
    atl: ls?.atl,
    tsb: ls?.tsb,
  );

  // VO₂max and Fitness Age used to be computed here. Both are DELETED, not
  // disabled. `maxHr` was a constant per user and `vo2maxEstimate` returned
  // 15.3·maxHr/restingHr, so the app's VO₂max was exactly k/RHR — the RHR chart
  // with a different unit on the axis. `physiologicalAge` then subtracted
  // (vo2max−35)/5 AND added (rhr−60)/6: the same variable, the same direction,
  // counted twice, with divisors chosen by nobody. There is no honest version
  // as a number — not in years, not in mL/kg/min, and not as a trend — and a
  // submaximal estimate is 13-15 % MAPE, i.e. the same class of thing.

  // ── the entry every ALERT surface reads: the newest SCORED night ─────────
  // `.last` is today's row, whose alert inputs `settled()` withholds until its
  // overnight is complete — and a withheld night is green / unflagged / normal
  // by construction, so publishing `.last` published "nothing to report" on
  // every pass. The same holds for a settled day with no overnight inputs (a
  // day worn only in daytime): each family holds it at its quiet state, and
  // publishing it would hide a run that is still open. So each family
  // publishes the newest settled night that carried ITS inputs (illness: the
  // nightly RHR; anomaly: the ≥2 features it needs to score a night;
  // temperature: the raw skin-temperature mean it was allowed to read).
  // Outputs are parallel to `dates`.
  // The entry carries its OWN `date`; consumers must date findings with it,
  // never with `recent.last`.
  int? newestScored(bool Function(int i) hasInput) {
    for (var i = n - 1; i >= 0; i--) {
      if (!unsettled[i] && hasInput(i)) return i;
    }
    return null; // nothing settled and scored → no verdict, not a green one
  }

  T? at<T>(List<T> out, int? i) => (i == null || i >= out.length) ? null : out[i];
  final latestIllness = at(illness, newestScored((i) => rhrList[i] != null));
  final latestAnomaly = at(
    anomaly,
    newestScored((i) =>
        [rhrList[i], rmssdList[i], tempAlertList[i], respList[i]]
            .where((v) => v != null)
            .length >=
        2),
  );
  // Same predicate that built the flag's input: an ambient-excluded night
  // still has a raw value, but the flag saw null and held it normal.
  final latestTemp =
      at(tempIllness, newestScored((i) => tempAlertList[i] != null));
  final latestWatch =
      at(illnessWatch, newestScored((i) => illnessWatch[i].score != null));

  // per-day flags (for notifications / trends): asleep/illness/anomaly/temp,
  // plus the nightly RESTING HR the "your resting HR trend shifted" CUSUM
  // notification reads back off these rows. That consumer
  // (`DerivationEngine._runNotifications`) needed `r['rhr']` and this builder
  // never emitted it, so its series was always empty, its `length >= 10` gate
  // never passed, and the notification was dead code. The value is already
  // computed right here (`rhrList`, parallel to `dates`) — emit it rather than
  // delete a wanted feature. Null stays null (the consumer filters on `is num`).
  //
  // The rhr here is deliberately RAW (not `settled`) — the trend wants today's
  // partial value. The flag travels with it so the one consumer that fires an
  // ALERT off the latest value can stand down on a half-drained night instead
  // of announcing a trend shift that corrects an hour later.
  final recent = <Map<String, dynamic>>[];
  // Only a window spanning two method families says which each row is, so the
  // trend-shift search can keep them apart.
  final mixedMethods = methods.toSet().length > 1;
  for (var i = 0; i < n; i++) {
    recent.add({
      'date': dates[i],
      'rhr': rhrList[i],
      if (mixedMethods) 'method': methods[i],
      'unsettled': unsettled[i],
      'illness': i < illness.length && illness[i].state == ana.IllnessState.red,
      'anomaly': i < anomaly.length && anomaly[i].flagged,
      'temp':
          i < tempIllness.length &&
          tempIllness[i].flag == ana.TempFlag.elevated,
      'illness_watch': illnessWatch[i].flagged,
    });
  }

  return <String, dynamic>{
    'computed_at_marker': true,
    'n_days': n,
    'illness': latestIllness?.toJson(),
    'anomaly': latestAnomaly?.toJson(),
    'temp_illness': latestTemp?.toJson(),
    'illness_watch': latestWatch?.toJson(),
    'load': load.toJson((v) => v.toJson()),
    // `value.pairs[]` carries the two night labels (SLP-08) alongside the
    // headline SRI — same arithmetic, decomposed.
    'regularity': sriJson,
    'overreaching': overreaching.toJson((v) => v.toJson()),
    'session_cost': {
      'rhr': morningEffects('rhr', rhrList),
      'rmssd': morningEffects('rmssd', rmssdList),
    },
    'social_jetlag': socialJetlag.toJson((v) => v.toJson()),
    'chronotype': chronotype.toJson((v) => v.toJson()),
    // IS / IV / RA / L5 / M10 (van Someren 1999) and the single-component
    // 24 h cosinor (Halberg/Nelson 1979). Both are ordinary Metric envelopes,
    // absent with a `need_baseline:` note until enough COMPLETE days exist.
    'circadian_rhythm': circadian.np,
    'circadian_cosinor': circadian.cosinor,
    // How the two above were fed: the run of consecutive fully-covered days
    // that was admitted, and the phase reference. Lets the UI say "5 of 7
    // nights" without re-deriving it from the note.
    'circadian_coverage': circadian.coverage,
    'sleep_debt': sleepDebt.toJson((v) => v.toJson()),
    'readiness_glassbox': _tagDeviceHrv(
        glassBox.toJson((v) => v.toJson()), gbRmssdDev != null),
    'brv': brv.toJson((v) => v.toJson()),
    // ── Coaching + fitness (forward-looking, today) ──
    'sleep_coach': <String, dynamic>{
      'need': need.toJson((v) => v.toJson()),
      // Minutes the nap credit ACTUALLY removed from `need` — not the raw nap
      // minutes, which the clamp can partly swallow. Lets the card show the
      // adjustment instead of applying it invisibly. Null means today produced
      // no nap reading, which is different from a confident zero: the UI must
      // not render "−0m" for "we do not know".
      'nap_credit_min': appliedNapCreditMin,
      // Minutes the strain bonus ACTUALLY added to `need`, same measure-what-
      // was-applied rule as `nap_credit_min` (the clamp can swallow part of it).
      // Null means today produced no strain reading — NOT a rest day. The UI
      // must not render "+0m" for "we do not know", and the missing bonus is
      // worth up to 45 min of need.
      'strain_bonus_min': appliedStrainBonusMin,
      'performance': perf.toJson((v) => v.toJson()),
      'bedtime': bedtime.toJson((v) => v.toJson()),
      'wake': wakeRec.toJson((v) => v.toJson()),
    },
    'strain_coach': strainTgt.toJson((v) => v.toJson()),
    'percentiles': percentiles,
    'recent': recent,
  };
}

// ── helpers (all pure) ───────────────────────────────────────────────────────

double? _numOrNull(Object? v) => v is num ? v.toDouble() : null;

/// Make [value] safe to hand to `jsonEncode`, dropping only the leaves that are
/// not.
///
/// ONE bad leaf used to destroy the WHOLE cross-day artifact. `jsonEncode`
/// throws `JsonUnsupportedObjectError` on a NaN or an Infinity, and the only
/// caller wrapped the encode in a catch that logged and returned — so a single
/// non-finite double took illness, anomaly, CTL/ATL/TSB, chronotype, the sleep
/// coach, VO₂max and every percentile down with it, silently, for as long as
/// the field stayed non-finite. That is not a hypothetical: an input with too
/// little history emitted `double.nan` as its percentile, which is every user's
/// first week.
///
/// The artifact is a bag of independent metrics, so it must degrade one field
/// at a time. A non-finite number, or anything else JSON cannot represent,
/// becomes `null` — which every reader here already means as ABSENT — and its
/// dotted path is appended to [droppedPaths] so the loss is recorded rather
/// than inferred.
Object? sanitizeForJson(
  Object? value,
  List<String> droppedPaths, {
  String path = '',
}) {
  if (value == null || value is bool || value is String) return value;
  if (value is num) {
    if (value is int) return value;
    if (value.isFinite) return value;
    droppedPaths.add(path.isEmpty ? '<root>' : path);
    return null;
  }
  if (value is Map) {
    final out = <String, dynamic>{};
    for (final e in value.entries) {
      final k = e.key;
      // A non-String key cannot be a JSON object key at all; keeping the value
      // under a stringified key would invent a field name, so drop the pair.
      if (k is! String) {
        droppedPaths.add(path.isEmpty ? '<key:$k>' : '$path.<key:$k>');
        continue;
      }
      out[k] = sanitizeForJson(
        e.value,
        droppedPaths,
        path: path.isEmpty ? k : '$path.$k',
      );
    }
    return out;
  }
  if (value is List) {
    return [
      for (var i = 0; i < value.length; i++)
        sanitizeForJson(value[i], droppedPaths, path: '$path[$i]'),
    ];
  }
  // Anything else (a DateTime, an un-`toJson`ed model, …) has no JSON form.
  droppedPaths.add(path.isEmpty ? '<root>' : path);
  return null;
}

/// Local wall-clock minute-of-day [0,1440) for an epoch SECOND. Uses a local
/// DateTime (the isolate inherits the device timezone) so clock times match what
/// the user sees — NOT the UTC `% 86400` time-of-day. Deterministic given the
/// system zone (same property the file's existing DateTime.parse(date) relies on).
double _localTodMin(int epochSec) {
  final t = DateTime.fromMillisecondsSinceEpoch(epochSec * 1000);
  return t.hour * 60.0 + t.minute + t.second / 60.0;
}

/// Local minute-of-day [0,1440) of [epochSec] on the clock night [d] was LIVED
/// on: [_localTodMin] moved by the record's `clock_shift_sec` (see
/// [recordedClockShiftSec]). A record without one was recorded in the phone's
/// current zone, or we cannot tell — and this IS [_localTodMin], to the second.
double _nightClockMin(int epochSec, Map<String, dynamic> d) {
  final shift = d['clock_shift_sec'];
  final shiftMin = shift is num && shift.isFinite ? shift / 60.0 : 0.0;
  return (_localTodMin(epochSec) + shiftMin) % 1440.0;
}

/// Clock-minutes-of-day [0,1440) that a hypnogram segment [startSec, endSec)
/// (epoch SECONDS) TOUCHES — every minute `floor(startClock)..ceil(endClock)`,
/// one entry per touched minute. We anchor the walk at the start of the minute
/// `startSec` falls in and STEP through elapsed time, mapping each minute
/// through [_nightClockMin]. This keeps two properties at once:
///  - Touched-minute parity with the old `ceil(endClock) - floor(startClock)`
///    span on ordinary nights: segments built from per-second labels start on
///    arbitrary seconds, so a plain `ceil(elapsed/60)` walk from `startSec`
///    dropped the last partly-touched minute (00:00:30–00:05:30 covered 0–4,
///    not 0–5) and flipped sleep/wake boundary bits. The `startSec % 60` offset
///    in the minute count restores the touched edge (reviewer measurement on
///    #915).
///  - DST honesty: across the autumn fall-back the clock steps back an hour, so
///    it is NOT monotone in elapsed time. Deriving the span from the endpoints'
///    clock-minute DIFFERENCE over-counted — a 10-minute segment spanned 1390
///    clock-minutes (#914). Stepping elapsed time and mapping each minute marks
///    only the minutes actually lived.
/// The repeated autumn hour maps two instants to the same clock-minute; the
/// caller (sriNightGrid) keeps the earlier one. Assumes
/// `clock_shift_sec` is a whole number of minutes. Empty/reversed segment covers
/// nothing; capped at a full grid (1440).
List<int> segmentClockMinutes(int startSec, int endSec, Map<String, dynamic> d) {
  if (endSec <= startSec) return const [];
  final base = startSec - (startSec % 60); // start of the first touched minute
  final n = math.min(((startSec % 60) + (endSec - startSec) + 59) ~/ 60, 1440);
  Duration zone(int s) =>
      DateTime.fromMillisecondsSinceEpoch(s * 1000).timeZoneOffset;
  // Same offset at both ends: consecutive minutes are consecutive clock
  // minutes, so only the first needs a zone conversion.
  if (zone(base) == zone(base + (n - 1) * 60)) {
    final first = _nightClockMin(base, d).floor();
    return [for (var k = 0; k < n; k++) (first + k) % 1440];
  }
  return [
    for (var k = 0; k < n; k++) _nightClockMin(base + k * 60, d).floor() % 1440,
  ];
}

/// One night's SRI grid: which clock-minutes-of-day [0,1440) the hypnogram
/// [hyp] observed ([cov]) and which of those were asleep ([asleep]).
///
/// Segment bounds are epoch SECONDS. Each segment is walked in ELAPSED minutes
/// and every instant mapped to its clock-minute (segmentClockMinutes), so a
/// segment crossing local midnight AND one crossing a DST change are both
/// covered by the same per-minute modulo. The old code derived the span from
/// the clock-minute DIFFERENCE of the two endpoints, which is wrong whenever
/// the clock is not monotone in elapsed time: across the autumn fall-back a
/// 10-minute segment read endMin-startMin == 1390 and marked nearly the whole
/// day observed/asleep (#914).
///
/// The repeated autumn hour maps two lived minutes onto one clock-minute. The
/// EARLIER lived minute owns the slot, so being awake in one occurrence and
/// asleep in the other can't turn the wake into sleep. Two segments touching
/// the SAME lived minute (a partly-covered boundary) still share it, asleep
/// winning, as before.
({List<bool> asleep, List<bool> cov}) sriNightGrid(
    Object? hyp, Map<String, dynamic> d) {
  const epochsPerDay = 1440;
  final asleep = List<bool>.filled(epochsPerDay, false);
  final cov = List<bool>.filled(epochsPerDay, false);
  // Epoch minute that owns each clock-minute slot; -1 = unclaimed.
  final owner = List<int>.filled(epochsPerDay, -1);
  if (hyp is! List) return (asleep: asleep, cov: cov);
  for (final seg in hyp) {
    if (seg is! Map) continue;
    final start = (seg['start'] as num?)?.toDouble();
    final end = (seg['end'] as num?)?.toDouble();
    final stage = seg['stage'] as String?;
    if (start == null || end == null) continue;
    // 'unobserved' is the band seeing nothing (off wrist, lost contact):
    // neither asleep nor awake, so those minutes stay uncovered.
    if (stage == 'unobserved') continue;
    final asleepSeg = stage != null && stage != 'wake';
    final s0 = start.round();
    final firstMin = (s0 - (s0 % 60)) ~/ 60;
    final mins = segmentClockMinutes(s0, end.round(), d);
    for (var k = 0; k < mins.length; k++) {
      final m = mins[k];
      final em = firstMin + k;
      if (owner[m] != -1 && em > owner[m]) continue; // later repeat
      if (em != owner[m]) {
        asleep[m] = false; // an earlier lived minute takes the slot
        owner[m] = em;
      }
      cov[m] = true;
      if (asleepSeg) asleep[m] = true;
    }
  }
  return (asleep: asleep, cov: cov);
}

/// How far a stored night's OWN local clock sits from the phone's CURRENT
/// zone, in seconds [0,86400) — 0 when it was recorded in this zone, or when
/// we cannot tell. Called by the record builder
/// (`DerivationEngine.crossDayInputRecord`), which writes it as
/// `clock_shift_sec` only when it is non-zero.
///
/// WHY THIS EXISTS. `onset_sec`/`wake_sec` are absolute instants. The only way
/// to put one on a wall clock is a zone, and `DateTime` only knows the phone's
/// CURRENT zone: after a trip it converts every past night with the new zone's
/// rules (DST-correct for the new zone, but the user was never there). The
/// zone they were in is not stored on the day row — but the per-day pipeline
/// wrote `sleep_onset_sec` (onehz_pipeline's `sleepClockOffsetSec`): the
/// onset's LOCAL clock position, frozen at derive time in the zone the phone
/// was in then ([onsetClockSec], signed seconds either side of
/// [kSleepClockAnchorSec]). Comparing that frozen clock with the same instant
/// re-read in today's zone yields the frame shift, which then applies to every
/// other instant of that night (wake, mid-sleep).
///
/// SNAPPED TO 15 MIN, because every real UTC offset is a multiple of 15 min
/// and the two clocks are the same instant read twice — any residue is
/// rounding, never a zone.
///
/// LIMITS, stated rather than hidden:
///   - A night without the frozen clock (derived before SLP-09 started writing
///     it, mid-August 2026) reads in the current zone, as it always did. Those
///     age out of the 90-night window.
///   - A night first derived AFTER the trip (synced only once there) froze
///     the new zone's clock and reads in it. A RE-derive keeps the clock the
///     stored row already had ([storedNightClockShiftSec]), so "Re-analyze
///     data" or a version bump does not move a pre-trip night.
///   - A DST change inside the night itself is applied with the CURRENT zone's
///     rules at the wake instant: off by at most an hour, twice a year, for a
///     traveller only (the shift is 0 at home).
int recordedClockShiftSec({
  required num? onsetSec,
  required num? onsetClockSec,
}) {
  if (onsetSec == null || onsetClockSec == null || !onsetClockSec.isFinite) {
    return 0;
  }
  final recordedSecOfDay =
      (onsetClockSec.round() + kSleepClockAnchorSec) % 86400;
  final nowFrameSecOfDay = (_localTodMin(onsetSec.toInt()) * 60).round();
  final raw = (recordedSecOfDay - nowFrameSecOfDay) % 86400;
  return ((raw / 900).round() * 900) % 86400;
}

/// [recordedClockShiftSec] of a stored `day_result` payload: its sleep onset
/// instant against the `sleep_onset_sec` clock it froze. 0 when either is
/// missing.
int storedNightClockShiftSec(Map<String, dynamic>? payload) {
  final sleep = payload?['sleep'];
  final win = sleep is Map ? sleep['window'] : null;
  final val = win is Map ? win['value'] : null;
  final onsetMs = val is Map ? val['onset_ms'] : null;
  final scalars = payload?['scalars'];
  final clock = scalars is Map ? scalars['sleep_onset_sec'] : null;
  return recordedClockShiftSec(
    onsetSec: onsetMs is num ? (onsetMs / 1000).round() : null,
    onsetClockSec: clock is num ? clock : null,
  );
}

/// A frozen sleep clock (signed seconds either side of
/// [kSleepClockAnchorSec], as `sleepClockOffsetSec` writes it) moved by
/// [shiftSec] and wrapped back into (-12 h, +12 h]. Null stays null.
double? shiftRecordedClockSec(num? clockSec, int shiftSec) {
  if (clockSec == null || !clockSec.isFinite) return null;
  var v = (clockSec + shiftSec) % 86400;
  if (v > 43200) v -= 86400;
  return v.toDouble();
}

/// Median of present values (null when empty). Pure.
double? _median(List<double> xs) {
  if (xs.isEmpty) return null;
  final s = [...xs]..sort();
  final mid = s.length ~/ 2;
  return s.length.isOdd ? s[mid] : (s[mid - 1] + s[mid]) / 2.0;
}

/// The value of [key] on the MOST RECENT day only, or null if that day did not
/// produce one.
///
/// Unlike a walk back to the last non-null, this never reaches back to an earlier day. For a
/// TODAY-scoped quantity that is the difference between "we have no reading"
/// and a fabricated one: a backward walk over 'nap_min' would credit YESTERDAY's
/// naps against tonight's sleep need whenever today's nap detection abstained,
/// which is imputation (AGENTS §3.3) and always errs toward recommending less
/// sleep than the user needs.
/// Requires the last record to be explicitly stamped `is_today` (see
/// `_refreshCrossDayInputArtifact`). Taking `days.last` positionally is not
/// enough: on a day with no derived row yet, the most recent record IS
/// yesterday, so a positional read reproduces the very imputation this replaces.
double? _todayNum(List<Map<String, dynamic>> days, String key) {
  if (days.isEmpty) return null;
  final last = days.last;
  if (last['is_today'] != true) return null;
  return _numOrNull(last[key]);
}

/// Sat/Sun => free day. We lack a real work/free calendar; the weekday split is
/// an explicit approximation (DateTime.parse is a pure function of the string).
bool _isFreeDay(String? date) {
  if (date == null || date.isEmpty) return false;
  final dt = DateTime.tryParse(date);
  if (dt == null) return false;
  return dt.weekday == DateTime.saturday || dt.weekday == DateTime.sunday;
}

/// Guard on how far [_denseDailyTrimp] will densify. A longer span (a user back
/// after a long break, or a corrupt date) keeps only the newest this-many
/// calendar days; load older than that has long since decayed out of CTL/ATL.
const int _maxDenseTrimpDays = 400;

/// A DENSE per-calendar-day TRIMP series (oldest→newest) over the span covered
/// by [dates], with every unloaded or unobserved day contributing a 0 impulse.
///
/// [dates] and [trimps] are parallel (one entry per derived day, oldest first);
/// [dates] may skip calendar days entirely (an underived day has no row).
/// PURE: `DateTime.parse` / `DateTime(y, m, d + 1)` are deterministic functions
/// of the input strings, and the day-step normalizes DST-length days correctly.
List<double> _denseDailyTrimp(List<String> dates, List<double?> trimps,
    {String? asOfDay}) {
  String? last;
  for (var i = 0; i < dates.length && i < trimps.length; i++) {
    final date = dates[i];
    if (date.isEmpty || DateTime.tryParse(date) == null) continue;
    if (last == null || date.compareTo(last) > 0) last = date;
  }
  if (last == null) return const <double>[];
  final end = DateTime.parse(last);
  var stop = DateTime(end.year, end.month, end.day);
  // Days after the newest row are unobserved rest, not "no time passed".
  final asOf = asOfDay == null ? null : DateTime.tryParse(asOfDay);
  if (asOf != null) {
    final a = DateTime(asOf.year, asOf.month, asOf.day);
    if (a.isAfter(stop)) stop = a;
  }
  // Densify only the newest [_maxDenseTrimpDays] calendar days. Falling back to
  // the per-row series here would hand back the compressed calendar this
  // function exists to remove.
  final from = DateTime(stop.year, stop.month, stop.day - (_maxDenseTrimpDays - 1));
  final byDate = <String, double>{};
  String? first;
  var anyLoad = false;
  for (var i = 0; i < dates.length && i < trimps.length; i++) {
    final date = dates[i];
    final dt = DateTime.tryParse(date);
    if (date.isEmpty || dt == null) continue;
    if (DateTime(dt.year, dt.month, dt.day).isBefore(from)) continue;
    byDate[date] = trimps[i] ?? 0.0;
    if (trimps[i] != null) anyLoad = true;
    if (first == null || date.compareTo(first) < 0) first = date;
  }
  // NO observed load at all is not "a run of zero-load days" — it is no load
  // history. Densifying it would hand the EWMA a synthetic all-zero series and
  // turn "we have never seen a workout" into a confident CTL/ATL/TSB of 0,
  // which is the fabrication this whole pass exists to remove. Abstain by
  // handing back an empty series and let the load model decline.
  if (!anyLoad || first == null) return const <double>[];
  final start = DateTime.parse(first);
  // Padding to asOfDay must not manufacture history: if the observed span up to
  // the newest row would not itself pass the ctlAtlTsb gate, ignore asOfDay so
  // the load model declines instead of reporting from a few days plus zeros.
  if (stop.isAfter(end) &&
      DateTime.utc(end.year, end.month, end.day)
                  .difference(DateTime.utc(start.year, start.month, start.day))
                  .inDays +
              1 <
          ana.ctlAtlMinDays) {
    return _denseDailyTrimp(dates, trimps);
  }
  final out = <double>[];
  var cursor = DateTime(start.year, start.month, start.day);
  while (!cursor.isAfter(stop)) {
    out.add(byDate[dayLabelOf(cursor)] ?? 0.0);
    cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
  }
  return out;
}

/// Absolute value of each present element (used to orient skin-temp by |z|).
List<double?> _absList(List<double?> xs) => [for (final v in xs) v?.abs()];

/// percentile-of-you JSON for the LAST value vs the all-but-last history.
/// Returns the honest absent envelope when there is no last value / no history.
///
/// [better] is which end of the scale is the GOOD end — it decides the label
/// ("among your best" vs "among your worst"), not the percentile. Getting it
/// wrong inverts the sentence the user reads: a resting HR in the 95th
/// percentile is the user's WORST night, not their best.
Map<String, dynamic> _pctOfYou(List<double?> series, ana.Better better) {
  if (series.isEmpty || series.last == null) {
    // No value tonight -> absent envelope (the package's own shape).
    return ana
        .percentileOfYou(double.nan, const <double>[], better: better)
        .toJson((v) => v.toJson());
  }
  final value = series.last!;
  final history = <double>[
    for (var i = 0; i < series.length - 1; i++)
      if (series[i] != null) series[i]!,
  ];
  return ana
      .percentileOfYou(value, history, better: better)
      .toJson((v) => v.toJson());
}

/// Build a GlassBoxInput for the LAST value vs the all-but-last history. Returns
/// null when there is no value tonight (so the input is simply absent — the
/// package reweights over the inputs that ARE present, never zero-filling).
/// Marks the breakdown's HRV row `source: device_rmssd` when it was the
/// device's own readings, so the row can say whose number it ranked.
Map<String, dynamic> _tagDeviceHrv(Map<String, dynamic> gb, bool device) {
  final rows = (gb['value'] is Map) ? (gb['value'] as Map)['breakdown'] : null;
  if (device && rows is List) {
    for (final r in rows) {
      if (r is Map && r['label'] == 'hrv') r['source'] = 'device_rmssd';
    }
  }
  return gb;
}

ana.GlassBoxInput? _glassInput(
  String label,
  List<double?> series,
  double weight, {
  required bool lowerIsBetter,
  double quantum = 0,
}) {
  if (series.isEmpty || series.last == null) return null;
  final history = <double>[
    for (var i = 0; i < series.length - 1; i++)
      if (series[i] != null) series[i]!,
  ];
  return ana.GlassBoxInput(
    label: label,
    value: series.last!,
    history: history,
    weight: weight,
    lowerIsBetter: lowerIsBetter,
    quantum: quantum,
  );
}

/// Minimum consecutive fully-covered days for the nonparametric battery.
///
/// IS is a between-day statistic: it asks how reproducible your 24 h profile is
/// from one day to the next, and it cannot answer that from two days. Seven is
/// the standard actigraphy recording protocol behind the published IS/IV/RA
/// reference ranges (van Someren 1999), so anything shorter would be scored
/// against norms it does not belong to.
const int kCircadianNpMinDays = 7;

/// Minimum consecutive fully-covered days for the 24 h cosinor.
///
/// A single day fits three parameters through 24 points and will always return
/// SOME amplitude and acrophase — including from noise. Three days is the point
/// at which a stable phase estimate is a claim about the person rather than
/// about one day's shape. (`cosinor` separately enforces ≥8 points and reports
/// the ADJUSTED R², so overfitting is already penalised in the fit itself.)
const int kCircadianCosinorMinDays = 3;

/// The circadian block: two envelopes plus what fed them.
typedef _Circadian = ({
  Map<String, dynamic> np,
  Map<String, dynamic> cosinor,
  Map<String, dynamic> coverage,
});

/// Nonparametric circadian metrics + a 24 h cosinor over the HOURLY HR profile.
///
/// INPUT HONESTY. The textbook input is continuous accelerometry (ENMO), and we
/// cannot use it: the 1 Hz substrate is pruned at `rawRetentionDays`, so no
/// multi-day accel series exists to analyse. What survives is `day_result`,
/// which is never pruned, and the per-day hourly HR profile stored on it.
/// `circadianNonparametric` names an HR series as an accepted input alongside
/// activity, and HR carries the same circadian rhythm the battery measures —
/// but M10/L5 are then the most- and least-ACTIVE-HR windows, not step counts,
/// and RA is an HR amplitude ratio. The note on each envelope says so. Skin
/// temperature is deliberately NOT used: the only stored temperature channel is
/// `skin_temp_raw`, which is not a temperature.
///
/// DAY ADMISSION. A day enters only when all 24 local-hour bins are covered
/// (≥5 real minutes each, enforced upstream in `_hourlyHrProfile`). Missing hours
/// are never filled — an imputed hour is exactly the kind of smooth, regular
/// signal IS is designed to reward, so imputation would manufacture rhythm
/// strength out of missing data. Only the LONGEST RUN of calendar-consecutive
/// admitted days is used (ties go to the more recent one), because IV differences
/// successive epochs and a jump across a multi-day gap is not a real hour-to-hour
/// transition. `first_day`/`last_day` in the coverage block date that run.
///
/// (A spring-forward day has 23 local hours, so one bin can never be covered and
/// the day is excluded. That is the honest outcome; it costs one day, twice a year.)
_Circadian _crossDayCircadian(List<Map<String, dynamic>> days) {
  const inputs = ['hourly_hr_epochs'];
  const epochsPerDay = 24;

  // LONGEST run of calendar-consecutive days with a complete 24 h profile —
  // not the trailing one.
  //
  // This used to keep only the run alive when the loop ended, and TODAY IS
  // ALWAYS INCOMPLETE: `days` carries today flagged `unsettled` rather than
  // dropped, and today cannot have 24 covered local hours until midnight. So the
  // final day always cleared the run and `have` was 0 every day, forever — IS/IV
  // and the cosinor were absent permanently while the note claimed `have=0`
  // about a corpus with 88–97 % daily coverage. That note was a false statement
  // about the user's own data. Measured on the real gen4 export: 08-08..08-12 is
  // a 5-day run, 08-13 fails (22/24 bins), 08-14 passes, 08-15 fails — shipped
  // have=0, correct have=5.
  final run = <List<double>>[];
  final best = <List<double>>[];
  String? runFirstDate;
  String? bestFirstDate;
  String? bestLastDate;
  String? prevDate;
  void keepBest() {
    // `>=` so that on a tie the MORE RECENT run wins — a circadian profile is
    // about how the user lives now.
    if (run.isNotEmpty && run.length >= best.length) {
      best
        ..clear()
        ..addAll(run);
      bestFirstDate = runFirstDate;
      bestLastDate = prevDate;
    }
  }

  for (final d in days) {
    final date = d['date'] as String?;
    final profile = _completeHourlyProfile(d['hourly_hr']);
    if (date == null || profile == null) {
      keepBest();
      run.clear();
      runFirstDate = null;
      prevDate = null;
      continue;
    }
    if (prevDate != null && !_isNextDay(prevDate, date)) {
      keepBest();
      run.clear();
      runFirstDate = null;
    }
    if (run.isEmpty) runFirstDate = date;
    run.add(profile);
    prevDate = date;
  }
  keepBest();

  final have = best.length;
  final x = <double>[for (final day in best) ...day];

  final np = have >= kCircadianNpMinDays
      ? ana.circadianNonparametric(x, epochsPerDay)
      : ana.Metric<ana.CircadianNp>.absent(
          tier: ana.Tier.high,
          inputs_used: inputs,
          note: ana.needBaselineNote(have: have, need: kCircadianNpMinDays),
        );

  // Cosinor time base: the run is consecutive by construction, so element i is
  // exactly i hours after the run's first midnight — and hour-of-day is `i % 24`,
  // which is what makes the acrophase readable as a clock time.
  final cos = have >= kCircadianCosinorMinDays
      ? ana.cosinor([for (var i = 0; i < x.length; i++) i.toDouble()], x)
      : ana.Metric<ana.CosinorFit>.absent(
          tier: ana.Tier.high,
          inputs_used: inputs,
          note: ana.needBaselineNote(
            have: have,
            need: kCircadianCosinorMinDays,
          ),
        );

  return (
    np: _withInputNote(np.toJson((v) => v.toJson())),
    cosinor: _withInputNote(cos.toJson((v) => v.toJson())),
    coverage: <String, dynamic>{
      'days_used': have,
      'days_need_np': kCircadianNpMinDays,
      'days_need_cosinor': kCircadianCosinorMinDays,
      'first_day': bestFirstDate,
      'last_day': bestLastDate,
      'signal': 'hourly_hr',
    },
  );
}

/// Append the substrate caveat to an envelope's note, so the claim never leaves
/// this file without saying what it was computed FROM.
Map<String, dynamic> _withInputNote(Map<String, dynamic> envelope) {
  const caveat = 'computed on hourly HEART-RATE means, not accelerometry '
      '(no multi-day accel survives raw pruning): M10/L5 are the highest- and '
      'lowest-HR windows and RA is an HR amplitude ratio';
  final existing = envelope['note'];
  // Never overwrite a `need_baseline:` note — the edge parses it verbatim.
  if (existing is String && existing.startsWith('need_baseline:')) {
    return envelope;
  }
  envelope['note'] = existing is String && existing.isNotEmpty
      ? '$existing; $caveat'
      : caveat;
  return envelope;
}

/// The day's 24 hourly means, or null if ANY hour is uncovered. No imputation.
List<double>? _completeHourlyProfile(Object? hourly) {
  if (hourly is! List || hourly.length != 24) return null;
  final out = <double>[];
  for (final v in hourly) {
    if (v is! num) return null; // null hour ⇒ day not admitted
    out.add(v.toDouble());
  }
  return out;
}

/// Is [b] the calendar day immediately after [a] ('YYYY-MM-DD')?
///
/// Parsed as UTC on purpose: these are date LABELS, and local parsing makes a
/// DST day 23 or 25 hours long, which rounds `inDays` to 0 or 2 and would break
/// a run that is genuinely consecutive.
bool _isNextDay(String a, String b) {
  final da = DateTime.tryParse('${a}T00:00:00Z');
  final db = DateTime.tryParse('${b}T00:00:00Z');
  if (da == null || db == null) return false;
  return db.difference(da).inDays == 1;
}

/// Reconstruct a per-minute asleep series for each day on a 1440-epoch grid from
/// the day's hypnogram (stage != 'wake' within [onset,wake] => asleep; minutes
/// with no hypnogram coverage => valid=false), concatenate across days, then run
/// the true Phillips SRI. If too few covered days, the package returns absent.
///
/// The SRI compares grid d-1 with grid d as if they were 24 h apart, so a
/// gap of missing calendar days gets one all-invalid grid rather than letting
/// the nights either side of it pair up. Returns the date of every grid, padding
/// included, since `SriPair.dayIndex` indexes those grids, not [days].
(ana.Metric<ana.SriResult>, List<String>) _crossDaySri(
    List<Map<String, dynamic>> days) {
  const epochsPerDay = 1440; // 1-minute epochs over 24 h
  final sleepWake = <bool>[];
  final valid = <bool>[];
  final gridDates = <String>[];

  for (final d in days) {
    final date = (d['date'] as String?) ?? '';
    if (gridDates.isNotEmpty) {
      final prev = DateTime.tryParse('${gridDates.last}T00:00:00Z');
      final cur = DateTime.tryParse('${date}T00:00:00Z');
      final gap = prev == null || cur == null ? 1 : cur.difference(prev).inDays;
      // One all-invalid grid already breaks the pair, so a gap of any length
      // pads ONE grid. The day list is the newest 90 rows, not 90 calendar
      // days: padding every missing day of a months-long break would allocate
      // 1440-epoch grids for all of it. The pad never surfaces in a pair (it
      // has no valid minutes), so its date is only a placeholder.
      for (var k = 1; k < math.min(gap, 2); k++) {
        final pad = prev!.add(Duration(days: k));
        gridDates.add(pad.toIso8601String().substring(0, 10));
        sleepWake.addAll(List<bool>.filled(epochsPerDay, false));
        valid.addAll(List<bool>.filled(epochsPerDay, false));
      }
    }
    gridDates.add(date);
    final grid = sriNightGrid(d['hypnogram'], d);
    sleepWake.addAll(grid.asleep);
    valid.addAll(grid.cov);
  }

  // SLP-08's per-pair floor. The analytics default is half a clock day (720
  // minutes), which is right for a grid built from continuous actigraphy and
  // UNREACHABLE on this one: `cov` is only set inside a hypnogram segment, so
  // an ordinary 8 h night marks 480 minutes and a pair — which needs the minute
  // observed on BOTH days — tops out around that. Left at the default the pairs
  // list is empty for every user forever, which reads as "no irregular nights"
  // rather than as a floor nobody can clear.
  //
  // 240 is four hours of clock-aligned overlap on both nights. It still throws
  // out the half-unobserved weekend the floor exists for, and it does NOT move
  // the published SRI: every accepted epoch counts toward the total whether or
  // not its pair is emitted.
  final m =
      ana.phillipsSri(sleepWake, epochsPerDay, valid: valid, minPairCases: 240);
  final r = m.value;
  if (r == null) return (m, gridDates);
  // phillipsSri sizes `days` and confidence off the grid length, so every
  // padded (all-invalid) day above would count as a comparison. Size them off
  // the pairs actually observed on both days instead, same formula.
  var observed = 0;
  for (var d = 1; d < gridDates.length; d++) {
    for (var e = 0; e < epochsPerDay; e++) {
      if (valid[(d - 1) * epochsPerDay + e] && valid[d * epochsPerDay + e]) {
        observed++;
        break;
      }
    }
  }
  return (
    ana.Metric<ana.SriResult>(
      value: ana.SriResult(r.sri, observed + 1, r.cases, r.pairs),
      confidence: (observed / 7.0).clamp(0.3, 0.95),
      tier: m.tier,
      inputs_used: m.inputs_used,
      drivers: m.drivers,
      note: m.note,
    ),
    gridDates,
  );
}

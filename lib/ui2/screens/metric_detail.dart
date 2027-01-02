// The shared metric drill-down — density 2 of 3.
//
// Glance (a row on Health) → MetricDetail (your normal range, what moves it,
// how this week compares) → Nerd stats (everything, in mono). There is no
// "advanced mode" switch: depth is a place you walk to, not a preference you
// set, so the same person gets the shallow read on Monday and the deep one
// when something looks wrong.
//
// Every metric goes through THIS screen. Forty bespoke detail screens is how
// the old UI ended up with forty different opinions about what a chart is.

import '../../l10n/decimal_text.dart';
import '../../l10n/display_text.dart';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../ble/adapters/signals.dart';
import '../../data/day_label.dart';
import '../../data/db.dart' show LocalDb;
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/vitals_only.dart';
import '../ui2.dart';
import 'advanced.dart';
import 'custom_chart_math.dart' show medianOf;
import 'day_steps.dart';
import 'detail_load.dart';
import 'home_screen.dart';
import 'investigate.dart';
import 'journal_compose.dart' show OsTextField;
import '../profile/devices.dart'
    show
        DeviceFilter,
        DeviceOption,
        declaringDeviceIds,
        liveSources,
        showReasonSheet,
        signalCandidates,
        signalDisplayName,
        signalWinners,
        unanimousWinner;
import 'sleep_detail.dart';

// ═══════════════════ the vocabulary ═══════════════════

/// [name] as it reads in a caption. German keeps it as written: its labels
/// can open with an adjective, so the DE strings put [name] first in the
/// sentence instead. Everywhere else the title case comes off.
String nounInSentence(AppLocalizations? l, String name) {
  if (name.isEmpty ||
      l?.localeName.startsWith('de') == true ||
      RegExp(r'^[A-ZА-ЯЁ]{2}').hasMatch(name) ||
      name.startsWith('SpO₂')) {
    return name;
  }
  // Lowercase the sentence opening, preserving acronyms within the label.
  return '${name[0].toLowerCase()}${name.substring(1)}';
}

/// Metrics a day's wear produces, not a night's. Their empty state asks for
/// the band through the day; "overnight" would send someone to bed to get a
/// step count.
const kDaytimeMetricKeys = {
  'steps',
  'calories',
  'strain',
  'trimp',
  'active_min',
  'wear',
  // After a workout, and sleep outside the main night.
  'hrr',
  'nap_min',
};

/// What a metric key means on screen, and whether we are willing to draw it.
class MetricSpec {
  /// The alias `getChart` / `getTrend` understand (`_trendKey` maps it on).
  final String chartKey;
  final String title;
  final String unit;

  /// Decimals to print when the unit's own rule in `metricValue` is too coarse.
  final int? decimals;
  final Color color;
  final IconData icon;
  final bool higherBetter;

  /// Non-null when this metric must NOT be charted. The string is the honest
  /// reason, shown as a `StatusCard` in place of the chart.
  final String? suppress;

  /// How it is computed, and who published the method. Rendered by Nerd stats.
  final String method;
  final String citation;

  /// The INPUT SIGNALS this metric physically needs. A device that does not
  /// declare every one of them cannot produce it, which is what makes the
  /// per-device filter and its three visibility gates computable from the
  /// registry with no query at all (final-plan §6.1, §6.5).
  ///
  /// SUPERSET, not intersection: a device qualifies only when its
  /// `BandAdapter.signals` covers all of these. Readiness has four inputs, so a
  /// chest strap that supplies two of them cannot serve a readiness chart, and
  /// offering it one would be a control that can only ever draw an empty axis.
  ///
  /// Empty is the honest default: a metric nobody has classified declares no
  /// requirement, every gate below evaluates false, and the screen is today's.
  final Set<InputSignal> requires;

  const MetricSpec({
    required this.chartKey,
    required this.title,
    this.unit = '',
    this.decimals,
    this.color = C.blue,
    this.icon = LucideIcons.activity,
    this.higherBetter = true,
    this.suppress,
    this.method = '',
    this.citation = '',
    this.requires = const {},
  });
}

const _specs = <String, MetricSpec>{
  'resting_hr': MetricSpec(
    chartKey: 'resting_hr',
    title: 'Resting heart rate',
    unit: 'bpm',
    color: C.red,
    icon: LucideIcons.heart,
    higherBetter: false,
    method: 'The lowest sustained sleeping heart rate of the night, taken over '
        'a rolling window of the overnight series. Not a spot reading, and not '
        'a daytime minimum.',
    citation: 'Nocturnal heart-rate minimum; personal baseline, not population',
    requires: {InputSignal.hr1Hz},
  ),
  'hrv': MetricSpec(
    chartKey: 'hrv',
    title: 'HRV',
    unit: 'ms',
    color: C.green,
    icon: LucideIcons.activity,
    method: 'The mean of RMSSD across every 5-minute window of the detected '
        'sleep session that holds at least 20 clean successive differences. '
        'Beats outside 300–2000 ms, and beats more than 20% from their local '
        'median, are dropped first. On a night whose beat timing looks noisy, '
        'only windows that pass the jitter check on their own, or that sit on '
        'a steady breathing line, count; a window, or a night, whose beats '
        'add up to more time than passed is left out. Older nights whose raw '
        'beats are gone keep the value an earlier version of this method gave '
        'them. '
        'Pulse-derived, so this is PRV: real and trendable, but not ECG HRV.',
    citation: 'Task Force 1996 · 20% local-median ectopic filter, after Malik',
    requires: {InputSignal.rrIntervals},
  ),
  'readiness': MetricSpec(
    chartKey: 'recovery',
    title: 'Recovery',
    color: C.green,
    icon: LucideIcons.batteryCharging,
    // The weights are DATA — `readiness_glassbox` emits one per input and the
    // Readiness screen renders them. Repeating them as prose here meant two
    // surfaces could disagree about the same composite, silently, forever.
    method: 'A weighted mix of a few inputs, each compared with your own '
        'history. Each input\'s weight, and whether it had enough history last '
        'night, is listed on the Recovery screen. A missing input is left out '
        'and the rest re-weighted, never counted as zero.',
    citation: 'Plews 2013 (lnRMSSD) · Hopkins smallest-worthwhile-change gate',
    requires: {
      InputSignal.rrIntervals,
      InputSignal.hr1Hz,
      InputSignal.accel1Hz,
      InputSignal.skinTempRaw,
    },
  ),
  'resp_rate': MetricSpec(
    chartKey: 'resp_rate',
    title: 'Respiratory rate',
    unit: 'br/min',
    color: C.teal,
    icon: LucideIcons.wind,
    higherBetter: false,
    method: 'Breathing rate recovered from respiratory sinus arrhythmia — the '
        'periodic modulation breathing imposes on beat timing. The spectral '
        'peak is found in overlapping five-minute stretches of clean beats '
        '(Lomb–Scargle on native beat times) and the night\'s rate is their '
        'median, reported only when most stretches agree. At a sleeping heart '
        'rate near or below 48 bpm the beats are too slow to resolve normal '
        'breathing, and the rate is withheld.',
    citation: 'Welch 1967 · Lomb–Scargle (Press & Rybicki 1989)',
    requires: {InputSignal.rrIntervals},
  ),
  'sleep': MetricSpec(
    chartKey: 'sleep',
    title: 'Time asleep',
    unit: 'min',
    color: C.blue,
    icon: LucideIcons.moon,
    method: 'Total sleep time from the wrist z-angle sleep window, staged by a '
        'combined actigraphy and heart-rate model.',
    citation: 'van Hees 2015 · Webster / Cole–Kripke rescoring',
    requires: {InputSignal.accel1Hz, InputSignal.hr1Hz},
  ),
  'efficiency': MetricSpec(
    chartKey: 'efficiency',
    title: 'Sleep efficiency',
    unit: '%',
    color: C.blue,
    icon: LucideIcons.bedDouble,
    method: 'Time asleep as a fraction of time in bed.',
    citation: 'AASM sleep-accounting definitions',
    requires: {InputSignal.accel1Hz, InputSignal.hr1Hz},
  ),
  'deep': MetricSpec(
    chartKey: 'deep',
    title: 'Deep sleep',
    unit: 'min',
    color: C.blue,
    icon: LucideIcons.moon,
    method: 'A low-confidence overlay: a wrist sensor cannot see slow-wave '
        'activity, so deep sleep here is heart-rate flatness inside NREM.',
    citation: 'Cole–Kripke wake spine + HRV overlay',
    requires: {InputSignal.accel1Hz, InputSignal.hr1Hz},
  ),
  'rem': MetricSpec(
    chartKey: 'rem',
    title: 'REM sleep',
    unit: 'min',
    color: C.teal,
    icon: LucideIcons.moon,
    method: 'Staged from beat-timing variability and movement. A wrist sensor '
        'separates REM from light sleep only approximately.',
    citation: 'Webster / Cole–Kripke rescoring + HRV staging',
    requires: {InputSignal.accel1Hz, InputSignal.hr1Hz},
  ),
  'steps': MetricSpec(
    chartKey: 'steps',
    title: 'Steps',
    unit: 'steps',
    color: C.green,
    icon: LucideIcons.footprints,
    method: 'Counted, never modelled. A step count comes from a gait-capable '
        'counter: the band\'s 100 Hz pedometer while it streams, or your '
        'phone\'s. Each stretch of the day is counted by whichever of the two '
        'was actually recording it, and a stretch both covered is counted '
        'once, so a session never takes the day from the sensor that carried '
        'the rest of it. There is no 1 Hz estimate — walking cadence sits above what '
        'one sample a second can resolve, so a day with no counter behind it '
        'reports no steps rather than a guess. A paired wearable\'s own daily '
        'count is the day\'s steps when it counted more than these, used '
        'whole and never added to them.',
    citation: 'AN-2554 pedometer · phone pedometer (HealthKit / Health Connect)',
    // Deliberately EMPTY — see final-plan §4.6. Steps are resolved by
    // `live_coverage_policy.dart`, which ranks by SPAN not device and credits
    // by overlap subtraction; a device-ownership filter on this screen would
    // be a per-device view of a quantity that is explicitly not per-device
    // (and would reintroduce the 622-vs-18,856 double count, db.dart:2166-2172).
    requires: {},
  ),
  'calories': MetricSpec(
    chartKey: 'calories',
    title: 'Active energy',
    unit: 'kcal',
    color: C.orange,
    icon: LucideIcons.flame,
    method: 'Heart-rate-to-energy regression over the waking span, anchored on '
        'your weight, age and sex. An estimate, and sensitive to all three.',
    citation: 'Keytel 2005 · Harris–Benedict / Mifflin BMR floor',
    requires: {InputSignal.hr1Hz},
  ),
  'strain': MetricSpec(
    chartKey: 'strain',
    title: 'Strain',
    color: C.purple,
    icon: LucideIcons.zap,
    method: 'Cardiovascular load over the day, compressed onto a 0–21 scale.',
    citation: 'Banister TRIMP family · log-compressed',
    requires: {InputSignal.hr1Hz},
  ),
  'trimp': MetricSpec(
    chartKey: 'trimp',
    title: 'Heart effort',
    color: C.purple,
    icon: LucideIcons.dumbbell,
    method: 'Training impulse: time in each heart-rate zone, weighted by the '
        'physiological cost of that zone.',
    citation: 'Banister 1975 · Edwards 1993',
    requires: {InputSignal.hr1Hz},
  ),
  'stress': MetricSpec(
    chartKey: 'stress',
    title: 'Stress',
    color: C.purple,
    icon: LucideIcons.brain,
    higherBetter: false,
    method: 'Baevsky stress index over a resting window: a histogram measure of '
        'how tightly beat intervals cluster. There is deliberately no fallback '
        'when the resting window is missing.',
    citation: 'Baevsky 2008',
    requires: {InputSignal.rrIntervals},
  ),
  'dip': MetricSpec(
    chartKey: 'dip',
    title: 'Overnight HR dip',
    unit: '%',
    color: C.indigo,
    icon: LucideIcons.trendingDown,
    method: 'How far sleeping heart rate falls below the waking average.',
    citation: 'Nocturnal dipping literature; personal baseline',
    requires: {InputSignal.hr1Hz},
  ),
  'hrr': MetricSpec(
    chartKey: 'hrr',
    title: 'Heart-rate recovery',
    unit: 'bpm',
    color: C.red,
    icon: LucideIcons.heartPulse,
    method: 'The drop in heart rate over the 60 seconds after a bout ends, '
        'averaged across the day\'s bouts.',
    citation: 'Cole 1999 (HRR-60)',
    requires: {InputSignal.hr1Hz},
  ),
  'lf_hf': MetricSpec(
    chartKey: 'lf_hf',
    title: 'LF / HF',
    color: C.purple,
    icon: LucideIcons.audioWaveform,
    method: 'The ratio of low- to high-frequency power in beat-interval '
        'variability, from a Lomb–Scargle periodogram (the series is unevenly '
        'sampled, so an FFT would be wrong).',
    citation: 'Laguna 1998 · Bigger 1992',
    requires: {InputSignal.rrIntervals},
  ),
  'hrv_cv': MetricSpec(
    chartKey: 'hrv_cv',
    title: 'HRV stability',
    unit: '%',
    color: C.green,
    icon: LucideIcons.activity,
    higherBetter: false,
    method: 'Within one night: the standard deviation of the night\'s beat '
        'intervals after artifact correction (SDNN) as a percentage of their '
        'mean. The chart shows how that per-night figure moves across nights; '
        'it is not a night-to-night coefficient of variation.',
    citation: 'SDNN (Task Force 1996) over Lipponen & Tarvainen 2019 corrected '
        'beats, normalised by mean NN',
    requires: {InputSignal.rrIntervals},
  ),
  'brv': MetricSpec(
    chartKey: 'brv',
    title: 'Breathing variability',
    decimals: 2,
    color: C.teal,
    icon: LucideIcons.wind,
    higherBetter: false,
    method: 'Coefficient of variation of per-window respiratory rate across '
        'the night.',
    citation: 'Within-user dispersion',
    requires: {InputSignal.rrIntervals},
  ),
  // Only the WHOOP importer writes this key today; the band derive does not.
  // The old cloud_v2 importer's relative index under the same key is kept
  // out on read (LocalDb.metricSeries).
  'spo2': MetricSpec(
    chartKey: 'spo2',
    title: 'Blood oxygen',
    unit: '%',
    color: C.pink,
    icon: LucideIcons.droplet,
    higherBetter: true,
    method: 'WHOOP\'s own nightly value, read from the blood oxygen column of '
        'an imported export and stored as-is.',
    citation: 'Imported from WHOOP',
  ),
  // Both of these were written to `metric_series` on every derive since v55 and
  // had no spec, so nothing could open them — `specOf` fell through to a
  // generic entry titled "nap min". They are 17/17 on real data.
  'nap_min': MetricSpec(
    chartKey: 'nap_min',
    title: 'Daytime sleep',
    unit: 'min',
    color: C.indigo,
    icon: LucideIcons.moon,
    method: 'Minutes of sleep detected OUTSIDE the main night: the same wrist '
        'z-angle window detector the night uses, confirmed by a heart-rate dip. '
        'Naps are counted separately and never folded into time asleep.',
    citation: 'van Hees 2015 window detection + nocturnal HR dip',
    requires: {InputSignal.accel1Hz, InputSignal.hr1Hz},
  ),
  'active_min': MetricSpec(
    chartKey: 'active_min',
    title: 'Movement minutes',
    unit: 'min',
    color: C.green,
    icon: LucideIcons.activity,
    method: 'Minutes whose acceleration sits above a movement floor. That floor '
        'is pooled from your own recent days once there are enough of them, and '
        'a population one before that. This is activity VOLUME, not locomotion: '
        'steps are counted by a pedometer and are never derived from it.',
    citation: 'ENMO over a personal dynamic-range floor',
    requires: {InputSignal.accel1Hz},
  ),
  'wear': MetricSpec(
    chartKey: 'wear',
    title: 'Wear time',
    unit: 'min',
    color: C.green,
    icon: LucideIcons.watch,
    method: 'Minutes with a band record present. The band logs to flash only '
        'while it is on a wrist, so record presence IS wear.',
    citation: 'Record-presence, not heart-rate validity',
    requires: {InputSignal.accel1Hz},
  ),

  // ── charted nowhere, on purpose ──
  'skin_temp': MetricSpec(
    chartKey: 'skin_temp',
    title: 'Skin temperature',
    color: C.orange,
    icon: LucideIcons.thermometer,
    higherBetter: false,
    suppress: 'This is a change from your usual, not a temperature. Last '
        'night\'s reading is on Vitals.',
    method: 'The night\'s mean raw sensor reading, expressed as distance from '
        'your own recent nights. The charted trend is that uncalibrated ADC '
        'distance, with no conversion to degrees. (A WHOOP 5 reads in real '
        'degrees; its nightly deviation is shown on Vitals in your temperature '
        'unit instead.)',
    citation: 'Relative only — uncalibrated ADC',
    requires: {InputSignal.skinTempRaw},
  ),
  // `odi_per_hour` and `strain_effort` used to live here as cards that
  // existed only to explain that they were empty. A metric this app does not
  // produce has no entry, no card and no key. See docs/internal/UI_ROADMAP.md.
  //
  // `rmssd_whole`, `stress_si` and `brv_slope` used to live here too, on the
  // same mistake in a quieter form: three fully written specs — title, unit,
  // colour, method, citation — whose whole rendered content was a card saying
  // they cannot be charted. Each is a bundle scalar and none of the three keys
  // is ever written to `metric_series`, so the series behind them is 0 rows and
  // always was. Nothing in the tree ever constructed them, the Explore
  // catalogue excludes them by name, and a spec that can only ever explain its
  // own emptiness is the absent-forever rule again. `stress` and `brv` are the
  // charted forms of two of the three and they stay.
};

MetricSpec specOf(String key) =>
    _specs[key] ??
    MetricSpec(chartKey: key, title: key.replaceAll('_', ' '));

/// Which cross-day percentile block and journal outcome, if any, belongs to
/// this metric. Only four outcomes are correlated by the journal engine.
const _outcomeOf = {
  'hrv': 'rmssd',
  'resting_hr': 'rhr',
  'readiness': 'readiness',
  'efficiency': 'efficiency',
};

// ═══════════════════ the screen ═══════════════════

class MetricData {
  /// DATED points, not bare values. `metric_series` holds one row per DERIVED
  /// day rather than one per calendar day, so a compacted list lets 22 stored
  /// days masquerade as 30 continuous ones — the chart then joins straight
  /// across a sync gap and calls the newest stored point "Today".
  final List<ChartPoint> series;

  /// L4 — THE DENOMINATOR. Worn minutes for the same days, off the same
  /// `getChart` call. A long trend drawn without it is an attendance chart
  /// wearing a physiology label: it cannot make a sparse month comparable, only
  /// refuse to pretend one is.
  final List<ChartPoint> wear;
  final Map<String, dynamic>? percentile;
  final List<Map<String, dynamic>> movers;

  /// Days this install actually has a derived record for. Nothing prunes
  /// `day_result` or `metric_series`, so this is the true horizon — and it is
  /// what decides which range buttons exist.
  final int daysAvailable;

  /// Noon stamps on the days where the algorithm version CHANGED — the days
  /// either side were not produced the same way.
  ///
  /// `getChart` has attached this to every result all along and the only thing
  /// reading it was the briefing engine, so a trend drew straight through a
  /// release boundary. This export holds three versions of the same days and
  /// readiness moved across them: 2026-08-08 went 43.8 → 47.9.
  final List<int> algoBreaks;

  /// The daily step-goal target, read from the profile. Only ever loaded for
  /// `key == 'steps'` — every other metric leaves it at the default and never
  /// draws it.
  final int stepGoal;

  /// WHICH DEVICES CONTRIBUTED TO EACH DAY in this series, keyed by day label.
  ///
  /// A DAY, NOT A SPAN. `MetricDetail`'s scrubber is per-calendar-day
  /// (`_dayOfSlot`), so a day with two contributing devices has no single
  /// owner and claiming one would be fabricated precision (final-plan §1.4,
  /// §4.4). Values are `device_id`s — `''` is the primary band.
  ///
  /// EMPTY on every single-device day, and on every day derived before schema
  /// 50: `metric_series_version.coverage_devices` is NULL there and NULL is
  /// never retro-filled with a guess. An empty map makes every gate in §8
  /// false, which is what keeps this screen byte-identical for one device.
  final Map<String, List<String>> coverage;

  /// WHAT WAS PHYSICALLY RECORDING on each day, keyed by day label, from
  /// `device_coverage` — which is written at ingest and never pruned, so it
  /// answers for days whose substrate is long gone.
  ///
  /// Loaded ONLY when [coverage] already shows two or more distinct devices
  /// across the window. Its single job is the middle row of §6.2's table:
  /// separating "your ring was on your finger and produced nothing" from
  /// "nothing was on your body". A single-device install never pays for it.
  final Map<String, List<String>> recording;

  /// The filter's rows. Registry facts crossed with [coverage] — see
  /// [_deviceOptions]. Empty means no filter is drawn.
  final List<DeviceOption> sources;

  /// The newest day bundle's personal `baselines` block, loaded only for the
  /// metrics the pipeline keeps a baseline for ([kBaselineKeyOf]). It is the
  /// usual range the chart draws, the same band the recovery breakdown draws.
  final Map<String, dynamic>? baselines;

  /// Why the newest night has no HRV, when it is a reason the wearer can act
  /// on (see [hrvRefusalReason]), and that night's day label. Both null on
  /// every other metric and on every night that published or was refused for
  /// a reason this screen does not explain. Without it a refused night reads
  /// as "not yet", which promises a number that is never coming.
  final String? hrvRefusal;
  final String? hrvRefusalDay;

  /// `recovery_state` while today's night is still settling, so today's point
  /// can still move; null once it is final and on a daytime metric.
  final String? nightState;

  /// [series] without a night that is still settling: history, averages and
  /// the usual range are read off finished nights only.
  List<ChartPoint> get settled => nightState == null
      ? series
      : [for (final p in series) if (daysBehind(p.t) != 0) p];

  const MetricData({
    this.series = const [],
    this.wear = const [],
    this.percentile,
    this.movers = const [],
    this.daysAvailable = 0,
    this.algoBreaks = const [],
    this.stepGoal = kDefaultStepGoal,
    this.coverage = const {},
    this.recording = const {},
    this.sources = const [],
    this.baselines,
    this.hrvRefusal,
    this.hrvRefusalDay,
    this.nightState,
  });

  static Future<MetricData> load(
    LocalRepository repo,
    String key, {
    /// Registry-only candidates, from `signalCandidates(app, requires: …)`.
    /// Const-empty default so every existing caller and every test compiles
    /// unchanged and gets today's screen.
    List<DeviceOption> candidates = const [],
  }) async {
    final spec = specOf(key);
    if (spec.suppress != null) return const MetricData();
    final chart = await repo.getChart(
      spec.chartKey,
      signals: {for (final s in spec.requires) s.name},
    );
    final days = await repo.availableDays();
    final outcome = _outcomeOf[key];
    final stepGoal = key == 'steps'
        ? ((await repo.getProfile())['step_goal'] as num?)?.toInt() ??
            kDefaultStepGoal
        : kDefaultStepGoal;

    Map<String, dynamic>? pct;
    var movers = const <Map<String, dynamic>>[];
    if (outcome != null) {
      final cd = await repo.getInsights();
      final all = cd['percentiles'];
      final one = all is Map ? all[outcome] : null;
      pct = envValue(one);
      final j = await repo.getJournalInsights(range: '90d');
      final ins = j['insights'];
      movers = [
        for (final e in (ins is List ? ins : const []))
          if (e is Map && e['outcome'] == outcome) e.cast<String, dynamic>(),
      ];
    }
    Map<String, dynamic>? baselines;
    String? hrvRefusal, hrvRefusalDay;
    if (kBaselineKeyOf.containsKey(key)) {
      // An unreadable bundle is no band, never a guessed one.
      try {
        final heart = await repo.getDayHeart(todayLabel());
        final b = heart['baselines'];
        if (b is Map) baselines = b.cast<String, dynamic>();
        final hrv = heart['hrv'];
        if (key == 'hrv' && hrv is Map && hrv['refusal'] is String) {
          hrvRefusal = hrv['refusal'] as String;
          hrvRefusalDay = heart['served_day'] as String?;
        }
      } catch (_) {}
    }
    // As Home greys them: with Vitals only a confirmed wake is final already.
    // Readiness is not here, `getChart` serves its pin or leaves it out.
    final night = chart['night_state'];
    final nightState = night is String &&
            key != 'readiness' &&
            !kDaytimeMetricKeys.contains(key) &&
            (!VitalsOnlyMode.instance.on || night == 'night_in_progress')
        ? night
        : null;
    final coverage = _coverageOf(chart['coverage_devices']);
    final recording = _coverageOf(chart['coverage_recording']);
    return MetricData(
      series: pointsOf(chart),
      wear: pointsOf({'points': chart['wear']}),
      percentile: pct,
      movers: movers,
      daysAvailable: days.length,
      algoBreaks: [
        for (final b in (chart['algo_breaks'] as List? ?? const []))
          if (b is Map && b['t'] is num) (b['t'] as num).round(),
      ],
      stepGoal: stepGoal,
      coverage: coverage,
      recording: recording,
      sources: _deviceOptions(candidates, coverage),
      baselines: baselines,
      hrvRefusal: hrvRefusal,
      hrvRefusalDay: hrvRefusalDay,
      nightState: nightState,
    );
  }
}

/// `{day: [deviceId, …]}` out of a `getChart` payload. A malformed or absent
/// key is an EMPTY map, never a partial one — a half-read coverage map would
/// attribute a day to fewer devices than actually fed it, which is the one
/// error this whole feature exists to avoid making.
Map<String, List<String>> _coverageOf(Object? raw) {
  if (raw is! Map) return const {};
  final out = <String, List<String>>{};
  for (final e in raw.entries) {
    final day = e.key;
    final ids = e.value;
    if (day is! String || ids is! List) continue;
    out[day] = [for (final v in ids) if (v is String) v];
  }
  return out;
}

/// Registry candidacy crossed with what the window actually holds.
///
/// A candidate with no coverage anywhere in the window stays SELECTABLE and
/// gains a reason — "you may ask this device, and the answer for this window is
/// nothing" is a different statement from "this device cannot answer at all",
/// and §6.3 draws both.
List<DeviceOption> _deviceOptions(
  List<DeviceOption> candidates,
  Map<String, List<String>> coverage,
) {
  if (candidates.length < 2) return const [];
  final seen = {for (final ids in coverage.values) ...ids};
  return [
    for (final o in candidates)
      if (!o.selectable || seen.contains(o.deviceId))
        o
      else
        (
          deviceId: o.deviceId,
          label: o.label,
          selectable: true,
          reason: 'no data in this range',
        ),
  ];
}

/// TWO OR MORE DISTINCT DEVICES APPEAR IN THE VISIBLE WINDOW'S ATTRIBUTION.
///
/// Not "two are paired" — two actually CONTRIBUTED. Two devices that both
/// measure HR where only one had data yesterday get pills (you can ask the
/// other one) and no label (there is nothing to disambiguate).
/// The devices behind one day, as the user's own words for them, in a stable
/// order. Empty when the day has no attribution — which is every day on a
/// single-device install and every day derived before schema 50.
List<String> _labelsFor(
  String day,
  Map<String, List<String>> coverage,
  List<DeviceOption> sources,
) {
  final ids = coverage[day];
  if (ids == null || ids.isEmpty) return const [];
  // `sources` order is `rankSources`' order, so `Ring + Band` is the same way
  // round on every day and in every readout.
  final names = [for (final o in sources) if (ids.contains(o.deviceId)) o.label];
  // ALL OF THEM OR NONE. `LocalDb.deleteDevice` drops the `device` row while
  // `metric_series_version.coverage_devices` keeps the id, so after forgetting
  // one of two sensors a day it fed has an id with no name. Naming the
  // survivor alone would credit one of two contributors, which is the thing
  // §4.4 refuses; the day goes unattributed instead.
  return names.length == ids.length ? names : const [];
}

/// "Ring", "Ring + Band", "" — the trailing clause of a readout with a value.
String _contributors(List<String> names) => names.join(' + ');

/// "Ring was recording", "2 devices were recording" — the trailing clause of a
/// readout with NO value but with coverage. Plural-safe without a plural rule:
/// naming two devices and getting the verb agreement wrong is how this reads as
/// machine output.
String _wereRecording(AppLocalizations? l, List<String> names) =>
    names.length == 1
        ? l?.metricDetailWasRecording(names.first) ??
            '${names.first} was recording'
        : l?.metricDetailDevicesWereRecording(names.length) ??
            '${names.length} devices were recording';

bool _labelSources(MetricData d) {
  if (d.coverage.isEmpty) return false;
  final seen = <String>{};
  for (final ids in d.coverage.values) {
    seen.addAll(ids);
    if (seen.length >= 2) return true;
  }
  return false;
}

/// Where one day of a metric opens. Each metric lands on the screen that
/// actually shows that day — Nerd stats is the fallback because it is the one
/// screen that exists for every key.
///
/// Shared with Home: a tile on a PAST day has to open that day, and
/// [MetricDetail] is anchored to today, so it cannot.
Widget metricDayScreen(String key, String day) => switch (key) {
      'sleep' ||
      'deep' ||
      'rem' ||
      'efficiency' =>
        SleepDetail(day: day),
      'steps' => DayStepsDetail(day: day),
      _ => Investigate(key, day: day),
    };

class MetricDetail extends StatefulWidget {
  final String metricKey;
  final MetricData? data;

  const MetricDetail(this.metricKey, {super.key, this.data});

  @override
  State<MetricDetail> createState() => _MetricDetailState();
}

typedef _MetricReading = ({
  MetricData data,
  Map<InputSignal, String?> winners,
});

class _MetricDetailState extends DetailState<MetricDetail, _MetricReading> {
  _MetricDetailState() : super('metric_detail');

  @override
  _MetricReading? get handed =>
      widget.data == null ? null : (data: widget.data!, winners: const {});

  @override
  String get initialDay => todayLabel();

  // The device and range select slices of one read, entirely in memory.
  @override
  List<Object> get filters => [widget.metricKey];

  // Today is its own window, not the left edge of the 7-day one. Asking "what
  // is it right now" and "what has it been lately" are different questions,
  // and a range list that starts at 7 days made the first one unanswerable.
  static const _windows = [1, 7, 30, 182, 365];

  List<String> _labelsOf(BuildContext c) {
    final l = AppLocalizations.of(c);
    return [
      l?.metricDetailToday ?? 'Today',
      l?.metricDetailRange7Days ?? '7 days',
      l?.metricDetailRange30Days ?? '30 days',
      l?.metricDetailRange6Months ?? '6 months',
      l?.metricDetailRangeYear ?? 'Year',
    ];
  }

  /// TODAY. A tile on Home showing today shows today's number, so the screen
  /// behind that tap opens on today's number (a past day's tile opens
  /// [metricDayScreen] instead) — anything else is a different question than the
  /// one that was asked.
  ///
  /// It used to open on 30 days, and worse, on the WIDEST range the install had
  /// data for: the clamp below meant three weeks of history landed you on 7
  /// days and three months on 30, so the default moved as the install aged and
  /// was never today. The range switcher is still here and still remembers
  /// nothing between visits — a default is where a screen starts, not a
  /// preference.
  int _range = 0;
  /// The slot the user has put a finger on, as an index into the DENSE window.
  /// Null until they touch the chart. A window change clears it: slot 12 of a
  /// 30-day window is not slot 12 of a year.
  /// A notifier, so a scrub rebuilds only the chart and its panel.
  final _pick = ValueNotifier<int?>(null);

  /// The day the drawn window ends on. Taken with the window, so a scrub after
  /// midnight still names the day each slot was filled for.
  DateTime _asOf = DateTime.now();
  List<String> _span = const [];
  String _spanKey = '';

  /// The device selected on the pill row, or null for the merged view. A
  /// window change clears it the same way it clears [_pick] — a device
  /// selection is about a window, and slot semantics change with the window.
  String? _device;

  /// The device winning EACH of this metric's required signals — read once
  /// per load from `signal_priority`, falling through to the physics ladder
  /// (§4.5 rule 3, already encoded in `d.sources`' rankSources order) where
  /// no row exists. Empty until a load resolves, and on a single-device
  /// install (the gate in `_load`), which is what keeps that case unchanged.
  ///
  /// A MAP, not one id. It used to be `signalPriority(spec.requires.first)`'s
  /// winner, which readiness — four required signals — can only answer for
  /// one of them: with a strap first for beat timing and the band first for
  /// continuous heart rate, the caption named the strap and said it was
  /// feeding readiness, and the Prefer button vanished for the band because
  /// it "already won" a signal it won one of four times.
  Map<InputSignal, String?> get _winners => model.last?.winners ?? const {};

  /// The device winning all of them, or null when they disagree.
  String? get _preferredId => unanimousWinner(_winners);

  /// Whether the winners disagree — the case the caption must not flatten.
  /// `_preferredId` is null here AND when nothing has resolved, so the two
  /// are only separable with this.
  bool get _split => _winners.isNotEmpty && _preferredId == null;

  /// How many range buttons this install has data behind.
  ///
  /// Nothing prunes the derived series, so the honest horizon is the life of
  /// the install — but offering "Year" to someone with three weeks is offering
  /// a button that can only ever show three weeks under a label that says a
  /// year. A range appears once there are enough days to fill it; the shortest
  /// one always appears, because it is where a new user starts.
  int _offered(MetricData d) {
    var n = 1;
    for (var i = 1; i < _windows.length; i++) {
      if (d.daysAvailable >= _windows[i]) n = i + 1;
    }
    return n;
  }

  /// The reason the next range up is not there yet, in its own words.
  String? _lockedNote(BuildContext c, MetricData d) {
    final n = _offered(d);
    if (n >= _windows.length) return null;
    final l = AppLocalizations.of(c);
    final label = _labelsOf(c)[n];
    return l?.metricDetailLockedNote(label, _windows[n], d.daysAvailable) ??
        '$label needs ${_windows[n]} days of history. '
            'You have ${d.daysAvailable}.';
  }

  Widget _ranges(BuildContext c, MetricData d, Color color) {
    final p = P.of(c);
    final n = _offered(d);
    final note = _lockedNote(c, d);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SubTabs(_labelsOf(c).sublist(0, n), _range.clamp(0, n - 1),
          (i) => setState(() => (_range = i, _pick.value = null, _device = null)),
          color: color),
      if (note != null) ...[
        const SizedBox(height: S.x2),
        Text(note, style: F.over.copyWith(color: p.ink3)),
      ],
    ]);
  }

  /// The AppState this screen told "a live-HR view is on screen", captured
  /// here so `dispose` can release it without touching `context`. Only the
  /// LIVE resting-HR screen (data == null) reads AppState at all — fixtures
  /// and goldens render with no Provider above them.
  AppState? _liveHrOwner;

  @override
  void initState() {
    super.initState();
    _updateLiveView();
  }

  @override
  void didUpdateWidget(MetricDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.metricKey != widget.metricKey) {
      _range = 0;
      _pick.value = null;
      _device = null;
    }
    _updateLiveView();
  }

  void _updateLiveView() {
    if (widget.data == null && widget.metricKey == 'resting_hr') {
      _liveHrOwner ??= context.read<AppState>()..retainLiveHrView();
    } else {
      _liveHrOwner?.releaseLiveHrView();
      _liveHrOwner = null;
    }
  }

  @override
  void dispose() {
    _liveHrOwner?.releaseLiveHrView();
    _pick.dispose();
    super.dispose();
  }

  @override
  Future<_MetricReading> read(LocalRepository repo) async {
    final spec = specOf(widget.metricKey);
    final app = context.read<AppState>();
    final candidates = signalCandidates(context, app, requires: spec.requires);
    final d = await MetricData.load(repo, widget.metricKey, candidates: candidates);
    var winners = const <InputSignal, String?>{};
    if (mounted && d.sources.length >= 2 && spec.requires.isNotEmpty) {
      final sources = liveSources(app);
      final stored = await LocalDb.signalPriorities();
      winners = await signalWinners(
        sources,
        requires: spec.requires,
        stored: stored,
        fallback: d.sources.firstWhereOrNull((o) => o.selectable)?.deviceId,
      );
    }
    return (data: d, winners: winners);
  }

  Future<void> _load() => load(LoadCause.background);

  // Today's slot holds a placeholder, so the window chips, the chart card and
  // the range card mount. The window count is the last value's, never a
  // reading.
  @override
  _MetricReading shape(_MetricReading? last) => (
    data: MetricData(
      series: [(t: DateTime.now().millisecondsSinceEpoch ~/ 1000, v: 0)],
      daysAvailable: last?.data.daysAvailable ?? 0,
    ),
    winners: const {},
  );

  /// Today's count against the goal, from the accepted reading and never
  /// [shape]: the ring holds it through a refresh.
  RingReading _goalRing(MetricData? d, Color color) {
    final steps = d == null ? null : denseDays(d.series, 1).lastOrNull;
    return RingReading(
      color: color,
      frac: steps == null || d!.stepGoal <= 0 ? null : steps / d.stepGoal,
    );
  }

  @override
  Widget detail(BuildContext c, _MetricReading? value) {
    final l = AppLocalizations.of(c);
    final spec = specOf(widget.metricKey);
    return detailScaffold(c, uiText(context, spec.title), [
      // Resting heart rate is the NIGHT's number; this is what the chest is
      // doing this second. Two different quantities, so the live one gets its
      // own card above the trend rather than a second figure on the same card,
      // where it would read as a correction to the headline.
      // `data == null` is the LIVE path: every fixture and golden injects its
      // own MetricData, and those render with no Provider above them by design.
      // The live card reads AppState, so it belongs only on the real one.
      if (widget.metricKey == 'resting_hr' && widget.data == null) ...[
        const SizedBox(height: S.x2),
        const LiveHrCard(),
        const SizedBox(height: S.x5),
      ],
      if (spec.suppress != null) ...[
        const SizedBox(height: S.x2),
        StatusCard(
          l?.metricDetailNotShownTitle ?? 'Not shown as a trend',
          uiText(context, spec.suppress!),
          icon: spec.icon,
        ),
        const SizedBox(height: S.x5),
        investigateRow(c, () => go(c, Investigate(widget.metricKey))),
      ] else if (Shown.failed(c, model.key)) ...[
        // Outranks a cached series on purpose: those numbers are from the last
        // read that WORKED, and a failed refresh must not present them as the
        // current answer. The only way forward is the retry.
        const SizedBox(height: S.x2),
        StatusCard(
          l?.wellnessLoadFailedTitle ?? 'This could not be read',
          l?.homeLoadFailedBody ??
              'Nothing was deleted.',
          fix: l?.homeTryAgain ?? 'Try again',
          icon: LucideIcons.databaseZap,
          onFix: () => load(LoadCause.retry),
        ),
      ] else ...[
        // The range tabs stand outside the pending region: a retry or a locale
        // refresh masks the region, and the tabs would be disabled with it.
        // They use the last accepted read's history until the new one lands.
        if (model.last case final last?) ...[
          _ranges(c, last.data, spec.color),
          const SizedBox(height: S.x5),
        ],
        detailBody(c, (r) {
        final d = r.data;
        final all = d.settled;
        final win = _windows[_range.clamp(0, _offered(d) - 1)];
        // Dense: one slot per calendar day in the window, `null` where no day
        // derived. The painter breaks the line at a null rather than joining
        // over it, and the axis labels can be dated because the slots ARE the
        // dates.
        // Today alone still shows an unfinished night, marked as one.
        final series = denseDays(win == 1 ? d.series : all, win,
            asOf: _asOf = DateTime.now());
        final vals = [for (final v in series) ?v];
        // Last night WAS measured and refused. "Not produced a value yet"
        // promises a number that is not coming; say why it is blank instead.
        final refusedToday = win == 1 &&
            d.hrvRefusal == 'noisy_beats' &&
            d.hrvRefusalDay == todayLabel();
        return [
        if (vals.isEmpty && refusedToday) ...[
          StatusCard(
            l?.metricDetailHrvRefusedTitle ?? 'No HRV for last night',
            // Words, not the card's `fix`: that is drawn as a link, and there is
            // nothing to open.
            '${l?.metricDetailHrvRefusedBody ?? "Your band's beat readings were too uneven to tell your breathing apart from measurement noise, so we left it blank rather than guess."} '
            '${l?.metricDetailHrvRefusedFix ?? "Wearing the band a little snugger, or a finger's width higher up your arm, usually helps."}',
            icon: spec.icon,
          ),
        ] else if (vals.isEmpty) ...[
          StatusCard(
            win == 1
                ? (l?.metricDetailNothingRecordedToday ??
                    'Nothing recorded today')
                : (l?.metricDetailNoHistoryYet(
                        nounInSentence(l, uiText(context, spec.title)),
                      ) ??
                      'No history for ${nounInSentence(l, uiText(context, spec.title))} yet'),
            // The title and the fix line carry it. The one thing left to say
            // is that other days are one tab away, when there are tabs.
            win == 1 && all.isNotEmpty && _offered(d) > 1
                ? (l?.metricDetailNoValueYetWiderRanges ??
                    'Earlier days are under the other ranges above.')
                : '',
            // Today opens first now, so this card is what someone with months
            // of history sees on a morning before the derive lands. Telling
            // them to wear the band is a promise that cannot change anything —
            // they already did, and the days are one tab away.
            fix: all.isEmpty
                ? (kDaytimeMetricKeys.contains(widget.metricKey)
                    ? (l?.dayStrainWearBandFix ??
                        'Wear your device through the day')
                    // This chart is beat-derived HRV. Only a device that
                    // records beats overnight fills it; many wearables report
                    // their own HRV (on their device page) instead, and a
                    // chest strap records only during workouts.
                    : widget.metricKey == 'hrv' && !_bandPaired(context)
                        ? (l?.metricDetailOwnHrvOnDevicePage ??
                            'If your device reports its own HRV, it is on its device page.')
                        : (l?.metricDetailWearBandFix ??
                            'Wear your device overnight to start the series'))
                : '',
            icon: spec.icon,
          ),
        if (win > 1) ..._refusedLatest(P.of(c), l, d),
        // An absent count can still have a saved goal. An unread profile
        // cannot: never offer the editor with a made-up default.
        if (widget.metricKey == 'steps' && win == 1) ...[
          const SizedBox(height: S.x5),
          OwnLoading(child: _StepGoalGauge(
              section: model.key,
              ring: _goalRing(value?.data, spec.color),
              steps: null, goal: d.stepGoal, color: spec.color, onSaved: _load)),
        ],
        const SizedBox(height: S.x5),
        investigateRow(c, () => go(c, Investigate(widget.metricKey))),
      ] else ...[
        _hero(c, spec, all, series, vals, win, d.wear, d.algoBreaks, d),
        // Today's count against the goal set on this screen's own edit
        // affordance — a trend average has no goal to be measured against, so
        // this stays win == 1 only, same gate as the Breakdown link below.
        if (widget.metricKey == 'steps' && win == 1) ...[
          const SizedBox(height: S.x5),
          OwnLoading(child: _StepGoalGauge(
              section: model.key,
              ring: _goalRing(value?.data, spec.color),
              steps: vals.last,
              goal: d.stepGoal,
              color: spec.color,
              onSaved: _load)),
        ],
        // On Today the window holds one value, and its lowest, typical and
        // highest would all be that same number. The normal range is a
        // property of your history, not of the window — so on Today it reads
        // the whole series.
        if (all.isNotEmpty)
          Section(
              l?.metricDetailNormalRangeSection ?? 'Your normal range',
              _range3(c, spec, win == 1 ? valuesOf(all) : vals,
                  d.nightState == null ? d.percentile : null, all.last.t)),
        if (d.movers.isNotEmpty)
          Section(l?.metricDetailWhatMovesItSection ?? 'What moves it',
              _movers(c, d.movers)),
        const SizedBox(height: S.x5),
        // Steps are the one metric assembled from SPANS of the day, each
        // counted by a different sensor. That breakdown is a day's worth of
        // detail and it belongs behind a tap, not on the tile and not as a
        // fourth card here.
        // HRV's own substrate (the Poincaré cloud, the night's curve,
        // deceleration capacity) is research detail, so this is the same door
        // to the Advanced screen that Health has, not a fourth card here.
        if (widget.metricKey == 'hrv') ...[
          detailLinkRow(
              c,
              LucideIcons.heartPulse,
              l?.healthAdvancedLinkTitle ?? 'Advanced charts',
              l?.healthAdvancedLinkSub ??
                  'Beat-to-beat detail and sleep timing, for the curious',
              () => go(c, const AdvancedScreen())),
          const SizedBox(height: S.x3),
        ],
        // TODAY ONLY, and it is called Breakdown.
        //
        // It describes how TODAY's number was put together, and it rendered
        // under the 7- and 30-day charts too, where it explained a day the
        // picture was not showing. On a wider range the way into one day is
        // the chart itself — touch a point and it opens that day.
        //
        // "Where today's came from" was the old name: accurate about the
        // content, and it read as a phrase rather than a place. A doorway
        // wants the plainest noun that is still true.
        if (widget.metricKey == 'steps' && win == 1) ...[
          detailLinkRow(
              c,
              LucideIcons.footprints,
              l?.metricDetailBreakdownLinkTitle ?? 'Breakdown',
              l?.metricDetailBreakdownLinkSub ??
                  'Each stretch of today, and what counted it',
              () => go(c, const DayStepsDetail())),
          const SizedBox(height: S.x3),
        ],
        investigateRow(c, () => go(c, Investigate(widget.metricKey))),
      ],
      ];
      }),
      ],
    ]);
  }

  // ── value → context → trend ──
  //
  // THE HEADLINE IS THE WINDOW'S NUMBER, not the latest reading.
  //
  // It used to be `vals.last`, which is the same figure in every range — so
  // switching 7 days to 30 days changed the chart and left the big number
  // sitting there, and on an additive metric it was worse than confusing:
  // today's 43 steps under a "30 days" tab reads as a month's total.
  //
  // The day count beside it is not decoration. It is what explains the case
  // that looks broken: with one day of history, seven days and thirty days
  // really do average to the same number, and "1 of 30 days" says so where
  // a bare figure looked like a bug.
  /// The label of one winning device, or the placeholder while nothing has
  /// resolved yet.
  String _labelOf(AppLocalizations? l, MetricData d, String? id) =>
      d.sources.firstWhereOrNull((o) => o.deviceId == id)?.label ??
      l?.metricDetailDefaultSource ??
      'the default source';

  /// What is feeding this metric, in as many lines as the truth needs: ONE
  /// naming the metric when every required signal resolves to the same
  /// device, one PER SIGNAL when they do not.
  ///
  /// The split case gets the signals' own names rather than a joined device
  /// list, because "Using Polar H10 and WHOOP for readiness" says the two are
  /// interchangeable here, and which device serves which input is the whole
  /// content of the setting. Rearranging them stays where it belongs, in the
  /// priority editor — this only has to stop asserting an agreement.
  List<String> _usingLines(
      BuildContext c, AppLocalizations? l, MetricSpec spec, MetricData d) {
    String line(String device, String subject) =>
        l?.metricDetailUsingForX(device, subject) ??
        'Using $device for $subject.';
    if (!_split) {
      return [
        line(
          _labelOf(l, d, _preferredId),
          nounInSentence(l, uiText(context, spec.title)),
        ),
      ];
    }
    return [
      for (final e in _winners.entries)
        line(_labelOf(l, d, e.value),
            nounInSentence(l, signalDisplayName(c, e.key))),
    ];
  }

  /// Non-null exactly when the pill row has a SELECTED, SELECTABLE device
  /// that is not already winning EVERY required signal — the condition under
  /// which the "Prefer this device" button does something.
  ///
  /// Split winners make `_preferredId` null, so the button is offered for any
  /// selectable device there, including one that already wins some of the
  /// signals: the tap that makes it win the rest is exactly the work left.
  DeviceOption? _preferCandidate(MetricData d) => d.sources.firstWhereOrNull(
      (o) => o.deviceId == _device && o.selectable && o.deviceId != _preferredId);

  /// Which slots to dim for the selected device, or null when there is
  /// nothing to dim.
  ///
  /// Selecting a device keeps the MERGED line and dims the days that device
  /// was not part of. The honest statement is "these are the days your ring
  /// was involved", not "this is your ring's 90-day RHR" (final-plan §6.4) —
  /// and the caption says which.
  ///
  /// A DAY WITH NO COVERAGE ENTRY IS UNKNOWN, NOT ABSENT, and is left bright.
  /// `coverage_devices` is NULL on every day derived before schema 50 and is
  /// never retro-filled, so dimming on a missing entry turned "we do not know"
  /// into "this device was not there" — over a whole window, on an install
  /// whose history predates the column. Null when nothing is dimmed: a
  /// fully-bright chart under "these are the days X was involved" is the same
  /// claim by other means, so the caption is gated on this too.
  List<bool>? _dimMask(MetricData d, int slots) {
    if (_device == null || slots <= 0) return null;
    final mask = <bool>[];
    var any = false;
    for (var i = 0; i < slots; i++) {
      final ids = d.coverage[_dayOfSlot(i, slots)] ?? const [];
      final out = ids.isNotEmpty && !ids.contains(_device);
      if (out) any = true;
      mask.add(out);
    }
    return any ? mask : null;
  }

  /// ONE string for the button's face and its announcement. The semantic label
  /// used to be a hardcoded English sentence over a face that went through
  /// `AppLocalizations` — so VoiceOver on a German install read the button out
  /// in English. Nothing is gained by the two differing.
  String _preferLabel(AppLocalizations? l, DeviceOption o) =>
      l?.metricDetailPreferX(o.label) ?? 'Prefer ${o.label}';

  /// Prefer acts on a completed read: while a re-read runs, the reading on
  /// screen may not be the one a write would be checked against. The button
  /// and the action share this test.
  SectionValue<_MetricReading>? get _preferable =>
      switch (model.section(model.key)) {
        final SectionValue<_MetricReading> v => v,
        _ => null,
      };

  Future<void> _prefer(DeviceOption o) async {
    final current = _preferable;
    if (!mounted || current == null) return;
    final spec = specOf(widget.metricKey);
    // PER SIGNAL, never per metric. "Priority for readiness" has no meaning —
    // readiness has four inputs (final-plan §4.5). A per-metric control is
    // therefore a mapping DOWN to that metric's signals, written for each of
    // them, and it is the only per-metric form allowed.
    //
    // And the ORDER is per signal too, built from the devices that declare
    // THAT signal — not from this metric's pills. `d.sources` is candidacy for
    // the whole of `spec.requires`, so a chest strap that emits RR and no
    // accelerometer is `selectable: false` on readiness; writing readiness'
    // three signals from one selectable-filtered list deleted that strap's
    // `rrIntervals` row, and `signal_priority`'s rows ARE the resolver's
    // candidate list, so it also vanished from HRV — a metric this screen was
    // never showing. `declaringDeviceIds` is the same list the priority editor
    // ranks, so the two writers can never disagree.
    final sources = liveSources(context.read<AppState>());
    for (final sig in spec.requires) {
      final declaring = declaringDeviceIds(sources, sig);
      try {
        // A selectable option declares every required signal, so it is in
        // `declaring` — unless the device was unpaired between load and tap.
        // Then this is a failed write, not a licence to insert an id no
        // adapter backs: a phantom row is a candidate the resolver would hand
        // a window to.
        if (!declaring.contains(o.deviceId)) throw StateError('gone');
        await LocalDb.setSignalPriority(sig, [
          o.deviceId,
          for (final id in declaring) if (id != o.deviceId) id,
        ]);
      } catch (_) {
        // Readiness writes four signals, so a throw on the second leaves two
        // written and two not. Say so and RE-READ rather than stamp
        // `_winners` optimistically — the caption then names whatever
        // actually persisted, which is the only thing anyone can act on, and
        // a half-written set of signals IS the split state the caption now
        // has words for.
        // `SignalPriorityScreen` handles its own write the same way.
        if (!mounted) return;
        await showReasonSheet(
          context,
          AppLocalizations.of(context)?.devicesRequestNotSaved ??
              'That request could not be saved. Please try again.',
        );
        await _load();
        return;
      }
    }
    // Bounded re-derive: `invalidateForPriorityChange` is M5's; M6 only calls
    // it if present. It has not landed on this branch yet (verified via
    // grep), so the write above stands on its own and the numbers move on the
    // next natural derive rather than immediately — stated here rather than
    // left for the reader to wonder.
    // Every signal in `spec.requires` was just written to this device, so the
    // whole set agrees — the loop above returned early if any write did not
    // land.
    if (mounted) {
      if (identical(model.section(model.key), current)) {
        model.accept(current.about, LoadCause.filter, (
          data: current.data.data,
          winners: {for (final sig in spec.requires) sig: o.deviceId},
        ));
      } else {
        await _load();
      }
    }
  }

  /// The newest night was measured and refused, so the newest reading shown is
  /// older than it looks. Says why, with the one thing the wearer can do.
  List<Widget> _refusedLatest(P p, AppLocalizations? l, MetricData d) => [
        if (d.hrvRefusal == 'noisy_beats') ...[
          const SizedBox(height: S.x2),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '${l?.metricDetailHrvRefusedLatest ?? "No HRV for your latest night: your band's beat readings were too uneven to measure it."} '
              '${l?.metricDetailHrvRefusedFix ?? "Wearing the band a little snugger, or a finger's width higher up your arm, usually helps."}',
              style: F.cap.copyWith(color: p.ink3),
            ),
          ),
        ],
      ];

  Widget _hero(BuildContext c, MetricSpec spec, List<ChartPoint> all,
      List<double?> series, List<double> vals, int win,
      List<ChartPoint> wear, List<int> algoBreaks, MetricData d) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final mean = vals.reduce((a, b) => a + b) / vals.length;
    final latest = vals.last;
    // WHICH DAY the newest reading is from. `metric_series` gets a row only on
    // a day that derives, so after a sync gap the newest stored point is days
    // old — and this line is the answer to "is there a today?".
    final asOf = all.isEmpty ? '' : axisDay(all.last.t);
    // Your usual range: the band behind the chart and the verdict on the
    // newest reading. Null under two weeks of history.
    final stored = valuesOf(all);
    final band = usualRangeFor(widget.metricKey, stored, d.baselines);
    final dim = _dimMask(d, series.length);
    final ub = unitBeside(spec.unit);
    final u = ub.isEmpty ? '' : ' ${uiText(context, ub)}';
    final diff = band == null ? 0.0 : latest - band.usual;

    return Surface(
      child: Column(children: [
        Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Figure(_fmt(spec, mean),
                      key: ValueKey((_range, _device)),
                      style: F.n48.copyWith(color: p.ink)),
                ),
              ),
              const SizedBox(width: S.x2),
              // NOT `spec.unit`. `metricValue('min', 443)` is already "7h 23m",
              // so every min-unit metric — Time asleep, Deep, REM, Wear time —
              // rendered its headline as "7h 23m min".
              Flexible(
                child: Text(
                  uiText(context, unitBeside(spec.unit)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: F.body.copyWith(color: p.ink3),
                ),
              ),
            ],
          ),
          const SizedBox(height: S.x1),
        Align(
          alignment: Alignment.centerLeft,
          child: Text(
            win == 1
                ? [
                    l?.metricDetailToday ?? 'Today',
                    if (d.nightState != null)
                      nightStateWord(d.nightState, l,
                          noScores: VitalsOnlyMode.instance.on),
                  ].join(' · ')
                : (l?.metricDetailDailyAverage(vals.length, win) ??
                    'Daily average · ${vals.length} of $win days'),
            style: F.cap.copyWith(color: p.ink3),
          ),
        ),
        // On a multi-day window the average is the headline, so the newest
        // reading needs its own line. On Today they are the same number, and
        // printing it twice would read as two different facts.
        if (win > 1 && asOf.isNotEmpty) ...[
          const SizedBox(height: S.x2),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
                (l?.metricDetailLatestReading(
                            _fmt(spec, latest), unitBeside(spec.unit), asOf) ??
                        'Latest ${_fmt(spec, latest)} ${unitBeside(spec.unit)} · $asOf')
                    .replaceAll('  ', ' '),
                style: F.cap.copyWith(color: p.ink3)),
          ),
        ],
        if (win > 1) ..._refusedLatest(p, l, d),
        // No verdict on a number that can still move.
        if (band != null && (win > 1 || d.nightState == null)) ...[
          const SizedBox(height: S.x2),
          Align(
            alignment: Alignment.centerLeft,
            child: ReadingVerdict(
              side: band.side(latest),
              detail: vsUsualText(
                l,
                '${signed(diff, _fmt(spec, diff.abs()))}$u',
                '${_fmt(spec, band.usual)}$u',
              ),
              higherBetter: betterDirection(widget.metricKey,
                  higherBetter: spec.higherBetter),
            ),
          ),
        ],
        if (d.sources.length >= 2) ...[
          const SizedBox(height: S.x4),
          DeviceFilter(
            options: d.sources,
            selected: _device,
            onSelect: (id) => setState(() => _device = id),
            color: spec.color,
          ),
          const SizedBox(height: S.x2),
          // Stacked: beside the lines, a long device name squeezed them to a
          // few letters each.
          for (final s in _usingLines(c, l, spec, d))
            Text(s, style: F.over.copyWith(color: p.ink3)),
          // Only offered for a SELECTED, SELECTABLE device that is not
          // already winning. A button whose effect is already true is a
          // button that teaches the control does nothing.
          if (_preferCandidate(d) case final o?)
            Pressable(
              onTap: _preferable == null ? null : () => _prefer(o),
              semanticLabel: _preferLabel(l, o),
              child: Text(
                _preferLabel(l, o),
                style: F.cap.copyWith(
                    color: p.on(spec.color), fontWeight: FontWeight.w600),
              ),
            ),
          if (_preferCandidate(d) != null) ...[
            const SizedBox(height: S.x1),
            Text(
              l?.metricDetailHistoryKeepsSource ??
                  'Days already finished keep the source they were calculated '
                      'with.',
              style: F.over.copyWith(color: p.ink3),
            ),
          ],
        ],
        // No chart on Today. These series carry one value per day, so a
        // one-day window is a single point — and a single point drawn on an
        // axis is a shape pretending to be a trend. "Your normal range" below
        // is the context that actually helps here.
        if (win > 1) const SizedBox(height: S.x5),
        if (win > 1)
        Builder(builder: (c) {
          // One axis, shared by the labels and the curve. `min` unit metrics
          // print `7h 30m` on the gridlines rather than `450`.
          final String Function(double) fmt = spec.unit == 'min'
              ? axisHm
              : (spec.unit == 'steps' || spec.unit == 'kcal'
                  ? (v) => thousands(v)
                  : spec.decimals == 2
                      ? axisFixed2
                      : (vals.every((v) => v.abs() >= 10) ? axisInt : axisFixed));
          // With a usual range the axis is scaled to the band, so a calm
          // month sits calmly inside it instead of filling the card.
          final axis = band?.axis(vals,
                  format: fmt, floor: spec.unit == '%' ? 0 : null) ??
              AxisSpec.of(vals,
                  ticks: 3, format: fmt, floor: spec.unit == '%' ? 0 : null);
          // WHERE A RELEASE SITS ON THE LINE.
          //
          // A break's stamp is the first day computed the NEW way, so the
          // boundary is between two slots, not on one — half a slot left of it.
          // A break at slot 0 is dropped: there is nothing before it in this
          // window to be incomparable with.
          final marks = <double>[
            if (series.length > 1)
              for (final t in algoBreaks)
                if (daysBehind(t) case final b?
                    when b >= 0 && b < series.length && series.length - 1 - b > 0)
                  (series.length - 1 - b - .5) / (series.length - 1),
          ];
                return ChartFrame(
                  section: model.key,
                  title: uiText(context, spec.title),
                  unit: spec.unit.isEmpty ? 'score' : spec.unit,
                  height: 150,
                  yAxis: axis,
                  band: band,
                  bandColor: p.wash(spec.color),
                  xMarks: marks,
                  // The mark's only screen-reader form, and the only thing that can
                  // say what it is. Deliberately flat: a version change is
                  // provenance, not an event that happened to the user.
            footnote: marks.isEmpty
                ? (band != null
                    ? null
                    : stored.length - 1 < kUsualMinDays
                        ? usualNeedsDaysText(l, stored.length)
                        : (l?.healthNoBaseline ?? 'no usual range yet'))
                : (l?.metricDetailAlgoBreakFootnote(marks.length) ??
                    (marks.length == 1
                        ? 'The dotted line is a change in how these days were '
                            'computed. Readings either side of it came from '
                            'different versions.'
                        : 'The dotted lines are changes in how these days were '
                            'computed. Readings either side of one came from '
                            'different versions.')),
            // The window IS the span now: `series` has one slot per calendar
            // day whether or not that day derived, so both edges are dates
            // rather than array positions. It used to read the length of a
            // compacted list, which meant a chart spanning two months labelled
            // its left edge "30 days ago".
            // Slot 0 is `length - 1` days behind today, not `length` — the
            // last slot IS today. A 30-slot window spans 29 days of distance.
            xLabels: [
              l?.metricDetailDaysAgoLabel(series.length - 1) ??
                  '${series.length - 1} day${series.length == 2 ? '' : 's'} ago',
              l?.metricDetailToday ?? 'Today',
            ],
            // The dots are already beside the big number two rows up; twice on
            // one card reads as two different claims.
            series: series,
            // TOUCHING A POINT OPENS THAT DAY.
            //
            // This chart will draw the night somebody's sleep collapsed and
            // there was no way into it: every single-day screen resolved the
            // newest day and stopped. A slot with a value came out of
            // `metric_series`, which gets a row only on a day that DERIVED, so
            // a non-null slot is by construction a day this install can open —
            // no membership check, and a null slot offers no door.
            child: ValueListenableBuilder<int?>(
valueListenable: _pick,
builder: (c, _, _) => Scrubber(
              // Slot i sits at i/(len-1) — exactly where `minMaxRuns` plots it,
              // so the readout names the day under the finger rather than the
              // bucket the finger is in.
              value: _pick.value == null
                  ? null
                  : _slotAt01(_pick.value!, series.length),
                    step: 1 / (series.length - 1),
                    label: uiText(context, spec.title),
              describe: (v) =>
                  _slotSays(c, spec, series, _slotAt(v, series.length), d),
              onChanged: (v) {
                _pick.value = _slotAt(v, series.length);
                // Past midnight: rebuild the window, so axis and panel agree.
                if (dayLabelOf(DateTime.now()) != dayLabelOf(_asOf)) {
                  setState(() {});
                }
              },
              // Fill only when the axis genuinely starts at zero. Shaded to
              // a baseline of 52 bpm, a 52→60 week reads as a mountain — the
              // truncated-axis form with the truncation hidden.
              child: dim == null
                  ? CustomPaint(
                      size: Size.infinite,
                      painter: LineChart(series, p.on(spec.color),
                          fill: axis?.min == 0,
                          dots: series.length <= 40,
                          t: animate(c, 1),
                          dotInk: p.card,
                          axis: axis,
                          selectedX: _pick.value == null
                              ? null
                              : _slotAt01(_pick.value!, series.length)),
                    )
                  // No painter signature changes: the merged series drawn
                  // dim UNDER the same series masked to the contributing
                  // days, drawn on top — the painter's own null-break
                  // behaviour is what makes the mask legible.
                  : Stack(children: [
                      CustomPaint(
                        size: Size.infinite,
                        painter: LineChart(series, p.ink3,
                            fill: axis?.min == 0,
                            dots: series.length <= 40,
                            t: animate(c, 1),
                            dotInk: p.card,
                            axis: axis),
                      ),
                      CustomPaint(
                        size: Size.infinite,
                        painter: LineChart(
                            [
                              for (var i = 0; i < series.length; i++)
                                dim[i] ? null : series[i],
                            ],
                            p.on(spec.color),
                            fill: axis?.min == 0,
                            dots: series.length <= 40,
                            t: animate(c, 1),
                            dotInk: p.card,
                            axis: axis,
                            selectedX: _pick.value == null
                                ? null
                                : _slotAt01(_pick.value!, series.length)),
                      ),
                    ]),
                  ),
),
                );
              },
            ),
          // Which device is selected, one line, only when it dims the chart —
          // see `_dimMask` for why a bright chart may not carry this sentence.
        if (win > 1 && _device != null && dim != null)
          Padding(
            padding: const EdgeInsets.only(top: S.x2),
            child: Text(
              l?.metricDetailDimmedCaption(
                      d.sources
                              .firstWhereOrNull((o) => o.deviceId == _device)
                              ?.label ??
                          '',
                    ) ??
                  'These are the days '
                      '${d.sources.firstWhereOrNull((o) => o.deviceId == _device)?.label ?? ''} '
                      'was involved. The line is your merged reading.',
              style: F.over.copyWith(color: p.ink3),
            ),
          ),
        if (win > 1)
          ValueListenableBuilder<int?>(
            valueListenable: _pick,
            builder: (c, _, _) => _panel(c, spec, series, d),
          ),
        // L4 — the coverage denominator, under the curve it belongs to.
        //
        // Deliberately unflattering, and gated to the ranges where it changes
        // the reading: a 7-day chart is one week you either wore or did not,
        // while a 6-month line drawn over four worn nights a month is an
        // attendance chart with a physiology label on it. It cannot make a
        // sparse month comparable — only refuse to pretend.
        //
        // A day with no `worn_min` row draws NOTHING, not a zero: wear older
        // than the `rawRetentionDays` substrate window is knowable only through
        // this derived key, and nothing here reconstructs it. Same card, not a
        // new one; the denominator is part of reading the chart, not a second
        // claim.
        if (win >= 30 && spec.chartKey != 'wear' && wear.isNotEmpty)
          Builder(builder: (c) {
            final hrs = [
              for (final v in denseDays(wear, win, asOf: _asOf)) v == null ? null : v / 60,
            ];
            final have = [for (final v in hrs) ?v];
            if (have.isEmpty) return const SizedBox.shrink();
            final axis =
                AxisSpec.of(have, ticks: 2, floor: 0, ceil: 24, format: axisInt);
            return Padding(
              padding: const EdgeInsets.only(top: S.x4),
              child: ChartFrame(
                title: l?.metricDetailWornChartTitle ?? 'Worn',
                unit: l?.metricDetailHoursADayUnit ?? 'h a day',
                height: 56,
                yAxis: axis,
                series: hrs,
                footnote: l?.metricDetailWearFootnote(have.length, win) ??
                    '${have.length} of these $win days have a wear '
                        'record. The rest are gaps in both charts — the line above '
                        'is not carried across one.',
                child: CustomPaint(
                  size: Size.infinite,
                  painter: Bars(hrs, p.ink3, axis: axis),
                ),
              ),
            );
          }),
      ]),
    );
  }

  // ── a point on the chart is a day you can open ──────────────────────────

  /// A 0…1 position along the plot as a slot index into the dense window, and
  /// back. Point i is drawn at `i / (len - 1)` — see `minMaxRuns` — so that is
  /// what both directions use.
  int _slotAt(double v, int len) =>
      len < 2 ? 0 : (v * (len - 1)).round().clamp(0, len - 1);

  double _slotAt01(int i, int len) => len < 2 ? 0 : i / (len - 1);

  /// The calendar day a dense slot stands for. Slot `len - 1` is today and
  /// slot 0 is `len - 1` days behind it — the same arithmetic [denseDays] fills
  /// with, walked through [DateTime]'s own calendar so the two days a year that
  /// are 23 or 25 hours long land on the right date.
  String _dayOfSlot(int i, int len) {
    final n = _asOf;
    return dayLabelOf(DateTime(n.year, n.month, n.day - (len - 1 - i)));
  }

  /// What the slider reads out. The value, the fact that the day is a hole,
  /// and — only when two devices contributed to this window — which of them
  /// was behind it (final-plan §6.2, at day granularity per §6.0).
  String _slotSays(
    BuildContext c,
    MetricSpec spec,
    List<double?> series,
    int i,
    MetricData d,
  ) {
    final l = AppLocalizations.of(c);
    final day = _dayOfSlot(i, series.length);
    final pretty = prettyDay(day, l);
    final v = series[i];

    // THE GATE. `_labelSources` is false on every single-device install, and
    // when it is false the two `return`s below are the two strings this
    // function returned before this change, character for character.
    final attribute = _labelSources(d);

    if (v != null) {
      final base = (l?.metricDetailSlotWithValue(
                  pretty, _fmt(spec, v), unitBeside(spec.unit)) ??
              '$pretty, ${_fmt(spec, v)} ${unitBeside(spec.unit)}')
          .trimRight();
      if (!attribute) return base;
      final who = _contributors(_labelsFor(day, d.coverage, d.sources));
      // A day inside a two-device window that nevertheless has one
      // contributor names that one; a day with NO attribution names none.
      // Never a single name on a day two devices fed (final-plan §4.4).
      return who.isEmpty ? base : '$base · $who';
    }

    // NO VALUE. Two different facts, and only the second is the user's doing.
    if (attribute) {
      final rec = _labelsFor(day, d.recording, d.sources);
      if (rec.isNotEmpty) {
        return l?.metricDetailSlotNoValueRecording(
                pretty, _wereRecording(l, rec)) ??
            '$pretty, no value · ${_wereRecording(l, rec)}';
      }
      // Empty is two different things (see `_labelsFor`): nothing recorded, or
      // something did and this install can no longer name it. Only the first
      // may be stated.
      if ((d.recording[day] ?? const []).isEmpty) {
        return l?.metricDetailSlotNothingRecording(pretty) ??
            '$pretty, nothing was recording';
      }
    }
    return l?.metricDetailSlotNoRecord(pretty) ?? '$pretty, no record';
  }

  /// The panel under the chart: the newest reading at rest, the touched day
  /// while a finger is on the chart, and the door into that day.
  ///
  /// A day with a value is a day that derived, so the door always leads
  /// somewhere. A day with no value reads a dash and offers nothing — an action
  /// button is a promise, and there is no screen behind an empty day.
  Widget _panel(
    BuildContext c,
    MetricSpec spec,
    List<double?> series,
    MetricData d,
  ) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final len = series.length;
    var latest = len - 1;
    while (latest > 0 && series[latest] == null) {
      latest--;
    }
    final i = (_pick.value ?? latest).clamp(0, len - 1);
    final day = _dayOfSlot(i, len);
    final v = series[i];
    final ub = unitBeside(spec.unit);
    final u = ub.isEmpty ? '' : ' ${uiText(c, ub)}';
    // The last 7 days up to today, whatever day is shown: the figure the shown
    // day is set against. Only recorded days count; none recorded is a dash.
    final week = [for (var k = math.max(0, len - 7); k < len; k++) ?series[k]];
    final avg =
        week.isEmpty ? null : week.reduce((a, b) => a + b) / week.length;
    String? versus;
    if (v != null && avg != null) {
      final diff = v - avg;
      versus = '${signed(diff, _fmt(spec, diff.abs()))}$u';
    }
    // The same gate and rule as `_slotSays`: a day with no attribution names
    // none, and a single-device window reserves nothing.
    final multi = _labelSources(d);
    final who = multi ? _contributors(_labelsFor(day, d.coverage, d.sources)) : '';
    // Same labels for the whole scrub; only len, locale or the day can change them.
    final spanKey = '$len|${l?.localeName}|${dayLabelOf(_asOf)}';
    if (spanKey != _spanKey) {
      _spanKey = spanKey;
      _span = [for (var k = 0; k < len; k++) dayNavLabel(_dayOfSlot(k, len), l)];
    }
    return Padding(
      padding: const EdgeInsets.only(top: S.x3),
      child: ChartPanel(
        // Scrubbed onto a no-value day the slider names no device, so the
        // panel does not either: the screen shows what the slider says.
        note: _pick.value != null && v == null ? '' : who,
        reserveNote: multi,
        time: dayNavLabel(day, l),
        timeSpan: _span,
        scrubbed: _pick.value != null,
        color: p.on(spec.color),
        cells: [
          ChartPanelCell(uiText(c, spec.title),
              color: p.on(spec.color),
              value: v == null ? null : '${_fmt(spec, v)}$u'),
        ],
        stats: [
          ChartPanelCell(l?.chartPanelSevenDayAvg ?? '7-day avg',
              value: avg == null ? null : '${_fmt(spec, avg)}$u'),
          ChartPanelCell(l?.chartPanelVsAvg ?? 'vs avg', value: versus),
        ],
        onOpen: v == null
            ? null
            : () => go(c, _dayScreen(widget.metricKey, day)),
        openLabel: l?.metricDetailOpenDay(prettyDay(day, l)) ??
            'Open ${prettyDay(day, l)}',
      ),
    );
  }

  Widget _dayScreen(String key, String day) => metricDayScreen(key, day);

  /// [latestTs] is the stamp on the newest STORED point — the day the rank was
  /// computed for. `metric_series` gets a row only on a day that derives and
  /// the rollup is served for a week, so "Today sits at the 12th percentile"
  /// was printed unconditionally two rows under a hero saying "4 days ago".
  Widget _range3(BuildContext c, MetricSpec spec, List<double> win,
      Map<String, dynamic>? pct, int? latestTs) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final sorted = [...win]..sort();
    final lo = sorted.first, hi = sorted.last;
    final mid = medianOf(win)!;
    final rawBand = pct?['label']?.toString();
    final band = rawBand == null ? null : uiText(c, rawBand);
    final rank = (pct?['percentile_of_you'] as num?);
    final isToday = (daysBehind(latestTs) ?? 0) <= 0;
    final share = rank?.round();

    return Surface(
      child: Column(children: [
        Row(children: [
          Expanded(
              child: _stat(p, _fmt(spec, lo), l?.metricDetailLowest ?? 'Lowest')),
          Expanded(
              child:
                  _stat(p, _fmt(spec, mid), l?.metricDetailTypical ?? 'Typical')),
          Expanded(
              child: _stat(
                  p, _fmt(spec, hi), l?.metricDetailHighest ?? 'Highest')),
        ]),
        const SizedBox(height: S.x4),
        Text(
          rank == null
              ? (l?.metricDetailFromDaysCount(win.length) ??
                  'From ${win.length} of your own days.')
              : (isToday
                  ? (band == null
                      ? (l?.metricDetailRankToday(share!) ??
                          'Today is higher than $share% of your own days.')
                      : (l?.metricDetailRankTodayBand(share!, band) ??
                          'Today is higher than $share% of your own days — '
                              '$band.'))
                  : (band == null
                      ? (l?.metricDetailRankFrom(axisDay(latestTs), share!) ??
                          'Your reading from ${axisDay(latestTs)} is higher '
                              'than $share% of your own days.')
                      : (l?.metricDetailRankFromBand(
                              axisDay(latestTs), share!, band) ??
                          'Your reading from ${axisDay(latestTs)} is higher '
                              'than $share% of your own days — $band.'))),
          style: F.cap.copyWith(color: p.ink3, height: 1.5),
        ),
      ]),
    );
  }

  Widget _stat(P p, String v, String l) => Column(children: [
        // Scales down rather than breaking "12,345" between digits.
        FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(v, style: F.n24.copyWith(color: p.ink))),
        const SizedBox(height: 3),
        Text(l, style: F.over.copyWith(color: p.ink3)),
      ]);

  /// Journal ↔ metric rank correlations. These are ASSOCIATIONS in your own
  /// history, which is why the copy says "on days you logged" and never
  /// "because".
  Widget _movers(BuildContext c, List<Map<String, dynamic>> movers) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final rows = movers.take(5).toList();
    return Column(children: [
      Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x4),
        child: Column(children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) Divider(color: p.line, height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: S.x3),
              child: Row(children: [
                Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(journalTagText(c, rows[i]['tag']?.toString() ?? ''),
                            style: F.body.copyWith(color: p.ink)),
                        Text(
                            l?.metricDetailDaysWithWithout(
                                    (rows[i]['n_with'] as num? ?? 0).toInt(),
                                    (rows[i]['n_without'] as num? ?? 0).toInt()) ??
                                '${rows[i]['n_with'] ?? 0} days with · '
                                    '${rows[i]['n_without'] ?? 0} without',
                            style: F.over.copyWith(color: p.ink3)),
                      ]),
                ),
                Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        _signed(rows[i]['delta'] as num?,
                            rows[i]['unit']?.toString()),
                        style: F.body.copyWith(
                            color: p.on(rows[i]['helped'] == true
                                ? C.green
                                : C.orange),
                            fontWeight: FontWeight.w600),
                      ),
                      // The sign alone does not say good or bad, and the
                      // colour is not readable by everyone.
                      Text(
                          rows[i]['helped'] == true
                              ? l?.metricDetailMoverBetter ?? 'better'
                              : l?.metricDetailMoverWorse ?? 'worse',
                          style: F.over.copyWith(color: p.ink3)),
                    ]),
              ]),
            ),
          ],
        ]),
      ),
      const SizedBox(height: S.x3),
      Text(
          l?.metricDetailPatternsNotCauses ??
              'Patterns in your own logs, not causes.',
          style: F.over.copyWith(color: p.ink3, height: 1.5)),
    ]);
  }

  String _signed(num? v, String? unit) {
    if (v == null) return '';
    final s = v.abs() >= 10 ? v.abs().round().toString() : displayFixed(v.abs(), 1);
    return '${signed(v.toDouble(), s)}${unit == null || unit.isEmpty ? '' : ' $unit'}';
  }

  String _fmt(MetricSpec spec, double v) =>
      metricValue(spec.unit, v, decimals: spec.decimals);
}

/// Today's steps against the goal, as one small ring — the same [Ring]
/// painter Home's recovery/strain/sleep dials use, at a size that reads as a
/// detail beside the hero number rather than a fourth headline. The goal
/// itself is editable in place: tap it, type, hit the check — no dialog.
/// Same 500–100,000 bound as `LocalRepositoryImpl.setStepGoal` — this is the
/// UI writer of `step_goal`, through `AppState.updateProfile` directly rather
/// than through that method.
class _StepGoalGauge extends StatefulWidget {
  /// Null when today has not produced a steps value yet — the ring then
  /// shows only the empty track, never a fabricated 0%.
  final double? steps;
  final int goal;
  final Color color;
  final Future<void> Function() onSaved;

  /// The load section this card belongs to, and what its ring shows.
  final Object section;
  final RingReading ring;

  const _StepGoalGauge(
      {required this.section,
      required this.ring,
      required this.steps,
      required this.goal,
      required this.color,
      required this.onSaved});

  @override
  State<_StepGoalGauge> createState() => _StepGoalGaugeState();
}

class _StepGoalGaugeState extends State<_StepGoalGauge> {
  bool _editing = false;
  bool _saving = false;
  late final TextEditingController _ctrl =
      TextEditingController(text: '${widget.goal}');

  @override
  void didUpdateWidget(covariant _StepGoalGauge old) {
    super.didUpdateWidget(old);
    // The goal just saved (or changed under us some other way) — keep the
    // field in sync so reopening the editor shows the current value, not
    // the one it was first built with.
    if (!_editing && old.goal != widget.goal) {
      _ctrl.text = '${widget.goal}';
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final t = Typed.of(_ctrl.text);
    // "12k" or "12,000" is not a blank field: closing the editor here kept
    // the old goal under a screen that looked as if it had saved the new one.
    // Keep the editor open with what was typed and say it was not read.
    if (t.bad) {
      sayUnreadable(context, [uiText(context, 'Goal')]);
      return;
    }
    final typed = t.value?.round();
    if (typed == null) {
      setState(() => _editing = false);
      return;
    }
    if (typed < 500 || typed > 100000) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            uiText(
              context,
              'A step goal of 500–100,000 is a real one. Nothing was saved.',
            ),
          ),
        ),
      );
      return;
    }
    _saving = true;
    try {
      await context.read<AppState>().updateProfile({'step_goal': typed});
    } catch (_) {
      _saving = false;
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(AppLocalizations.of(context)?.devicesRequestNotSaved ??
              'That request could not be saved. Please try again.')));
      return;
    }
    _saving = false;
    if (!mounted) return;
    // typed again while the write was in flight: keep the editor open on that
    if (Typed.of(_ctrl.text).value?.round() == typed) {
      setState(() => _editing = false);
    }
    // The parent's onSaved reloads and calls setState — never on a widget
    // that navigated away while the write was in flight.
    if (!mounted) return;
    await widget.onSaved();
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final steps = widget.steps;
    final frac =
        steps == null || widget.goal <= 0 ? null : steps / widget.goal;
    return Surface(
      child: Row(children: [
        SizedBox(
          width: 56,
          height: 56,
          child: Stack(alignment: Alignment.center, children: [
            RingDial(
              widget.ring,
              section: widget.section,
              placeholder: widget.color,
              stroke: 7,
              size: 56,
            ),
            // No steps recorded yet is absent, not zero — the track alone
            // says that; a percentage here would fabricate a reading.
            RingFigure(
              size: 56,
              stroke: 7,
              child: Slow(
                section: widget.section,
                child: frac == null
                    ? const SizedBox.shrink()
                    : Figure('${(frac * 100).clamp(0, 999).round()}%',
                        style: F.over.copyWith(color: p.ink)),
              ),
            ),
              ],
            ),
          ),
          const SizedBox(width: S.x3),
          Expanded(
            child: Slow(section: widget.section, child: _editing
                ? Row(
                    children: [
                      Expanded(
                        child: OsTextField(
                          controller: _ctrl,
                          label: uiText(context, 'Goal'),
                          keyboard: TextInputType.number,
                        ),
                      ),
                      const SizedBox(width: S.x2),
                      Pressable(
                        semanticLabel: uiText(context, 'Save step goal'),
                        onTap: _save,
                        child: Icon(LucideIcons.check, size: 20, color: p.ink),
                      ),
                    ],
                  )
                : Pressable(
                    semanticLabel: uiText(context, 'Edit daily step goal'),
                    onTap: () => setState(() => _editing = true),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              uiText(context, 'Goal'),
                              style: F.over.copyWith(color: p.ink3),
                            ),
                            const SizedBox(width: S.x1),
                            Icon(LucideIcons.pencil, size: 12, color: p.ink3),
                          ],
                        ),
                        Figure(
                          AppLocalizations.of(
                                context,
                              )?.metricDetailStepsGoalValue(
                                widget.goal,
                                thousands(widget.goal),
                              ) ??
                              '${thousands(widget.goal)} steps',
                          style: F.body.copyWith(color: p.ink),
                        ),
                      ],
                    ),
                  ),
          )),
        ],
      ),
    );
  }
}

// ═══════════════════ shared detail chrome ═══════════════════

/// Every detail screen is the same frame: a back bar, then a scroll. Keeping it
/// in one function is the reason the back affordance is in the same place on
/// all of them.
Widget detailScaffold(BuildContext c, String title, List<Widget> body,
    {String sub = '', Widget? trailing}) {
  final p = P.of(c);
  return Scaffold(
    backgroundColor: p.bg,
    body: SafeArea(
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: S.x4),
          child: NavBar(title,
              sub: sub,
              trailing: trailing,
              onBack: () => Navigator.of(c).maybePop()),
        ),
        Expanded(
          child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x12),
              children: body),
        ),
      ]),
    ),
  );
}

// ═══════════════════ which day a detail screen is showing ═══════════════════
//
// Nothing prunes `day_result`, so an install holds every day it has ever
// derived — and until this existed every single-day screen resolved `days.first`
// and stopped there. The chart on this screen would happily draw the night
// somebody's sleep collapsed and offer no way into it.

/// The day a single-day screen should load: the one it was OPENED with when
/// that day exists, else the screen's own idea of now, else the newest day on
/// disk.
///
/// [want] is the day the caller asked for and [prefer] the screen's own
/// resolution (`today_day`, a held-over night). With no [want] this is exactly
/// what every loader did inline, which is why passing no day changes nothing.
String? pickDay(List<String> days, String? want, [String? prefer]) {
  final d = want ?? prefer;
  // No derived days at all: there is nothing to fall back TO, so the caller's
  // own answer stands or the screen renders its absence.
  if (days.isEmpty) return d;
  if (d != null && days.contains(d)) return d;
  return days.first;
}

/// 'Today' when it is, otherwise the day itself. Never "N days ago" — a
/// control you steer with needs the name of the place, not the distance to it.
String dayNavLabel(String? day, [AppLocalizations? l]) =>
    (_dayBehind(day) ?? 1) <= 0 ? l?.healthToday ?? 'Today' : prettyDay(day, l);

int? _dayBehind(String? dayId) {
  final d = dayId == null ? null : DateTime.tryParse(dayId);
  return d == null ? null : calendarDaysBetween(d, DateTime.now());
}

/// The calendar, restricted to the days that exist. A picker that offers an
/// empty day is a dead end, so [days] greys out everything it does not contain.
Future<String?> chooseDay(
    BuildContext c, List<String> days, String? current) async {
  if (days.isEmpty) return null;
  final have = days.toSet();
  final sorted = [...days]..sort(); // oldest → newest
  final first = DateTime.parse(sorted.first);
  final last = DateTime.parse(sorted.last);
  final want = DateTime.tryParse(current ?? '') ?? last;
  final picked = await showDatePicker(
    context: c,
    initialDate: want.isBefore(first) ? first : (want.isAfter(last) ? last : want),
    firstDate: first,
    lastDate: last,
    selectableDayPredicate: (d) => have.contains(dayLabelOf(d)),
    helpText: AppLocalizations.of(c)?.metricDetailChooseDayHelp ?? 'Choose a day',
  );
  return picked == null ? null : dayLabelOf(picked);
}

/// The day stepper every single-day screen wears under its nav bar.
///
/// [days] is `availableDays()` — NEWEST FIRST, and only days that derived. Both
/// arrows and the picker walk that list, so there is no way to steer onto a day
/// this install has no record of. With fewer than two days there is nowhere to
/// go and the control renders nothing rather than two dead arrows.
class DayNav extends StatelessWidget {
  final String? day;
  final List<String> days;
  final ValueChanged<String> onDay;

  const DayNav({
    super.key,
    required this.day,
    required this.days,
    required this.onDay,
  });

  @override
  Widget build(BuildContext c) {
    if (days.length < 2) return const SizedBox.shrink();
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final i = days.indexOf(day ?? '');
    // days is newest first: the OLDER day is further down the list.
    final older = i < 0 ? days.first : (i + 1 < days.length ? days[i + 1] : null);
    final newer = i > 0 ? days[i - 1] : null;

    Widget arrow(IconData icon, String label, String? to) => Opacity(
          opacity: to == null ? .35 : 1,
          child: Pressable(
            onTap: to == null ? null : () => onDay(to),
            semanticLabel: label,
            child: Icon(icon, size: 20, color: p.ink),
          ),
        );

    return GuideBox(child: Container(
      decoration: BoxDecoration(color: p.card2, borderRadius: R.rMd),
      child: Row(children: [
        arrow(LucideIcons.chevronLeft, l?.metricDetailPreviousDay ?? 'Previous day',
            older),
        Expanded(
          child: Pressable(
            onTap: () async {
              final picked = await chooseDay(c, days, day);
              if (picked != null && picked != day) onDay(picked);
            },
              semanticLabel:
                  l?.metricDetailChooseDayShowing(dayNavLabel(day, l)) ??
                  'Choose a day. Showing ${dayNavLabel(day, l)}',
              child: Text(
                dayNavLabel(day, l),
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        arrow(LucideIcons.chevronRight, l?.metricDetailNextDay ?? 'Next day', newer),
      ]),
    ));
  }
}

/// [DayNav] and the gap under it, spread into a `detailScaffold` body — or
/// nothing at all when there is only one day to look at.
List<Widget> dayNavRow(
        String? day, List<String> days, ValueChanged<String> onDay) =>
    days.length < 2
        ? const []
        : [
            DayNav(day: day, days: days, onDay: onDay),
            const SizedBox(height: S.x3),
          ];

/// A plain door onto another screen. Deliberately quiet: a doorway is not a
/// card, and a metric screen that grows a second loud card stops having a
/// headline.
Widget detailLinkRow(BuildContext c, IconData icon, String title, String sub,
    VoidCallback onTap) {
  final p = P.of(c);
  return Pressable(
    onTap: onTap,
    semanticLabel: '$title: $sub',
    child: Container(
      padding: const EdgeInsets.all(S.x4),
      decoration: BoxDecoration(color: p.card2, borderRadius: R.rMd),
      child: Row(children: [
        Icon(icon, size: 17, color: p.ink3),
        const SizedBox(width: S.x3),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title,
                style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600)),
            Text(sub, style: F.over.copyWith(color: p.ink3)),
          ]),
        ),
        Icon(LucideIcons.chevronRight, size: 18, color: p.ink3),
      ]),
    ),
  );
}

/// The door into density 3 — the screen the user sees as "Nerd stats". Kept
/// deliberately plain: it is a workbench entrance, not a feature, and it now
/// reads as a companion to the picture above it rather than as the place the
/// interesting numbers are hiding.
///
/// The identifier stays `investigateRow` to match `investigate.dart` and the
/// `investigate_row` gallery key; only the string changed.
Widget investigateRow(BuildContext c, VoidCallback onTap) => detailLinkRow(
    c,
    LucideIcons.cpu,
    AppLocalizations.of(c)?.metricDetailNerdStatsTitle ?? 'Nerd stats',
    // One line at 1x. A subtitle that wraps makes this row taller than every
    // other `detailLinkRow` in the app, which is a layout change dressed up as
    // a copy change — keep it at or under the old string's length.
    AppLocalizations.of(c)?.metricDetailNerdStatsSub ??
        'The figures behind the picture',
    onTap);

/// A two-column legend. Used by the hypnogram and the overnight stack.
class Legend extends StatelessWidget {
  final List<(String, Color)> items;
  const Legend(this.items, {super.key});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Wrap(
      spacing: S.x4,
      runSpacing: S.x2,
      children: [
        for (final e in items)
          Row(mainAxisSize: MainAxisSize.min, children: [
            Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: e.$2, shape: BoxShape.circle)),
            const SizedBox(width: 5),
            Text(e.$1, style: F.over.copyWith(color: p.ink2)),
          ]),
      ],
    );
  }
}

/// The mono table Nerd stats is built from — label left, value right, both in
/// a fixed-pitch face so columns line up and nothing pretends to be prose.
class MonoTable extends StatelessWidget {
  final String title;
  final List<(String, String)> rows;
  const MonoTable(this.title, this.rows, {super.key});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    // A row with nothing behind it is dropped, not dashed. On a workbench an
    // em-dash reads as "we tried and got nothing", which is indistinguishable
    // from "this metric does not apply to this night".
    final present = [for (final r in rows) if (r.$2 != '—' && r.$2.isNotEmpty) r];
    if (present.isEmpty) return const SizedBox.shrink();
    return Surface(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title.toUpperCase(), style: F.over.copyWith(color: p.ink3)),
        const SizedBox(height: S.x3),
        for (final r in present)
          MergeSemantics(child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(r.$1,
                        style: F.cap
                            .copyWith(color: p.ink3, fontFamily: 'Menlo')),
                  ),
                  const SizedBox(width: S.x3),
                  Flexible(
                    child: Text(r.$2,
                        textAlign: TextAlign.right,
                        style: F.cap.copyWith(
                            color: p.ink,
                            fontFamily: 'Menlo',
                            fontWeight: FontWeight.w600)),
                  ),
                ]),
          )),
      ]),
    );
  }
}

/// A band is paired, or there is no AppState above (gallery, tests: as
/// before).
bool _bandPaired(BuildContext c) {
  try {
    return c.read<AppState>().isPaired;
  } catch (_) {
    return true;
  }
}

import '../../integrations/doctor_report.dart';
import '../../integrations/report_style.dart' show reportClock;
import '../../state/clock_format.dart' show use24HourClock;
import '../profile/devices.dart' show bandLabelFor;
import '../../sync/reset_gate.dart';
import '../activity/share.dart' show shareOrigin;
import '../activity/stopwatch.dart';
import '../../l10n/display_text.dart';
// HEALTH — observation-oriented. "What is happening, what is changing, is
// anything unusual?"
//
// Rows, not a wall of cards. A card is a claim that something deserves your
// attention; forty of them side by side is a claim about nothing. Overview is
// a list you scan, Trends is where change lives, Vitals is what the sensor
// measured, and Labs is what a laboratory measured — the only numbers in this
// app that are absolute.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:share_plus/share_plus.dart';
import 'package:provider/provider.dart';

import '../../compute/athlete_type.dart';
import '../../compute/findings.dart';
import '../../compute/vo2max_standing_read.dart';
import '../../compute/stress_day.dart' show StressDay;
import '../../data/day_label.dart';
import '../../data/db.dart';
import '../../data/lab_catalogue.dart';
import '../../data/local_repository.dart';
import '../../import/journal_csv_import.dart' show isValidDayLabel;
import '../../import/lab_csv_import.dart' show kMaxLabUnitChars;
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../models/metric.dart';
import '../../models/payloads.dart' show todayHeadlineOf;
import '../../notify/athlete_type_watch.dart' show loadAthleteReadings;
import '../../state/app_state.dart';
import '../../state/units_controller.dart';
import '../../state/vitals_only.dart';
import '../profile/profile.dart' show ProfileAvatar, SetRow, settingsGroup;
import '../profile/wearable_numbers.dart'
    show WearableCells, kHealthWearableRows;
import '../athlete/athlete_emblem.dart';
import '../ui2.dart';
import 'detail_load.dart';
import '../guides/help_entry.dart';
import 'advanced.dart';
import 'air_nights.dart' show AirNightsEntryCard;
import 'athlete_type.dart';
import 'blood_pressure.dart' show CuffBpEntryCard;
import 'ecg.dart' show EcgEntryCard, pairedIsMaverickOf;
import 'calm_breathing.dart';
import 'compare_days.dart';
import 'cycle_rows.dart' show CycleHealthRow, cycleOn;
import 'findings_log.dart';
import 'focus_timer.dart';
import 'slot_scrub.dart';
import 'custom_chart.dart';
import 'home_screen.dart';
import 'investigate.dart';
import 'journal_compose.dart';
import 'metric_detail.dart';
import 'stress_screen.dart' show stressRow, stressToday;
import 'wellness_screen.dart';
import 'what_changed.dart';

/// A read this screen can live without. The wear block and the nap block are
/// ADDITIONS to the repository interface, so an implementation written before
/// them throws `UnimplementedError` from the base class — and neither is worth
/// taking every number on Health down for. An empty map is what both readers
/// already treat as "we never looked", which is the truth in that case.
///
/// Deliberately not applied to the metric reads above it: a failure there IS
/// the screen failing, and it must not be swallowed into a page of blanks.
/// Takes a CALLBACK, not a future: the base class's stub is `=> throw`, which
/// fires synchronously at the call site and never becomes a future to await.
Future<Map<String, dynamic>> _soft(
    Future<Map<String, dynamic>> Function() read) async {
  try {
    return await read();
  } catch (_) {
    return const {};
  }
}

class HealthData {
  final Map<String, dynamic> today, insights, profile;

  /// Timestamped. The x axis and the "how old is this number" line are both
  /// read off the points' own dates — `metric_series` has one row per DERIVED
  /// day, so the newest stored point can be a week old.
  final Map<String, List<ChartPoint>> charts;

  /// Derived days INSIDE THE LAST 30 CALENDAR DAYS — see [load].
  final int daysWithData;

  /// Non-null when the cross-day rollup was withheld — see [staleInsightsCard].
  final Map<String, dynamic>? insightsStale;

  /// THE MEASURED REASON THE OVERNIGHT ROWS ARE EMPTY, or null.
  ///
  /// Five of the rows below are read from the night, and when the band was on a
  /// charger through it they are all absent for one reason that is already on
  /// disk. `_wearBlock` has written the off-wrist stretches on every derive
  /// since it existed and nothing has ever read them. See [wearGapWhy] for what
  /// disqualifies a gap from being the answer.
  final String? nightGap;

  /// The newest derived day's nap minutes, and which day that is.
  final int? napMin;
  final String napDay;

  /// EVERYTHING THE APP HAS EVER NOTICED, newest first — see findings.dart.
  /// Recomputed from the rollup on every load rather than logged, so the
  /// history is there from the first run instead of starting empty today.
  final List<Finding> findings;

  /// mL/kg/min; null until enough recent runs carry a VO2max estimate.
  final double? vo2max;

  /// What the athlete type is read from; null when the sessions could not be
  /// read, which leaves its card out rather than claiming nothing is measured.
  final AthleteReadings? athlete;

  /// Today's daytime stress, or null when the strap stores no daytime beats.
  final StressDay? stressNow;

  const HealthData({
    this.today = const {},
    this.insights = const {},
    this.profile = const {},
    this.charts = const {},
    this.daysWithData = 0,
    this.insightsStale,
    this.nightGap,
    this.napMin,
    this.napDay = '',
    this.findings = const [],
    this.vo2max,
    this.athlete,
    this.stressNow,
  });

  /// The stored points for [key].
  List<ChartPoint> points(String key) => charts[key] ?? const [];

  /// [days] slots ending today, `null` where nothing was derived — the shape
  /// every painter in this app takes.
  List<double?> spark(String key, int days) => denseDays(points(key), days);

  Metric daily(String k) {
    final d = today['daily'];
    return metricOf(d is Map ? d[k] : null);
  }

  /// Every one of these is a real envelope from the pipeline, read in one
  /// place so Overview cannot disagree with itself. Trends is a different
  /// question — it plots what is STORED, and dates its hero when the newest
  /// stored point is not today's.
  Metric get hrv {
    final b = today['hrv'];
    final rmssd = b is Map ? b['rmssd'] as num? : null;
    // A held-over night's refusal is not today's reason, as on Home.
    if (b is! Map || (rmssd == null && heldOverNightOf(today) != null)) {
      return Metric.empty;
    }
    return Metric.parse(
        {...b.cast<String, dynamic>(), 'value': rmssd, 'unit': 'ms'});
  }

  Metric get sleepMin {
    final b = today['sleep'];
    return metricOf(b is Map ? b['duration_min'] : null);
  }

  Metric get stress => metricOf(today['stress']);
  Metric get resp => metricOf(today['resp']);

  // One decode of each day bundle per load, not one per getter (see
  // LocalRepository.sharingDayReads).
  static Future<HealthData> load(LocalRepository repo) =>
      repo.sharingDayReads(() => _read(repo));

  static Future<HealthData> _read(LocalRepository repo) async {
    final today = await repo.getToday();
    final cd = await repo.getInsights();
    final profile = await repo.getProfile();
    final days = await repo.availableDays();

    final charts = <String, List<ChartPoint>>{};
    for (final k in const [
      'resting_hr',
      'hrv',
      'sleep',
      'stress',
      'resp_rate',
    ]) {
      charts[k] = pointsOf(await repo.getChart(k));
    }

    // The last 30 CALENDAR days, not the newest 30 rows. `availableDays()` is
    // unbounded — every derived day since install — so `daysWithData` was the
    // whole history and `.clamp(0, 30)` painted "30 of 30" for anyone past
    // their first month, however many days they had actually missed.
    // `DateTime(y, m, d - 29)` and not `subtract(Duration(days: 29))`: the
    // duration form lands at 23:00 the day before across a DST boundary.
    final n = DateTime.now();
    final from = dayLabelOf(DateTime(n.year, n.month, n.day - 29));

    // The night the overnight rows describe, and the evening before it: a gap
    // that starts at 11:20 PM is filed under the previous calendar day's wear
    // block, and asking only about the night's own day would report it as
    // beginning at midnight. The window is 8 PM → 10 AM, which is wide enough
    // to hold any bedtime this app would score and narrow enough that an
    // afternoon on the charger is not offered as the reason a night is missing.
    final nightDay = heldOverNightOf(today) ?? todayLabel();
    final nd = DateTime.tryParse(nightDay);
    // `day - 1`, not a subtracted duration: calendar arithmetic, which lands
    // on the right date across a DST boundary where 24 h does not.
    final prevDay = nd == null
        ? nightDay
        : dayLabelOf(DateTime(nd.year, nd.month, nd.day - 1));
    final nightStart = localDayStartSec(prevDay);
    final dayStart = localDayStartSec(nightDay);
    final gap = (nightStart == null || dayStart == null)
        ? null
        : wearGapWhy(
            [await _soft(() => repo.getDayWear(prevDay)),
             await _soft(() => repo.getDayWear(nightDay))],
            fromSec: nightStart + 20 * 3600,
            toSec: dayStart + 10 * 3600,
          );

    // The two inputs the rollup's `recent[]` does not carry. Both come off
    // `metric_series`, which keeps one value per derived day for as long as the
    // day exists — the same store the trend charts draw, so the log cannot
    // disagree with the chart a tap away about which mornings were low.
    String labelAt(int t) =>
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t * 1000));
    final ready = {
      for (final p in pointsOf(await repo.getChart('recovery')))
        labelAt(p.t): p.v,
    };
    final irregular = {
      for (final p in pointsOf(await repo.getChart('irregular_rhythm_flag')))
        if (p.v == 1) labelAt(p.t),
    };

    // The newest DERIVED day, not today: `getDayNaps` reads the exact day it is
    // asked for (an editable list must not be served off another day), and
    // today has usually not derived yet.
    final napDay = days.isEmpty ? todayLabel() : days.first;
    final naps = await _soft(() => repo.getDayNaps(napDay));

    // A failed read leaves the VO2max row and the athlete type out; the rest of
    // the screen is unaffected.
    AthleteReadings? athlete;
    try {
      athlete = await loadAthleteReadings();
    } catch (_) {}

    return HealthData(
      today: today,
      insights: cd,
      profile: profile,
      charts: charts,
      daysWithData: days.where((d) => d.compareTo(from) >= 0).length,
      insightsStale: staleReasonOf(cd),
      nightGap: gap,
      napMin: (naps['nap_min'] as num?)?.round(),
      napDay: napDay,
      findings:
          findingsHistory(cd, readiness: ready, irregularDays: irregular),
      vo2max: athlete?.vo2max,
      athlete: athlete,
      stressNow: await stressToday(repo),
    );
  }
}

class VitalsData {
  /// The day these four blocks describe. When today has no derived record the
  /// loader falls back to the newest one there is, which is routinely days ago
  /// — and every row was captioned "Today" regardless.
  final String? day;

  /// Every derived day, newest first — what [DayNav] steers over.
  final List<String> days;

  final Map<String, dynamic> timeline, lungs, wear, hrv;
  const VitalsData({
    this.day,
    this.days = const [],
    this.timeline = const {},
    this.lungs = const {},
    this.wear = const {},
    this.hrv = const {},
  });

  // One decode of each day bundle per load, not one per getter (see
  // LocalRepository.sharingDayReads).
  static Future<VitalsData> load(LocalRepository repo, {String? want}) =>
      repo.sharingDayReads(() => _read(repo, want));

  static Future<VitalsData> _read(LocalRepository repo, String? want) async {
    final today = await repo.getToday();
    final days = await repo.availableDays();
    final day = pickDay(
        days, want, (today['status'] as Map?)?['today_day']?.toString());
    if (day == null) return VitalsData(days: days);
    final timeline = await repo.getDayTimeline(day);
    return VitalsData(
      // The repository stamps the bundle it actually served; prefer it over the
      // day we asked for, which is what its own comment says to do.
      day: timeline['date']?.toString() ?? day,
      days: days,
      timeline: timeline,
      lungs: await repo.getDayLungs(day),
      wear: await repo.getDayWear(day),
      hrv: await repo.getDayHrv(day),
    );
  }
}

/// Whole calendar days between a `'YYYY-MM-DD'` day id and today, or null when
/// there is no day. Zero or less means the day IS today.
int? _behind(String? dayId, [DateTime? now]) {
  final d = dayId == null ? null : DateTime.tryParse(dayId);
  return d == null ? null : calendarDaysBetween(d, now ?? DateTime.now());
}

/// The skin-temperature reading as Health › Vitals words it, and as Today's
/// no-scores tile repeats it: one wording, so the two cannot disagree. Null
/// when the block measured nothing.
///
/// WHOOP 5 reads in real °C (`dev_c`), so it says degrees, converted to the
/// user's unit: a DEVIATION, so it scales by 9/5 with NO +32 offset. Otherwise
/// it is `value`, a z-score (SD from your own nights), never converted.
({String value, String unit, String sub})? skinTempText(
    Map<String, dynamic>? block,
    {String? night,
    UnitsController? units,
    AppLocalizations? l}) {
  final z = block?['value'] as num?;
  final devC = (block?['dev_c'] as num?)?.toDouble();
  if (z == null && devC == null) return null;
  String sign(num v) => v >= 0 ? '+' : '−';
  final shown = devC == null ? null : (units?.tempDeltaValue(devC) ?? devC);
  return (
    value: shown != null
        ? '${sign(shown)}${shown.abs().toStringAsFixed(1)}'
        : '${sign(z!)}${z.abs().toStringAsFixed(2)}',
    unit: devC != null ? (units?.tempUnit ?? '°C') : 'SD',
    sub: [
      if (block?['provisional'] == true) l?.wearableProvisional ?? 'Provisional',
      night == null
          ? (l?.healthVsOwnNights ?? 'vs your own nights')
          : (l?.healthVsOwnNightsOn(prettyDay(night, l)) ??
              'vs your own nights · ${prettyDay(night, l)}'),
    ].join(' · '),
  );
}

class LabsData {
  final List<Map<String, dynamic>> results;
  final List<LabMarker> markers;
  const LabsData({this.results = const [], this.markers = const []});

  static Future<LabsData> load() async {
    final rows = await LocalDb.labResults();
    final defs = await LocalDb.labMarkerDefs();
    return LabsData(
      results: rows,
      markers: [
        ...kLabMarkers,
        for (final d in defs)
          if (!kLabMarkersByKey.containsKey(d['key']))
            LabMarker(
              key: d['key'].toString(),
              label: (d['label'] ?? d['key']).toString(),
              unit: (d['unit'] ?? '').toString(),
              category: LabCategory.blood,
              decimals: (d['decimals'] as num?)?.toInt() ?? 1,
              ranges: [
                if (d['ref_low'] is num && d['ref_high'] is num)
                  LabRefRange(
                      low: (d['ref_low'] as num).toDouble(),
                      high: (d['ref_high'] as num).toDouble()),
              ],
              custom: true,
            ),
      ],
    );
  }
}

// ═══════════════════ the catalogue ═══════════════════
//
// EXPLORE. The app persists 39 daily series and carries 25 written metric
// specs — title, unit, colour, icon, method, citation — and until this tab
// existed `MetricDetail` was constructed with SEVEN keys anywhere in the tree.
// Sixteen finished screens had no navigation edge at all. That is a routing
// gap, not a content gap, and this is the routing.
//
// It is an index, not a dashboard: nothing here computes, nothing here is a
// number about you. It says what this app can tell you, groups it the way a
// person would look for it, and says for each one how many days it actually
// has — which is the only honest answer to "is there anything in there".

/// One catalogue entry: the [MetricSpec] key (which is what [MetricDetail]
/// takes), the `metric_series` key its history is stored under, and the single
/// line that says what it answers.
///
/// Icon, colour and title are NOT here — they come off the spec. A second copy
/// is how two screens end up disagreeing about what a metric is called.
class _CatRow {
  final String key, series, blurb;

  /// Only an import writes this series, so with no history the row is left
  /// out entirely instead of being listed as not measured yet.
  final bool importOnly;
  const _CatRow(this.key, this.series, this.blurb, {this.importOnly = false});

  bool shown(Map<String, int> counts) =>
      !importOnly || (counts[series] ?? 0) > 0;
}

class _Cat {
  final String title;
  final List<_CatRow> rows;
  const _Cat(this.title, this.rows);
}

/// The families, in the order a person looks for them.
///
/// What is deliberately NOT here:
/// - ODI and anything apnea-shaped. A capability this app does not produce
///   has no entry, no card and no key, and an index that listed them to
///   explain their absence would be the exact thing the absent-forever rule
///   forbids.
/// - `rmssd_whole`, `stress_si`, `brv_slope`. Real numbers, but single-night
///   with no series ever. They had written specs for a while and nothing could
///   open them; the specs are gone now, so there is nothing to route to either.
///   `stress` and `brv` below are the charted forms of two of the three.
/// - Body clock, zones, Nerd stats. Each already has a door at the same depth
///   as this one; adding a second is navigation debt.
const _catalogue = <_Cat>[
  _Cat('Heart & rhythm', [
    _CatRow('resting_hr', 'rhr', 'The lowest sustained rate of the night'),
    _CatRow('hrv', 'rmssd', 'RMSSD of beat-to-beat intervals during sleep'),
    _CatRow('hrv_cv', 'hrv_cv',
        'SDNN as a share of the average beat interval, within one night'),
    _CatRow('lf_hf', 'lf_hf', 'Where beat-timing power sits across frequencies'),
    _CatRow('dip', 'dip_pct', 'How far your heart rate falls while you sleep'),
    _CatRow('hrr', 'hrr_bpm', 'How fast it falls in the minute after a bout'),
  ]),
  _Cat('Sleep', [
    _CatRow('sleep', 'tst_min', 'Time asleep, from motion and beat timing'),
    _CatRow('efficiency', 'efficiency', 'Asleep as a share of time in bed'),
    _CatRow('deep', 'deep_min', 'Heart-rate flatness inside NREM'),
    _CatRow('rem', 'rem_min', 'Staged from beat variability and movement'),
    _CatRow('nap_min', 'nap_min', 'Sleep detected outside the main night'),
  ]),
  _Cat('Breathing', [
    _CatRow('resp_rate', 'resp_rate', 'Breaths per minute, recovered from beat timing'),
    _CatRow('brv', 'brv_cv', 'How much that rate varies across the night'),
    _CatRow('spo2', 'spo2', "Your device's own reading, not computed here",
        importOnly: true),
  ]),
  _Cat('Movement & load', [
    _CatRow('steps', 'steps', 'Counted by a pedometer, never modelled'),
    _CatRow('active_min', 'active_min', 'Minutes of movement volume, not locomotion'),
    _CatRow('calories', 'calories', 'Active energy from heart rate and your profile'),
    _CatRow('strain', 'strain', 'Cardiovascular load over the day, on 0–21'),
    _CatRow('trimp', 'trimp', 'Heart points with no cap; Strain is the 0–21 view'),
  ]),
  _Cat('Body & wear', [
    _CatRow('skin_temp', 'skin_temp_z', 'Distance from your own recent nights'),
    _CatRow('wear', 'worn_min', 'Minutes with a band record present'),
  ]),
];

/// Catalogue category titles and row blurbs are read off a top-level `const`
/// list, which cannot call `AppLocalizations.of(context)` itself — so the
/// lookup happens here, at render time, keyed off the same literal English
/// text/row key the const list already carries as its fallback.
String _catTitle(AppLocalizations? l, String title) => switch (title) {
      'Heart & rhythm' => l?.healthCatHeartRhythm ?? title,
      'Sleep' => l?.healthRowSleep ?? title,
      'Breathing' => l?.healthCatBreathing ?? title,
      'Movement & load' => l?.healthCatMovementLoad ?? title,
      'Body & wear' => l?.healthCatBodyWear ?? title,
      _ => title,
    };

String _rowBlurb(AppLocalizations? l, String key, String blurb) =>
    switch (key) {
      'resting_hr' => l?.healthBlurbRestingHr ?? blurb,
      'hrv' => l?.healthBlurbHrv ?? blurb,
      'hrv_cv' => l?.healthBlurbHrvCv ?? blurb,
      'lf_hf' => l?.healthBlurbLfHf ?? blurb,
      'dip' => l?.healthBlurbDip ?? blurb,
      'hrr' => l?.healthBlurbHrr ?? blurb,
      'sleep' => l?.healthBlurbSleep ?? blurb,
      'efficiency' => l?.healthBlurbEfficiency ?? blurb,
      'deep' => l?.healthBlurbDeep ?? blurb,
      'rem' => l?.healthBlurbRem ?? blurb,
      'nap_min' => l?.healthBlurbNapMin ?? blurb,
      'resp_rate' => l?.healthBlurbRespRate ?? blurb,
      'brv' => l?.healthBlurbBrv ?? blurb,
      'spo2' => l?.healthBlurbSpo2 ?? blurb,
      'steps' => l?.healthBlurbSteps ?? blurb,
      'active_min' => l?.healthBlurbActiveMin ?? blurb,
      'calories' => l?.healthBlurbCalories ?? blurb,
      'strain' => l?.healthBlurbStrain ?? blurb,
      'trimp' => l?.healthBlurbTrimp ?? blurb,
      'skin_temp' => l?.healthBlurbSkinTemp ?? blurb,
      'wear' => l?.healthBlurbWear ?? blurb,
      _ => blurb,
    };

/// Strain and heart points are load scores, not measurements: Vitals only
/// leaves them out of Explore (and out of its "N of M" count).
bool _hidden(_CatRow r) => VitalsOnlyMode.instance.hides(r.key);

class ExploreData {
  /// Non-null `metric_series` rows per key — used ONLY as has / hasn't.
  ///
  /// The number itself is never rendered per row (see `_family`): as a value
  /// beside a metric it reads as a score, and it collapses "rare", "new key"
  /// and "substrate pruned" into one figure. What it is good for is the split —
  /// which rows have history, which are named in the empty card, and the
  /// "N of M measures" header, where the aggregate is honest because it is
  /// about the DEVICE and not about any one metric.
  final Map<String, int> counts;

  /// The newest reading of the last 30 days per series, and its day.
  final Map<String, ({double value, String day})> latest;
  const ExploreData({this.counts = const {}, this.latest = const {}});

  static Future<ExploreData> load() async {
    final keys = [
      for (final f in _catalogue)
        for (final r in f.rows) r.series,
    ];
    final n = DateTime.now();
    final from = dayLabelOf(DateTime(n.year, n.month, n.day - 29));
    final latest = <String, ({double value, String day})>{};
    for (final k in keys) {
      final rows = await LocalDb.metricSeries(k, from: from);
      if (rows.isEmpty) continue;
      // The detail behind the row leaves these days out, so the row does too.
      final notOurs = await LocalDb.metricNotOursDates(k);
      for (final r in rows.reversed) {
        final day = r['date'].toString(), v = r['value'];
        if (v is! num || notOurs.contains(day)) continue;
        latest[k] = (value: v.toDouble(), day: day);
        break;
      }
    }
    return ExploreData(
        counts: await LocalDb.metricSeriesCounts(keys), latest: latest);
  }
}

class HealthScreen extends StatefulWidget {
  final HealthData? data;
  final VitalsData? vitals;
  final LabsData? labs;
  final ExploreData? explore;

  /// Which sub-tab to open on. Goldens use it; production starts at 0.
  final int tab;

  /// The wall clock, injected only by tests. The illness watch ages by the
  /// calendar, so a test of "a day later" needs to move it.
  final DateTime? now;

  const HealthScreen(
      {super.key,
      this.data,
      this.vitals,
      this.labs,
      this.explore,
      this.tab = 0,
      this.now});

  @override
  State<HealthScreen> createState() => _HealthScreenState();
}

class _HealthScreenState extends State<HealthScreen> with RevisionReload {
  List<String> _tabsOf(AppLocalizations? l) => [
        l?.healthTabOverview ?? 'Overview',
        l?.healthTabAllMeasures ?? 'All measures',
        l?.healthTabLabs ?? 'Labs',
      ];
  late int _tab = widget.tab;

  final _day = DetailLoad<HealthData>('health');
  final _vitalSigns = DetailLoad<VitalsData>('health_vitals');
  final _results = DetailLoad<LabsData>('health_labs');
  final _catalog = DetailLoad<ExploreData>('health_explore');
  late final _model = DetailSections([_day, _vitalSigns, _results, _catalog]);
  String? _vDay;

  @override
  void initState() {
    super.initState();
    if (widget.data case final d?) {
      _day.accept(About.day(_day.key, todayLabel(widget.now)), LoadCause.initial, d);
    } else {
      _load(LoadCause.initial);
    }
    if (widget.vitals case final v?) {
      _vitalSigns.accept(_aboutVitals(v.day), LoadCause.initial, v);
    }
    if (widget.labs case final l?) {
      _results.accept(About.undated(_results.key), LoadCause.initial, l);
    }
    if (widget.explore case final e?) {
      _catalog.accept(About.undated(_catalog.key), LoadCause.initial, e);
    }
    _open(_tab);
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  @override
  bool get revisionReloads => widget.data == null;

  // A revision also supersedes each tab's unfinished first read. A tab never
  // opened has no section yet and still costs nothing.
  @override
  void reload() {
    _load(LoadCause.background);
    if (_model.section(_vitalSigns.key) != null) _loadVitals(LoadCause.background);
    if (_model.section(_results.key) != null) _loadLabs();
    if (_model.section(_catalog.key) != null) _loadExplore(LoadCause.background);
  }

  void _load(LoadCause cause) {
    final about = About.day(_day.key, todayLabel(widget.now));
    _day.refresh(about, cause, () {
      final repo = repoOf(context);
      if (repo == null) throw StateError('No repository');
      return HealthData.load(repo);
    }, (_) => about);
  }

  About _aboutVitals(String? day) =>
      About.day(_vitalSigns.key, day ?? todayLabel(widget.now));

  void _loadVitals(LoadCause cause) {
    final want = _vDay;
    final about = _aboutVitals(want);
    _vitalSigns.refresh(about, cause, () {
      final repo = repoOf(context);
      if (repo == null) throw StateError('No repository');
      return VitalsData.load(repo, want: want);
    }, (v) => v.day == null ? about : _aboutVitals(v.day));
  }

  void _goVitalsDay(String day) {
    // Null follows the calendar when a kept-alive tab returns to today.
    _vDay = homeSwitcherDay(day);
    _loadVitals(LoadCause.day);
  }

  Future<RefreshOutcome> _loadLabs(
      [LoadCause cause = LoadCause.background]) async {
    if (!mounted) return const RefreshSuperseded();
    final about = About.undated(_results.key);
    return _results.refresh(about, cause, LabsData.load, (_) => about);
  }

  void _loadExplore(LoadCause cause) {
    final about = About.undated(_catalog.key);
    _catalog.refresh(about, cause, ExploreData.load, (_) => about);
  }

  StatusCard _readFailed(String what, VoidCallback retry) {
    final l = AppLocalizations.of(context);
    return StatusCard(
      l?.healthCouldNotRead(what) ?? 'Could not read your $what',
      l?.healthReadFailedBody ??
          'Nothing was deleted.',
      fix: l?.healthTryAgain ?? 'Try again',
      icon: LucideIcons.databaseZap,
      onFix: retry,
    );
  }

  void _open(int i) {
    if (i == 1 && _model.section(_catalog.key) == null) _loadExplore(LoadCause.initial);
    // Handed its data by a test: nothing to read from.
    if (i == 0 && widget.data == null && _model.section(_vitalSigns.key) == null) {
      _loadVitals(LoadCause.initial);
    }
    if (i == 2 && _model.section(_results.key) == null) _loadLabs(LoadCause.initial);
  }

  void _select(int i) {
    setState(() => _tab = i);
    _open(i);
  }

  @override
  Widget build(BuildContext c) => ShownScope(source: _model, builder: _build);

  Widget _build(BuildContext c) {
    final d = Shown.failed(c, _day.key)
        ? null : Shown.data<HealthData>(c, _day.key);
    final l = AppLocalizations.of(c);
    // Settings › Vitals only drops the scores (stress, the recovery line,
    // strain, sleep need) from every sub-tab; rebuilt live when it flips.
    return ListenableBuilder(
        listenable: VitalsOnlyMode.instance,
        builder: (c, _) => ListView(padding: pad, children: [
      ScreenTitle(l?.healthTitle ?? 'Health',
          trailing: const ProfileAvatar(accent: C.domHealth)),
      SubTabs(_tabsOf(l), _tab, _select, color: C.blue),
      const SizedBox(height: S.x5),
      switch (_tab) {
        1 => _explore(c, d),
        2 => _labs(c, d),
        _ => _overviewTab(c, d),
      },
      // The active wearable's heart rows, each with its class, source line and
      // reason; nothing on a WHOOP-only install, nor when handed data. They
      // have their own store, so they stand outside the Health region: one
      // instance, readable while Health is pending, loaded or failed, where
      // inside the region a retry would mask them with it.
      if (_tab == 0 && _vDay == null && widget.data == null)
        const Fast(child: WearableCells(kHealthWearableRows)),
      if (_tab == 0) ...[
        ..._yourDay(c),
        ..._tools(c),
        const SizedBox(height: S.x5),
        BigButton(uiText(c, 'Share a report for your doctor'),
            icon: LucideIcons.fileText, color: C.blue, soft: true,
            busy: _sharingReport, onTap: () => _shareReport(c)),
      ],
      const HelpEntry(topic: GuideTopic.health),
    ]));
  }

  bool _sharingReport = false;

  /// The paired band's model for the report's Device card: `WHOOP MG` for a
  /// remembered MG, else the registry's name for its family (`WHOOP 5`,
  /// `WHOOP 4`). Null when nothing names it, never a guess.
  String? _bandName(BuildContext c) {
    try {
      final a = c.read<AppState>();
      if (a.pairedIsMaverick) return 'WHOOP MG';
      return bandLabelFor(a.paired?.generation);
    } catch (_) {
      return null;
    }
  }

  /// Last 90 days as a one-page PDF, handed to the share sheet. Built on the
  /// phone; it goes wherever the user sends it.
  Future<void> _shareReport(BuildContext c) async {
    if (_sharingReport) return;
    setState(() => _sharingReport = true);
    final origin = shareOrigin(c);
    final messenger = ScaffoldMessenger.of(c);
    const subject = 'Health summary';
    final failed = AppLocalizations.of(c)?.healthReportFailed ??
        'Could not build the report. Try again.';
    final gen = ResetGate.generation;
    final band = _bandName(c);
    try {
      final f = await buildDoctorReport(
        clock: (t) => reportClock(t, use24h: use24HourClock),
        band: band,
      );
      if (ResetGate.changedSince(gen)) {
        try {
          await f.delete();
        } catch (_) {}
        return; // a reset began: do not hand the record to the share sheet
      }
      await Share.shareXFiles([XFile(f.path, mimeType: 'application/pdf')],
          subject: subject, sharePositionOrigin: origin);
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(failed)));
    } finally {
      _sharingReport = false;
      if (mounted) setState(() {});
    }
  }

  Widget _athleteCard(BuildContext c, AthleteResult r) {
    final l = AppLocalizations.of(c);
    return ActionCard(
      l?.atypeTitle ?? 'Athlete type',
      r.type?.label ??
          (l?.atypeMeasured(r.measured) ?? '${r.measured} of 3 measured'),
      l?.wellnessOpen ?? 'Open',
      LucideIcons.personStanding,
      C.orange,
      leading: switch (r.type) {
        null => null,
        final t => AthleteEmblem(t, size: S.x10),
      },
      onTap: () => go(c, const AthleteTypeScreen()),
    );
  }

  // ─────────────── OVERVIEW ───────────────
  /// Today's card, or one stored day once the user steps back.
  Widget _overviewTab(BuildContext c, HealthData? d) {
    final l = AppLocalizations.of(c);
    final v = Shown.data<VitalsData>(c, _vitalSigns.key);
    final vitalsFailed = Shown.failed(c, _vitalSigns.key)
        ? _readFailed(l?.healthWhatVitals ?? 'vitals',
            () => _loadVitals(LoadCause.retry))
        : null;
    final healthFailed = Shown.failed(c, _day.key)
        ? _readFailed(l?.healthWhatVitals ?? 'vitals', () {
            _load(LoadCause.retry);
            // One card stands for both reads, so it retries both.
            if (vitalsFailed != null) _loadVitals(LoadCause.retry);
          })
        : null;
    final today = todayLabel(widget.now);
    final stored = v?.days ?? _vitalSigns.last?.days ?? const <String>[];
    final days = stored.contains(today) ? stored : [today, ...stored];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      // Its own node, or a greyed-out arrow's label runs into "Loading".
      if (dayNavRow(_vDay ?? today, days, _goVitalsDay) case final nav
          when nav.isNotEmpty)
        Semantics(container: true, child: Column(children: nav)),
      if (_vDay == null) ...[
        healthFailed ??
            // The region's shape is its data class with nothing read: the
            // tab's own cards, each saying absent, under the mask.
            detailRegion<HealthData>(c, _day.key,
                value: d,
                shape: () => const HealthData(athlete: AthleteReadings()),
                body: (d) => _overview(c, d, v)),
        // Cycle has its own read too, and is the way to log a period.
        if (healthFailed != null && cycleOn(c)) ...[
          const SizedBox(height: S.x3),
          _rowList(P.of(c), const [CycleHealthRow()]),
        ],
        // The heart and wear rows have their own read, and it can have worked.
        if (healthFailed != null && vitalsFailed == null) ...[
          const SizedBox(height: S.x3),
          detailRegion<VitalsData>(c, _vitalSigns.key,
              value: v,
              shape: () => const VitalsData(),
              body: (v) =>
                  _rowList(P.of(c), _dayRows(c, null, v, breathing: false))),
        ],
        // One card is enough when both reads failed.
        if (healthFailed == null && vitalsFailed != null) ...[
          const SizedBox(height: S.x3),
          vitalsFailed,
        ],
      ] else ...[
        // Skin temperature comes from the Health read, not the day's own.
        ?healthFailed,
        vitalsFailed ??
            detailRegion<VitalsData>(c, _vitalSigns.key,
                value: v,
                shape: () => const VitalsData(),
                body: (v) => _vitalsBody(c, d, v)),
      ],
    ]);
  }

  /// What the user tells the app back, each behind its own row.
  List<Widget> _yourDay(BuildContext c) {
    final l = AppLocalizations.of(c);
    return [
      const SizedBox(height: S.x5),
      settingsGroup(c, l?.healthYourDay ?? 'Your day', [
        SetRow(LucideIcons.notebookPen, C.domMind,
            l?.logJournalMood ?? 'Journal and mood',
            onTap: () => go(c, const JournalCompose())),
        SetRow(LucideIcons.pill, C.domMind,
            l?.wellnessTabMedication ?? 'Medication',
            onTap: () => go(c, const WellnessScreen())),
        SetRow(LucideIcons.repeat, C.blue, l?.wellnessTabHabits ?? 'Habits',
            onTap: () =>
                go(c, const WellnessScreen(tab: WellnessScreen.habitsTab))),
        SetRow(LucideIcons.chartLine, C.domMind,
            l?.healthLogsAndNumbers ?? 'Your logs and your numbers',
            onTap: () => go(c, const JournalFindings())),
      ]),
    ];
  }

  List<Widget> _tools(BuildContext c) {
    final l = AppLocalizations.of(c);
    // No AppState above this screen in a golden: the switch is then off.
    bool on;
    try {
      on = c.select<AppState, bool>((a) => a.stayAwakeOn);
    } catch (_) {
      on = false;
    }
    // Armed with no band hears nothing and cannot buzz: say so.
    final unlinked = on && !c.select<AppState, bool>((a) => a.isConnected);
    return [
      const SizedBox(height: S.x5),
      settingsGroup(c, l?.healthTools ?? 'Tools', [
        SetRow(LucideIcons.wind, C.domMind, l?.toolBreathe ?? 'Breathe',
            onTap: () => go(c, const CalmBreathing())),
        SetRow(LucideIcons.timer, C.domMind,
            l?.focusTimerTitle ?? 'Focus timer',
            onTap: () => go(c, const FocusTimerScreen())),
        SetRow(LucideIcons.clock, C.domMove, l?.stopwatchTitle ?? 'Stopwatch',
            sub: l?.stopwatchSub ?? 'Time laps, planks and rests',
            onTap: () => go(c, const StopwatchScreen())),
        SetRow(LucideIcons.eye, C.orange,
            l?.wellnessStayAwakeTitle ?? 'Stay awake',
            sub: unlinked
                ? (l?.wellnessStayAwakeNoBand ??
                    'On, but the band is not connected. It cannot buzz until it reconnects.')
                : on
                ? (l?.wellnessStayAwakeOnMeta ??
                    'On. Learning your awake level for 10 minutes. After that the band buzzes if your heart rate stays well below it, close to your resting rate when that is known.')
                : (l?.wellnessStayAwakeMeta ??
                    'Start it while you are awake. The band buzzes if your heart rate drops and stays low, close to your resting rate when that is known. It cannot tell if you are actually sleepy, so do not rely on it while driving.'),
            toggle: on,
            onTap: () => c.read<AppState>().setStayAwake(!on)),
      ]),
    ];
  }

  Widget _overview(BuildContext c, HealthData d, VitalsData? v) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final rows = <Widget>[];
    final gaps = <Widget>[];

    // ALL FIVE ROWS ARE READ FROM THE NIGHT, so all five take the same
    // measured gap. `overnight: false` is for a row that is not — a hole at
    // 2 AM says nothing about a daytime number, and offering it as the reason
    // would be the invented cause the whole absence layer refuses.
    // `rising` is the ONE value judgement a row makes, and it is per metric:
    // resting heart rate falling is good news, HRV rising is. A metric this
    // project makes no directional claim about takes [Rising.neither] and
    // draws its arrow in ink — the direction is stated, the verdict is not
    // invented.
    void row(Metric m, IconData icon, Color col, String name, String sub,
        String value, String unit, List<double?> series, String metricKey,
        {String? whyAbsent,
        bool overnight = true,
        Rising rising = Rising.neither}) {
      if (m.isEmpty) {
        final s = StatusCard.forMetric(
            l?.healthNoMetric(nounInSentence(l, name)) ??
                'No ${name.toLowerCase()}',
            m,
            why: whyAbsent ?? '', gap: overnight ? d.nightGap : null);
        if (s != null) gaps.add(s);
        return;
      }
      rows.add(MetricRow(icon, col, name, value,
          sub: sub,
          unit: unit,
          series: series,
          rising: rising,
          onTap: () => go(c, MetricDetail(metricKey))));
    }

    // Five of these rows come off the overnight block, and `getToday` holds
    // that block over until today's settles. "Last night" / "Overnight" were
    // fixed literals, so a days-old night was stated as last night's — while
    // the Trends tab one tap away correctly said "as of 4 days ago" about the
    // same numbers.
    final night = heldOverNightOf(d.today);
    String ofNight(String s) =>
        night == null ? s : '$s · ${prettyDay(night, l)}';

    final sleepMin = d.sleepMin;

    final status = d.today['status'];
    final unsettled =
        unsettledNightNote(status is Map ? status['overnight_state'] : null, l);

    final rhr = d.daily('resting_hr');
    row(rhr, LucideIcons.heart, C.red, l?.healthRowRestingHr ?? 'Resting heart rate',
        ofNight(l?.healthSubOvernight ?? 'Overnight'),
        rhr.value == null ? '' : '${rhr.value!.round()}', 'bpm',
        d.spark('resting_hr', 24), 'resting_hr',
        // Sleep duration and nocturnal RHR are gated separately, so "no night
        // was scored" is often the wrong reason and contradicts the Sleep row
        // sitting two lines down. Only the branch this screen can SEE is
        // stated — the other named a beat-quality gate it never read.
        // Nocturnal resting heart rate: lower is the direction every part of
        // this app already treats as better — it is what the illness CUSUM
        // watches for a RISE, and what readiness scores as `lowerIsBetter`.
        rising: Rising.bad,
        whyAbsent: sleepMin.isEmpty
            ? (unsettled ??
                l?.healthWhyReadFromSleep ??
                'Read from sleep, and no night was scored.')
            : '');

    final hrvMetric = d.hrv;
    row(hrvMetric, LucideIcons.activity, C.green, l?.healthRowHrv ?? 'HRV',
        ofNight(l?.healthSubAsleep ?? 'Asleep'),
        hrvMetric.value == null ? '' : '${hrvMetric.value!.round()}', 'ms',
        d.spark('hrv', 24), 'hrv',
        rising: Rising.good,
        // Blaming signal quality unconditionally told a day-one user their
        // sensor produced dirty data on a night that never happened.
        whyAbsent: sleepMin.isEmpty
            ? (unsettled ??
                l?.healthWhyReadOnlyFromSleep ??
                'Read only from sleep, and no night was scored.')
            : '');

    row(
      sleepMin,
      LucideIcons.moon,
      C.blue,
      l?.healthRowSleep ?? 'Sleep',
      night == null
          ? (l?.healthSubLastNight ?? 'Last night')
          : prettyDay(night, l),
      hm(sleepMin.value),
      '',
      d.spark('sleep', 24),
      'sleep',
      // More sleep is the direction this app coaches towards — `sleepNeed`
      // exists to say you are short of it, never over it.
      rising: Rising.good,
        whyAbsent: unsettled ??
            l?.healthWhySleepNotLongEnough ??
            'No sleep period long enough to score was recorded.',
    );
    if (cycleOn(c)) rows.add(const CycleHealthRow());

    final vo2 = d.vo2max;
    if (vo2 != null) {
      // From the live profile, not the one read at load: an age or sex edit
      // must change it without a reload.
      final fa = fitnessAgeFor(vo2, _liveProfile(c) ?? d.profile);
      rows.add(MetricRow(LucideIcons.gauge, C.orange, 'VO2max', '${vo2.round()}',
          unit: 'mL/kg/min',
          sub: fa == null
              ? (l?.healthVo2maxSub ?? 'From your recent runs')
              : (l?.healthVo2maxFitnessAge('${fa.round()}') ??
                  'Fitness age ${fa.round()} · from your recent runs')));
    }
    // Under the overnight rows: what the day itself has.
    final dayRows =
        v == null ? const <Widget>[] : _dayRows(c, d, v, breathing: false);

    final vitalsOnly = VitalsOnlyMode.instance.on;
    // Low readiness is a finding about a score: Vitals only leaves it out.
    final findings = [
      for (final f in d.findings)
        if (!vitalsOnly || f.kind != FindingKind.lowReadiness) f,
    ];
    final stressBlock = d.today['stress'];
    final stressScore =
        stressBlock is Map ? (stressBlock['score'] as num?) : null;
    // Stress is a 0–100 score, not a measurement: no row and no gap card.
    final stressNow = d.stressNow;
    // Nothing read yet today: last night's level stays.
    if (!vitalsOnly &&
        stressNow != null &&
        stressNow.day == todayLabel() &&
        (stressNow.slots.isNotEmpty || stressNow.learning)) {
      rows.add(stressRow(c, stressNow));
    } else if (!vitalsOnly) {
    row(
        d.stress,
        LucideIcons.brain,
        C.purple,
        l?.healthRowStress ?? 'Stress',
        // The level is analytics' English token; it goes through the same
        // localized mapping Wellness uses, or a German row read 'elevated'.
        ofNight((stressBlock is Map && stressBlock['level'] is String
                ? stressLevelLabel(l, stressBlock['level'] as String)
                : null) ??
            (l?.healthRowStress ?? 'Stress')),
        stressScore == null ? '' : '${stressScore.round()}',
        // 0–100, and the scale has to be on the row. Wellness has always shown
        // it for the same number.
        '/100',
        d.spark('stress', 24),
        'stress',
        rising: Rising.bad,
        // Was 'No resting stretch long enough last night.' — one of several
        // gates stress abstains on, asserted for all of them.
        whyAbsent: sleepMin.isEmpty
            ? (unsettled ??
                l?.healthWhyReadFromNight ??
                'Read from the night, and no night was scored.')
            : '');
    }

    final respMetric = d.resp;
    row(respMetric, LucideIcons.wind, C.teal, l?.healthRowRespRate ?? 'Respiratory rate',
        ofNight(l?.healthSubAsleep ?? 'Asleep'),
        respMetric.value == null ? '' : respMetric.value!.toStringAsFixed(1),
        'br/min',
        d.spark('resp_rate', 24), 'resp_rate',
        // DELIBERATELY UNJUDGED. Readiness scores a rise as a cost, but that
        // is a deviation from your own baseline, not a claim that breathing
        // slower is better health — nobody here would tell you a falling
        // respiratory rate is good news. Direction, no verdict.
        // THE ESTIMATOR'S OWN REASON when it left one, not a guess written
        // here. `respiration.rsa` records which gate it failed — too few beats,
        // artifact fraction over the gate, no stable HF peak, or a peak that
        // moved across spectral resolutions — and the repository now carries
        // that note through. This screen guessed "too noisy" for all four,
        // which was right about a quarter of the time.
        whyAbsent: respMetric.note?.isNotEmpty == true
            ? respMetric.note!
            : (sleepMin.isEmpty
                ? (unsettled ??
                    l?.healthWhyReadOnlyFromSleep ??
                    'Read only from sleep, and no night was scored.')
                : (l?.healthWhyNoReadingLastNight ??
                    'No reading from last night.')));

    final illness = d.today['illness'];
    final state = illness is Map ? illness['state']?.toString() : null;
    // The CUSUM watch runs on NOCTURNAL RESTING HEART RATE ALONE. The copy here
    // used to name skin temperature as a second firing signal; the detector has
    // never been given a temperature series. `z` is its own standardised
    // deviation, so the sentence can say how far out the night sat.
    final illnessZ = illness is Map ? (illness['z'] as num?) : null;
    // The payload carries the night it is about. It is one entry per DERIVED
    // day, so after a gap "Last night" named a night the user did not wear the
    // band for.
    final illnessDay = illness is Map ? illness['date']?.toString() : null;
    final illnessBehind = _behind(illnessDay, widget.now);

    // Hoisted out of the tree so the section that now wraps it does not push
    // its copy two levels deeper. The card itself is untouched.
    // Same freshness rule as the push and Home: only today's or yesterday's
    // night, judged by the WALL CLOCK at build time — a payload loaded
    // yesterday and rebuilt today with no new sync has aged a day all the same.
    final illnessCard = state == null ||
            state == 'green' ||
            illnessDay == null ||
            !isRecentFindingDate(illnessDay, today: todayLabel(widget.now))
        ? null
        : Observation(
            state == 'red'
                ? (l?.healthIllnessRedTitle ??
                    'Recent nights add up to a raised resting heart rate')
                : (illnessBehind == null || illnessBehind <= 0
                    ? (l?.healthIllnessLastNightTitle ??
                        'Last night sat outside your normal range')
                      : (l?.healthIllnessDayTitle(prettyDay(illnessDay, l)) ??
                            'The night ending ${prettyDay(illnessDay, l)} sat outside your normal range')),
            // The RUN is what is above baseline — the accumulator only clears
            // after two nights back under. The stored z is the LATEST night's
            // own deviation and can be negative while the run is still up,
            // which read as "tracking above your own baseline, 1.3 deviations
            // below it".
            illnessZ == null
                ? (l?.healthIllnessBodyNoZ ??
                    'Your resting heart rate has run above your usual over recent nights. This tracks one signal, so it shows a pattern, not a cause.')
                : (l?.healthIllnessBodyWithZ(
                        illnessZ.abs().toStringAsFixed(1),
                        illnessZ >= 0
                            ? (l.healthDirectionAbove)
                            : (l.healthDirectionBelow)) ??
                    'Recent nights together put your resting heart rate above '
                        'your usual. On its own, that night was '
                        '${illnessZ.abs().toStringAsFixed(1)}× your normal '
                        'night-to-night swing ${illnessZ >= 0 ? 'above' : 'below'} '
                        'it. A pattern, not a cause.'),
            advice: l?.healthIllnessAdvice ??
                'Worth noting if it continues past a couple of days.',
          );

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      // WHOOP MG only: the ECG door appears once the paired band has
      // positively identified itself as an MG, and stays while it is away.
      if (pairedIsMaverickOf(c)) ...[
        const EcgEntryCard(),
        const SizedBox(height: S.x3),
      ],
      // Cuff blood pressure, only once a reading has been imported: the band
      // cannot measure it, so there is nothing to show before that.
      const CuffBpEntryCard(),
      // Where today's recovery stands, in Home's words: the overnight rows
      // below can be a held-over night while Home greys today's own number.
      if (!vitalsOnly)
      if (recoveryStateLine(todayHeadlineOf(d.today), l) case final note?) ...[
        Text('${l?.homeRingRecovery ?? 'Recovery'} · $note',
            style: F.cap.copyWith(color: p.ink3)),
        const SizedBox(height: S.x2),
      ],
      _rowList(p, [...rows, ...dayRows]),
      // A name read off three numbers, not a measurement: Vitals only drops it.
      if (d.athlete case final a? when !vitalsOnly) ...[
        const SizedBox(height: S.x3),
        _athleteCard(c, athleteTypeOf(a, _liveProfile(c) ?? d.profile)),
      ],
      for (final g in gaps) ...[const SizedBox(height: S.x3), g],
      // Only while the weather integration is on.
      const AirNightsEntryCard(),
      // OBSERVATIONS — the illness watch, wrapped, plus a door to the other
      // three detectors.
      //
      // The illness card stays first: it is the one finding
      // with copy specific enough to be worth a card of its own. What it gains
      // is a title over it and a way through to the anomaly, skin temperature
      // and resting-HR findings, which fired for months and reached no screen
      // at all. NOT a feed — see findings_log.dart. Nothing here is unread,
      // badged or dismissible, and it does not appear on Home.
      const SizedBox(height: S.x4),
      if (illnessCard != null || findings.isNotEmpty) ...[
        Section(
          l?.healthObservationsTitle ?? 'Observations',
          illnessCard ??
              // No live illness, but the log is not empty: the newest entry in
              // place and the rest one tap away. ONE row — a wall of findings
              // on the tab you land on is the feed this is not.
              Surface(
                onTap: () => go(c, FindingsLog(findings)),
                child: FindingRow(findings.first),
              ),
          action: findings.isEmpty ? null : (l?.healthSeeAll ?? 'See all'),
          onAction:
              findings.isEmpty ? null : () => go(c, FindingsLog(findings)),
        ),
      ],

      const SizedBox(height: S.x3),
      detailLinkRow(
          c,
          LucideIcons.calendarDays,
          l?.whatChangedTitle ?? 'What changed',
          l?.healthWhatChangedSub ?? 'Any day against your own usual',
          () => go(c, const WhatChangedScreen())),

      // THERE IS NO "BODY COMPOSITION" SECTION, AND THE NEXT PERSON SHOULD NOT
      // BUILD ONE. It used to print the onboarding weight scalar, and the ask
      // that replaced it was "is their weight normal for the intake and the
      // burn" — a bar like the against-your-usual ones. Three measurements
      // killed it, in order of how hard they kill it:
      //
      //   1. INTAKE. `food_entry` (nutrition_store.dart) does not exist in any
      //      real database on hand, and `journal_metric` exists in one with
      //      zero rows. So the honest fill rate for logged days is 0, and
      //      `DayLogState.partial` is the state a real log lands in most of the
      //      time by design — an occasion with no kcal is a VALID log and makes
      //      the day's energy a floor, not a total. Self-report is also under
      //      by 20-30% in free-living adults, which is the same size as the
      //      deficits anyone would be looking for. A balance computed off that
      //      is not a small error, it is the wrong sign about half the time.
      //
      //   2. BURN. `calories_total` is tier ESTIMATE, confidence 0.5: a Mifflin
      //      floor over the covered day plus a Keytel surplus over the wake
      //      span. On the real export it swings 2 454 - 4 545 kcal across a
      //      fortnight, and a barely-worn day still publishes a confident
      //      1 715 with 0 active. That daily swing alone is bigger than the
      //      imbalance a verdict would be claiming to see.
      //
      //   3. WEIGHT. It is one profile scalar here, not a series, so it can
      //      never be an against-your-usual bar. The trend that IS honest
      //      already exists somewhere better: `weightTrendEwma` drawn by the
      //      Journal weight screen, gaps left as gaps. Read the ceiling written
      //      above it in journal_fields.dart before reopening this — weekly
      //      scale noise is +/-1 kg and a 2 400 kcal weekly imbalance moves
      //      ~0.3 kg, so the residual is several times smaller than the noise
      //      it would have to be read out of. The 7 700 kcal/kg rule is a
      //      population approximation, never a personal constant.
      //
      // A bar drawn from any two of those three is arithmetic on a floor
      // wearing the costume of a measurement, and this screen exists to not do
      // that. If someone logs food completely for months AND weighs in
      // repeatedly, the thing to build is still not a verdict on the person.
    ]);
  }

  /// The two ways of putting numbers side by side, and the charts for the
  /// curious, under the list they are about.
  List<Widget> _compare(BuildContext c, HealthData? d) {
    final l = AppLocalizations.of(c);
    return [
      const SizedBox(height: S.x5),
      settingsGroup(c, l?.healthCompare ?? 'Compare', [
        SetRow(LucideIcons.columns2, C.blue,
            l?.compareDaysTitle ?? 'Compare days',
            sub: l?.compareDaysSub ?? 'Two days side by side',
            onTap: () => go(c, const CompareDays())),
        SetRow(LucideIcons.chartSpline, C.blue,
            l?.customChartTitle ?? 'Compare two metrics',
            sub: l?.customChartEntrySub ?? 'Put any two on one chart',
            onTap: () => go(c, const CustomChartScreen())),
        SetRow(LucideIcons.activity, C.green,
            l?.healthHeartRateVariability ?? 'Heart rate variability',
            sub: l?.healthTimeFrequencyNonLinear ??
                'Time, frequency and non-linear',
            onTap: () => go(c, const Investigate('hrv'))),
        SetRow(LucideIcons.flaskConical, C.blue,
            l?.healthAdvancedLinkTitle ?? 'Advanced charts',
            sub: l?.healthAdvancedLinkSub ??
                'Beat-to-beat detail and sleep timing, for the curious',
            onTap: () => go(c, const AdvancedScreen())),
      ]),
      if (d != null)
        Section(
          l?.healthConsistencyTitle ?? 'Consistency',
          Surface(
            child: Consistency(
              // Already windowed to the last 30 calendar days by
              // `HealthData.load` — the clamp is a floor for a bad count, not
              // the window.
              d.daysWithData.clamp(0, 30),
              30,
              VitalsOnlyMode.instance.on
                  ? (l?.healthDaysWithDataVitals ??
                      'Days with data in the last 30 days')
                  : (l?.healthDaysWithRecord ??
                      'Days with a score in the last 30 days'),
              C.domHealth,
            ),
          ),
        ),
    ];
  }

  // ─────────────── VITALS ───────────────
  Widget _rowList(P p, List<Widget> rows) => rows.isEmpty
      ? const SizedBox.shrink()
      : Surface(
          pad: const EdgeInsets.symmetric(horizontal: S.x4),
          child: Column(children: [
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0) Divider(color: p.line, height: 1),
              rows[i],
            ],
          ]),
        );

  /// The rows one day carries itself. Today's list already has breathing from
  /// the night, so it leaves that one out.
  List<Widget> _dayRows(BuildContext c, HealthData? d, VitalsData v,
      {bool breathing = true}) {
    final l = AppLocalizations.of(c);
    // WHICH DAY this tab is showing. Every row here used to say "Today" for a
    // day the loader had fallen back to, which after a sync gap is days ago.
    final behind = _behind(v.day);
    final isToday = behind == null || behind <= 0;
    final dayWord = isToday ? (l?.healthToday ?? 'Today') : prettyDay(v.day, l);
    // Skin temperature comes off the latest OVERNIGHT bundle, not the day the
    // other three rows describe, so it gets its own night when they differ.
    final tempNight = heldOverNightOf(d?.today ?? const {});

    final highs = v.timeline['highs'];
    num? high(String k) {
      final e = highs is Map ? highs[k] : null;
      return e is Map ? e['v'] as num? : null;
    }

    final lo = high('low_hr'), hi = high('peak_hr');
    final respBlock = v.lungs['resp'];
    final resp = respBlock is Map ? respBlock['value'] as num? : null;
    final worn = v.wear['worn_min'] as num?;
    final coverage = v.wear['coverage_pct'] as num?;
    // #450: the latest derive could not refresh wear, so this is an earlier
    // one's figure. Say so rather than let a frozen morning read as now.
    final wearAsOf = v.wear['as_of'] as num?;
    final wearAsOfText =
        wearAsOf == null ? '' : asOfText(wearAsOf, v.day ?? todayLabel(), l);
    // It is that one night's reading: a past day picked in the switcher must
    // not wear it.
    final tempHere = isToday ||
        v.day == null ||
        v.day == tempNight ||
        v.day == v.days.firstOrNull;
    final temp = skinTempText(
        !tempHere
            ? null
            : (d?.today['skin_temp'] as Map?)?.cast<String, dynamic>(),
        night: tempNight,
        units: unitsOf(c),
        l: l);
    // MetricRow, not a private copy of it. The one this screen used to grow
    // stacked the value over its qualifier in a shrink-wrapped column, so
    // 'bpm today' and 'SD from your own nights' set each row's width and no
    // two values landed on the same x. The qualifier is not a unit and does
    // not belong beside the number: it goes under the name, where every other
    // list in the app already puts it.
    return [
      if (lo != null && hi != null)
        MetricRow(LucideIcons.heart, C.red, l?.healthRowHeartRate ?? 'Heart rate',
            '${lo.round()} – ${hi.round()}',
            sub: dayWord, unit: 'bpm'),
      if (breathing && resp != null)
        MetricRow(LucideIcons.wind, C.teal, l?.healthRowRespRate ?? 'Respiratory rate',
            resp.toStringAsFixed(1),
            sub: l?.healthSubAsleep ?? 'Asleep', unit: 'br/min'),
      if (temp != null)
        // NAME THE QUANTITY. This is `skin_temp_z` — standard deviations from
        // the user's own baseline. It printed signed and unitless beside a
        // heart rate in bpm, so it read as °C; and the sleep scrub's
        // "temperature" is a THIRD quantity again (raw ADC minus that day's
        // median), which is why neither may go unlabelled.
        MetricRow(
          LucideIcons.thermometer,
          C.orange,
          l?.healthRowSkinTemp ?? 'Skin temperature',
          temp.value,
          sub: temp.sub,
          unit: temp.unit,
          // Both this row and the wear row below it carry a FULL, written,
          // cited spec in `metric_detail.dart` that no tap in the app opened.
          // The number was on screen and its method was unreachable.
          onTap: () => go(c, const MetricDetail('skin_temp')),
        ),
      if (worn != null)
        MetricRow(LucideIcons.watch, C.green, l?.healthRowWearTime ?? 'Wear time',
            hm(worn),
            // `83.33333333333333% of the day` shipped. It is a percentage.
            sub: [
              coverage == null
                  ? dayWord
                  : (l?.healthCoverageOf(coverage.round(),
                          isToday ? (l.healthTheDay) : dayWord) ??
                      '${coverage.round()}% of '
                          '${isToday ? 'the day' : dayWord}'),
              if (wearAsOf != null)
                l?.healthWearNotUpdatedSince(wearAsOfText) ??
                    'not updated since $wearAsOfText',
            ].join(' · '),
            onTap: () => go(c, const MetricDetail('wear'))),
    ];
  }

  Widget _vitalsBody(BuildContext c, HealthData? d, VitalsData v) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final rows = _dayRows(c, d, v);
    final rmssd = v.hrv['rmssd'] as num?;

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (rows.isEmpty) ...[
        // Skin temperature comes from the Health read, so until that lands
        // this day is not known to be empty: the card is held under the mask
        // rather than saying nothing was measured and then being replaced.
        // A failed Health read has its own card above, and the day is still
        // not known to be empty: no claim of an empty day beside it.
        if (!Shown.failed(c, _day.key))
          Slow(
            section: _day.key,
            child: StatusCard(
              l?.healthNothingMeasuredDay ?? 'Nothing measured for this day',
              l?.healthNoBandRecordings ?? 'No band recordings reached this day.',
              fix: syncOf(c) == null
                  ? ''
                  : (l?.healthSyncTheBand ?? 'Sync your device'),
              icon: LucideIcons.watch,
              onFix: syncOf(c),
            ),
          ),
      ] else
        _rowList(p, rows),

      // No skin-temperature caveat card here. The row's own unit already says
      // the reading is relative, and `metric_detail` carries the method for
      // anyone who taps through — a whole card restating it on the way past is
      // the kind of explanation this screen was asked to stop giving.

      // No "Sleep architecture" deep dive either: Sleep is a tab of its own,
      // and a second door into it from Vitals is a duplicate entry point, not
      // a feature.
      if (rmssd != null)
        Section(
          l?.healthDeepDivesTitle ?? 'Deep dives',
          DeepDiveCard(
              l?.healthHeartRateVariability ?? 'Heart rate variability',
              '${rmssd.round()}',
              'ms',
              l?.healthTimeFrequencyNonLinear ?? 'Time, frequency and non-linear',
              C.green,
              onTap: () => go(c, Investigate('hrv', day: v.day))),
        ),
      // The chart is its own card, outside the deep dive's tap target: a touch
      // on it reads a night, and only the card above opens Investigate.
      if (rmssd != null && d != null) ...[
        const SizedBox(height: S.x3),
        Surface(child: _hrvPreview(c, d)),
      ],
    ]);
  }

  /// The HRV preview. Framed like every other chart:
  /// what it is, what it is measured in, what the heights mean, and how far
  /// back it reaches — all read off the series actually drawn.
  Widget _hrvPreview(BuildContext c, HealthData d) {
    const days = 30;
    final pts = d.points('hrv');
    // The window is thirty CALENDAR nights, dense, ending last night. The list
    // used to be the newest thirty STORED nights, which after a sync gap could
    // span two months while both axis labels — counted off the array — claimed
    // it spanned thirty. Nights with no record are holes, not joined across.
    final end = DateTime.now();
    final win = denseDays(pts, days);
    final have = [for (final v in win) ?v];
    final axis = AxisSpec.of(have, ticks: 2);
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final heading = l?.healthHeartRateVariability ?? 'Heart rate variability';
    return SlotScrub(
      series: win,
      anchor: end,
      bars: false,
      label: heading,
      color: p.on(C.green),
      format: (v) => '${v.round()} ms',
      // The axis calls the last slot "Last night"; so do the panel and slider.
      dayWord: (i) =>
          i == win.length - 1 ? (l?.healthSubLastNight ?? 'Last night') : null,
      builder: (c, pick, scrub, panel) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ChartFrame(
            title: l?.healthRmssdOfLastNights(have.length, days) ??
                'HRV, ${have.length} of the last $days nights',
            unit: 'ms',
            height: 48,
            yAxis: axis,
            xLabels: have.length < 2
                ? const []
                : [
                    l?.healthNightsAgo(days - 1) ?? '${days - 1} nights ago',
                    l?.healthSubLastNight ?? 'Last night',
                  ],
            empty: have.length < 2
                ? NoData(
                    message: l?.healthOneNightNotTrend ??
                        'One night is not a trend yet')
                : null,
            series: win,
            child: scrub(CustomPaint(
              size: Size.infinite,
              painter: LineChart(win, p.on(C.green),
                  t: animate(c, 1),
                  axis: axis,
                  selectedX: pick == null ? null : pick / (win.length - 1)),
            )),
          ),
          if (have.length >= 2) ...[const SizedBox(height: S.x3), panel],
        ],
      ),
    );
  }

  // ─────────────── EXPLORE ───────────────
  Widget _explore(BuildContext c, HealthData? d) {
    if (Shown.failed(c, _catalog.key)) {
      return _readFailed(AppLocalizations.of(c)?.healthMeasuresUnit ?? 'measures',
          () => _loadExplore(LoadCause.retry));
    }
    final e = Shown.data<ExploreData>(c, _catalog.key);
    return detailRegion<ExploreData>(c, _catalog.key,
        value: e,
        shape: () => const ExploreData(),
        body: (e) => _exploreBody(c, e, d));
  }

  Widget _exploreBody(BuildContext c, ExploreData e, HealthData? d) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    var have = 0, total = 0;
    for (final f in _catalogue) {
      for (final r in f.rows) {
        if (!r.shown(e.counts) || _hidden(r)) continue;
        total++;
        if ((e.counts[r.series] ?? 0) > 0) have++;
      }
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Surface(
        child: Consistency(have, total,
            l?.healthMeasuresWithHistory ??
                'Measures with history',
            C.domHealth,
            unit: 'measures',
          ),
        ),
        const SizedBox(height: S.x3),
        // Not a promise of insight — a statement of what a tap gets you. Every
        // row below opens the same drill-down: the chart, your own range, the
        // method in full, and the paper it came from.
      Text(
          l?.healthEachOneOpens ??
              'Each one opens its chart, your own range, and how it is worked out.',
          style: F.over.copyWith(color: p.ink3, height: 1.6)),
      for (final f in _catalogue) _family(c, p, f, e),
      ..._compare(c, d),
    ]);
  }

  Widget _family(BuildContext c, P p, _Cat f, ExploreData e) {
    final counts = e.counts;
    final l = AppLocalizations.of(c);
    final have = [
      for (final r in f.rows)
        if ((counts[r.series] ?? 0) > 0 && !_hidden(r)) r,
    ];
    final none = [
      for (final r in f.rows)
        if ((counts[r.series] ?? 0) == 0 && r.shown(counts) && !_hidden(r)) r,
    ];

    return Section(
      _catTitle(l, f.title),
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (have.isNotEmpty)
            Surface(
              pad: const EdgeInsets.symmetric(horizontal: S.x4),
              child: Column(
                children: [
                  for (var i = 0; i < have.length; i++) ...[
                    if (i > 0) Divider(color: p.line, height: 1),
                    Builder(
                      builder: (c) {
                        final r = have[i];
                        final s = specOf(r.key);
                        // The newest reading, never the day count: nine
                        // days of breathing rate beside seventeen of resting
                        // HR reads as a score of the app. Skin temperature
                        // stays blank: whether it is degrees or a deviation is
                        // decided on its own screen.
                        final at =
                            r.key == 'skin_temp' ? null : e.latest[r.series];
                        final behind = at == null ? null : _behind(at.day);
                        final blurb = _rowBlurb(l, r.key, r.blurb);
                        return MetricRow(
                          s.icon,
                          s.color,
                          uiText(c, s.title),
                          at == null
                              ? ''
                              : metricValue(s.unit, at.value,
                                  decimals: s.decimals),
                          unit: at == null ? '' : unitBeside(s.unit),
                          // Today's go undated, and so do last night's: a night
                          // carries the date it ended on.
                          sub: behind == null || behind <= 0
                              ? blurb
                              : '$blurb · ${prettyDay(at!.day, l)}',
                          onTap: () => go(c, MetricDetail(r.key)),
                        );
                      },
                    ),
                  ],
                ],
              ),
            ),
          if (none.isNotEmpty) ...[
            if (have.isNotEmpty) const SizedBox(height: S.x3),
            StatusCard(
            have.isEmpty
                ? (l?.healthNothingMeasuredHere ?? 'Nothing measured here yet')
                : (l?.healthNotMeasuredYet ?? 'Not measured yet'),
              // No cause is named, because none is known here: this screen reads
              // a row count, and a count of zero says the day never produced one
              // — never why. No `fix:` either; there is no button that makes a
              // derive happen for a night that has already been scored.
              '${none.map((r) => uiText(c, specOf(r.key).title)).join(' · ')}. '
                '${l?.healthNoDayProduced ?? 'No readings yet.'}',
              icon: LucideIcons.chartLine,
            ),
          ],
        ],
      ),
    );
  }

  // ─────────────── LABS ───────────────
  Widget _labs(BuildContext c, HealthData? d) {
    if (Shown.failed(c, _results.key)) {
      return _readFailed(AppLocalizations.of(c)?.healthWhatLabResults ?? 'lab results',
          () => _loadLabs(LoadCause.retry));
    }
    final l = Shown.data<LabsData>(c, _results.key);
    return detailRegion<LabsData>(c, _results.key,
        value: l,
        shape: () => const LabsData(),
        body: (l) => _labsBody(c, d, l));
  }

  Widget _labsBody(BuildContext c, HealthData? d, LabsData l) {
    final p = P.of(c);
    final loc = AppLocalizations.of(c);
    final sex = d?.profile['sex']?.toString();
    // Newest draw per marker. `labResults` is already taken_on DESC.
    final latest = <String, Map<String, dynamic>>{};
    for (final r in l.results) {
      latest.putIfAbsent(r['marker'].toString(), () => r);
    }
    final byKey = {for (final m in l.markers) m.key: m};
    // A stored result with no number is not a measurement — it is dropped, the
    // way MonoTable drops an empty row. A bare em-dash in a lab column reads as
    // "the assay failed", which is a claim about your blood.
    final rows = latest.values.where((r) => r['value'] is num).toList()
      ..sort((a, b) => (byKey[a['marker']]?.label ?? '')
          .compareTo(byKey[b['marker']]?.label ?? ''));
    final lastDraw = l.results.isEmpty ? null : l.results.first['taken_on'];
    // Markers the user named themselves — the only ones whose DEFINITION is
    // theirs to remove. A catalogue marker is the app's and stays.
    final mine = l.markers.where((m) => m.custom).toList();
    final counts = <String, int>{};
    for (final r in l.results) {
      final k = r['marker'].toString();
      counts[k] = (counts[k] ?? 0) + 1;
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (rows.isEmpty)
        StatusCard(
          loc?.healthNoLabResults ?? 'No lab results',
          loc?.healthNoLabResultsBody ??
              'Add a result from a blood test report.',
          icon: LucideIcons.testTube,
        )
      else ...[
        Surface(
          pad: const EdgeInsets.symmetric(horizontal: S.x4),
          child: Column(children: [
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0) Divider(color: p.line, height: 1),
              _lab(p, byKey[rows[i]['marker'].toString()], rows[i], sex,
                  () => _removeResult(byKey[rows[i]['marker'].toString()],
                      rows[i], l)),
            ],
          ]),
        ),
        const SizedBox(height: S.x3),
        Text(
            loc?.healthLastPanel(displayDay(lastDraw?.toString(), loc)) ??
                'Last panel ${displayDay(lastDraw?.toString(), loc)} · logged by hand',
            style: F.over.copyWith(color: p.ink3)),
      ],
      if (mine.isNotEmpty) _myMarkers(p, mine, counts),
      const SizedBox(height: S.x4),
      BigButton(loc?.healthAddAResult ?? 'Add a result',
          icon: LucideIcons.plus,
          color: C.blue,
          soft: true,
          onTap: () => _addLab(c, l)),
      const SizedBox(height: S.x4),
      // The app never prints "abnormal" anywhere, so it does not need to say
      // it does not. What the user cannot know without being told is that the
      // range shown here is not the range their own lab used.
      Text(loc?.healthRangesDifferByLab ??
              'Ranges differ by lab. Use the one on your report.',
          style: F.over.copyWith(color: p.ink3, height: 1.6)),
    ]);
  }

  String _markerName(LabMarker? m, String fallback) => m == null
      ? fallback
      : m.custom
      ? m.label
      : uiText(context, m.label);

  /// A blank stored unit means the catalogue's (see [LabMarker.judgesUnit]),
  /// so the row never prints a verdict with no unit beside it.
  /// The catalogue's decimals belong to its own unit: 5.4 mmol/L of glucose
  /// at the mg/dL catalogue's 0 decimals would print as 5. A result in another
  /// unit prints as it was stored, and so does one under the user's own marker.
  static String _valueOf(LabMarker? m, Map<String, dynamic> r, double v) =>
      m != null && !m.custom && m.judgesUnit(r['unit'])
          ? m.format(v)
          : v == v.roundToDouble()
          ? v.round().toString()
          : '$v';

  static String _unitOf(LabMarker? m, Map<String, dynamic> r) {
    final stored = '${r['unit'] ?? ''}'.trim();
    return stored.isEmpty ? (m?.unit ?? '') : stored;
  }

  Widget _lab(P p, LabMarker? m, Map<String, dynamic> r, String? sex,
      VoidCallback onRemove) {
    final l = AppLocalizations.of(context);
    final v = (r['value'] as num?)?.toDouble();
    final unit = _unitOf(m, r);
    // In the unit printed beside it, and judged against the limits as printed.
    final range = m?.rangeIn(r['unit'], sex: sex);
    final inRange = v == null ? null : range?.contains(v);
    final drawn = displayDay(r['taken_on'].toString(), l);

    // The whole row is the control, with the bin as its affordance — the same
    // shape a logged meal takes, and it costs no width, which at 3x text is
    // the difference between a row that fits and one that overflows.
    return Pressable(
      onTap: onRemove,
      semanticLabel:
          l?.healthRemoveMarkerFrom(
            _markerName(m, r['marker'].toString()),
            drawn,
          ) ??
          'Remove ${m?.label ?? r['marker']} from $drawn',
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x3),
        child: Row(children: [
          // Out of range changes SHAPE, not only hue: an arrow says which side.
          SizedBox(
            width: 12,
            child: Center(
              child: inRange == false
                  ? Icon(
                      v! > range!.high
                          ? LucideIcons.arrowUp
                          : LucideIcons.arrowDown,
                      size: 12,
                      color: p.on(C.orange),
                      semanticLabel: v > range.high
                          ? l?.healthDirectionAbove ?? 'above'
                          : l?.healthDirectionBelow ?? 'below',
                    )
                  : Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        // No interval means NO OPINION — a grey dot, never a
                        // green one.
                        color: inRange == null ? p.ink3 : p.on(C.green),
                        shape: BoxShape.circle,
                      ),
                    ),
            ),
          ),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _markerName(m, r['marker'].toString()),
                    style: F.body.copyWith(color: p.ink),
                  ),
              Text(
                  range == null
                      ? (l?.healthNoReferenceInterval(drawn) ??
                          'No reference interval · $drawn')
                      : (l?.healthTypicalRange(
                              _num(range.low), _num(range.high), drawn) ??
                          'Typical ${_num(range.low)}–${_num(range.high)} · '
                              '$drawn'),
                  style: F.over.copyWith(color: p.ink3)),
            ]),
          ),
          const SizedBox(width: S.x2),
          // Sized to its text like before, but capped: a result in another
          // unit prints every digit it was stored with, and at large text a
          // long one would push the row past the screen. It wraps instead.
          ConstrainedBox(
            constraints: BoxConstraints(
                maxWidth: MediaQuery.sizeOf(context).width * 0.4),
            child: Text.rich(
              TextSpan(children: [
                TextSpan(
                    text: v == null ? '' : _valueOf(m, r, v),
                    style: F.n17.copyWith(
                        color: inRange == false ? p.on(C.orange) : p.ink)),
                const TextSpan(text: '\u2009'),
                TextSpan(text: unit, style: F.over.copyWith(color: p.ink3)),
              ]),
              textAlign: TextAlign.end,
              softWrap: true,
            ),
          ),
          // This is the user's own blood work in an app that keeps it on their
          // phone; being able to take it back out is the premise, not a setting.
          const SizedBox(width: S.x2),
          Icon(LucideIcons.trash2, size: 16, color: p.ink3),
        ]),
      ),
    );
  }

  /// One reading of one marker on one date. Named in full before it goes:
  /// there is no undo here, and a generic "are you sure?" over a column of
  /// blood results is how the wrong one is lost.
  Future<void> _removeResult(
      LabMarker? m, Map<String, dynamic> r, LabsData l) async {
    final loc = AppLocalizations.of(context);
    final marker = r['marker'].toString();
    final takenOn = r['taken_on'].toString();
    final label = _markerName(m, marker);
    final v = (r['value'] as num).toDouble();
    final unit = _unitOf(m, r);
    // The row on screen is the NEWEST draw of its marker, so an earlier one
    // takes its place rather than the marker disappearing — which without
    // being told reads as the delete having failed.
    final older = l.results.firstWhere(
      (o) => o['marker'] == marker && o['taken_on'] != takenOn,
      orElse: () => const <String, dynamic>{},
    )['taken_on'];
    final drawn = displayDay(takenOn, loc);
    final olderDrawn =
        older == null ? '' : displayDay(older.toString(), loc);

    final ok = await confirmRemove(
      context,
      title: loc?.healthRemoveLabelFrom(label, drawn) ??
          'Remove $label from $drawn?',
      body: (loc?.healthRemoveLabBody(_valueOf(m, r, v), unit) ??
              'The ${_valueOf(m, r, v)} $unit you logged for that draw. '
                  'It leaves this device and there is no undo.') +
          (older == null
              ? ''
              : (loc?.healthRemoveLabOlderNote(olderDrawn) ??
                  ' Your $olderDrawn draw stays, and shows here instead.')),
    );
    if (!ok || !mounted) return;
    await LocalDb.deleteLabResult(marker, takenOn);
    await _loadLabs(); // any outcome: the removal is done either way
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(older == null
          ? (loc?.healthRemovedNoneLeft(label, drawn) ??
              'Removed $label from $drawn. No $label results left.')
          : (loc?.healthRemovedShowingOlder(label, drawn, olderDrawn) ??
              'Removed $label from $drawn. Showing your $olderDrawn draw now.')),
    ));
  }

  /// Markers the user named. Only the DEFINITION is theirs to remove here —
  /// see [_removeMarker] for why one holding results is refused.
  Widget _myMarkers(P p, List<LabMarker> mine, Map<String, int> counts) {
    final l = AppLocalizations.of(context);
    return Section(
      l?.healthMarkersYouNamed ?? 'Markers you named',
      Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x4),
        child: Column(children: [
          for (var i = 0; i < mine.length; i++) ...[
            if (i > 0) Divider(color: p.line, height: 1),
            Pressable(
              semanticLabel: l?.healthRemoveTheMarker(mine[i].label) ??
                  'Remove the ${mine[i].label} marker',
              onTap: () => _removeMarker(mine[i], counts[mine[i].key] ?? 0),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: S.x3),
                child: Row(children: [
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(mine[i].label,
                              style: F.body.copyWith(color: p.ink)),
                          Text(
                              (counts[mine[i].key] ?? 0) == 0
                                  ? (l?.healthNothingLoggedUnderIt ??
                                      'Nothing logged under it')
                                  : (l?.healthResultsCount(
                                          counts[mine[i].key] ?? 0,
                                          mine[i].unit) ??
                                      '${counts[mine[i].key]} '
                                          '${(counts[mine[i].key] ?? 0) == 1 ? 'result' : 'results'} · '
                                          '${mine[i].unit}'),
                              style: F.over.copyWith(color: p.ink3)),
                        ]),
                  ),
                  const SizedBox(width: S.x2),
                  Icon(LucideIcons.trash2, size: 16, color: p.ink3),
                ]),
              ),
            ),
          ],
        ]),
      ),
    );
  }

  /// Removing a marker DEFINITION, which is not the same act as removing its
  /// readings — `deleteLabMarkerDef` deliberately leaves those alone, because
  /// they were real draws and each row carries its own unit.
  ///
  /// But this screen labels a result THROUGH its marker, so a definition
  /// deleted out from under one leaves the reading rendering as its raw
  /// storage key with no interval. Both ways out of that are worse than this
  /// one: deleting the readings too destroys blood work nobody asked to
  /// destroy, and keeping them degrades a number this app calls absolute. So
  /// a marker that still holds results is refused, and says how to proceed —
  /// the results are one screen up, each removable on its own.
  Future<void> _removeMarker(LabMarker m, int results) async {
    final l = AppLocalizations.of(context);
    if (results > 0) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(l?.healthStillHoldsResults(results, m.label) ??
            '${m.label} still holds $results '
                '${results == 1 ? 'result' : 'results'}. Remove those first — '
                'the marker is what labels them.'),
      ));
      return;
    }
    final ok = await confirmRemove(
      context,
      title: l?.healthRemoveMarkerQ(m.label) ?? 'Remove ${m.label}?',
      body: l?.healthRemoveMarkerBody ??
          'It leaves the marker list, so you can no longer log it. Nothing '
              'measured goes with it — you have no results under it.',
    );
    if (!ok || !mounted) return;
    await LocalDb.deleteLabMarkerDef(m.key);
    await _loadLabs();
  }

  /// A limit as written: rounding 0.74 to 0.7 would print another interval.
  String _num(double v) =>
      v == v.roundToDouble() ? v.round().toString() : '$v';

  /// Deliberately plain. Entering blood work is a rare, careful act; it does
  /// not need a designed flow, it needs the marker, the number and the date.
  Future<void> _addLab(BuildContext c, LabsData l) async {
    final loc = AppLocalizations.of(c);
    // Null while the user is naming a marker of their own.
    LabMarker? marker = l.markers.first;
    // The unit this marker was last logged in: a lab keeps printing the same.
    // Last logged, not last drawn: old reports get typed in too.
    String unitFor(LabMarker m) {
      final mine = l.results.where((r) => r['marker'] == m.key).toList()
        ..sort((a, b) => ((b['updated_at'] as num?) ?? 0)
            .compareTo((a['updated_at'] as num?) ?? 0));
      final last = mine.isEmpty ? '' : '${mine.first['unit'] ?? ''}'.trim();
      return m.otherUnits.any((u) => u.unit == last) ? last : m.unit;
    }

    var unitText = unitFor(l.markers.first);
    var ownName = '';
    var ownUnit = '';
    var lowText = '';
    var highText = '';
    // Plain strings, not controllers: the fields own theirs, so nothing here
    // is disposed while the dialog is still animating out.
    var valueText = '';
    var takenOnText = todayLabel();
    String? err;
    // The marker and date whose replacement has been warned about.
    String? replacing;

    // Checked in the dialog, so a bad entry keeps everything typed.
    // Strict, not DateTime.tryParse: that takes '20250101' and rolls
    // '2026-02-30' into March, and the raw text is the sort key and half the
    // primary key. A future draw is refused like the CSV import does: it is a
    // typo far more often than a real blood test.
    String? check() => Typed.of(valueText).value == null
        ? (loc?.healthValueMustBeNumber ??
            'The value needs to be a number on its own, without the unit. '
                'Nothing was saved.')
        : !isValidDayLabel(takenOnText.trim())
            ? (loc?.healthDateFormatError ??
                'The date needs to be YYYY-MM-DD. Nothing was saved.')
            : takenOnText.trim().compareTo(todayLabel()) > 0
                ? (loc?.healthDateInFuture ??
                    'That date is after today. Nothing was saved.')
                : null;

    String? checkOwn() {
      final name = ownName.trim();
      final key = customLabMarkerKey(name);
      if (key == 'custom_' || ownUnit.trim().isEmpty) {
        return loc?.healthOwnMarkerIncomplete ??
            'Your marker needs a name and a unit. Nothing was saved.';
      }
      for (final m in l.markers) {
        if (m.key == key ||
            m.label.toLowerCase() == name.toLowerCase() ||
            _markerName(m, m.label).toLowerCase() == name.toLowerCase()) {
          final taken = _markerName(m, m.label);
          return loc?.healthOwnMarkerTaken(taken) ??
              '$taken is already in the list. Nothing was saved.';
        }
      }
      final low = Typed.of(lowText), high = Typed.of(highText);
      final ranged = low.value != null &&
          high.value != null &&
          low.value! < high.value!;
      return ranged || (low.blank && high.blank)
          ? null
          : (loc?.healthOwnMarkerRangeError ??
              'The range needs two numbers, the lower one first, or leave '
                  'both blank. Nothing was saved.');
    }

    String shownUnit() => marker != null
        ? unitText
        : ownUnit.trim().isEmpty
            ? '…'
            : ownUnit.trim();

    final ok = await showDialog<bool>(
      context: c,
      animationStyle: sheetMotion(c),
      builder: (dc) => StatefulBuilder(
        builder: (dc, setLocal) => AlertDialog(
          title: Text(loc?.healthAddAResult ?? 'Add a result'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Unlabelled it announces only its current value — a marker
                // name, with no statement of what the field is.
                Semantics(
                  label: loc?.healthMarkerLabel ?? 'Marker',
                  child: DropdownButton<LabMarker?>(
                    isExpanded: true,
                    // a long name wraps at large text instead of being cut
                    itemHeight: null,
                    value: marker,
                    items: [
                      for (final m in l.markers)
                        DropdownMenuItem(
                          value: m,
                          child: Text(_markerName(m, m.label)),
                        ),
                      DropdownMenuItem(
                        value: null,
                        child: Text(loc?.healthOwnMarker ?? 'Your own marker'),
                      ),
                    ],
                    onChanged: (m) => setLocal(() {
                      marker = m;
                      if (m != null) unitText = unitFor(m);
                      err = null;
                    }),
                  ),
                ),
              // Keyed, because these come and go: without a key the field
              // below would take over what was typed here.
              if (marker == null) ...[
                TextFormField(
                  key: const ValueKey('own_name'),
                  initialValue: ownName,
                  onChanged: (s) => ownName = s,
                  inputFormatters: [LengthLimitingTextInputFormatter(60)],
                  decoration: InputDecoration(
                      labelText: loc?.healthOwnMarkerName ?? 'Marker name'),
                ),
                TextFormField(
                  key: const ValueKey('own_unit'),
                  initialValue: ownUnit,
                  onChanged: (s) => setLocal(() => ownUnit = s),
                  inputFormatters: [
                    LengthLimitingTextInputFormatter(kMaxLabUnitChars)
                  ],
                  decoration: InputDecoration(
                      labelText: loc?.healthUnitLabel ?? 'Unit'),
                ),
                TextFormField(
                  key: const ValueKey('own_low'),
                  initialValue: lowText,
                  onChanged: (s) => lowText = s,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                      labelText: loc?.healthOwnMarkerLow ??
                          'Lower limit (optional)'),
                ),
                TextFormField(
                  key: const ValueKey('own_high'),
                  initialValue: highText,
                  onChanged: (s) => highText = s,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                      labelText: loc?.healthOwnMarkerHigh ??
                          'Upper limit (optional)'),
                ),
              ] else if (marker!.otherUnits.isNotEmpty)
                Semantics(
                  label: loc?.healthUnitLabel ?? 'Unit',
                  child: DropdownButton<String>(
                    key: const ValueKey('unit'),
                    isExpanded: true,
                    itemHeight: null,
                    value: unitText,
                    items: [
                      for (final u in [
                        marker!.unit,
                        for (final o in marker!.otherUnits) o.unit,
                      ])
                        DropdownMenuItem(value: u, child: Text(u)),
                    ],
                    onChanged: (u) => setLocal(() => unitText = u ?? unitText),
                  ),
                ),
              TextFormField(
                key: const ValueKey('value'),
                onChanged: (s) => valueText = s,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                    labelText: loc?.healthValueUnit(shownUnit()) ??
                        'Value (${shownUnit()})'),
              ),
              TextFormField(
                key: const ValueKey('date'),
                initialValue: takenOnText,
                onChanged: (s) => takenOnText = s,
                decoration: InputDecoration(
                    labelText: loc?.healthDateDrawn ?? 'Date drawn (YYYY-MM-DD)'),
              ),
              if (err != null)
                Padding(
                  padding: const EdgeInsets.only(top: S.x2),
                  child: Text(err!,
                      style: TextStyle(color: Theme.of(dc).colorScheme.error)),
                ),
            ]),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.of(dc).pop(false),
                child: Text(loc?.actionCancel ?? 'Cancel')),
            TextButton(
                onPressed: () {
                  final e = (marker == null ? checkOwn() : null) ?? check();
                  final date = takenOnText.trim();
                  final markerKey = marker?.key ?? customLabMarkerKey(ownName);
                  final old = l.results.where((r) =>
                      r['marker'] == markerKey && r['taken_on'] == date);
                  final key = '$markerKey|$date';
                  if (e == null && old.isNotEmpty && replacing != key) {
                    // The store replaces on (marker, date): ask first.
                    replacing = key;
                    final value = _valueOf(marker, old.first,
                        (old.first['value'] as num).toDouble());
                    final unit = _unitOf(marker, old.first);
                    setLocal(() => err = loc?.healthLabReplaceWarning(
                            value, unit) ??
                        'You already have $value $unit for that date. Save '
                            'again to replace it.');
                  } else if (e == null) {
                    Navigator.of(dc).pop(true);
                  } else {
                    setLocal(() => err = e);
                  }
                },
                child: Text(loc?.actionSave ?? 'Save')),
          ],
        ),
      ),
    );

    if (ok != true || !mounted) return;
    final v = Typed.of(valueText);
    final date = takenOnText.trim();
    final own = marker == null;
    try {
      await LocalDb.putLabResult(
        marker: marker?.key ?? customLabMarkerKey(ownName),
        takenOn: date,
        value: v.value!,
        unit: own ? ownUnit.trim() : unitText,
        newMarker: own
            ? {
                'key': customLabMarkerKey(ownName),
                'label': ownName.trim(),
                'unit': ownUnit.trim(),
                'category': LabCategory.blood.name,
                'ref_low': Typed.of(lowText).value,
                'ref_high': Typed.of(highText).value,
              }
            : null,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(loc?.healthCouldNotSaveIt(e.toString()) ??
                'Could not save it: $e')));
      }
      return;
    }
    await _loadLabs();
  }
}

/// The profile map as it is now; null where no AppState is provided.
Map<String, dynamic>? _liveProfile(BuildContext c) {
  try {
    return c.select<AppState, Map<String, dynamic>?>((a) => a.user);
  } on ProviderNotFoundException {
    return null;
  }
}

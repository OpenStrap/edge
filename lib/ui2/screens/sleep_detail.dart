import 'package:flutter/foundation.dart' show DiagnosticPropertiesBuilder, DoubleProperty;
import '../skeleton/load_memory.dart';
import 'sleep_load.dart';
import '../skeleton/async_section.dart';
import '../skeleton/reading_actions.dart';
import '../../l10n/display_text.dart';
// SLEEP — one question, answered in three seconds, then revealed by scrolling.
//
// "How did my night go?" → what happened → how it compares to YOUR nights →
// what stood out → the signals underneath → the one thing to do tonight. Same
// screen, layered by scroll depth; there is no advanced mode to switch into.
//
// There is no sleep score. No composite exists in the pipeline, and inventing
// one here would mean choosing weights in a UI file. What replaces it is the
// comparison every "86" is a lossy summary of: last night against the middle
// half of the user's OWN recent nights, per measure, with the night count
// attached. A quartile band needs no thresholds, no population norms and no
// constants — it is the user's own distribution, so it cannot be wrong about
// somebody it was never fitted to.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:provider/provider.dart';

import '../../compute/vendor_sleep.dart' show vendorStagesReported;
import '../../data/day_label.dart';
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart' show displayDay;
import '../../l10n/decimal_text.dart';
import '../../state/app_state.dart';
import '../../state/locale_controller.dart';
import '../../state/prefs.dart';
import '../../state/vitals_only.dart';
import '../../models/activity_suggestion.dart' show ActivityKind;
import '../../models/metric.dart';
import '../profile/alarm.dart' show alarmDoor;
import '../profile/devices.dart' show DeviceFilter;
import '../profile/profile.dart' show ProfileAvatar;
import '../ui2.dart';
import 'coach.dart' show AskCoachRow;
import 'detected_activities.dart' show PendingReview, reviewText;
import 'home_screen.dart';
import 'investigate.dart';
import 'metric_detail.dart';
import 'naps.dart';
import 'rough_night.dart';
import '../../state/live_sleep_policy.dart' show LiveSleepResult;
import 'sleep_live_tap.dart';

/// Nights of history before a personal normal is claimed at all. Below this the
/// quartiles of three or four nights are noise wearing a band's clothing.
const _minNights = 7;

/// Nights before "your shortest night in N" is worth saying. A record inside a
/// week is a coincidence.
const _recordNights = 14;

/// How far back the comparison window reaches. Long enough to be stable, short
/// enough to still be "you lately" rather than "you last season".
const _window = 28;

/// Other sleep shorter than this is not worth a line under the total (the nap
/// detector's own floor is 15 min).
const _kOtherSleepMinMin = 15;

/// Minutes asleep in the day's periods that are not the main sleep. A period
/// with no known duration adds nothing (the stored total is absent then, and
/// the caller shows no line without it).
int _otherSleepMin(Object? periods) {
  if (periods is! List) return 0;
  var sum = 0;
  for (final p in periods.whereType<Map>()) {
    if (p['is_main'] == true) continue;
    sum += (p['duration_min'] as num?)?.round() ?? 0;
  }
  return sum;
}

/// The window a "Change the times" correction means. Each picked clock time
/// lands on whichever calendar day puts it nearest the time it corrects, so a
/// bedtime moved across midnight (23:50 → 00:20, or 00:30 → 23:40) stays on
/// the same night instead of jumping a whole day. A wake still at or before
/// the onset becomes the first `up` after it. `day + k` rather than adding a Duration:
/// calendar arithmetic across a possible DST boundary, not elapsed time.
/// A picker left on the measured clock time keeps the measured instant:
/// rebuilding it drops the seconds, and in a DST fall-back hour the local
/// wall time names two instants.
(DateTime, DateTime) correctedSleepWindow(
    DateTime onset, DateTime wake, TimeOfDay bed, TimeOfDay up,
) {
  DateTime nearest(DateTime ref, TimeOfDay t) {
    if (ref.hour == t.hour && ref.minute == t.minute) return ref;
    DateTime? best;
    for (var k = -1; k <= 1; k++) {
      final c = DateTime(ref.year, ref.month, ref.day + k, t.hour, t.minute);
      if (best == null ||
          c.difference(ref).abs() < best.difference(ref).abs()) {
        best = c;
      }
    }
    return best!;
  }

  final newOnset = nearest(onset, bed);
  // The picked wake is the first occurrence of `up` after the onset (the
  // measured instant when the clock is untouched and still follows it by less
  // than a day), never the occurrence nearest the old wake: after an overlong
  // live tap that put the wake a day late and stored a 32 h window.
  var newWake = wake;
  if (!(wake.hour == up.hour &&
      wake.minute == up.minute &&
      wake.isAfter(newOnset) &&
      wake.difference(newOnset).inHours < 24)) {
    newWake = newOnset;
    for (var k = 0; !newWake.isAfter(newOnset); k++) {
      newWake = DateTime(newOnset.year, newOnset.month, newOnset.day + k,
          up.hour, up.minute,
      );
    }
  }
  return (newOnset, newWake);
}

/// The window two picked clock times mean for a night with nothing measured:
/// it ends on [day], and the bedtime is the last [bed] before that wake.
/// [correctedSleepWindow] can't answer this: with only a placeholder to be
/// near, it put an afternoon bedtime on the day before.
(DateTime, DateTime) windowEndingOn(DateTime day, TimeOfDay bed, TimeOfDay up) {
  final wake = DateTime(day.year, day.month, day.day, up.hour, up.minute);
  final onset = DateTime(day.year, day.month, day.day, bed.hour, bed.minute);
  return (
    onset.isBefore(wake)
        ? onset
        : DateTime(day.year, day.month, day.day - 1, bed.hour, bed.minute),
    wake,
  );
}

/// A per-second label from the segmenter, or NULL for a second nobody watched.
///
/// `unobserved` is not a stage. The catch-all used to be `SleepStage.light`, so
/// every second the band never recorded was drawn — and read — as light sleep:
/// a three-hour hole came out as three hours of sleep. Null draws as a gap, and
/// an unrecognised label from an older bundle now goes the same way, which is
/// the honest direction to fail in.
SleepStage? _stageOf(Object? raw) => switch (raw?.toString()) {
      'wake' || 'awake' => SleepStage.awake,
      'rem' => SleepStage.rem,
      'deep' => SleepStage.deep,
      'light' || 'nrem' => SleepStage.light,
      _ => null,
    };

/// 15-minute bands. The stager sees a wrist, so "you fell asleep in 7 minutes"
/// is a precision nobody measured.
String _solBand(BuildContext c, double m) {
  final l = AppLocalizations.of(c);
  if (m < 15) return l?.sleepDetailSolUnder15 ?? 'under 15 minutes';
  if (m >= 60) return l?.sleepDetailSolOverHour ?? 'over an hour';
  final lo = (m ~/ 15) * 15;
  return l?.sleepDetailSolRange(lo, lo + 15) ?? '$lo–${lo + 15} minutes';
}

/// Two call sites drew this byte-identical card; one function so they cannot
/// drift apart.
Widget _noOvernightLines(BuildContext c) {
  final l = AppLocalizations.of(c);
  return StatusCard(
    l?.sleepDetailNoNightDataTitle ?? 'No overnight data',
    l?.sleepDetailNoNightDataBody ?? 'Not enough heart rate or breathing was recorded overnight to draw.',
    icon: LucideIcons.activity,
  );
}

/// Local noon of a 'YYYY-MM-DD' day, in epoch seconds — the stamp `getChart`
/// puts on that day's stored scalar. Used to cut the history at last night, so
/// a night is never compared against a window that contains itself.
int? _noonOf(String? day) => day == null
    ? null
    : (DateTime.tryParse('$day 12:00:00')?.millisecondsSinceEpoch ?? 0) ~/ 1000;

/// The middle half of the user's own nights, plus its median and its count.
///
/// Nearest-rank quartiles, no interpolation: with 20-odd samples the difference
/// is smaller than a minute and interpolation invents a value nobody slept.
/// Null below [_minNights] — the screen says so rather than drawing a band.
({double lo, double mid, double hi, int n})? _band(List<double> xs) {
  if (xs.length < _minNights) return null;
  final s = [...xs]..sort();
  double q(double f) => s[((s.length - 1) * f).round()];
  return (lo: q(.25), mid: q(.5), hi: q(.75), n: s.length);
}

String _pct(double v) => '${v.round()}%';

/// The efficiency gap in percentage points, in the reader's language. It is
/// glued in front of the localized lower/higher phrase, so an English unit
/// here left every other locale reading a half-English verdict.
String sleepEfficiencyDelta(AppLocalizations? l, double v) =>
    l?.sleepDetailPointsDelta('${v.round()}') ?? '${v.round()} percentage points';

/// A reading with its unit, in the display locale: metric detail prints the
/// same number through [displayFixed] and a translated unit, so a raw
/// "14.2 br/min" here showed a Russian user two different spellings of one
/// night.
@visibleForTesting
String sleepReadingText(AppLocalizations? l, num value, int places,
        String unit,
) =>
    '${displayFixed(value, places)} ${localizedText(l, unit)}';

/// SLP-13 — the three staged figures of a night, as the intervals they are.
///
/// Null when the night published no stage split. A night with no REM figure
/// (a band that folds REM into light) still has its light/deep split; its REM
/// interval is then not a measurement and is not shown. The half-widths come from
/// `stageIntervals`, which scales them by THIS night's own segmentation
/// confidence — a well-covered night gets a narrow range and one scraping the
/// observed floor gets a wide one. A missing confidence is the widest case, not
/// the narrowest: we do not know how well we saw the night, so we say the least.
({ana.StageInterval light, ana.StageInterval deep, ana.StageInterval rem})?
    _ranges(Map<String, dynamic> n) {
  final l = (n['light_min'] as num?)?.round();
  final d = (n['deep_min'] as num?)?.round();
  final r = (n['rem_min'] as num?)?.round();
  final t = (n['duration_min'] as num?)?.round();
  if (l == null || d == null || t == null) return null;
  return ana.stageIntervals(
    lightSec: l * 60,
    deepSec: d * 60,
    remSec: (r ?? 0) * 60,
    tstSec: t * 60,
    confidence: (n['stages_confidence'] as num?)?.toDouble() ?? 0.0,
  );
}

/// A stage interval as one label. Seconds in, because that is what the analytics
/// interval carries; `hm` wants minutes.
String _rangeText(ana.StageInterval i) =>
    '${nbsp(hm(i.loSec / 60))}–${nbsp(hm(i.hiSec / 60))}';

String _capitalise(String s) =>
    s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

class SleepData {
  final String? day;

  /// The night this screen opens on when nobody asked for one: the night
  /// `getToday` served (a held-over night before the first sync of the day
  /// or across a gap), else today. Tonight's plan belongs under this night
  /// and anything newer, and under nothing older. Comparing [day] against
  /// the wall-clock date instead hid the plan on the landing view every
  /// morning a night was held over.
  final String? latestDay;

  /// Every day this install has derived, newest first — what [DayNav] steers
  /// over. Empty in a fixture, which is why a golden shows no stepper.
  final List<String> days;

  final Map<String, dynamic> night;
  final Map<String, dynamic> timeline;
  final Metric need, debt, bedtime;

  /// The user's own recent nights, LAST NIGHT EXCLUDED, oldest→newest. Minutes
  /// for duration and deep, whole percent for efficiency, epoch seconds for
  /// onset. Empty until enough nights exist, which the screen renders as a
  /// [StatusCard] rather than as a comparison against nothing.
  final List<double> tstHistory, deepHistory, effHistory;
  final List<int> onsetHistory;

  /// The shape of last night, as the pipeline published it to `metric_series`.
  /// Not recomputed here: `_sleepRuns` in `onehz_pipeline.dart` owns where a run
  /// ends, and a second definition on this screen is how the hypnogram and the
  /// sentence under it start disagreeing.
  ///
  ///   * [unobservedMin] — minutes of the in-bed window nobody watched.
  ///   * [awakenings] — sustained wake runs, a FLOOR, never a total.
  ///   * [longestSleepMin] — the longest unbroken stretch; never bridges a hole.
  ///   * [solMin] — sleep-onset latency, and ONLY on a user-set window.
  final double? unobservedMin, awakenings, longestSleepMin, solMin;

  const SleepData({
    this.day,
    this.latestDay,
    this.days = const [],
    this.night = const {},
    this.timeline = const {},
    this.need = Metric.empty,
    this.debt = Metric.empty,
    this.bedtime = Metric.empty,
    this.tstHistory = const [],
    this.deepHistory = const [],
    this.effHistory = const [],
    this.onsetHistory = const [],
    this.unobservedMin,
    this.awakenings,
    this.longestSleepMin,
    this.solMin,
    this.deviceNights = const [],
  });

  bool get hasNight => night['duration_min'] is num;

  /// Whether tonight's need, debt and bedtime belong under this night. They
  /// come from today's cross-day rollup whichever night is selected, so on
  /// an older night they are not that night's numbers. Without [latestDay]
  /// (a fixture) the calendar decides.
  bool get isLatestNight {
    final d = day;
    if (d == null) return true;
    final top = latestDay;
    if (top != null) return d.compareTo(top) >= 0;
    return (daysBehind(_noonOf(d)) ?? 0) <= 0;
  }

  /// Stage samples for the painter — the segment list resampled onto a fixed
  /// number of columns so a four-hour segment and a four-minute one stay in
  /// proportion.
  List<SleepStage?> get stages => stagesOf(night);

  /// Each paired device's own staging of this night (`getDeviceNights`).
  final List<Map<String, Object?>> deviceNights;

  static List<SleepStage?> stagesOf(Map<String, Object?> night) {
    final pts = night['hypnogram'];
    if (pts is! List || pts.length < 2) return const [];
    final ts = <int>[], st = <SleepStage?>[];
    for (final e in pts) {
      if (e is Map && e['t'] is num) {
        ts.add((e['t'] as num).round());
        st.add(_stageOf(e['stage']));
      }
    }
    if (ts.length < 2) return const [];
    final t0 = ts.first, t1 = ts.last;
    if (t1 <= t0) return const [];
    const cols = 240;
    return [
      for (var i = 0; i < cols; i++)
        st[_indexAt(ts, t0 + ((t1 - t0) * i / cols).round())],
    ];
  }

  /// The stage at second [t], read from the night's own timestamped
  /// boundaries rather than from the 240-column resample [stagesOf] draws, so a
  /// one-second step across a boundary changes the stage. `known` is false when
  /// the night carries no staging at all; a stretch the band did not observe is
  /// known, with a null stage.
  static (bool, SleepStage?) stageAt(Map<String, Object?> night, int t) {
    final pts = night['hypnogram'];
    if (pts is! List) return (false, null);
    final ts = <int>[], st = <SleepStage?>[];
    for (final e in pts) {
      if (e is Map && e['t'] is num) {
        ts.add((e['t'] as num).round());
        st.add(_stageOf(e['stage']));
      }
    }
    if (ts.length < 2) return (false, null);
    return (true, st[_indexAt(ts, t)]);
  }

  static int _indexAt(List<int> ts, int t) {
    var lo = 0;
    for (var i = 0; i < ts.length; i++) {
      if (ts[i] <= t) lo = i;
    }
    return lo;
  }

  /// The trailing [_window] values of a stored scalar series, with any point
  /// dated on or after [cut] dropped.
  static List<double> _trailing(Object? chart, int? cut, {double scale = 1}) {
    final pts = [
      for (final p in pointsOf(chart))
        if (cut == null || p.t < cut) p.v * scale,
    ];
    return pts.length <= _window ? pts : pts.sublist(pts.length - _window);
  }

  /// One stored scalar for ONE day. `metric_series` stamps a day at local noon,
  /// which is exactly what [_noonOf] builds, so this is an equality match rather
  /// than a nearest-point search.
  static double? _on(Object? chart, int? noon) {
    if (noon == null) return null;
    for (final p in pointsOf(chart)) {
      if (p.t == noon) return p.v;
    }
    return null;
  }

  /// [timeline] with the part of the night before midnight in front. A day's
  /// lanes start at its own midnight; a night that began earlier has its first
  /// hours on the day before. Not skin temperature: each day's line is a
  /// difference from that day's own median, so two days don't join.
  static Future<Map<String, dynamic>> _withEveningBefore(LocalRepository repo,
      Map<String, dynamic> timeline, Object? onset) async {
    final start = timeline['day_start'];
    if (start is! num || onset is! num || onset >= start) return timeline;
    final d = DateTime.fromMillisecondsSinceEpoch(start.toInt() * 1000);
    final evening = dayLabelOf(DateTime(d.year, d.month, d.day - 1));
    final Map<String, dynamic> before;
    try {
      before = await repo.getDayTimeline(evening);
    } catch (e) {
      debugPrint('sleep detail: evening before not read: $e');
      return timeline;
    }
    if (before['date'] != evening) return timeline;
    List<Object?> joined(String key) {
      final own = timeline[key] is List ? timeline[key] as List : const [];
      // The sleep-only HRV line already starts at the onset.
      final end = switch (own.firstOrNull) {
        {'t': final num first} when first < start => first,
        _ => start,
      };
      return [
        for (final e in before[key] is List ? before[key] as List : const [])
          if (e is Map && e['t'] is num && e['t'] >= onset && e['t'] < end) e,
        ...own,
      ];
    }

    return {
      ...timeline,
      for (final key in const ['hr', 'hrv', 'resp']) key: joined(key),
    };
  }

  static Future<SleepData> load(LocalRepository repo, {String? want,
    void Function(SleepSection, SleepData)? onSection,
    void Function(SleepSection)? onSectionFailed,
  }) async {
    final today = await repo.getToday();
    // THE NIGHT `getToday` ACTUALLY SERVED. Home's Sleep card is that night, so
    // tapping it has to open that night. Resolving on `today_day` alone opened
    // a day that has a day_result but no night — wear the band all day with it
    // off overnight and the card said "7h 04m" while this screen answered "No
    // night to show" about the same tap.
    final days = await repo.availableDays();
    // #638 adds a SECOND night to the payload: while today's drain is still
    // arriving, `sleep_provisional` is today's own night and `showing_prior_
    // overnight` still holds the last scored one. Home draws its ring from
    // the provisional night, so the tap has to open TODAY; the held-over night
    // is not the night the user just looked at.
    final todayDay = (today['status'] as Map?)?['today_day']?.toString();
    final prefer = provisionalSleepOf(today).value != null
        ? todayDay
        : heldOverNightOf(today) ?? todayDay;
    final latest = pickDay(days, null, prefer);
    final day = pickDay(days, want, prefer);
    if (day == null) return SleepData(days: days, latestDay: latest);

    onSection?.call(SleepSection.dates,
        SleepData(day: day, latestDay: latest, days: days));
    final night = await repo.getDaySleepV2(day);
    onSection?.call(SleepSection.night,
        SleepData(day: day, latestDay: latest, days: days, night: night));
    var deviceNights = const <Map<String, Object?>>[];
    var timeline = const <String, dynamic>{};
    var signalsFailed = false;
    try {
      try {
        deviceNights = await repo.getDeviceNights(day);
      } on UnimplementedError {
        // A repository without per-device nights: ours only.
      }
      timeline = await _withEveningBefore(
          repo, await repo.getDayTimeline(day), night['onset_ts']);
    } catch (_) {
      if (onSectionFailed == null) rethrow;
      signalsFailed = true;
      onSectionFailed(SleepSection.signals);
    }
    if (!signalsFailed) {
      onSection?.call(SleepSection.signals, SleepData(
        day: day, latestDay: latest, days: days, night: night,
        timeline: timeline, deviceNights: deviceNights,
      ));
    }

    var need = Metric.empty;
    var debt = Metric.empty;
    var bedtime = Metric.empty;
    var tst = const <double>[];
    var deep = const <double>[];
    var eff = const <double>[];
    var onsets = const <int>[];
    double? unobserved, wakeups, longest, sol;
    try {
      final cd = await repo.getInsights();
      final coach = cd['sleep_coach'];
      final needEnv = coach is Map ? coach['need'] : null;
      final needSec = envValue(needEnv)?['need_sec'] as num?;
      final debtEnv = cd['sleep_debt'];
      final debtH = envValue(debtEnv)?['debt_hours'] as num?;
      final bedEnv = coach is Map ? coach['bedtime'] : null;
      need = envMetric(needEnv, needSec == null ? null : needSec / 60, unit: 'min');
      debt = envMetric(debtEnv, debtH == null ? null : debtH * 60, unit: 'min');
      bedtime = envMetric(bedEnv, envValue(bedEnv)?['bedtime_min_of_day'] as num?);

      // Personal history for the comparisons. These are `metric_series` reads —
      // one small row per day per key — not day bundles, so the whole comparison
      // costs three scalar queries and one window query rather than 28 payload
      // decodes.
      final cut = _noonOf(day);
      tst = _trailing(await repo.getChart('sleep'), cut);
      deep = _trailing(await repo.getChart('deep'), cut);
      // Stored as whole percent; the night's own `efficiency` is 0…1.
      eff = _trailing(await repo.getChart('efficiency'), cut);
      // The shape of THIS night. Four scalar series, read for one day each — the
      // day bundle's `accounting` carries the same figures but `_daySleep` does
      // not re-export them, and metric_series is one row per day per key.
      unobserved = _on(await repo.getChart('unobserved_min'), cut);
      wakeups = _on(await repo.getChart('awakenings'), cut);
      longest = _on(await repo.getChart('longest_sleep_min'), cut);
      sol = _on(await repo.getChart('sol_min'), cut);
      // The nights BEFORE this one, like the series above. The newest nights
      // overall would compare a past night against nights that came after it.
      final wins = await repo.sleepWindows(days: _window, before: day);
      onsets = <int>[
        for (final w in wins.reversed)
          if (w['onset_ts'] is num) (w['onset_ts'] as num).round(),
      ];
    } catch (_) {
      if (onSectionFailed == null) rethrow;
      onSectionFailed(SleepSection.history);
    }

    return SleepData(
      day: day,
      latestDay: latest,
      days: days,
      night: night,
      timeline: timeline,
      need: need,
      debt: debt,
      bedtime: bedtime,
      tstHistory: tst,
      deepHistory: deep,
      effHistory: eff,
      onsetHistory: onsets,
      unobservedMin: unobserved,
      awakenings: wakeups,
      longestSleepMin: longest,
      solMin: sol,
      deviceNights: deviceNights,
    );
  }
}

/// What the Sleep stepper stores for [day]: null when it is the newest night
/// on offer, so the screen keeps following the newest night. The tab lives in
/// the shell's IndexedStack and is never disposed — stepping back a night and
/// forward again stored that night's literal date, and the next morning's
/// sync reloaded onto it, so the tab sat on yesterday's night until the
/// arrows were touched again.
String? sleepStepperDay(String day, String? latestDay) =>
    day == latestDay ? null : day;

/// What the Sleep screen stores for its night once a correction to [edited]
/// has re-derived. The edit pins [edited] so the reload can't wander to
/// another night, but on the tab that pin is never cleared by anything else:
/// once a newer night arrived the tab stayed on the corrected one and lost
/// the sleep plan, until the arrows were touched. So the pin is released when
/// the edited night is still the newest one. A night the user stepped to
/// meanwhile ([current] != [edited]) is left alone.
String? sleepDayAfterOverride(
        String? current, String edited, String? latestDay,
) =>
    current == edited ? sleepStepperDay(edited, latestDay) : current;

/// The scrub card's skin-temperature reading. The timeline value is a
/// deviation from the day's median: raw sensor counts on gen4, with no °C
/// behind them, and °C on gen5. Printed bare as "-12.40" beside "52 bpm" it read
/// as a twelve-degree drop, so it carries an explicit sign and no padding
/// past the precision it actually has, with the display locale's decimal mark
/// like the readings beside it.
@visibleForTesting
String sleepScrubTempDelta(num v) {
  final s = displayFixed(v.abs(), 1);
  if ((v.abs() * 10).round() == 0) return '±$s';
  return v < 0 ? '−$s' : '+$s';
}

/// Seconds either side of the scrubbed instant that the skin-temperature cell
/// medians over. The same tolerance the single-sample lookup uses, so a point
/// that showed a value still does — only steadier.
const int kSleepScrubTempWindowSec = 900;

/// The scrub card's skin-temperature value, smoothed. A single scrubbed sample
/// of the raw ADC deviation is noisy and jumps between neighbouring instants,
/// which reads as an alarming °C swing it is not (#1172). Return the MEDIAN of
/// the samples within [window] of [t] — a steadier, still-honest deviation of
/// real samples, no imputation. Null when none are in range (so a gap still
/// reads as a dash); a lone sample returns itself, so nothing that showed
/// before now vanishes.
@visibleForTesting
num? sleepScrubTempSmoothed(Object? timeline, int t,
    {int window = kSleepScrubTempWindowSec}) {
  if (timeline is! List) return null;
  final vals = <num>[];
  for (final e in timeline) {
    if (e is Map && e['t'] is num && e['v'] is num) {
      if (((e['t'] as num).round() - t).abs() <= window) {
        vals.add(e['v'] as num);
      }
    }
  }
  if (vals.isEmpty) return null;
  vals.sort();
  final n = vals.length;
  return n.isOdd ? vals[n ~/ 2] : (vals[n ~/ 2 - 1] + vals[n ~/ 2]) / 2;
}

class SleepDetail extends StatefulWidget {
  final SleepData? data;

  /// The night to open. Null means last night — which is what every caller
  /// passed before this existed and what the stepper starts from.
  final String? day;

  /// The Sleep tab's root rather than a pushed screen: a tab header with the
  /// profile avatar instead of a back arrow, pull to re-read, and [footer]
  /// (alarm and body clock) under the night.
  final bool embedded;
  final List<Widget> footer;

  /// Rendered above [footer], and only while the night on screen is the
  /// latest one. The sleep plan is advice for tonight; under a night stepped
  /// back to two weeks ago it read as that night's advice.
  final List<Widget> todayFooter;

  const SleepDetail(
      {super.key,
      this.data,
      this.day,
      this.embedded = false,
      this.footer = const [],
      this.todayFooter = const [],
      this.fixWindow,
  });

  /// An in-bed stretch too long to save as it is: the pickers open on it.
  final LiveSleepResult? fixWindow;

  @override
  State<SleepDetail> createState() => _SleepDetailState();
}

class _SleepDetailState extends State<SleepDetail> with RevisionReload {
  /// The wake tap's message lives in the tap's own state, and saving the night
  /// rebuilds this screen in another shape: the key carries it over.
  final _liveTapKey = GlobalKey();

  /// Once on top, tonight stays there for this visit, so ending the sleep does
  /// not move the card, and its message, away from the tap.
  bool _tonightOnTop = false;

  /// A pushed copy lives for one look. The tab is kept alive by the shell, so
  /// it has to re-read when a sync or a derive lands.
  @override
  bool get revisionReloads => widget.embedded && widget.data == null;

  @override
  void reload() => _model.refresh(LoadCause.background);

  late final _model = SleepLoad(
    repo: () => repoOf(context),
    app: () => context.read<AppState?>(),
    settings: () => [
      VitalsOnlyMode.instance.on,
      Localizations.maybeLocaleOf(context)?.toLanguageTag() ?? '',
    ],
    observation: (repo, day) async =>
        Prefs.getString(kRoughNightDismissed, '') == day
            ? null
            : loadRoughNight(repo, day, c: context),
    day: widget.day,
    handed: widget.data,
  )..addListener(_nightChanged);

  String? _shownDay;
  void _nightChanged() {
    final day = _model.dates.day;
    if (_shownDay != day) {
      _shownDay = day;
      _scrubT.value = null;
      _staging = null;
    }
    if (_overrideWaiting &&
        !_model.loading &&
        !_model.failed &&
        _model.night?.day == _overrideWaitingDay &&
        _model.night?.night['has_sleep'] == true) {
      _overrideWaiting = false;
      _overrideFailed = null;
    }
  }

  String? get _day => _model.day;
  bool get _failed => _model.failed;
  SleepData? get _d => _model.night;

  /// The pushed screen's scaffold, or the tab's own header and footer.
  Widget _frame(BuildContext c, String title, List<Widget> body,
      {String sub = '',
  }) {
    final nav = _model.dates;
    final content = <Widget>[
      ...dayNavRow(_day ?? nav.latestDay ?? nav.day, nav.days, _goDay),
      ReadingActions(
        failed: _failed ||
            _model.section(SleepSection.observation) is SectionFailed,
        showBack: _day != null,
        accent: C.domSleep,
        backLabel: AppLocalizations.of(c)?.homeBackToToday ?? 'Back to today',
        onBack: () {
          final latest = nav.latestDay;
          if (latest != null) _goDay(latest);
        },
        onRetry: () => _model.refresh(LoadCause.retry),
      ),
      ...body,
    ];
    Widget status(Widget child) => LoadingStatus(pending: _model.loading, failed: _failed,
      query: _model.request, userInitiated: _model.cause.requested, label: title, child: child,
    );
    if (!widget.embedded) {
      return status(detailScaffold(c, title, content, sub: sub));
    }
    final p = P.of(c);
    return status(RefreshIndicator(
      onRefresh: () => _model.refresh(LoadCause.pullToRefresh),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(S.x4, S.x4, S.x4, S.x16),
        children: [
          ScreenTitle(title,
              trailing: const ProfileAvatar(accent: C.domSleep),
            ),
          if (sub.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: S.x1, bottom: S.x2),
              child: Text(sub, style: F.over.copyWith(color: p.ink3)),
            ),
          ...content,
          if (!_failed && (Shown.data<SleepData>(c, SleepSection.night)?.isLatestNight ?? _day == null))
            Slow(section: SleepSection.night, child: Fast(child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: widget.todayFooter,
            ))),
          for (final item in widget.footer) Fast(child: item),
        ],
      ),
    ),
    );
  }

  Widget _values(Widget child) => Slow(section: SleepSection.night, child: child);

  bool _saving = false; // an override write + its forced re-derive is in flight
  /// The instant both night charts have selected, in epoch seconds. One value
  /// for both: a device's night and ours can have different bounds, so a
  /// fraction of one is a different time on the other. A chart whose night does
  /// not contain the instant shows no cursor.
  ///
  /// A notifier, so a scrub rebuilds only the two charts and their panels.
  final _scrubT = ValueNotifier<int?>(null);

  /// Whose staging the hypnogram shows: null for ours, else a device id from
  /// [SleepData.deviceNights].
  String? _staging;

  /// Why the last correction did not take. Null when it did.
  String? _overrideFailed;

  /// The night [_overrideFailed] is about. The tab can move to a newer night
  /// without a tap once the edit's pin is released, and the notice must not
  /// follow it there.
  String? _overrideFailedDay;

  /// The night a correction notice on screen belongs to: the shown night, else
  /// the selected one, else today, which is where a window typed on a day with
  /// no row is stored.
  String _noticeNight(SleepData d) => d.day ?? _model.day ?? todayLabel();

  /// [_overrideFailed], when it is about the night [d] shows.
  String? _noticeFor(SleepData d) =>
      _overrideFailedDay == _noticeNight(d) ? _overrideFailed : null;

  /// [_overrideFailed] holds "saved, waiting for the band", not a failure.
  bool _overrideWaiting = false;
  String? _overrideWaitingDay;

  @override
  void initState() {
    super.initState();
    VitalsOnlyMode.instance.addListener(_onNoScores);
    if (widget.data == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _model.refresh(LoadCause.initial);
        if (widget.fixWindow case final r?) _fixLive(r);
      });
    }
  }

  void _onNoScores() {
    if (widget.data == null) reload();
    setState(() {});
  }

  @override
  void dispose() {
    VitalsOnlyMode.instance.removeListener(_onNoScores);
    _model.dispose();
    _scrubT.dispose();
    super.dispose();
  }

  // `_rough` bakes `AppLocalizations` strings into `knows`/`moved` at load
  // time (see `loadRoughNight`), so a language switch while this screen is
  // alive would otherwise leave the rough-night card showing the old locale
  // until the user steps to another day. Sentinel so the system-default
  // locale (`code == null`) is not mistaken for "never seen yet" on the first
  // pass — same fix as `RevisionReload`/`DayTimelineScreen`.
  static const Object _localeUnset = Object();
  Object? _seenLocale = _localeUnset;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (revisionReloads) return;
    final Object localeKey;
    try {
      final code = context.watch<LocaleController>().code;
      localeKey = code ?? Localizations.localeOf(context);
    } catch (_) {
      return;
    }
    if (identical(_seenLocale, _localeUnset)) {
      _seenLocale = localeKey;
    } else if (_seenLocale != localeKey && widget.data == null) {
      _seenLocale = localeKey;
      _model.refresh(LoadCause.dependencies);
    }
  }

  @override
  void debugFillProperties(DiagnosticPropertiesBuilder properties) {
    super.debugFillProperties(properties);
    properties.add(DoubleProperty('estimatedReadMs', LoadMemory.local.estimate('sleep:duration'),
      ),
    );
  }

  void _goDay(String day) {
    _overrideFailed = null;
    _overrideWaiting = false;
    _model.showDay(day);
  }

  @override
  Widget build(BuildContext c) => ShownScope(source: _model, builder: _build);

  Widget _build(BuildContext c) {
    final d = Shown.data<SleepData>(c, SleepSection.night) ?? const SleepData();
    final signals = Shown.data<SleepData>(c, SleepSection.signals);
    final history = Shown.data<SleepData>(c, SleepSection.history);
    final signalsReady = _model.section(SleepSection.signals) is SectionValue;
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final title = l?.sleepDetailNavTitle ?? 'Sleep';
    if (Shown.waiting(c, SleepSection.night) && !Shown.has(c, SleepSection.night)) {
      final sub = _model.dates.days.length < 2
          ? dayNavLabel(_day ?? _model.dates.day, l).toUpperCase()
          : '';
      return _frame(c, title, sub: sub, [
        _answer(c, p, const SleepData(), const {}),
        const SizedBox(height: S.x3),
        _night(c, p, const SleepData(), const {}),
        ..._napsButton(c, l, _day ?? _model.dates.day),
      ]);
    }

    if (_failed && !Shown.has(c, SleepSection.night)) {
      return _frame(c, title, [
        Text(l?.wellnessLoadFailedTitle ?? 'This could not be read',
            style: F.body.copyWith(color: p.ink2)),
        const SizedBox(height: S.x2),
        _answer(c, p, const SleepData(), const {}),
      ]);
    }

    if (isEvening(DateTime.now()) || _inBed(c)) _tonightOnTop = true;

    if (!d.hasNight) {
      // "No night" also covers a night the user REJECTED outright (edge#248):
      // staging was skipped on purpose, so this day has no window at all — but
      // that must stay reversible the same way any other override is.
      final rejectedDay = d.day;
      // A day with no row at all (nothing synced yet) still takes a typed
      // window; the row waits for the band.
      final doorDay = d.day ?? todayLabel();
      final rejected =
          (d.night['sleep_source'] as String?) == 'rejected' && rejectedDay != null;
      return _frame(c, title, [
        if (d.isLatestNight) _tonight(c, p, history),
        const SizedBox(height: S.x4),
        // A day CAN be in `availableDays` and still hold no night — the band
        // was worn through the day and off overnight. Stepping onto one of
        // those says so and leaves the stepper above it, so it is a day you
        // walk off rather than a dead end.
        StatusCard(
          rejected
              ? (l?.sleepDetailRejectedTitle ?? 'Marked as not sleep')
              : (l?.sleepDetailNoNightTitle ?? 'No night to show'),
          rejected
              ? (l?.sleepDetailRejectedBody ??
                  'You told us this stretch was not sleep, so nothing is '
                      'scored for it.')
              : (_userWindowEmpty(d.night, l) ??
                  _autoNightUnrecorded(d.night, l) ??
                  l?.sleepDetailNoNightBody ??
                  'No stretch of band recordings long enough to score.'),
          fix: rejected ? '' : (l?.sleepDetailNoNightFix ??
              'Wear your device overnight and sync in the morning'),
          icon: rejected ? LucideIcons.undo2 : LucideIcons.moon,
        ),
        // Undo goes back to automatic, which needs the whole night window.
        // "I was asleep" does not: a bedtime after midnight still lands, and
        // the write is refused (and said so) when it doesn't.
        // Never recorded (not pruned) is not a dead end: the typed window
        // is stored and applied when the band syncs, so that falls through
        // to the button below.
        if (rejectedDay != null &&
            ((!_model.correctable && (rejected || _model.recordingsPruned)) ||
                (rejected && !_model.wholeNightKept))) ...[
          // Uncorrectable with nothing ever recorded (a fresh install, a
          // night without the band) offers no button and says nothing more:
          // the card above already says why there is no night. "No longer on
          // the phone" is only true once the prune has actually run past it;
          // a rejected night was recorded by definition.
          if (_model.correctable) ...[
            const SizedBox(height: S.x2),
            _eveningPrunedNote(c, l),
          ] else if (rejected || _model.recordingsPruned) ...[
            const SizedBox(height: S.x2),
            _uncorrectableNote(c, l),
          ],
        ] else if (rejected) ...[
          const SizedBox(height: S.x2),
          TextButton(
            onPressed: _saving ||
                    _model.loading ||
                    Shown.waiting(c, SleepSection.night) ||
                    !_model.correctable
                ? null
                : () => _clearWindow(rejectedDay),
            child: Text(
                l?.sleepDetailUndoRejection ?? 'Undo — go back to automatic',
            ),
          ),
          if (!_saving && _noticeFor(d) != null)
            StatusCard(
              l?.sleepDetailCorrectionFailedTitle ??
                  'That correction has not been applied',
              _noticeFor(d)!,
              icon: LucideIcons.triangleAlert,
            ),
        ] else ...[
          // A night the detector missed is the other half of "it got it
          // wrong": the same manual window a mis-staged night gets, stored as
          // an override so every later re-analysis stages from it.
          const SizedBox(height: S.x2),
          TextButton(
            // A new window can wait for a first sync. Pruned nights are
            // excluded above and the write checks the chosen times again.
            onPressed: _saving || _model.loading || _failed
                ? null
                : () => _addWindow(doorDay),
            child: Text(l?.sleepDetailIWasAsleep ?? 'I was asleep'),
          ),
          if (!_model.wholeNightKept && _model.correctable) _eveningPrunedNote(c, l),
          if (_saving)
            Semantics(
              container: true,
              liveRegion: true,
              child: Text(l?.sleepDetailReanalysing ?? 'Re-analysing the night…',
                  style: F.cap.copyWith(color: P.of(c).ink3),
              ),
            ),
          if (!_saving && _noticeFor(d) != null)
            Semantics(
              container: true,
              liveRegion: true,
              child: StatusCard(
                _overrideWaiting
                    ? (l?.sleepDetailWindowWaitingTitle ?? 'Saved')
                    : l?.sleepDetailCorrectionFailedTitle ??
                        'That correction has not been applied',
                _noticeFor(d)!,
                icon: _overrideWaiting ? LucideIcons.clock : LucideIcons.triangleAlert,
              ),
            ),
        ],
        // A day with no main-sleep window can still have naps — worn all
        // day, off overnight, or a rejected night — so this door to the naps
        // screen does not live inside the window card.
        ..._napsButton(c, l, d.day),
      ]);
    }

    final n = d.night;
    final tonightFirst = d.isLatestNight && _tonightOnTop;
    final unusual = _unusual(c, p, history ?? d, n);
    final usual = history == null ? null : _versusUsual(c, p, history, n);

    // The stepper names the night, so the nav bar does not say it twice. With
    // one night on disk there is no stepper, and then the subtitle is the only
    // thing that dates the screen, so it names the day the way the stepper
    // would rather than printing the raw yyyy-MM-dd key.
    return _frame(c, title,
        sub: d.days.length < 2 ? dayNavLabel(_day ?? d.day, l).toUpperCase() : '', [
      // In the evening, and while in bed, tonight comes before last night.
      if (tonightFirst) ...[
        _tonight(c, p, history),
        const SizedBox(height: S.x4),
      ],

      // ── 1 · THE ANSWER ──
      _answer(c, p, d, n),

      // ── 2 · THE NIGHT ITSELF ──
      const SizedBox(height: S.x3),
      // Ours, or any paired device's own staging of the same night — shown
      // side by side as alternatives, never merged.
      if (d.deviceNights.isNotEmpty) ...[
        _values(DeviceFilter(
          allLabel: 'OpenStrap',
          showWithOne: true,
          options: [
            for (final dn in d.deviceNights)
              (
                deviceId: dn['device_id'] as String,
                label: (dn['label'] as String?) ?? 'Device',
                selectable: true,
                reason: null,
              ),
          ],
          selected: _staging,
          onSelect: (id) => setState(() {
            _staging = id;
            _scrubT.value = null;
          }),
        ),
          ),
        const SizedBox(height: S.x2),
      ],
      if (_deviceNight(d) case final dn?)
        _night(c, p, d, dn, device: dn)
      else
        _night(c, p, d, n),

      // ── 2b · WHOSE WINDOW IS THIS ──
      ...?_windowCard(c, p, d, n)?.map(_values),
      ..._napsButton(c, l, d.day),

      // ── TONIGHT ──
      // Tonight's need, debt and bedtime come from today's cross-day rollup
      // whichever night is selected, so on a past night they are not that
      // night's numbers.
      if (d.isLatestNight && !tonightFirst) _tonight(c, p, history),
      // A held-over night is the latest one, and still not last night.
      _values(AskCoachRow(d.day == null || d.day == todayLabel()
          ? (l?.askCoachSleep ?? 'How was last night against my usual?')
          : (l?.askCoachSleepDay(displayDay(d.day, l)) ??
              'How was my sleep on ${displayDay(d.day, l)} against my usual?'))),

      // ── 3 · WHAT IT WAS MADE OF ──
      Section(l?.sleepDetailStagesSection ?? 'Stages',
          _stages(c, p, _deviceNight(d) ?? n, device: _deviceNight(d) != null),
        ),

      // ── 4 · AGAINST THE USER'S OWN NIGHTS ──
      if (history == null || usual != null)
        Section(l?.sleepDetailVersusUsualSection ?? 'Against your usual',
          Slow(section: SleepSection.history, memoryId: 'sleep-history',
            label: l?.sleepDetailVersusUsualSection ?? 'Against your usual',
            // Pending: the card's own shape (nothing read), masked by the Slow,
            // not a blank box. A failed read keeps its dash.
            child: usual ?? (Shown.failed(c, SleepSection.history)
                ? const Text('—')
                : (_versusUsual(c, p, const SleepData(), n) ??
                    const SizedBox(height: 96))),
          ),
        ),

      // ── 5 · WHAT STOOD OUT ──
      // Named after the night the nav bar is already showing. "Unusual last
      // night — Nothing stood out." is a present-tense all-clear, and it was
      // printed over a night that could be days old.
      if (unusual != null)
        Section(
            (daysBehind(_noonOf(_day ?? d.latestDay ?? d.day)) ?? 0) <= 0
                ? (l?.sleepDetailUnusualLastNight ?? 'Unusual last night')
                : (l?.sleepDetailUnusualOnDay(prettyDay(_day ?? d.latestDay ?? d.day, l),
                      ) ??
                    'Unusual on ${prettyDay(_day ?? d.latestDay ?? d.day, l)}'),
            _values(unusual),
          ),

      // ── 6 · THE SIGNALS UNDERNEATH ──
        Section(l?.sleepDetailOvernightSection ?? 'Overnight signals',
          Slow(section: SleepSection.signals, memoryId: 'sleep-signals',
            label: l?.sleepDetailOvernightSection ?? 'Overnight signals',
            child: signals == null
                ? (Shown.failed(c, SleepSection.signals)
                    ? const Text('—')
                    : _overnight(c, p, const SleepData()))
                : ExcludeSemantics(
                    excluding: !signalsReady,
                    child: IgnorePointer(
                      ignoring: !signalsReady,
                      child: _overnight(c, p, signals),
                    ),
                  ),
          ),
        ),

      const SizedBox(height: S.x5),
      // The night this screen is steered to, not the newest one. Dropping it
      // meant stepping back to Tuesday and then tapping Nerd stats landed
      // on last night — the same numbers every time, whichever day you
      // came from.
      _values(investigateRow(
          c, () => go(c, Investigate('sleep', day: _day ?? d.day)),
          ),
        ),
    ],
    );
  }

  /// Total sleep, when it ran, and the two ratios that qualify it. Everything
  /// here is measured; nothing is a judgement.
  Widget _answer(BuildContext c, P p, SleepData d, Map<String, dynamic> n) {
    final l = AppLocalizations.of(c);
    final tst = n['duration_min'] as num?;
    final eff = n['efficiency'] as num?;
    final inBed = n['in_bed_min'] as num?;
    final waiting = Shown.waiting(c, SleepSection.night);
    final allDay = n['total_asleep_min'] as num?;
    // Other sleep is read off the same bounded periods the total is summed from,
    // not `total - duration_min`: a main period clamped on read would otherwise
    // hide real naps.
    final other = _otherSleepMin(n['periods']);
    final from = clockOfTs(n['onset_ts'] as num?);
    final to = clockOfTs(n['wake_ts'] as num?);
    // Wall clock minus the minutes nobody watched. `efficiency_pct` has always
    // divided by this, so on a night with a hole the honest denominator just
    // read as a worse night unless the screen says which window it is.
    final unobserved = d.unobservedMin;
    final watched = (inBed == null || unobserved == null || unobserved <= 0)
        ? null
        : math.max(0, inBed - unobserved);
    return Surface(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _values(Figure(
              _failed && !Shown.has(c, SleepSection.night) ? '?' : hm(tst), style: F.n48.copyWith(color: p.ink),
            ),
          ),
        const SizedBox(height: S.x1),
        Text(l?.sleepDetailTotalSleep ?? 'Total sleep',
            style: F.cap.copyWith(color: p.ink3),
          ),
        // A second sleep or naps the same day. Absent total stays absent: an
        // unjudged nap day publishes no total, so nothing is claimed here.
        if (allDay != null && other >= _kOtherSleepMinMin) ...[
          const SizedBox(height: S.x2),
          _values(Figure(
              l?.sleepDetailOtherSleep(hm(other), hm(allDay)) ??
                  'Plus ${hm(other)} of other sleep, ${hm(allDay)} in all',
              style: F.body.copyWith(color: p.ink2),
              ),
            ),
        ],
        if (from.isNotEmpty && to.isNotEmpty) ...[
          const SizedBox(height: S.x4),
          Row(children: [
            Icon(LucideIcons.moon, size: 15, color: p.ink3),
            const SizedBox(width: S.x2),
            Flexible(
              child: _values(Figure('$from → $to',
                  style: F.body
                      .copyWith(color: p.ink, fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
            ),
          ],
            ),
        ],
        if (waiting || inBed != null || eff != null) ...[
          const SizedBox(height: S.x4),
          InlineMetrics([
            if (waiting || inBed != null) (l?.sleepDetailInBed ?? 'IN BED', hm(inBed), C.indigo),
            if (watched != null)
              (l?.sleepDetailRecorded ?? 'RECORDED', hm(watched), C.sky),
            if (waiting || eff != null)
              (watched == null
                  ? (l?.sleepDetailAsleepOfThat ?? 'ASLEEP OF THAT')
                  : (l?.sleepDetailAsleep ?? 'ASLEEP'),
                  eff == null ? Figure.absent : _pct(eff * 100), C.green,
                  ),
          ], section: SleepSection.night,
            ),
        ],
        if (watched != null) ...[
          const SizedBox(height: S.x3),
          _values(Figure(
            l?.sleepDetailRecordedExplain(hm(watched), hm(inBed!)) ??
                'Recorded ${hm(watched)} of your ${hm(inBed!)} in bed. '
                    'Percentages use the recorded time.',
            section: SleepSection.night,
            style: F.over.copyWith(color: p.ink3, height: 1.5),
          ),
            ),
        ],
      ],
      ),
    );
  }

  /// Where this night's window came from, and the user's say over it.
  ///
  /// `sleep_source` has been on the day bundle all along — 'auto' (staged from
  /// the signals), 'auto_fallback' (the HR-led guess staging falls back to when
  /// it cannot find the edges), 'manual' / 'confirmed' (the user's own). The
  /// repository comment already said it "drives the Sleep screen's confirm
  /// prompt + edit affordance"; nothing did, and `sleep_override` had no writer
  /// anywhere in the app, so the derive engine's user-window restage path could
  /// never run and a mis-staged night was uncorrectable.
  ///
  /// Naps have their own screen and their own table (`sleep_nap`, with a real
  /// writer — `LocalDb.putNapEdit`/`deleteNapEdit`), reached from the Health
  /// screen's nap row. They are not folded into this card: a night's window
  /// is one thing you either confirm or move, naps are a list you add to and
  /// remove from, and `_editWindow` below only ever asks two time pickers for
  /// one pair of times — the wrong shape for "how many, which ones".
  /// The door to the naps screen, for [day] — not inside `_windowCard`, so it
  /// still renders on a day with no scored main-sleep window (worn all day,
  /// off overnight, or a night the user rejected outright).
  List<Widget> _napsButton(BuildContext c, AppLocalizations? l, String? day) {
    if (day == null) return const [];
    return [
      const SizedBox(height: S.x2),
      GuideBox(child: TextButton(
        onPressed:
            _saving || Shown.waiting(c, SleepSection.night) ? null : () => go(c, NapsScreen(day: day)),
        child: PendingReview(ActivityKind.nap, (c, n) => Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: S.x2,
          children: [
            Text(l?.sleepDetailEditNaps ?? 'Naps'),
            if (n > 0) ...[
              Text(reviewText(c, n),
                  style: F.cap.copyWith(color: P.of(c).ink3)),
              const ReviewDot(),
            ],
          ],
        )),
      ),
      ),
    ];
  }

  List<Widget>? _windowCard(
      BuildContext c, P p, SleepData d, Map<String, dynamic> n,
  ) {
    final l = AppLocalizations.of(c);
    final day = d.day;
    final t0 = (n['onset_ts'] as num?)?.round();
    final t1 = (n['wake_ts'] as num?)?.round();
    if (day == null || t0 == null || t1 == null) return null;
    final source = (n['sleep_source'] as String?) ?? 'auto';
    final mine = source == 'manual' || source == 'confirmed';
    final fallback = source == 'auto_fallback';
    final vendor = source == 'vendor_staged';

    final busy = _saving;
    final locked = busy || _model.loading || !_model.correctable || _failed;
    return [
      const SizedBox(height: S.x3),
      Surface(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(mine ? LucideIcons.userCheck : LucideIcons.wandSparkles,
                size: 16, color: p.ink3,
                ),
            const SizedBox(width: S.x2),
            Expanded(
              child: Text(
                mine
                    ? (l?.sleepDetailWindowMine ?? 'You set this window')
                    : fallback
                        ? (l?.sleepDetailWindowEstimatedHr ??
                            'Sleep times estimated from heart rate')
                        : vendor
                        ? (l?.sleepDetailStagedByRing ?? 'Staged by your device')
                        : (l?.sleepDetailWindowDetected ??
                            'Sleep times detected automatically'),
                style: F.body.copyWith(color: p.ink),
              ),
            ),
          ],
            ),
          if (fallback) ...[
            const SizedBox(height: S.x2),
            Text(
              l?.sleepDetailWindowBestGuess ??
                  'These are a best guess. Check them.',
              style: F.cap.copyWith(color: p.ink3),
            ),
          ],
          // SLP-02 — settling time, and ONLY here. On the auto path the window
          // is built from stillness gated on a sleep-ish heart rate, so it
          // cannot begin before you are already lying quiet: the 40 minutes of
          // tossing falls outside it and the latency would come out near zero.
          // On a window the user asserted, the number means what people think
          // it means. The pipeline abstains for both reasons; this only draws
          // what it published.
          if (mine && d.solMin != null) ...[
            const SizedBox(height: S.x2),
            Text(
              l?.sleepDetailWindowSol(_solBand(c, d.solMin!)) ??
                  'From the start of your window to asleep: '
                      '${_solBand(c, d.solMin!)}.',
              style: F.cap.copyWith(color: p.ink3),
            ),
          ],
          const SizedBox(height: S.x2),
          // No buttons when uncorrectable; the note says why: pruned
          // recordings, or (imported, never worn) nothing to re-analyse.
          if (!_model.correctable && !_model.loading)
            _model.recordingsPruned
                ? _uncorrectableNote(c, l)
                : _noRecordingsNote(c, l)
          else
          ExcludeSemantics(
            excluding: !_model.correctable,
            child: Wrap(spacing: S.x2, children: [
            if (fallback && _model.confirmable)
              TextButton(
                onPressed: locked ? null : () => _confirmWindow(day),
                child: Text(l?.sleepDetailConfirmTimes ?? 'These times are right',
                      ),
              ),
            TextButton(
              onPressed: locked ? null : () => _editWindow(day, t0, t1),
              child: Text(mine
                  ? (l?.sleepDetailChangeTimes ?? 'Change the times')
                  : (l?.sleepDetailSetTimesMyself ?? 'Set the times myself'),
                    ),
            ),
            if (mine && _model.wholeNightKept)
              TextButton(
                onPressed: locked ? null : () => _clearWindow(day),
                child:
                    Text(l?.sleepDetailBackToAutomatic ?? 'Back to automatic',
                      ),
              ),
            // The missing third answer next to "Looks right"/"Edit": naps
            // already have a reject action (sleep_nap source='rejected');
            // a whole-night main-sleep session didn't (edge#248).
            TextButton(
              onPressed: locked
                  ? null
                  : () async {
                      // On the oldest kept night there is no undo.
                      if (!_model.wholeNightKept &&
                          !await confirmRemove(c,
                              title: l?.sleepDetailNotSleep ?? 'Not sleep',
                              body: l?.sleepDetailNotSleepNoUndo ??
                                  'This can\u2019t be undone: the evening before this night is no longer on the phone.',
                              remove: l?.sleepDetailNotSleep ?? 'Not sleep',
                                )) {
                        return;
                      }
                      _rejectWindow(day);
                    },
              child: Text(l?.sleepDetailNotSleep ?? 'Not sleep'),
            ),
            ]),
          ),
          if (_model.correctable && !_model.wholeNightKept) _eveningPrunedNote(c, l),
          if (busy) ...[
            const SizedBox(height: S.x2),
            Semantics(
              container: true,
              liveRegion: true,
              child: Text(l?.sleepDetailReanalysing ?? 'Re-analysing the night…',
                  style: F.cap.copyWith(color: p.ink3),
                ),
            ),
          ],
          if (!busy && _noticeFor(d) != null) ...[
            const SizedBox(height: S.x3),
            Semantics(
              container: true,
              liveRegion: true,
              child: StatusCard(
                l?.sleepDetailCorrectionFailedTitle ??
                    'That correction has not been applied',
                _noticeFor(d)!,
                icon: LucideIcons.triangleAlert,
              ),
            ),
          ],
        ],
        ),
      ),
    ];
  }

  /// Stands in for the correction buttons on a night that can no longer be
  /// re-analysed, so it isn't offered a fix that can't land.
  Widget _uncorrectableNote(BuildContext c, AppLocalizations? l) => Text(
        l?.sleepDetailCorrectionUnavailable ??
            'This night\u2019s detailed recordings are no longer on the phone, '
                'so its sleep can\u2019t be corrected now.',
        style: F.cap.copyWith(color: P.of(c).ink3),
      );

  /// An uncorrectable night whose recordings were never here to prune.
  Widget _noRecordingsNote(BuildContext c, AppLocalizations? l) => Text(
        l?.sleepDetailCorrectionNoRecordings ??
            'This night has no detailed recordings on the phone, so its sleep '
                'can\u2019t be corrected.',
        style: F.cap.copyWith(color: P.of(c).ink3),
      );

  /// On the oldest kept night: says why only some corrections are offered.
  Widget _eveningPrunedNote(BuildContext c, AppLocalizations? l) => Text(
        l?.sleepDetailCorrectionEveningPruned ??
            'The evening before this night is no longer on the phone, so only '
                'a bedtime after midnight, or Not sleep, can be applied.',
        style: F.cap.copyWith(color: P.of(c).ink3),
      );

  Future<void> _confirmWindow(String day) => _runOverride(
        day,
        () => context.read<AppState>().confirmSleep(day),
        applied: (n) => n['sleep_source'] == 'confirmed',
      );

  Future<void> _clearWindow(String day) => _runOverride(
      day, () => context.read<AppState>().clearSleepOverride(day));

  Future<void> _rejectWindow(String day) => _runOverride(
        day,
        () => context.read<AppState>().rejectSleep(day),
        applied: (n) =>
            n['sleep_source'] == 'rejected' && n['has_sleep'] != true,
      );

  /// Two pickers, seeded from the window we already have — the user is
  /// correcting times, not entering a date. See [correctedSleepWindow].
  ///
  /// True when the window was stored. It is written without requiring
  /// recordings by default: the night may not have synced yet. [endsOn] is the
  /// day the window must end on when the seed is a placeholder, not a night.
  Future<bool> _editWindow(String day, int t0, int t1,
      {bool requireSubstrate = false, bool moveFromDay = true, DateTime? endsOn,
  }) async {
    final onset = DateTime.fromMillisecondsSinceEpoch(t0 * 1000);
    final wake = DateTime.fromMillisecondsSinceEpoch(t1 * 1000);
    final l = AppLocalizations.of(context);
    final bed = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(onset),
      helpText: l?.sleepDetailBedTimeHelp ?? 'WHEN YOU GOT INTO BED',
    );
    if (bed == null || !mounted) return false;
    final up = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(wake),
      helpText: l?.sleepDetailWakeTimeHelp ?? 'WHEN YOU GOT UP',
    );
    if (up == null || !mounted) return false;
    final (newOnset, newWake) = endsOn != null
        ? windowEndingOn(endsOn, bed, up)
        : correctedSleepWindow(onset, wake, bed, up);
    // Applied = the stored night IS the typed window. The source alone can't
    // say: re-timing a night that is already manual leaves it unchanged, and
    // a window erased by the derive comes back as a different source.
    bool near(Object? ts, DateTime t) =>
        ts is num &&
        (ts.round() - t.millisecondsSinceEpoch ~/ 1000).abs() <= 120;
    // Keyed to the day the corrected window ends on; the derive reads
    // overrides by that key. A moved key leaves the old row behind: clear it.
    final key = dayLabelOf(newWake);
    return _runOverride(
      key,
      () async {
        final app = context.read<AppState>();
        final rederived = await app.setSleepOverride(key, newOnset, newWake,
            requireSubstrate: requireSubstrate,
        );
        // Not for a live tap: its day never held a row, and may hold another night's.
        if (key != day && moveFromDay) await app.clearSleepOverride(day);
        return rederived;
      },
      applied: (n) =>
          n['sleep_source'] == 'manual' &&
          near(n['onset_ts'], newOnset) &&
          near(n['wake_ts'], newWake),
    );
  }

  bool _inBed(BuildContext c) {
    try {
      return c.select<AppState, bool>((a) => a.sleepLiveStart != null);
    } catch (_) {
      return false; // a fixture without the app state
    }
  }

  Widget _liveTap(Widget? idle) => SleepLiveTap(
        key: _liveTapKey,
        idle: idle,
        onSaved: () => _model.refresh(LoadCause.background),
        onTooLong: _fixLive,
      );

  /// Probably a start that was never closed: let the user fix the times. The
  /// start is kept when nothing was saved (picker dismissed, write refused),
  /// so the bedtime isn't lost with the failed save.
  Future<void> _fixLive(LiveSleepResult r) async {
    final app = context.read<AppState>();
    final start = app.sleepLiveStart;
    final saved = await _editWindow(r.dayId, r.onsetSec, r.wakeSec,
        requireSubstrate: false, moveFromDay: false);
    // A bedtime tapped while the edit saved is a new one: keep it.
    if (saved && mounted && app.sleepLiveStart == start) {
      app.cancelSleepLive();
    }
  }

  /// "I was asleep" on a night with no window: the edit pickers, seeded with
  /// 23:00 the evening before and 07:00 on [day] (the night belongs to the
  /// day it ends on).
  Future<void> _addWindow(String day) async {
    final d = DateTime.tryParse(day);
    if (d == null) return;
    await _editWindow(
      day,
      DateTime(d.year, d.month, d.day - 1, 23).millisecondsSinceEpoch ~/ 1000,
      DateTime(d.year, d.month, d.day, 7).millisecondsSinceEpoch ~/ 1000,
      endsOn: d,
    );
  }

  /// Every override path is the same shape: write it, wait for the forced
  /// re-derive, then reload the screen from what the engine produced. The
  /// screen must not keep drawing the old night's numbers under a new window.
  ///
  /// [applied] reads the reloaded night and says whether the edit took. Without
  /// it, a changed source is the test (clearing an override).
  ///
  /// True when the row was stored (the write did not throw), whether or not
  /// the reloaded night shows it yet.
  Future<bool> _runOverride(
    String day,
    Future<Object?> Function() write, {
    bool Function(Map<String, dynamic> night)? applied,
  }) async {
    if (_saving) return false;
    setState(() {
      _saving = true;
      _overrideFailed = null;
      _overrideWaiting = false;
    });
    // A read can start while the time pickers are open (a sync, any
    // revision). The confirmed times are kept and written once it lands, so
    // the write is never judged against a night that is still being read.
    await _model.settled();
    if (!mounted) return false;
    if (_model.section(SleepSection.night) is! SectionValue) {
      // The night did not load; its failure card offers the retry.
      setState(() => _saving = false);
      return false;
    }
    final l = AppLocalizations.of(context);
    String? failed;
    // setSleepOverride says false when the row is stored but the re-derive
    // threw; that is a failure to apply, not "waiting for the band".
    var rederived = true;
    // Read before the write: the write's own reload marks the night unread,
    // and an unread night reads as 'auto', the very value a clear produces.
    final before = _source;
    // New times can end on another day and be saved under it while this
    // night stays on screen, so leaving the night is measured from this
    // selection, not from the key.
    final shown = _model.day ?? _model.dates.day;
    try {
      rederived = await write() != false;
    } on SleepCorrectionUnavailable catch (e) {
      // Nothing was written, and re-analysing everything can't reach this
      // night either, so the generic "tap Re-analyze everything" advice is
      // wrong.
      failed = e.napOverlap
          ? (l?.napsOverlap ??
              'That overlaps a nap already on this day. '
                  'Remove that one first, rather than counting the same hour twice.')
          : e.eveningPruned
          ? (l?.sleepDetailCorrectionEveningPruned ??
              'The evening before this night is no longer on the phone, so '
                  'only a bedtime after midnight, or Not sleep, can be '
                  'applied.')
          : (l?.sleepDetailCorrectionUnavailable ??
              'This night\u2019s detailed recordings are no longer on the '
                  'phone, so its sleep can\u2019t be corrected now.');
    } catch (e) {
      debugPrint('sleep detail: override failed: $e');
      failed = l?.sleepDetailCorrectionNotSaved ??
          'That correction may not have been saved. Check this night, then try again.';
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (mounted) await _model.afterOverride(day);
    if (!mounted) return failed == null;
    // EVERY failure below this screen is silent: the forced re-derive catches
    // and logs its own throw, and it returns at its first line when another
    // re-analysis is already running. Both leave the write in the database and
    // the night on screen unchanged — indistinguishable from a correction that
    // worked, which is how a rejected one got dropped without a word. So the
    // reloaded night is checked against what the edit asked for.
    // The user stepped to another night meanwhile: nothing on screen is
    // about this edit.
    final selectedDay = _model.day ?? _model.dates.day;
    if (selectedDay != null && selectedDay != day && selectedDay != shown) {
      return failed == null;
    }
    // A refused write is reported where it started. Whether a stored edit
    // took can only be read from the edited night after a full reload. When
    // the key moved or the read failed there is no such night, so no verdict
    // is given; the failed night offers its own retry.
    final nightMatches = _d != null && _d!.day == day;
    if (failed == null &&
        ((selectedDay != null && selectedDay != day) ||
            (_model.failed && !nightMatches))) {
      return true;
    }
    final took = applied != null
        ? applied(_d?.night ?? const <String, dynamic>{})
        : _d != null && _source != before;
    if (failed != null || !took) {
      final empty = _userWindowEmpty(_d?.night ?? const <String, dynamic>{}, l);
      // Stored, but the band has nothing for this day yet.
      final waiting =
          failed == null &&
          !_model.failed &&
          rederived &&
          empty == null &&
          (_d?.day == null || (!_model.correctable && !_model.recordingsPruned));
      setState(() {
        _overrideWaiting = waiting;
        _overrideWaitingDay = waiting ? day : null;
        _overrideFailedDay = _noticeNight(_d ?? const SleepData());
        _overrideFailed = failed ??
            empty ??
            (waiting
                ? l?.sleepDetailWindowWaitingSync ??
                    'If your band has this night stored, it scores after the next sync.'
                : null) ??
            l?.sleepDetailReanalyseFailed ??
            'Your change is saved, but this night wasn’t updated. Open Analytics and tap Re-analyze everything.';
      });
    }
    return failed == null;
  }

  /// Why a night the user set the times for still has nothing to show, or
  /// null when it isn't one. The re-analysis ran and kept the window; the band
  /// just recorded too little of it (charger, off the wrist) or no sleep in it,
  /// so the generic "another run was busy, re-analyse everything" would send
  /// the user to a re-run that gives the same answer.
  static String? _userWindowEmpty(
      Map<String, dynamic> n, AppLocalizations? l) {
    final src = n['sleep_source'];
    if ((src != 'manual' && src != 'confirmed') || n['has_sleep'] == true) {
      return null;
    }
    return n['absence_reason'] != null
        ? (l?.sleepDetailWindowUnrecorded ??
            'Your times are saved, but the band wasn\u2019t recording for most '
                'of those hours (off your wrist or charging), so there\u2019s '
                'no night to score.')
        : (l?.sleepDetailWindowNoSleep ??
            'Your times are saved, but the band\u2019s recordings for those '
                'hours show no sleep to score.');
  }

  /// Why an automatic night has nothing to show, when the derive knows: the
  /// heart rate found a night but the band recorded too little movement
  /// across it to stage one. Null otherwise, so an ordinary empty night keeps
  /// the generic message.
  static String? _autoNightUnrecorded(
      Map<String, dynamic> n, AppLocalizations? l,
  ) {
    final src = n['sleep_source'];
    if (src == 'manual' ||
        src == 'confirmed' ||
        src == 'rejected' ||
        n['has_sleep'] == true ||
        n['absence_reason'] == null) {
      return null;
    }
    return l?.sleepDetailNightUnrecorded ??
        'Your heart rate shows a night\u2019s sleep, but the band recorded '
            'too little movement data for most of it, so there\u2019s no '
            'night to score.';
  }

  /// Where the drawn window came from: 'auto', 'auto_fallback', 'manual' or
  /// 'confirmed'.
  String? get _source => (_d?.night['sleep_source'] as String?) ?? 'auto';

  /// The hypnogram, as the centrepiece rather than as an illustration. The
  /// cycle count rides underneath it because it is a property of this shape,
  /// not a section of its own.
  /// The selected device's night, or null when ours is shown.
  Map<String, dynamic>? _deviceNight(SleepData d) {
    final id = _staging;
    if (id == null) return null;
    for (final dn in d.deviceNights) {
      if (dn['device_id'] == id) return Map<String, dynamic>.from(dn);
    }
    return null;
  }

  Widget _night(BuildContext c, P p, SleepData d, Map<String, dynamic> n,
      {Map<String, dynamic>? device,
  }) {
    final l = AppLocalizations.of(c);
    final stages = device == null ? d.stages : SleepData.stagesOf(device);
    if (Shown.waiting(c, SleepSection.night) && stages.isEmpty) {
      return Surface(child: ChartFrame(section: SleepSection.night,
        title: l?.sleepDetailThroughTheNight ?? 'Through the night',
        unit: l?.sleepDetailUnitStage ?? 'stage', height: 132,
        child: const SizedBox.expand(),
        ),
      );
    }
    if (stages.isEmpty) {
      return _values(StatusCard(
        l?.sleepDetailNoHypnogramTitle ?? 'No hypnogram for this night',
        l?.sleepDetailNoHypnogramBody ??
            'Staging needs movement and beat timing. One was missing.',
        icon: LucideIcons.chartNoAxesColumn,
      ),
      );
    }
    final t0 = (n['onset_ts'] as num?)?.round();
    final t1 = (n['wake_ts'] as num?)?.round();
    final cycles = (n['cycle_count'] as num?)?.toInt() ?? 0;
    final mean = n['cycles_mean_min'] as num?;
    // One lane per stage, tall enough for its own name at any text size.
    final scaler = MediaQuery.textScalerOf(c);
    final lane = math.max(33.0, scaler.scale(F.over.fontSize!) * F.over.height! + 8,
    );
    final totals = _stageTotals(device ?? n, device: device != null);
    return Surface(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        LayoutBuilder(builder: (c, box) {
          final (nameW, totW) =
              _hypnogramColumns(c, box.maxWidth, stages, totals);
          final plotW =
              box.maxWidth - nameW - S.x2 - (totW == null ? 0 : totW + S.x2);
          final mid = t0 != null && t1 != null && t1 > t0
              ? clockOfTs(t0 + (t1 - t0) ~/ 2)
              : null;
          return ChartFrame(
            section: SleepSection.night,
            title: l?.sleepDetailThroughTheNight ?? 'Through the night',
            unit: l?.sleepDetailUnitStage ?? 'stage',
            height: lane * 4,
            // Under the bars only, not under the names and totals beside them.
            xInsets: EdgeInsets.only(
                left: nameW + S.x2, right: totW == null ? 0 : totW + S.x2),
            xLabels: [
              clockOfTs(t0),
              // The middle time gives way where three do not fit: large text,
              // or "10:30 PM" on a narrow phone.
              if (mid != null &&
                  !bigText(c) &&
                  _widest(c, [clockOfTs(t0), mid, clockOfTs(t1)], F.over) <=
                      plotW / 3)
                mid,
              clockOfTs(t1),
            ],
            child: _labelledHypnogram(
                c, p, d, stages, n, lane, totals, nameW, totW),
          );
        }),
        _values(ValueListenableBuilder<int?>(
          valueListenable: _scrubT,
          builder: (c, _, _) => _scrubPanel(c, p, d, n),
        )),
        if (device != null) ..._deviceStaging(c, p, device),
        // Not our staging: say whose it is, wherever it is drawn.
        if (device == null && n['sleep_source'] == 'vendor_staged') ...[
          const SizedBox(height: S.x2),
          _values(Pill(l?.sleepDetailStagedByRing ?? 'Staged by your device', C.n500,
              ),
            ),
        ],
        if (cycles > 0) ...[
          const SizedBox(height: S.x2),
          _values(Figure(
            mean == null
                ? (l?.sleepDetailCycleCount(cycles) ??
                    '$cycles ${cycles == 1 ? 'cycle' : 'cycles'}.')
                : (l?.sleepDetailCycleCountAvg(cycles, hm(mean)) ??
                    '$cycles ${cycles == 1 ? 'cycle' : 'cycles'}, ${hm(mean)} '
                        'on average.'),
            section: SleepSection.night,
            style: F.over.copyWith(color: p.ink3, height: 1.5),
          ),
          ),
        ],
        // Counted by our own staging, so not under another device's.
        if (_shape(c, d) case final shape? when device == null) ...[
          const SizedBox(height: S.x2),
          _values(Figure(shape, section: SleepSection.night, style: F.over.copyWith(color: p.ink3, height: 1.5)),
            ),
        ],
      ],
      ),
    );
  }

  /// What a device's own staging says, in its words: whose it is, its stage
  /// minutes, and which stages it cannot report at all.
  List<Widget> _deviceStaging(BuildContext c, P p, Map<String, dynamic> dn) {
    final l = AppLocalizations.of(c);
    final label = (dn['label'] as String?) ?? 'Device';
    final minutes = <String, int>{
      for (final e in ((dn['stage_min'] as Map?) ?? const {}).entries)
        if (e.key is String && e.value is num)
          e.key as String: (e.value as num).round(),
    };
    final reported = vendorStagesReported(dn['family'] as String?);
    String name(String s) => switch (s) {
          'wake' => l?.sleepDetailStageAwake ?? 'Awake',
          'light' => l?.sleepDetailLight ?? 'Light',
          'deep' => l?.sleepDetailDeep ?? 'Deep',
          'rem' => l?.sleepDetailStageRem ?? 'REM',
          _ => s,
        };
    final parts = [
      for (final s in const ['deep', 'rem', 'light', 'wake'])
        if (reported.contains(s) && minutes[s] != null)
          '${name(s)} ${hm(minutes[s]!.toDouble())}',
    ];
    final missing = [
      for (final s in const ['rem', 'wake'])
        if (!reported.contains(s)) name(s),
    ];
    return [
      const SizedBox(height: S.x2),
      _values(Pill(l?.sleepDetailStagedBy(label) ?? 'Staged by $label', C.n500),
      ),
      if (parts.isNotEmpty) ...[
        const SizedBox(height: S.x2),
        _values(Figure(parts.join(' · '),
            style: F.over.copyWith(color: p.ink2, height: 1.5),
          ),
        ),
      ],
      if (missing.isNotEmpty) ...[
        const SizedBox(height: S.x1),
        _values(Figure(
          l?.sleepDetailDeviceMissingStages(label, missing.join(' / ')) ??
              '$label does not report ${missing.join(' or ')}; that time is '
                  'counted in its other stages.',
          style: F.over.copyWith(color: p.ink3, height: 1.5),
        ),
        ),
      ],
    ];
  }

  /// The shape of the night in one line — how broken it was, and the longest
  /// piece of it. Null when the pipeline published neither.
  ///
  /// The count is a FLOOR and says so: our stager sees sustained wake, and the
  /// 3-15 s cortical arousals a PSG counts are invisible to a 1 Hz wrist, so the
  /// true number is higher than this one. Five minutes is a choice, not
  /// physiology, so it is stated rather than assumed. No arousal index, no
  /// explanation, only the shape.
  String? _shape(BuildContext c, SleepData d) {
    final l = AppLocalizations.of(c);
    final w = d.awakenings?.round();
    final longest = d.longestSleepMin;
    final parts = [
      if (w != null)
        w == 0
            ? (l?.sleepDetailNoLongWakeups ??
                'No wake-ups of 5 minutes or more.')
            : (l?.sleepDetailLongWakeups(w) ??
                'At least $w wake-up${w == 1 ? '' : 's'} of 5 minutes or more.'),
      if (longest != null)
        l?.sleepDetailLongestStretch(hm(longest)) ??
            'Longest unbroken stretch ${hm(longest)}.',
    ];
    return parts.isEmpty ? null : parts.join(' ');
  }

  /// A [Scrubber], not a drag gesture: what matters is where the pointer IS,
  /// and the 44 pt tap rule does not apply to a continuous readout. What DOES
  /// apply is that the readout has to exist without a pointer — [Scrubber]
  /// carries the slider role and speaks [describe] at each step.
  Widget _hypnogram(BuildContext c, P p, SleepData d, List<SleepStage?> stages,
          Map<String, dynamic> n, double height,
  ) =>
      ValueListenableBuilder<int?>(
valueListenable: _scrubT,
builder: (c, _, _) => Scrubber(
        value: _fracIn(_scrubT.value, _spanOf(n)),
        onChanged: (v) => _scrubT.value = _instantAt(v, _spanOf(n)),
        label: AppLocalizations.of(c)?.sleepDetailHypnogramLabel ?? 'Hypnogram',
        describe: (v) {
          final l = AppLocalizations.of(c);
          final t0 = (n['onset_ts'] as num?)?.toInt();
          final t1 = (n['wake_ts'] as num?)?.toInt();
          final at = (t0 == null || t1 == null || t1 <= t0)
              ? (l?.sleepDetailPercentThroughNight((v * 100).round()) ??
                  '${(v * 100).round()}% through the night')
              : clockOfTs(t0 + ((t1 - t0) * v).round());
          // The same boundaries the panel reads, at the same second.
          final (known, st) = (t0 == null || t1 == null || t1 <= t0)
              ? (
                  stages.isNotEmpty,
                  stages.isEmpty
                      ? null
                      : stages[(v * (stages.length - 1))
                          .round()
                          .clamp(0, stages.length - 1,
                    )],
            )
              : SleepData.stageAt(n, t0 + ((t1 - t0) * v).round());
          final base = _scrubBase(c, at, known, st);
          // The panel under this chart is silent while a finger is on it, so
          // the slider speaks the whole reading, signals included.
          return (t0 == null || t1 == null || t1 <= t0)
              ? base
              : _scrubSays(c, p, d, base, t0 + ((t1 - t0) * v).round());
        },
        child: SizedBox(
          height: height,
          child: Stack(children: [
            // One painter per watched stretch, laid out by its width in
            // columns, with nothing at all where the band was not recording.
            // Every painter gets the same height, so the four lanes stay on the
            // same four lines across the whole night.
            Row(children: [
              for (final (st, cols) in Hypnogram.runs(stages))
                Expanded(
                  flex: cols,
                  child: st == null
                      ? const SizedBox.expand()
                      : CustomPaint(
                          size: Size.infinite,
                          painter: Hypnogram(st, p, t: animate(c, 1)),
                        ),
                ),
            ],
          ),
            if (_fracIn(_scrubT.value, _spanOf(n)) case final f?)
              // Aligned by fraction rather than by a measured offset, so the
              // cursor needs no width from the layout.
              Align(
                alignment: Alignment(f * 2 - 1, 0),
                child: SizedBox(width: 2, height: double.infinity,
                    child: ColoredBox(color: p.ink),
              ),
              ),
          ],
      ),
        ),
      ),
);

  /// The stretch a night's chart runs over: onset to wake, or a unit-less
  /// stand-in when the night has no bounds (then the cursor is a percentage and
  /// only the hypnogram, which needs no clock, uses it).
  static (int, int) _spanOf(Map<String, dynamic> n) {
    final t0 = (n['onset_ts'] as num?)?.toInt();
    final t1 = (n['wake_ts'] as num?)?.toInt();
    return (t0 == null || t1 == null || t1 <= t0) ? (0, 1000000) : (t0, t1);
  }

  /// Where [t] sits across [span], or null when it is outside it.
  static double? _fracIn(int? t, (int, int) span) =>
      t == null || t < span.$1 || t > span.$2
          ? null
          : (t - span.$1) / (span.$2 - span.$1);

  static int _instantAt(double v, (int, int) span) =>
      span.$1 + ((span.$2 - span.$1) * v).round();

  /// The slider's first words: the time and, when the night is staged at all,
  /// the stage there ("not measured" for a known hole). A night with no
  /// staging says no stage, as its panel shows none.
  String _scrubBase(BuildContext c, String at, bool known, SleepStage? stage) {
    if (!known) return at;
    final l = AppLocalizations.of(c);
    final name = stage == null
        ? (l?.sleepDetailNotMeasured ?? 'not measured')
        : _stageName(c, stage);
    return l?.sleepDetailScrubAt(at, name) ?? '$at, $name';
  }

  /// The night's signals at second [t]: the cells the panel lists under the
  /// stage, and what the slider speaks, from one place.
  List<ChartPanelCell> _signalCells(
      BuildContext c, P p, SleepData d, int t) {
    final l = AppLocalizations.of(c);
    num? at(String key) {
      final list = d.timeline[key];
      if (list is! List) return null;
      num? best;
      var bestGap = 1 << 30;
      for (final e in list) {
        if (e is Map && e['t'] is num && e['v'] is num) {
          final gap = ((e['t'] as num).round() - t).abs();
          if (gap < bestGap) {
            bestGap = gap;
            best = e['v'] as num;
          }
        }
      }
      return bestGap > 900 ? null : best;
    }

    // A signal gets a cell when the night recorded it at all; then a moment
    // without it reads a dash rather than the cell disappearing.
    bool recorded(String key) {
      final list = d.timeline[key];
      return list is List &&
          list.any((e) => e is Map && e['t'] is num && e['v'] is num);
    }

    String? reading(String key, int places, String unit) {
      final v = at(key);
      return v == null
          ? null
          : sleepReadingText(l, places == 0 ? v.round() : v, places, unit);
    }

    return [
      if (recorded('hr'))
        ChartPanelCell(l?.sleepDetailHeartRate ?? 'Heart rate',
            color: p.on(C.red), value: reading('hr', 0, 'bpm'),
        ),
      if (recorded('hrv'))
        ChartPanelCell(l?.sleepDetailHrv ?? 'HRV',
            color: p.on(C.green), value: reading('hrv', 0, 'ms'),
        ),
      if (recorded('resp'))
        ChartPanelCell(l?.sleepDetailBreathing ?? 'Breathing',
            color: p.on(C.teal), value: reading('resp', 1, 'br/min'),
        ),
      if (recorded('skin_temp'))
        ChartPanelCell(l?.sleepDetailTempRelative ?? 'Temp (rel.)',
            color: p.on(C.orange),
            // Smoothed over a window rather than the single scrubbed sample:
            // the bare per-point deviation is noisy and read as a °C swing.
            value: switch (sleepScrubTempSmoothed(d.timeline['skin_temp'], t)) {
              final v? => sleepScrubTempDelta(v),
              _ => null,
            },
        ),
    ];
  }

  /// [base] (the time and stage) with every signal at second [t] after it:
  /// the whole reading the panel shows, for the slider to speak while the
  /// panel is silent.
  String _scrubSays(BuildContext c, P p, SleepData d, String base, int t) {
    final l = AppLocalizations.of(c);
    final none = l?.metricDetailNoRecordLabel ?? 'No record';
    return [
      base,
      for (final x in _signalCells(c, p, d, t))
        '${x.label} ${x.value ?? none}',
    ].join(', ');
  }

  /// The panel under a night chart: at rest the stage and every signal at wake
  /// (LATEST), while scrubbing the same at that instant (SELECTED). Both
  /// charts share one scrub fraction; each panel reads its own chart's instant.
  ///
  /// The stage comes from the night's timestamped boundaries ([n], so a
  /// device's own staging reads its own night); each signal is its nearest
  /// reading within 15 minutes or a dash — never a neighbour further away.
  /// Skin temperature is the exception: it shows the median of the samples in
  /// that 15-minute window, not the single nearest, because the bare per-point
  /// ADC deviation is noisy enough to read as a °C swing (see
  /// [sleepScrubTempSmoothed]).
  Widget _scrubPanel(BuildContext c, P p, SleepData d, Map<String, dynamic> n) {
    final l = AppLocalizations.of(c);
    final t0 = (n['onset_ts'] as num?)?.toInt();
    final t1 = (n['wake_ts'] as num?)?.toInt();
    if (t0 == null || t1 == null || t1 <= t0) return const SizedBox.shrink();
    // The shared instant, when this night contains it; else this chart rests.
    final scrubbed = _fracIn(_scrubT.value, (t0, t1)) != null;
    final t = scrubbed ? _scrubT.value! : t1;

    final (known, stage) = SleepData.stageAt(n, t);
    final pigment = stage == null ? null : Hypnogram.pigment[stage];
    final stageInk = pigment == null ? null : p.on(pigment);
    String sentence(String s) =>
        s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);
    final cells = <ChartPanelCell>[
      if (known)
        ChartPanelCell(sentence(l?.sleepDetailUnitStage ?? 'stage'),
            color: stageInk,
            // A hole has no pigment; it keeps the swatch's width all the same.
            reserveSwatch: true,
            value: stage == null
                ? (l?.sleepDetailNotMeasuredCap ?? 'Not measured')
                : _stageName(c, stage),
            valueColor: stageInk ?? p.ink2,
        ),
      ..._signalCells(c, p, d, t),
    ];
    if (cells.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: S.x3),
      child: ChartPanel(
        time: clockOfTs(t),
        // Every half hour and the wake itself: the caption reserves the
        // tallest of these, so a scrub never reflows the panel.
        timeSpan: [
          for (var s = t0; s < t1; s += 1800) clockOfTs(s),
          clockOfTs(t1),
        ],
        scrubbed: scrubbed,
        color: stageInk ?? p.ink2,
        cells: cells,
      ),
    );
  }

  String _stageName(BuildContext c, SleepStage s) {
    final l = AppLocalizations.of(c);
    return switch (s) {
      SleepStage.awake => l?.sleepDetailStageAwake ?? 'Awake',
      SleepStage.rem => l?.sleepDetailStageRem ?? 'REM',
      SleepStage.light => l?.sleepDetailStageLight ?? 'Light sleep',
      SleepStage.deep => l?.sleepDetailStageDeep ?? 'Deep sleep',
    };
  }

  /// The hypnogram with each lane named on its left and its total on its
  /// right, so nobody has to match a colour to a key.
  ///
  /// The plot comes first. The name column is capped at [_nameShare] of the
  /// card and ellipsizes past it ("Бодрствование" at 3x would otherwise eat
  /// the chart), and the totals column is dropped whenever it would leave the
  /// plot under [_minPlotShare], and always above the big-text threshold. The
  /// Stages table under the chart carries the same figures.
  static const _nameShare = .3, _minPlotShare = .55;

  Widget _labelledHypnogram(BuildContext c, P p, SleepData d,
      List<SleepStage?> stages, Map<String, dynamic> n, double lane,
      Map<SleepStage, String> totals, double nameW, double? totW,
  ) {
    final l = AppLocalizations.of(c);
    final ink = Hypnogram.cols(p);

    Widget column(String Function(SleepStage) text, double width,
            {bool right = false, bool coloured = false,
    }) =>
        SizedBox(
          width: width,
          child: Column(children: [
            for (final s in SleepStage.values)
              SizedBox(
                height: lane,
                child: Align(
                  alignment:
                      right ? Alignment.centerRight : Alignment.centerLeft,
                  child: Text(
                    text(s),
                    textAlign: right ? TextAlign.right : TextAlign.left,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: coloured
                        ? _laneNameStyle.copyWith(
                            color: p.dark
                                ? ink[s]
                                : p.on(Hypnogram.pigment[s]!))
                        : F.over.copyWith(color: p.ink2),
                  ),
                ),
              ),
          ],
      ),
        );

    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      // Spoken by the totals column, or by the scrubber's own readout.
      ExcludeSemantics(
          child: column((s) => _laneName(l, s, stages, totals), nameW,
              coloured: true)),
      const SizedBox(width: S.x2),
      Expanded(child: _hypnogram(c, p, d, stages, n, lane * 4)),
      if (totW != null) ...[
        const SizedBox(width: S.x2),
        Semantics(
          label: [
            for (final s in SleepStage.values)
              if (totals[s] case final t?) '${s.label(l)} $t',
          ].join(', '),
          child: ExcludeSemantics(
              child: column((s) => totals[s] ?? '', totW, right: true),
              ),
        ),
      ],
    ],
      );
  }

  static final _laneNameStyle = F.over.copyWith(fontWeight: FontWeight.w600);

  /// A lane the night never used, and has no figure for, stays unnamed: a
  /// band that folds REM into light should not print REM at all.
  static String _laneName(AppLocalizations? l, SleepStage s,
          List<SleepStage?> stages, Map<SleepStage, String> totals) =>
      totals[s] != null || stages.contains(s) ? s.label(l) : '';

  /// The width of the widest of [ts] on one line, at the reader's text size.
  static double _widest(BuildContext c, Iterable<String> ts, TextStyle st) {
    var w = 0.0;
    for (final t in ts) {
      final tp = TextPainter(
          text: TextSpan(text: t, style: st),
          textScaler: MediaQuery.textScalerOf(c),
          textDirection: Directionality.of(c),
          maxLines: 1,
      )
        ..layout();
      w = math.max(w, tp.width);
      tp.dispose();
    }
    return w.ceilToDouble();
  }

  /// The widths beside the bars in a chart [w] wide: the stage names, and the
  /// totals or null where they do not fit.
  static (double, double?) _hypnogramColumns(BuildContext c, double w,
      List<SleepStage?> stages, Map<SleepStage, String> totals) {
    final l = AppLocalizations.of(c);
    final nameW = math.min(
        _widest(
            c,
            [for (final s in SleepStage.values) _laneName(l, s, stages, totals)],
            _laneNameStyle),
        w * _nameShare);
    final totW = _widest(c, totals.values, F.over);
    final fits = !bigText(c) &&
        totals.isNotEmpty &&
        w - nameW - totW - 2 * S.x2 >= w * _minPlotShare;
    return (nameW, fits ? totW : null);
  }

  /// What each stage came to, as the Stages table prints it: a device's own
  /// minutes, a device-staged night's exact minutes, or our estimator's range.
  /// Awake is always one figure. A stage with nothing to say is left out.
  Map<SleepStage, String> _stageTotals(Map<String, dynamic> n,
      {bool device = false,
  }) {
    if (device) {
      final m = (n['stage_min'] as Map?) ?? const {};
      final reported = vendorStagesReported(n['family'] as String?);
      String? at(String k) =>
          reported.contains(k) && m[k] is num ? hm((m[k] as num).toDouble()) : null;
      return {
        SleepStage.awake: ?at('wake'),
        SleepStage.rem: ?at('rem'),
        SleepStage.light: ?at('light'),
        SleepStage.deep: ?at('deep'),
      };
    }
    final vendor = n['sleep_source'] == 'vendor_staged';
    final r = vendor ? null : _ranges(n);
    String? exact(String k) =>
        vendor && n[k] is num ? hm((n[k] as num).toDouble()) : null;
    final awake = n['awake_min'] as num?;
    return {
      SleepStage.awake: ?(awake == null ? null : hm(awake)),
      SleepStage.rem: ?(exact('rem_min') ??
          (r != null && n['rem_min'] != null ? _rangeText(r.rem) : null)),
      SleepStage.light: ?(exact('light_min') ?? (r == null ? null : _rangeText(r.light))),
      SleepStage.deep: ?(exact('deep_min') ?? (r == null ? null : _rangeText(r.deep))),
    };
  }

  /// One stage of the night: a name and what it came to. The value is one
  /// string — the range for a staged figure, a plain duration for Awake — so
  /// the column has ONE right edge down the whole table. It is `Flexible`
  /// rather than fixed because "1h 15m–2h 30m" is twice the width the old
  /// minutes column was sized for; above the big-text threshold the row
  /// restacks rather than squeeze, exactly like [MetricRow].
  Widget _stageRow(BuildContext c, P p, (String, String, Color) s) {
    final dot = Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(color: s.$3, shape: BoxShape.circle),
    );
    final name = Text(s.$1, style: F.body.copyWith(color: p.ink));
    final value = Figure(s.$2,
        textAlign: TextAlign.right,
        style: F.cap.copyWith(color: p.ink, fontWeight: FontWeight.w600),
    );
    if (!bigText(c)) {
      return Row(children: [
        dot,
        const SizedBox(width: S.x3),
        Expanded(child: name),
        const SizedBox(width: S.x3),
        Flexible(child: _values(value)),
      ],
      );
    }
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      dot,
      const SizedBox(width: S.x3),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          name,
          const SizedBox(height: S.x1),
          _values(Figure(s.$2, style: F.cap.copyWith(color: p.ink, fontWeight: FontWeight.w600,
                  ),
                ),
      ),
    ],
          ),
        ),
      ],
    );
  }

  /// SLP-13 — the stage block, as ranges.
  ///
  /// The share column is GONE and that is the point. A percentage is computed
  /// from the exact minute count, so printing "19%" beside "45m–1h 15m" would
  /// have restored, on the same row, the precision the range exists to retire.
  /// Nothing is lost that the range does not carry better.
  ///
  /// Awake keeps a single figure. It is not one of the three the overlay splits
  /// — asleep-versus-awake is a different decision with a different weakness,
  /// already stated where the awakening count is, and `stageIntervals` publishes
  /// no interval for it. Inventing one here would be exactly the fabricated
  /// precision this item removes.
  Widget _stages(BuildContext c, P p, Map<String, dynamic> n,
      {bool device = false,
  }) {
    final l = AppLocalizations.of(c);
    // The same figures, and the same colours, as the lanes on the chart.
    final totals = _stageTotals(n, device: device);
    final ink = Hypnogram.cols(P.of(c));
    final rows = <(String, String, Color)>[
      for (final s in const [
        SleepStage.deep,
        SleepStage.rem,
        SleepStage.light,
        SleepStage.awake,
      ])
        if (totals[s] case final v?) (s.label(l), v, ink[s]!),
    ];
    if (rows.isEmpty) {
      return _values(StatusCard(
        l?.sleepDetailNoStageSplitTitle ?? 'No stage split for this night',
        l?.sleepDetailNoStageSplitBody ??
            'No beat timing across the whole window.',
        icon: LucideIcons.chartNoAxesColumn,
      ),
      );
    }
    return Column(children: [
      Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x4),
        child: Column(children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) Divider(color: p.line, height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: S.x3),
              child: _stageRow(c, p, rows[i]),
            ),
          ],
        ],
          ),
      ),
      if (!device && n['sleep_source'] != 'vendor_staged' && _ranges(n) != null) ...[
        const SizedBox(height: S.x2),
        Text(
          l?.sleepDetailStageRangeExplain ??
              'Each stage is a range, narrower the better we saw the night. Deep is the widest; awake is one figure. Nerd stats has exact counts.',
          style: F.over.copyWith(color: p.ink3, height: 1.5),
        ),
      ],
    ],
    );
  }

  // ── AGAINST YOUR USUAL ────────────────────────────────────────────────────

  /// The four comparisons that used to be five progress bars against invented
  /// denominators (`1 - waso/120`, `1 - sol/3600`) — numbers with no owner,
  /// which moved when nothing physiological had. Each row is now the user's own
  /// distribution: the middle half of their recent nights, and where last night
  /// landed in it.
  ///
  /// This section absorbs the separate "what was different" block a delta table
  /// would have been. Deltas and verdicts are the same comparison rendered
  /// twice; the strip IS the delta, the sentence beside it IS the verdict.
  Widget? _versusUsual(
      BuildContext c, P p, SleepData d, Map<String, dynamic> n,
  ) {
    final l = AppLocalizations.of(c);
    final rows = <Widget>[];

    final tst = (n['duration_min'] as num?)?.toDouble();
    if (tst != null) {
      rows.add(_Compare(
        // No-scores mode measures the night against your usual, not a need.
        label: VitalsOnlyMode.instance.on
            ? (l?.sleepDetailAskUsualDuration ??
                'Did you get your usual sleep duration?')
            : (l?.sleepDetailAskEnough ?? 'Did you sleep enough?'),
        value: hm(tst),
        tonight: tst,
        history: d.tstHistory,
        color: C.indigo,
        low: l?.sleepDetailShorterThanUsual ?? 'shorter than usual',
        high: l?.sleepDetailLongerThanUsual ?? 'longer than usual',
        fmt: (v) => hm(v),
        dfmt: (v) => hm(v),
      ),
      );
    }

    // SLP-13 — the deep row keeps its band but stops asserting a difference off
    // a figure the Stages card has just published as a range. `blur` is this
    // night's own half-width in minutes: the verdict only fires when the WHOLE
    // interval sits outside the band, and it drops the magnitude, because the
    // size of a gap between one fuzzy number and a band of fuzzy numbers is the
    // most confident thing on the card and the least supported.
    final deepRange =
        n['sleep_source'] == 'vendor_staged' ? null : _ranges(n)?.deep;
    if (n['sleep_source'] == 'vendor_staged' && n['deep_min'] is num) {
      // The device's own count: no estimator interval to blur it by.
      final deep = (n['deep_min'] as num).toDouble();
      rows.add(_Compare(
          label: l?.sleepDetailAskDeep ?? 'Did you get your usual deep sleep?',
        value: hm(deep),
        tonight: deep,
        history: d.deepHistory,
        color: C.blue,
        low: l?.sleepDetailLessThanUsual ?? 'less than usual',
        high: l?.sleepDetailMoreThanUsual ?? 'more than usual',
        fmt: (v) => hm(v),
        dfmt: (v) => hm(v),
      ),
      );
    } else if (deepRange != null) {
      final deep = deepRange.pointSec / 60;
      rows.add(_Compare(
        label: l?.sleepDetailAskDeep ?? 'Did you get your usual deep sleep?',
        value: _rangeText(deepRange),
        tonight: deep,
        blur: (deepRange.hiSec - deepRange.loSec) / 120,
        history: d.deepHistory,
        color: C.blue,
        low: l?.sleepDetailLessThanUsual ?? 'less than usual',
        high: l?.sleepDetailMoreThanUsual ?? 'more than usual',
        fmt: (v) => hm(v),
        dfmt: (v) => hm(v),
      ),
      );
    }

    final eff = (n['efficiency'] as num?)?.toDouble();
    if (eff != null) {
      rows.add(_Compare(
        label: l?.sleepDetailAskSleptThrough ??
            'Did you sleep through your time in bed?',
        value: _pct(eff * 100),
        tonight: eff * 100,
        history: d.effHistory,
        color: C.green,
        low: l?.sleepDetailLowerThanUsual ?? 'lower than usual',
        high: l?.sleepDetailHigherThanUsual ?? 'higher than usual',
        fmt: _pct,
        dfmt: (v) => sleepEfficiencyDelta(l, v),
      ),
      );
    }

    // Timing is measured on an axis anchored at last night's onset: every past
    // night becomes signed minutes relative to it, wrapped across midnight, so
    // 11:50 PM and 12:10 AM are twenty minutes apart rather than 23 hours. The
    // band edges are formatted back into clock times, which is the only form
    // anyone reads a bedtime in.
    final onset = (n['onset_ts'] as num?)?.round();
    if (onset != null && d.onsetHistory.isNotEmpty) {
      final rel = [for (final o in d.onsetHistory) _relMinutes(o, onset)];
      rows.add(_Compare(
        label: l?.sleepDetailAskOnTime ??
            'Did you fall asleep at your usual time?',
        value: clockOfTs(onset),
        tonight: 0,
        history: rel,
        color: C.purple,
        low: l?.sleepDetailEarlierThanUsual ?? 'earlier than usual',
        high: l?.sleepDetailLaterThanUsual ?? 'later than usual',
        fmt: (v) => clockOfTs(onset + (v * 60).round()),
        dfmt: (v) => hm(v),
      ),
      );
    }

    final have = [
      d.tstHistory.length,
      d.deepHistory.length,
      d.effHistory.length,
      d.onsetHistory.length,
    ].reduce(math.max);

    // Title and the COUNT, no prose. The sentence about population averages
    // was slop; "3 of 7 nights so far" is the one thing on this card a user can
    // act on — it says the comparison is coming and when. Dropping the whole
    // card took the count with it.
    if (rows.isEmpty || have < _minNights) {
      return _values(StatusCard(
        l?.sleepDetailNotEnoughNightsTitle ?? 'Not enough nights to compare',
        l?.sleepDetailNightsSoFar(have, _minNights) ??
            '$have of $_minNights nights so far',
        icon: LucideIcons.chartNoAxesColumn,
      ),
      );
    }

    return Column(children: [
      Surface(
        child: Column(children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const SizedBox(height: S.x5),
            rows[i],
          ],
        ],
          ),
      ),
      const SizedBox(height: S.x2),
      Text(
          l?.sleepDetailBarExplain ??
              'The bar is the middle half of your own nights.',
          style: F.over.copyWith(color: p.ink3, height: 1.5),
        ),
    ],
    );
  }

  /// Signed minutes from [ref] to [t], as times of day, wrapped to ±12 h.
  static double _relMinutes(int t, int ref) {
    final a = DateTime.fromMillisecondsSinceEpoch(t * 1000);
    final b = DateTime.fromMillisecondsSinceEpoch(ref * 1000);
    var diff = (a.hour * 60 + a.minute) - (b.hour * 60 + b.minute);
    if (diff > 720) diff -= 1440;
    if (diff < -720) diff += 1440;
    return diff.toDouble();
  }

  // ── UNUSUAL ───────────────────────────────────────────────────────────────

  /// Only what genuinely stands out, and only against this user's own record.
  ///
  /// An extreme is a FACT — "the shortest night in your last 28" needs no
  /// threshold, no population norm and no model. Everything softer than an
  /// extreme is already visible one section up, where it belongs. When nothing
  /// qualifies, that is the answer and it is shown.
  Widget? _unusual(BuildContext c, P p, SleepData d, Map<String, dynamic> n) {
    final l = AppLocalizations.of(c);
    final items = <Widget>[];

    void extreme(
      double? v,
      List<double> hist,
      String noun,
      String lowLabel,
      String highLabel,
      String Function(double) fmt,
    ) {
      if (v == null || hist.length < _recordNights) return;
      final lo = hist.reduce(math.min), hi = hist.reduce(math.max);
      // Strictly beyond, not equal to. Stage minutes are whole minutes so ties
      // are ordinary, and a tie printed "less than any of your last 20 nights,
      // the lowest of which was 41m" — the claim and its evidence disagreeing
      // in one sentence.
      if (v < lo) {
        items.add(InsightCard(
            lowLabel,
            l?.sleepDetailLessThanAny(noun, fmt(v), hist.length, fmt(lo)) ??
                '$noun ${fmt(v)} — less than any of your last ${hist.length} '
                    'nights, the lowest of which was ${fmt(lo)}.',
            icon: LucideIcons.trendingDown,
            color: C.orange,
          ),
        );
      } else if (v > hi) {
        items.add(InsightCard(
            highLabel,
            l?.sleepDetailMoreThanAny(noun, fmt(v), hist.length, fmt(hi)) ??
                '$noun ${fmt(v)} — more than any of your last ${hist.length} '
                    'nights, the highest of which was ${fmt(hi)}.',
            icon: LucideIcons.trendingUp,
            color: C.green,
          ),
        );
      }
    }

    extreme(
        (n['duration_min'] as num?)?.toDouble(),
        d.tstHistory,
        l?.sleepDetailYouSlept ?? 'You slept',
        l?.sleepDetailShortestNightLately ?? 'Your shortest night lately',
        l?.sleepDetailLongestNightLately ?? 'Your longest night lately',
        hm,
    );
    // SLP-13a — NO deep-sleep extreme. `segment.dart` emits
    // `deep_low_confidence` and calls the Light/Deep split unvalidated; ranking
    // last night's deep minutes against 28 other nights of the same unvalidated
    // split is the most confident wrong claim the screen could make. The row in
    // "Against your usual" stays, because a band is a distribution, not a
    // record claim.

    // Detection against the user's own resting baseline, never a diagnosis: a
    // sleeping heart rate this far above baseline is the signal the illness
    // watch is built on, and it is worth saying on the night it happens.
    // ONE CARD ABOUT THE NIGHT'S AUTONOMIC STATE, EVER.
    //
    // When the rough-night card is up it says everything this one says and
    // more, off a strictly harder gate: `elevated` is a flat baseline + 4 bpm
    // on one channel, the rough card needs two of four channels past their own
    // minimal detectable change on this person's scale. Showing both puts two
    // cards on one observation and the reader cannot tell they are one.
    final rough = Shown.data<RoughNight>(c, SleepSection.observation);
    if (rough != null) {
      items.add(RoughNightCard(
        // Another night is another card: nothing picked or saving carries over.
        key: ValueKey(rough.day),
        night: rough,
        onDismiss: _model.dismissObservation,
      ),
      );
    }

    final noc = n['nocturnal'];
    final vsBase = noc is Map ? noc['vs_baseline_bpm'] as num? : null;
    // Closing or answering the rough card must not bring this one up instead.
    final dismissed = Prefs.getString(kRoughNightDismissed, '') == d.day;
    if (rough == null &&
        !dismissed &&
        noc is Map &&
        noc['elevated'] == true &&
        vsBase != null) {
      items.add(InsightCard(
        l?.sleepDetailSleepingHrHighTitle ?? 'Sleeping heart rate ran high',
        l?.sleepDetailSleepingHrHighBody(displayFixed(vsBase, 1)) ??
            '${displayFixed(vsBase, 1)} bpm above your usual. Common after alcohol, a late meal, a hard session or an infection starting. A measurement, not a diagnosis.',
        icon: LucideIcons.heartPulse,
        color: C.red,
      ),
      );
    }

    if (items.isEmpty) {
      // Only claim "nothing unusual" once there is enough history to have
      // looked. Before that the section is absent rather than reassuring from
      // no evidence — and the section above has already said why.
      // Nor over a card the user closed: something did stand out.
      if (dismissed ||
          d.tstHistory.length < _recordNights ||
          !Shown.has(c, SleepSection.observation) ||
          Shown.failed(c, SleepSection.observation)) {
        return null;
      }
      return Surface(
        color: p.card2,
        elevation: 0,
        child: Row(children: [
          Icon(LucideIcons.check, size: 16, color: p.on(C.green)),
          const SizedBox(width: S.x3),
          Expanded(
            child: Text(l?.sleepDetailNothingStoodOut ?? 'Nothing stood out.',
                style: F.cap.copyWith(color: p.ink2, height: 1.5),
              ),
          ),
        ],
        ),
      );
    }

    return Column(children: [
      for (var i = 0; i < items.length; i++) ...[
        if (i > 0) const SizedBox(height: S.x3),
        items[i],
      ],
    ],
    );
  }

  // ── OVERNIGHT SIGNALS ─────────────────────────────────────────────────────

  Widget _overnight(BuildContext c, P p, SleepData d) {
    final loc = AppLocalizations.of(c);
    /// One lane as `(timestamp, value)`. The timestamp is the point — the
    /// signals arrive on different cadences.
    List<(int, double)> stamped(String key) {
      final l = d.timeline[key];
      if (l is! List) return const [];
      return [
        for (final e in l)
          if (e is Map && e['v'] is num && e['t'] is num)
            ((e['t'] as num).round(), (e['v'] as num).toDouble()),
      ];
    }

    final n = d.night;
    final hr = stamped('hr'),
        hrv = stamped('hrv'),
        resp = stamped('resp'),
        temp = stamped('skin_temp');
    final all = [...hr, ...hrv, ...resp, ...temp];

    // The night's own nocturnal summary — measured, and until now shown
    // nowhere on the screen that owns it.
    final noc = d.night['nocturnal'];
    final respV = (d.night['resp'] is Map)
        ? (d.night['resp'] as Map)['value'] as num?
        : null;
    // Three, not four: `InlineMetrics` divides the card evenly, and a fourth
    // column truncates "14.2 br/min" to "14.2 br/…" at 390 pt. The nocturnal
    // dip was the fourth and is the one number here that is a ratio of two
    // others rather than a reading of its own.
    final summary = <(String, String, Color)>[
      if (noc is Map && noc['sleeping_hr_avg'] != null)
        (loc?.sleepDetailSleepingHr ?? 'SLEEPING HR',
            sleepReadingText(loc, noc['sleeping_hr_avg'] as num, 0, 'bpm'),
            C.red,
        ),
      if (noc is Map && noc['sleeping_hr_min'] != null)
        (loc?.sleepDetailLowest ?? 'LOWEST',
            sleepReadingText(loc, noc['sleeping_hr_min'] as num, 0, 'bpm'),
            C.blue,
        ),
      if (respV != null)
        (loc?.sleepDetailBreathingCaps ?? 'BREATHING',
            sleepReadingText(loc, respV, 1, 'br/min'), C.teal,
        ),
    ];

    if (all.isEmpty) {
      return summary.isEmpty
          ? _noOvernightLines(c)
          : Surface(child: InlineMetrics(summary),
            );
    }

    // ONE grid for all lanes. `NightStack` reads index as instant, so lanes of
    // different lengths spread across the same width put different times under
    // one vertical slice — which is the entire premise of a stacked night view.
    // The window is the night the axis labels name, and the column count is the
    // densest lane, capped: past ~a column per pixel the extra buckets only add
    // holes.
    var t0 = (n['onset_ts'] as num?)?.round() ??
        all.map((e) => e.$1).reduce((a, b) => a < b ? a : b);
    var t1 = (n['wake_ts'] as num?)?.round() ??
        all.map((e) => e.$1).reduce((a, b) => a > b ? a : b);
    if (t1 <= t0) {
      t0 = all.map((e) => e.$1).reduce((a, b) => a < b ? a : b);
      t1 = all.map((e) => e.$1).reduce((a, b) => a > b ? a : b);
    }
    // The bucket width is set by the SPARSEST lane, not the densest.
    //
    // Heart rate is stored per minute and breathing and skin temperature per
    // five, so a grid sized to heart rate leaves four empty buckets between
    // every breathing sample — and an empty bucket is a HOLE, which the painter
    // correctly draws as a break. The breathing lane was therefore drawn as a
    // dotted line on every night the app has ever rendered, describing a sensor
    // dropout that never happened. Sizing the grid to the slowest lane makes
    // every lane continuous and costs the fast lane nothing a 330 pt chart
    // could have shown anyway. Lanes with almost nothing in them are excluded
    // from the vote (they really are sparse) and the floor keeps a stray short
    // lane from coarsening the whole night.
    //
    // The vote counts points INSIDE the window, not stored points. These lanes
    // are ALL-DAY curves — `hr_curve` at one a minute, `resp_day`/
    // `skin_temp_day` at one per five — so voting on their total length picked
    // ~385 columns from the 24 h heart-rate lane and left the 5-min lanes with
    // a hole in three buckets out of four, on every normal night.
    int inWindow(List<(int, double)> l) {
      var n = 0;
      for (final (t, _) in l) {
        if (t >= t0 && t <= t1) n++;
      }
      return n;
    }

    final lens = [
      for (final l in [hr, hrv, resp, temp])
        if (inWindow(l) >= 8) inWindow(l),
    ];
    // The floor is the admission threshold, not 60: a lane admitted with 48
    // in-window samples was still stretched over 60 buckets and drawn broken.
    final cols = t1 <= t0
        ? 0
        : lens.isEmpty
            ? 2
            : lens.reduce(math.min).clamp(8, 480);

    /// Bucket mean per column; null where the lane has nothing in that
    /// bucket. A null is a HOLE — the painter breaks the line rather than
    /// drawing across a gap the data never covered.
    List<double?> grid(List<(int, double)> v) {
      final sum = List<double>.filled(cols, 0), cnt = List<int>.filled(cols, 0);
      for (final (t, x) in v) {
        if (t < t0 || t > t1) continue;
        final i = (((t - t0) / (t1 - t0)) * (cols - 1)).round().clamp(0, cols - 1,
        );
        sum[i] += x;
        cnt[i]++;
      }
      return [
        for (var i = 0; i < cols; i++)
          cnt[i] == 0 ? null : sum[i] / cnt[i],
      ];
    }

    final series = <List<double?>>[], colors = <Color>[];
    final legend = <(String, Color)>[];
    final axes = <AxisSpec?>[];
    final units = <String>[];

    // Each lane keeps its own scale — they are different quantities — but the
    // scale is PINNED to the night's own range and its unit is named. Three
    // unlabelled lines on three invisible axes was the least readable chart
    // in the app.
    void lane(List<(int, double)> raw, String label, String unit, Color col,
        {String Function(double) format = axisInt, bool range = true,
    }) {
      if (raw.isEmpty || cols == 0) return;
      final g = grid(raw);
      final present = <double>[for (final v in g) ?v];
      if (present.length < 2) return;
      series.add(g);
      colors.add(col);
      // The night's own low and high, in numbers. A lane is auto-fitted to
      // its night, so without them a 52–55 bpm night and a 48–80 one drew
      // the same height of wiggle and nothing on the card told them apart.
      var lo = present.first, hi = present.first;
      for (final v in present) {
        if (v < lo) lo = v;
        if (v > hi) hi = v;
      }
      legend.add((
          range
              ? '$label ${format(lo)}–${format(hi)} ${uiText(c, unit)}'
              : '$label (${uiText(c, unit)})',
          col,
      ));
      axes.add(AxisSpec.of(present, ticks: 2, format: format));
      units.add(unit);
    }

    // Solved against the card, like every other mark: raw pigment measures
    // 1.7-2.5:1 on white and a lane's colour is what tells you which signal
    // you are looking at.
    lane(hr, loc?.sleepDetailHeartRate ?? 'Heart rate', 'bpm', p.on(C.red));
    lane(hrv, loc?.sleepDetailHrv ?? 'HRV', 'ms', p.on(C.green));
    lane(resp, loc?.sleepDetailBreathing ?? 'Breathing', 'br/min', p.on(C.teal),
    );
    // Skin temperature is a deviation, and only gen5's is in °C. The unit
    // says so rather than implying a thermometer. No low–high: sensor counts
    // like "-206.6–68.2" read as impossible temperatures.
    lane(temp, loc?.sleepDetailSkinTemp ?? 'Skin temp', 'rel', p.on(C.orange),
        format: axisFixed, range: false,
    );

    if (series.isEmpty) {
      return summary.isEmpty
          ? _noOvernightLines(c)
          : Surface(child: InlineMetrics(summary),
            );
    }
    final linked = n['onset_ts'] is num &&
        n['wake_ts'] is num &&
        t0 == (n['onset_ts'] as num).round() &&
        t1 == (n['wake_ts'] as num).round();
    return Surface(
      child: Column(children: [
        if (summary.isNotEmpty) ...[
          InlineMetrics(summary),
          const SizedBox(height: S.x5),
        ],
        ChartFrame(
          section: SleepSection.signals,
          title: loc?.sleepDetailThroughTheNight ?? 'Through the night',
          unit: units.map((u) => uiText(c, u)).join(' · '),
          height: 44.0 * series.length + 20,
          xLabels: [
            clockOfTs(n['onset_ts'] as num?),
            clockOfTs(n['wake_ts'] as num?),
          ],
          legend: legend,
          // No footnote. The legend already names each lane and its unit, and
          // the lanes are visibly separate — a paragraph explaining that they
          // are separate was describing the picture instead of letting it work.
          // The hypnogram's cursor, on the same onset→wake clock: scrub
          // either chart and both show the same instant, with the readout
          // under each. Only when the night has both ends, which is what
          // makes the two time bases one.
          child: linked
              ? ValueListenableBuilder<int?>(
valueListenable: _scrubT,
builder: (c, _, _) => Scrubber(
                  value: _fracIn(_scrubT.value, (t0, t1)),
                  onChanged: (v) => _scrubT.value = _instantAt(v, (t0, t1)),
                  label: loc?.sleepDetailThroughTheNight ?? 'Through the night',
                  describe: (v) {
                    final t = _instantAt(v, (t0, t1));
                    final (known, stage) = SleepData.stageAt(n, t);
                    return _scrubSays(
                        c, p, d, _scrubBase(c, clockOfTs(t), known, stage), t,
                      );
                  },
                  child: CustomPaint(
                      size: Size.infinite,
                      painter: NightStack(series, colors,
                          axes: axes,
                          selectedX: _fracIn(_scrubT.value, (t0, t1)),
                          cursor: p.ink,
                      ),
                    ),
                ),
)
              : CustomPaint(
                  size: Size.infinite,
                  painter: NightStack(series, colors, axes: axes),
                  ),
        ),
        if (linked)
          ValueListenableBuilder<int?>(
            valueListenable: _scrubT,
            builder: (c, _, _) => _scrubPanel(c, p, d, n),
          ),
      ],
      ),
    );
  }

  // ── TONIGHT ───────────────────────────────────────────────────────────────

  /// What to do before the next night: the target bedtime, the alarm and the
  /// "Going to bed" tap. Vitals only has no need or target to show, so there
  /// it is the alarm and the tap.
  Widget _tonight(BuildContext c, P p, SleepData? d) {
    final l = AppLocalizations.of(c);
    final alarm = alarmArmOfContext(c);
    final paired = alarm != null && c.select<AppState, bool>((a) => a.isPaired);
    final target = VitalsOnlyMode.instance.on ||
            (d == null && Shown.failed(c, SleepSection.history))
        ? null
        : Slow(
            section: SleepSection.history,
            child: d == null ? const Text('—') : _target(c, p, d),
          );
    return Section(
      l?.sleepDetailTonightSection ?? 'Tonight',
      Surface(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // No app state (golden, widget test): no store to write a tap to.
          if (alarm == null) ?target else Fast(child: _liveTap(target)),
          // The alarm buzzes the band; without one it has nothing to arm.
          if (paired) ...[
            const SizedBox(height: S.x3),
            Divider(color: p.line, height: 1),
            Fast(child: alarmDoor(c, alarm.$1, alarm.$2, inCard: true)),
          ],
        ]),
      ),
    );
  }

  Widget _target(BuildContext c, P p, SleepData d) {
    final l = AppLocalizations.of(c);
    final need = d.need.value;
    final bed = d.bedtime.value;
    final debt = d.debt.value;
    final reason = [
      if (need != null) l?.sleepDetailYourNeedIs(hm(need)) ?? 'Your need is ${hm(need)}',
      if (debt != null && debt >= 1)
        l?.sleepDetailYouAreDown(hm(debt)) ?? 'you are ${hm(debt)} down',
    ].join(', ');
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x4),
      child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: need == null && bed == null
              ? [
                  Text(
                      whyFromNote(d.need.note) ??
                          l?.sleepDetailSleepNeedNotEstablished ??
                          'Sleep need not established',
                      style: F.body.copyWith(color: p.ink2)),
                ]
              : [
                  Text(
                      bed != null
                          ? (l?.sleepTurnInBy ?? 'Turn in by')
                          : (l?.homeNeed ?? 'Need'),
                      style: F.cap.copyWith(color: p.ink3)),
                  Text(bed != null ? clock(bed) : hm(need),
                      style: F.n34.copyWith(color: p.ink)),
                  if (reason.isNotEmpty) ...[
                    const SizedBox(height: S.x2),
                    Text('$reason.',
                        style: F.body.copyWith(color: p.ink2, height: 1.5)),
                  ],
                ]),
    );
  }
}

// ── the comparison row ──────────────────────────────────────────────────────

/// One measure of last night against the middle half of the user's own nights.
///
/// Deliberately not a chart: a full plot per measure is four charts in a
/// section nobody would read, and the only two facts here are "where is the
/// band" and "where did last night land". A strip carries both, and the
/// sentence under it carries the same thing in words for anyone who cannot see
/// the strip.
class _Compare extends StatelessWidget {
  final String label, value, low, high;
  final double tonight;
  final List<double> history;
  final Color color;

  /// How far [tonight] could be wrong on this row's own axis, in the same
  /// units. Zero for a measured quantity. Non-zero on a row whose value is an
  /// ESTIMATE with a published interval (SLP-13): the verdict then needs the
  /// whole interval to clear the band, and it states the direction without a
  /// size, because the size would be a difference of two things neither of
  /// which is a count.
  final double blur;

  /// [fmt] renders a value on this row's axis (minutes → `7h 23m`, relative
  /// minutes → a clock time). [dfmt] renders the SIZE of a difference on it.
  final String Function(double) fmt, dfmt;

  const _Compare({
    required this.label,
    required this.value,
    required this.tonight,
    this.blur = 0,
    required this.history,
    required this.color,
    required this.low,
    required this.high,
    required this.fmt,
    required this.dfmt,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final band = _band(history);

    final head = Row(children: [
      Expanded(child: Text(label, style: F.body.copyWith(color: p.ink)),
        ),
      const SizedBox(width: S.x2),
      Flexible(
        child: Figure(value,
            textAlign: TextAlign.right,
            style: F.n17.copyWith(color: p.ink, fontWeight: FontWeight.w600),
          ),
      ),
    ],
    );

    if (band == null) {
      // The value is real, the comparison is not available yet. Say which is
      // which rather than dropping the row or drawing an empty band.
      return Column(children: [
        head,
        const SizedBox(height: S.x1),
        Figure(
            l?.sleepDetailNoPersonalRangeYet(history.length, _minNights) ??
                'No personal range yet — ${history.length} of $_minNights nights.',
            style: F.over.copyWith(color: p.ink3),
          ),
      ],
      );
    }

    final verdict = tonight + blur < band.lo
        ? (blur > 0 ? _capitalise(low) : '${dfmt((band.mid - tonight).abs())} $low')
        : tonight - blur > band.hi
            ? (blur > 0
                ? _capitalise(high)
                : '${dfmt((tonight - band.mid).abs())} $high')
            : blur > 0
                // NOT "typical". The interval overlaps the band, which means
                // this night is not far enough from usual for us to tell —
                // a different statement, and the honest one.
                ? (l?.sleepDetailNotFarEnoughToCall ??
                    'Not far enough from usual to call')
                : (l?.sleepDetailTypicalForYou ?? 'Typical for you');

    final lo = math.min(tonight, history.reduce(math.min));
    final hi = math.max(tonight, history.reduce(math.max));

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      head,
      const SizedBox(height: S.x3),
      _Strip(
          lo: lo,
          hi: hi,
          bandLo: band.lo,
          bandHi: band.hi,
          mark: tonight,
          color: color,
        ),
      const SizedBox(height: S.x2),
      Figure(
          l?.sleepDetailVerdictSummary(
                  verdict, fmt(band.lo), fmt(band.hi), band.n,
                ) ??
              '$verdict · usual ${fmt(band.lo)}–${fmt(band.hi)} over ${band.n} '
                  'nights',
          style: F.over.copyWith(color: p.ink3, height: 1.5),
        ),
    ],
    );
  }
}

/// The strip: a neutral track across the observed range, the middle half of the
/// user's nights filled in, and last night as a mark that overhangs both so it
/// is legible whether it lands on the band or off it.
class _Strip extends StatelessWidget {
  final double lo, hi, bandLo, bandHi, mark;
  final Color color;

  const _Strip({
    required this.lo,
    required this.hi,
    required this.bandLo,
    required this.bandHi,
    required this.mark,
    required this.color,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final span = hi - lo;
    double f(double v) => span <= 0 ? .5 : ((v - lo) / span).clamp(0.0, 1.0);
    return ExcludeSemantics(
      child: LayoutBuilder(
        builder: (c, box) {
          final w = box.maxWidth;
          final left = f(bandLo) * w;
          // A degenerate band (every night identical) still has to be visible,
          // so it keeps a minimum width rather than collapsing to nothing.
          final width = math.max(4.0, (f(bandHi) - f(bandLo)) * w);
          return SizedBox(
            height: 18,
            width: w,
            child: Stack(children: [
              Positioned(
                left: 0,
                top: 5,
                width: w,
                height: 8,
                child: DecoratedBox(
                    decoration:
                        BoxDecoration(color: p.track, borderRadius: R.rPill,
                    ),
                  ),
              ),
              Positioned(
                left: math.min(left, w - width),
                top: 5,
                width: width,
                height: 8,
                child: DecoratedBox(
                    decoration: BoxDecoration(
                        color: p.on(color), borderRadius: R.rPill,
                    ),
                  ),
              ),
              Positioned(
                left: (f(mark) * w - 1.5).clamp(0.0, w - 3),
                top: 0,
                width: 3,
                height: 18,
                child: DecoratedBox(
                    decoration:
                        BoxDecoration(color: p.ink, borderRadius: R.rPill,
                    ),
                  ),
              ),
            ],
            ),
          );
        },
      ),
    );
  }
}

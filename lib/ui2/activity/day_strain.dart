// DAY STRAIN — when the day's effort actually happened.
//
// `getDayStrain` was fully implemented and called by nothing. Everything drawn
// here was already computed and persisted: `series.strain_curve` (one point per
// WAKE MINUTE), the zone minutes, and `max_hr_used` — the ceiling the pipeline
// actually integrated against, printed rather than laundered into the score.
//
// The CURVE leads. The 0–21 is a summary of the curve, not the other way round:
// two days can land on the same number with completely different shapes, and
// the shape is the thing you can act on.
//
// What this screen deliberately does NOT draw:
//   * CTL/ATL/TSB. That is a fortnight of history and it already has a card one
//     tap away on the Workout tab. A day screen repeating it is noise.
//   * the resting heart rate TRIMP was anchored on. `getDayHeart`'s
//     `resting_hr` is now that same nocturnal number (`scalars.rhr` no longer
//     falls back to daytime HR), so it COULD be printed — it just does not earn
//     a line on a day screen whose subject is the curve. Naming the input in a
//     sentence is enough.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../data/day_label.dart';
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../l10n/decimal_text.dart';
import '../../models/metric.dart' show whyFromNote;
import '../../state/clock_format.dart' show dayAxisLabels;
import '../screens/coach.dart' show AskCoachRow;
import '../screens/detail_load.dart';
import '../screens/home_screen.dart' show asOfText;
import '../screens/metric_detail.dart' show dayNavRow, detailScaffold;
import '../ui2.dart';
import 'catalogue.dart' show zonesWhy;
import 'zones.dart' show ZonesDetail;

/// Below this the day is not comparable to a full one and the screen says so.
/// Wear coverage is a percentage of the whole day, so a normal night off the
/// wrist already costs ~30 points — this is "most of the waking day", not
/// "nearly all of it".
const _lowCoveragePct = 60;

/// The trace, the score, and everything needed to say what the score is made
/// of. Every field is nullable: a day the band never saw renders its absence.
class DayStrainData {
  /// The local day the strain actually came from. `getDayStrain` falls back to
  /// the last settled bundle while today is still deriving, so this is read off
  /// the curve's own timestamps, or off the payload's `served_day` when there
  /// is no curve, rather than off the label we asked for.
  final DateTime? day;

  /// One slot per minute of [day], null where nothing was recorded. A compacted
  /// curve under a 00:00–24:00 axis draws a sync gap as though it were measured.
  final List<double?> curve;

  final double? strain;

  /// Five zone minutes, or null when the day banked no split.
  final List<int>? zoneMin;

  /// The HR ceiling the pipeline integrated against — `max_hr_used`, the same
  /// number the maths saw.
  final num? maxHrUsed;

  /// Whether [maxHrUsed] is the maximum the user typed, not the age estimate.
  final bool maxHrEntered;

  /// TS-04 — which anchors THIS day's zone bars were binned on: 'karvonen'
  /// (observed ceiling + measured resting HR), 'observed' (measured ceiling
  /// only) or 'tanaka' (the age estimate). The bar's footnote states what the
  /// bar IS, rather than what it usually is.
  final String? zoneSource;
  final num? zoneMaxHr;

  /// The five lower zone edges, in bpm, of the set this day was binned with.
  final List<num>? zoneLowerBpm;

  final int? peakHr, wornMin, coveragePct;

  /// When [wornMin] and [coveragePct] were last computed, if an earlier
  /// derive's wear was carried forward (#450). Null when they are current.
  final int? wearAsOf;

  /// WHY the day has no strain, as the bundle said it — never a sentence
  /// written on this screen. Null means nothing came back with the absence, and
  /// the screen then says exactly that.
  final String? note;

  /// The days that derived, NEWEST FIRST, for the day stepper. Empty when the
  /// screen was handed its data (goldens) or the list could not be read; with
  /// fewer than two the stepper draws nothing.
  final List<String> days;

  const DayStrainData({
    this.day,
    this.curve = const [],
    this.strain,
    this.zoneMin,
    this.maxHrUsed,
    this.maxHrEntered = false,
    this.zoneSource,
    this.zoneMaxHr,
    this.zoneLowerBpm,
    this.peakHr,
    this.wornMin,
    this.coveragePct,
    this.wearAsOf,
    this.note,
    this.days = const [],
  });

  bool get hasCurve => curve.any((v) => v != null);

  /// The local label of the day this screen shows (today when [day] is null).
  String get shownDay => day == null ? todayLabel() : dayLabelOf(day!);

  /// Lays the curve's epoch-second points onto the fixed 00:00–24:00 axis,
  /// one slot per WALL-CLOCK minute of the first point's local day.
  ///
  /// The slot is the local `hour * 60 + minute`, not minutes elapsed since
  /// midnight: a fall-back day is 1500 minutes long and a spring-forward day
  /// 1380, so elapsed minutes pushed everything after the transition an hour
  /// off the axis labels, and on fall-back cut 23:00–24:00 — the end of a
  /// cumulative curve, which left the trace short of the day strain printed
  /// under it. On the repeated hour the later sample wins (points arrive in
  /// time order), which is the right one for a running total.
  static (DateTime?, List<double?>) gridCurve(List<(int, double)> pts) {
    if (pts.isEmpty) return (null, const <double?>[]);
    final first = DateTime.fromMillisecondsSinceEpoch(pts.first.$1 * 1000);
    final day = DateTime(first.year, first.month, first.day);
    final out = List<double?>.filled(1440, null);
    for (final p in pts) {
      final t = DateTime.fromMillisecondsSinceEpoch(p.$1 * 1000);
      if (t.isBefore(day)) continue;
      // The curve runs wake to bedtime, so a late sleeper's last minutes fall
      // after local midnight. Draw them at the end of the axis (latest wins)
      // rather than dropping them: the trace must end at the printed strain.
      final sameDay =
          t.year == day.year && t.month == day.month && t.day == day.day;
      out[sameDay ? t.hour * 60 + t.minute : 1439] = p.$2;
    }
    return (day, out);
  }

  /// [forDay] is the label the caller is looking at; null means today. Home's
  /// day switcher passes it, so a past day's strain ring opens that day's
  /// curve rather than today's.
  ///
  /// [days] is the stepper's list from an earlier load; passing it skips
  /// re-reading every derived day on each step.
  static Future<DayStrainData> load(LocalRepository repo,
      {String? forDay, List<String>? days}) async {
    final asked = forDay ?? todayLabel();
    // The stepper's days, read beside the strain rather than before it. A
    // failed read costs the stepper, never the screen.
    Future<List<String>> readDays() async {
      if (days != null) return days;
      try {
        return await repo.availableDays();
      } catch (_) {
        return const [];
      }
    }

    final daysRead = readDays();
    final s = await repo.getDayStrain(asked);
    final stepDays = await daysRead;
    if (s.isEmpty) return DayStrainData(days: stepDays);

    final pts = <(int, double)>[
      for (final e in (s['curve'] as List? ?? const []))
        if (e is Map && e['t'] is num && e['v'] is num)
          ((e['t'] as num).toInt(), (e['v'] as num).toDouble()),
    ];

    final (curveDay, grid) = gridCurve(pts);
    // A day can carry a strain with no curve (an import, a rescaled old day):
    // then the repository's own label says which day was served.
    final day = curveDay ?? DateTime.tryParse('${s['served_day']}');

    // Wear for THE DAY THAT WAS SERVED, not the day we asked for — both
    // reads fall back the same way, so asking for the resolved label is what
    // keeps the coverage figure and the trace describing one day.
    //
    // Read even when there is NO curve, which it did not used to be. Whether
    // the band saw the day is what decides if "wear the band through the day"
    // is an instruction or an insult, and a day with no strain is exactly the
    // day that question gets asked on.
    Map<String, dynamic> wear = const {};
    try {
      wear = await repo.getDayWear(day == null ? asked : dayLabelOf(day));
    } catch (_) {
      wear = const {};
    }

    final z = s['zones'];
    final zoneMin = z is Map &&
            [for (var i = 1; i <= 5; i++) z['z$i']].every((v) => v is num)
        ? [for (var i = 1; i <= 5; i++) (z['z$i'] as num).toInt()]
        : null;

    final hr = s['hr'];
    return DayStrainData(
      day: day,
      curve: grid,
      strain: (s['strain'] as num?)?.toDouble(),
      zoneMin: zoneMin,
      maxHrUsed: s['max_hr_used'] as num?,
      maxHrEntered: s['max_hr_source'] == 'entered',
      zoneSource: s['zone_source'] as String?,
      zoneMaxHr: s['zone_max_hr'] as num?,
      zoneLowerBpm: switch (s['zone_lower_bpm']) {
        final List e when e.length == 5 && e.every((v) => v is num) =>
          e.cast<num>(),
        _ => null,
      },
      peakHr: hr is Map ? (hr['max'] as num?)?.toInt() : null,
      wornMin: (wear['worn_min'] as num?)?.toInt(),
      coveragePct: (wear['coverage_pct'] as num?)?.toInt(),
      wearAsOf: (wear['as_of'] as num?)?.toInt(),
      // The headline absence's reason, at the top level of the payload — the
      // same string as `absent.strain`.
      note: s['note'] as String?,
      days: stepDays,
    );
  }
}


class DayStrainDetail extends StatefulWidget {
  /// Preloaded, for goldens. Null means read the repo on open.
  final DayStrainData? data;

  /// The day to read, as a local label. Null means today.
  final String? day;
  const DayStrainDetail({super.key, this.data, this.day});

  @override
  State<DayStrainDetail> createState() => _DayStrainDetailState();
}

class _DayStrainDetailState extends DetailState<DayStrainDetail, DayStrainData> {
  _DayStrainDetailState() : super('day_strain');

  @override
  DayStrainData? get handed => widget.data;
  @override
  String? get initialDay => widget.day ?? todayLabel();
  @override
  String? resolvedDay(DayStrainData data) => data.day == null ? null : data.shownDay;
  @override
  Future<DayStrainData> read(LocalRepository repo) {
    final days = model.last?.days;
    return DayStrainData.load(repo, forDay: requestedDay,
        days: days == null || days.isEmpty ? null : days);
  }

  @override
  Future<void> showDay(String next) async {
    requestedDay = next;
    final outcome = await load(LoadCause.day);
    // A failed step returns to the last completed curve. A step overtaken
    // by a newer one leaves the newer one alone.
    final previous = model.last;
    if (mounted && outcome is RefreshFailed && requestedDay == next &&
        previous != null) {
      requestedDay = model.lastDay;
      model.accept(About.day(model.key, requestedDay!, settings),
          LoadCause.day, previous);
    }
  }

  // A flat placeholder trace, so the trace card and the inputs section mount.
  // Zone minutes stay unset: their bars are drawn from decoration lengths,
  // which the mask keeps, and a placeholder length would read as a reading.
  @override
  DayStrainData shape(DayStrainData? last) =>
      DayStrainData(day: DateTime.now(), curve: const [0, 0]);

  @override
  Widget detail(BuildContext c, DayStrainData? value) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final d = value ?? const DayStrainData();
    final day = d.day;
    // The date the drawn day IS. `getDayStrain` serves the last settled bundle
    // while today is still deriving, and a screen headed "Today" over
    // yesterday's trace is the whole reason this is read off the curve.
    // Same rule as Day Steps: the stepper names the day, so the nav bar only
    // does when there is no stepper.
    final sub = day == null || d.days.length >= 2
        ? ''
        : dayLabelOf(day) == todayLabel()
        ? (l?.dayStrainToday ?? 'TODAY')
        : localizedDate(day, l?.localeName ?? 'en', pattern: 'd MMMM');

    return detailScaffold(
      c,
      l?.dayStrainTitle ?? 'Day strain',
      [
        ...dayNavRow(requestedDay, model.last?.days ?? const [], showDay),
        if (Shown.failed(c, model.key))
          StatusCard(
            l?.wellnessLoadFailedTitle ?? 'This could not be read',
            l?.homeLoadFailedBody ?? 'Nothing was deleted.',
            fix: l?.homeTryAgain ?? 'Try again',
            onFix: () => load(LoadCause.retry),
          )
        else
          detailBody(c, (d) => [
            ..._trace(p, l, d),
            _askCoach(l, d),
            ..._zones(p, l, d),
            Section(l?.dayStrainInputsSection ?? 'What this is made of',
                _inputs(p, l, d)),
          ]),
      ],
      sub: sub,
    );
  }

  /// A picked day with no curve is still that day, not today.
  Widget _askCoach(AppLocalizations? l, DayStrainData d) {
    final day = d.day == null ? requestedDay ?? todayLabel() : dayLabelOf(d.day!);
    if (day == todayLabel()) {
      return AskCoachRow(
          l?.askCoachStrain ?? 'How much more should I do today?');
    }
    final on = displayDay(day, l);
    return AskCoachRow(
        l?.askCoachStrainDay(on) ??
            'How was my strain on $on against my usual?');
  }

  // ── the curve, and only then the number ────────────────────────────────────
  List<Widget> _trace(P p, AppLocalizations? l, DayStrainData d) {
    if (!d.hasCurve) {
      // THE BUNDLE'S REASON, or none. This card used to state one — "it needs a
      // resting heart rate from a scored night and a day the band was on your
      // wrist" — and it printed that on a day with a scored night (RHR 56.8)
      // and 89 % wear, because the sentence was written here rather than
      // handed over. A cause the screen did not receive is a guess.
      final why = whyFromNote(d.note, unit: 'days');
      // And "wear the band" is only an instruction on a day the band did not
      // see. Offered on a day it was on the wrist all along it is worse than
      // no button, because the user spends trust doing it.
      final saw = (d.wornMin ?? 0) > 0 || (d.coveragePct ?? 0) > 0;
      // A day CAN carry a strain with no trace behind it: `backfillStrainScale`
      // rescales the stored headline onto the current scale and DROPS the
      // per-minute curve, which cannot be rescaled with it. Measured on
      // whoop-4, that is 6 of 17 days — and on every one of them this card said
      // "this day produced no strain" directly above a day that produced 10.8.
      // The absence is the TRACE, so that is what the card is allowed to name;
      // why the trace is not stored is not something this screen was told.
      final s = d.strain;
      return [
        StatusCard(
          s == null
              ? (l?.dayStrainNoTraceTitle ?? 'No strain trace for this day')
              : (l?.dayStrainNoMinuteTraceTitle ??
                  'No minute-by-minute trace for this day'),
          s == null
              ? why ??
                  (l?.dayStrainNoReasonBody ??
                      'There is no strain for this day.')
              : (l?.dayStrainScoredNoTraceBody(displayFixed(s, 1)) ??
                  'The day strain is ${displayFixed(s, 1)}. There is no '
                      'minute-by-minute chart for it.'),
          fix: (s == null && !saw)
              ? (l?.dayStrainWearBandFix ?? 'Wear your device through the day')
              : '',
          icon: LucideIcons.trendingUp,
        ),
      ];
    }
    // The whole 0–21 scale the header names, so the ticks and the header
    // agree and two days can be compared by eye.
    const axis = AxisSpec(min: 0, max: 21, ticks: 4, format: axisInt);
    final drawn = d.curve.where((v) => v != null).length;
    return [
      Surface(
        child: Column(children: [
          ChartFrame(
            section: model.key,
            title: l?.dayStrainChartTitle ?? 'Strain through the day',
            unit: '0–21',
            height: 170,
            yAxis: axis,
            xLabels: dayAxisLabels(),
            series: d.curve,
            footnote: l?.dayStrainChartFootnote(drawn) ??
                'Effort above your usual waking pace. It can ease later if you slow back toward that pace. From $drawn recorded waking minutes.',
            child: CustomPaint(
              size: Size.infinite,
              painter: LineChart(d.curve, p.on(C.purple),
                  axis: axis, t: animate(context, 1)),
            ),
          ),
          if (d.strain != null || d.peakHr != null || d.wornMin != null) ...[
            const SizedBox(height: S.x4),
            InlineMetrics([
              if (d.strain != null)
                (l?.dayStrainTitle ?? 'Day strain', displayFixed(d.strain!, 1),
                    C.purple),
              if (d.peakHr != null)
                (l?.dayStrainPeakHr ?? 'Peak HR', '${d.peakHr} ${l?.activityZonesBpmUnit ?? 'bpm'}', C.red),
              if (d.wornMin != null)
                // #450: a carried figure says where it stops, or a frozen
                // morning reads as the whole day so far.
                (
                  d.wearAsOf == null
                      ? (l?.dayStrainWorn ?? 'Worn')
                      : (l?.dayStrainWornAsOf(
                              asOfText(d.wearAsOf!, d.shownDay, l)) ??
                          'Worn as of ${asOfText(d.wearAsOf!, d.shownDay, l)}'),
                  '${d.wornMin} ${l?.wearableUnitMin ?? 'min'}',
                  C.teal,
                ),
            ]),
          ],
        ]),
      ),
      if (d.coveragePct != null && d.coveragePct! < _lowCoveragePct)
        Padding(
          padding: const EdgeInsets.only(top: S.x4),
          child: StatusCard(
            l?.dayStrainLowCoverageTitle(d.coveragePct!) ??
                'The band saw ${d.coveragePct}% of this day',
            l?.dayStrainLowCoverageBody ??
                'Strain is a total over the minutes that were recorded, so a '
                    'partly-worn day reads lower than a full one and the two are '
                    'not comparable.',
            icon: LucideIcons.watch,
          ),
        ),
    ];
  }

  // ── where the effort sat ───────────────────────────────────────────────────
  List<Widget> _zones(P p, AppLocalizations? l, DayStrainData d) {
    final z = d.zoneMin;
    if (z == null) return const [];
    final total = z.fold<int>(0, (a, b) => a + b);
    if (total <= 0) return const [];
    return [
      Section(
        l?.dayStrainTimeInZonesSection ?? 'Time in zones',
        Surface(
          child: ZoneRows(
            [for (final v in z) v.toDouble()],
            lowerBpm: d.zoneLowerBpm,
            title: l?.dayStrainZonesChartTitle ?? 'Time in zones',
            // TS-03/TS-04 — the edges, and where THIS day's came from. Stated
            // per day, not as a standing hedge: the same screen tomorrow can be
            // banded on a measured ceiling, and a footnote that still said
            // "estimated from your age" would then be false. The 28-day
            // distribution is NOT here — it lives one tap away and is gated on
            // the same anchors (TS-05).
            footnote: zonesWhy(d.zoneSource, d.zoneMaxHr, l),
          ),
        ),
        // Progressive disclosure: this day screen gains a LINK, not a row. The
        // ceiling, the edges in bpm and the 28-day distribution are all one tap
        // behind it.
        action: l?.dayStrainHowSet ?? 'How these are set',
        onAction: () => Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const ZonesDetail())),
      ),
    ];
  }

  // ── the inputs, named ──────────────────────────────────────────────────────
  Widget _inputs(P p, AppLocalizations? l, DayStrainData d) {
    final max = d.maxHrUsed;
    return Surface(
      elevation: 0,
      color: p.card2,
      child: Text(
        [
          l?.dayStrainInputsBase ??
              'How hard your heart worked while awake, by minutes in each heart-rate zone, on a 0–21 scale.',
          if (max != null && d.maxHrEntered)
            l?.dayStrainInputsMaxHrEntered(max.round()) ??
                'Strain uses the maximum heart rate you entered, '
                    '${max.round()} bpm.'
          else if (max != null)
            l?.dayStrainInputsMaxHr(max.round()) ??
                'It assumes a maximum of ${max.round()} bpm, estimated '
                    'from your age, not measured.',
          // Said out loud because the zone bar above can now be banded on a
          // MEASURED ceiling while this number is still the age estimate, and
          // two different ceilings on one screen with nothing saying so is
          // exactly the defect TS-03a removed.
          if (max != null &&
              !d.maxHrEntered &&
              (d.zoneSource == 'karvonen' || d.zoneSource == 'observed'))
            l?.dayStrainInputsMeasuredCeilingNote ??
                'The zone bar uses your measured maximum. Strain uses the estimate.',
          l?.dayStrainInputsRhrAnchor ??
              'The other anchor is your resting heart rate from the night before, '
                  'so a night the band missed moves the whole day.',
        ].join(' '),
        style: F.cap.copyWith(color: p.ink3, height: 1.5),
      ),
    );
  }
}

// DAY STEPS — when the day's steps were counted, and by what.
//
// The day total on Home is a sum of SPANS: each stretch of the day goes to the
// sensor that was actually recording it, overlaps are counted once, and the
// rest of the day is not counted at all. That resolution has never been
// visible anywhere — the tile can say "Strap + phone" in two words and stops
// there. This is the screen that shows the stretches.
//
// WHY THE SOURCE IS THE POINT, and not a footnote on it. The two counters are
// not two readings of one quantity. Measured against camera-annotated free
// living (docs/internal/OXWALK_VALIDATION.md), a wrist reads a real walk about
// a quarter low and can read rhythmic hand work as walking — its error runs
// both ways and has no ceiling above. The same class of counter carried at the
// trunk barely over-counts at all. So a strap-counted hour and a phone-counted
// hour are different kinds of number, and the one place a user could ever learn
// that is here, beside the spans themselves.
//
// It is ONE line, in the frame's footnote, phrased for whichever sensors
// actually counted this day — not a warning per span, not a percentage beside
// every number, not a modal. No numbers from that study appear on screen: a
// "33% error" printed against today's count would be read as a correction the
// user could apply, and it is not one (the error changes sign with the
// activity, which is exactly why no gain fixes it).
//
// What this screen deliberately does NOT do: no goal, no target, no comparison
// with yesterday, no streak. It answers one question — where did today's steps
// come from — and the trend lives one screen up.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../data/day_label.dart';
import '../../data/local_repository.dart';
import '../../models/metric.dart' show whyFromNote;
import '../activity/catalogue.dart' show activityByName;
import '../profile/devices.dart' show bandLabelFor;
import '../ui2.dart';
import 'home_screen.dart' show clockOfTs, prettyDay, repoOf, thousands;
import 'metric_detail.dart'
    show dayNavLabel, dayNavRow, detailScaffold, pickDay;

/// One resolved stretch of the day.
class DayStepSpan {
  const DayStepSpan({
    required this.startTs,
    required this.endTs,
    required this.steps,
    required this.fromBand,
    this.activity,
  });

  final int startTs, endTs, steps;

  /// The band's own 100 Hz pedometer (as opposed to the phone's).
  final bool fromBand;

  /// The session type this span sits inside, when it sits inside one. Null is
  /// the ordinary case: a step count is not an activity, and the phone's hourly
  /// windows are not bouts.
  final String? activity;
}

class DayStepsData {
  const DayStepsData({
    this.day,
    this.days = const [],
    this.spans = const [],
    this.total = 0,
    this.strap = 0,
    this.phone = 0,
    this.dayTotal,
    this.daySource,
    this.note,
    this.bandLabel = _defaultBand,
    this.bandHasNoCounter = false,
  });

  /// The fallback name for the strap. Nothing is paired, or the link has not
  /// said which generation it is this process — either way, naming a model we
  /// were not told is a guess.
  static const _defaultBand = 'Your band';

  /// The day these spans belong to, and every derived day this install has —
  /// newest first, which is what [DayNav] steers over.
  final String? day;
  final List<String> days;

  final List<DayStepSpan> spans;

  /// The spans' own totals, from the ladder. Not re-summed here.
  final int total, strap, phone;

  /// What the day actually published, and off which sensor. Usually [total] —
  /// but a day whose only counter was the strap's on-chip one, derived before
  /// its hourly spans were stored, publishes a figure with no spans behind it.
  ///
  /// [total] stays the ladder's own sum, so it agrees with [strap] and [phone]
  /// and with the bars drawn from them. On a counter day the repository
  /// publishes the counter's figure as both, so the two still agree there.
  final int? dayTotal;
  final String? daySource;

  /// The bundle's own reason for an absent count. Never a sentence written
  /// here.
  final String? note;

  /// The paired band's name, in the same words the Devices screen uses —
  /// or [_defaultBand] when nothing has told us which band it is.
  final String bandLabel;

  /// The paired band has no step counter of its own (a WHOOP 4.0): it only
  /// counts while the app is receiving its live movement stream, so a walk
  /// with the phone left behind leaves no steps at all. Said on the screen so
  /// "it isn't tracking my steps" has its answer where the steps are.
  final bool bandHasNoCounter;

  bool get mixed => strap > 0 && phone > 0;

  static Future<DayStepsData> load(
    LocalRepository repo, {
    String bandLabel = _defaultBand,
    bool bandHasNoCounter = false,
    String? want,
  }) async {
    final days = await repo.availableDays();
    final day = pickDay(days, want, todayLabel()) ?? todayLabel();
    final d = await repo.getDaySteps(day);
    return DayStepsData(
      day: day,
      days: days,
      spans: [
        for (final s in (d['spans'] as List? ?? const []))
          if (s is Map &&
              s['start_ts'] is num &&
              s['end_ts'] is num &&
              s['steps'] is num)
            DayStepSpan(
              startTs: (s['start_ts'] as num).toInt(),
              endTs: (s['end_ts'] as num).toInt(),
              steps: (s['steps'] as num).toInt(),
              fromBand: s['source'] != 'phone',
              activity: s['activity'] as String?,
            ),
      ],
      total: (d['total'] as num?)?.toInt() ?? 0,
      strap: (d['strap'] as num?)?.toInt() ?? 0,
      phone: (d['phone'] as num?)?.toInt() ?? 0,
      dayTotal: (d['day_total'] as num?)?.toInt(),
      daySource: d['day_source'] as String?,
      note: d['note'] as String?,
      bandLabel: bandLabel,
      bandHasNoCounter: bandHasNoCounter,
    );
  }
}

/// 24 hourly buckets, one list per sensor, apportioned across the hours each
/// span covers.
///
/// Walked a minute at a time rather than by arithmetic on hour offsets, so the
/// two days a year that are 23 or 25 hours long put their steps in the hour
/// they happened in.
///
/// Splitting a span's steps across hours by TIME is the resolver's own model,
/// not a new claim: `resolveDaySteps` already apportions by shared time when it
/// settles an overlap. Nothing is invented — a span's steps stay inside the
/// span's own extent.
(List<double?>, List<double?>) hourlySteps(List<DayStepSpan> spans) {
  final band = List<double>.filled(24, 0);
  final phone = List<double>.filled(24, 0);
  for (final s in spans) {
    final dur = s.endTs - s.startTs;
    if (dur <= 0) continue;
    for (var t = s.startTs; t < s.endTs; t += 60) {
      final secs = (s.endTs - t).clamp(0, 60);
      final h = DateTime.fromMillisecondsSinceEpoch(t * 1000).hour;
      final share = s.steps * secs / dur;
      if (s.fromBand) {
        band[h] += share;
      } else {
        phone[h] += share;
      }
    }
  }
  // ONE BAR PER HOUR, in the colour of the sensor that counted most of it.
  // Two overlaid bars would hide the shorter one behind the taller, which is
  // the one thing a source chart may not do. The hour's height is still every
  // step counted in it, and the rows below carry the exact spans.
  final a = List<double?>.filled(24, null);
  final b = List<double?>.filled(24, null);
  for (var h = 0; h < 24; h++) {
    final sum = band[h] + phone[h];
    if (sum < .5) continue; // never measured — a hole, not a zero
    if (band[h] >= phone[h]) {
      a[h] = sum;
    } else {
      b[h] = sum;
    }
  }
  return (a, b);
}

/// Contiguous stretches from the SAME sensor, read as one.
///
/// The phone banks one row per HOUR, so a measured real day arrives as
/// seventeen phone rows that each say the same thing: seventeen lines of "your
/// phone" is the "too much on one screen" failure, not disclosure. Adjacent
/// hours from one sensor ARE one stretch of coverage.
///
/// Three things stop a merge, and each is information the list would otherwise
/// destroy: a GAP (an hour nothing covered), a stretch the OTHER sensor counted
/// starting inside the joined window (a walk the strap saw must never end up
/// buried inside a phone row that spans it), and a different session name. The
/// chart is drawn from the unmerged spans, so this changes what is listed and
/// never what is plotted.
List<DayStepSpan> mergeAdjacent(List<DayStepSpan> spans) {
  final out = <DayStepSpan>[];
  for (final s in spans) {
    final last = out.isEmpty ? null : out.last;
    final crossed = last != null &&
        spans.any((o) =>
            o.fromBand != s.fromBand &&
            o.startTs >= last.startTs &&
            o.startTs < s.endTs);
    if (last != null &&
        last.fromBand == s.fromBand &&
        last.activity == s.activity &&
        s.startTs <= last.endTs &&
        !crossed) {
      out[out.length - 1] = DayStepSpan(
        startTs: last.startTs,
        endTs: s.endTs > last.endTs ? s.endTs : last.endTs,
        steps: last.steps + s.steps,
        fromBand: s.fromBand,
        activity: s.activity,
      );
    } else {
      out.add(s);
    }
  }
  return out;
}

class DayStepsDetail extends StatefulWidget {
  /// Preloaded, for goldens. Null means read the repo on open.
  final DayStepsData? data;

  /// The day to open. Null means today.
  final String? day;

  const DayStepsDetail({super.key, this.data, this.day});

  @override
  State<DayStepsDetail> createState() => _DayStepsDetailState();
}

class _DayStepsDetailState extends State<DayStepsDetail> {
  DayStepsData? _d;
  bool _loading = true;
  String? _day;
  // A quick second tap on the day stepper starts a second load; the first
  // can finish last and must not paint the old day under the new label.
  int _loadToken = 0;
  // The last read threw. The old day's numbers must not stay up under the
  // new day's label, and a first read that failed is not an empty day.
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _day = widget.day;
    if (widget.data != null) {
      _d = widget.data;
      _loading = false;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final token = ++_loadToken;
    final repo = repoOf(context);
    if (repo == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _failed = true;
        });
      }
      return;
    }
    try {
      final d = await DayStepsData.load(repo,
          bandLabel: bandLabel(context),
          bandHasNoCounter: pairedBandHasNoCounter(context),
          want: _day);
      if (mounted && token == _loadToken) {
        setState(() => (_d = d, _loading = false, _failed = false));
      }
    } catch (_) {
      if (mounted && token == _loadToken) {
        setState(() => (_loading = false, _failed = true));
      }
    }
  }

  void _goDay(String day) {
    setState(() {
      _day = day;
      _loading = true;
      _failed = false;
    });
    _load();
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final d = _d ?? const DayStepsData();
    // Same rule as Sleep: the stepper names the day, so the nav bar only does
    // when there is no stepper.
    return detailScaffold(c, l?.dayStepsTitle ?? 'Steps',
        sub: d.days.length < 2 ? dayNavLabel(d.day, l).toUpperCase() : '', [
      ...dayNavRow(_day ?? d.day, d.days, _goDay),
      if (_loading) ...[
        const SizedBox(height: S.x8),
        const Center(child: CircularProgressIndicator()),
      ] else if (_failed) ...[
        const SizedBox(height: S.x2),
        StatusCard(
          (_day ?? d.day) == null
              ? (l?.wellnessLoadFailedTitle ?? 'This could not be read')
              : (l?.homeDayLoadFailedTitle(prettyDay(_day ?? d.day, l)) ??
                  '${prettyDay(_day ?? d.day, l)} could not be read'),
          l?.homeLoadFailedBody ??
              'The stored day failed to load. Nothing was deleted — this is a '
                  'read that went wrong, not missing data.',
          fix: l?.homeTryAgain ?? 'Try again',
          icon: LucideIcons.databaseZap,
          onFix: () {
            setState(() => (_loading = true, _failed = false));
            _load();
          },
        ),
      ] else if (d.spans.isEmpty)
        _absent(c, d)
      else ...[
        _chart(c, p, d),
        Section(l?.dayStepsThroughDay ?? 'Through the day', _rows(c, p, d)),
      ],
    ]);
  }

  // ── nothing to place on a clock ────────────────────────────────────────────
  Widget _absent(BuildContext c, DayStepsData d) {
    final l = AppLocalizations.of(c);
    // A day CAN carry a step count with no spans behind it: a strap-counter
    // day derived before the counter's hourly spans were stored kept only the
    // total. Saying "no steps" over the tile's 6,000 would be false, so the
    // absence this card names is the one that is real — the times.
    final chip = d.daySource == 'strap_counter' && (d.dayTotal ?? 0) > 0;
    // The day this card is about, named. It used to say "today" on a screen
    // that could only ever be today; now it can be any day on disk.
    final when = dayNavLabel(d.day) == 'Today'
        ? (l?.dayStepsToday ?? 'today')
        : (l?.dayStepsOnDay(prettyDay(d.day, l)) ?? 'on ${prettyDay(d.day, l)}');
    return StatusCard(
      chip
          ? (l?.dayStepsNoTimesTitle(when) ?? 'No times behind the count $when')
          : (l?.dayStepsNoStepsTitle(when) ?? 'No steps counted $when'),
      chip
          ? (l?.dayStepsStrapCounterBody(thousands(d.dayTotal), when) ??
                'The ${thousands(d.dayTotal)} steps $when came from the '
                    'strap’s own counter, which didn’t keep times for this day, '
                    'so they can’t go on a clock.')
          : _withNoCounterHint(
              c,
              d,
              whyFromNote(d.note, unit: 'days') ??
                  (l?.dayStepsNothingCounted(when) ??
                      'Nothing that can count steps recorded $when.'),
            ),
      icon: chip ? LucideIcons.watch : LucideIcons.footprints,
    );
  }

  // ── when they were counted ─────────────────────────────────────────────────
  Widget _chart(BuildContext c, P p, DayStepsData d) {
    final l = AppLocalizations.of(c);
    final (band, phone) = hourlySteps(d.spans);
    final totals = [for (var h = 0; h < 24; h++) band[h] ?? phone[h]];
    final axis = AxisSpec.of(totals.whereType<double>(), floor: 0);
    return Surface(
      child: Column(
        children: [
          ChartFrame(
            title: l?.dayStepsChartTitle ?? 'When they were counted',
            unit: l?.dayStepsUnit ?? 'steps',
            height: 150,
            yAxis: axis,
            xLabels: const ['00:00', '12:00', '24:00'],
            series: totals,
            // ONE colour, one key — a day with a single sensor has nothing to
            // tell apart, and a legend of one is noise.
            legend: d.mixed
                ? [
                    (d.bandLabel, p.on(C.green)),
                    (l?.dayStepsYourPhone ?? 'Your phone', p.on(C.teal)),
                  ]
                : const [],
            footnote: _honesty(c, d),
            empty: axis == null ? const NoData() : null,
            child: Stack(
              children: [
                CustomPaint(
                  size: Size.infinite,
                  painter: Bars(
                    band,
                    p.on(C.green),
                    axis: axis,
                    t: animate(c, 1),
                  ),
                ),
                CustomPaint(
                  size: Size.infinite,
                  painter: Bars(
                    phone,
                    p.on(C.teal),
                    axis: axis,
                    t: animate(c, 1),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: S.x4),
          InlineMetrics(
            d.mixed
                ? [
                    (l?.dayStepsCounted ?? 'Counted', thousands(d.total), C.green),
                    (d.bandLabel, thousands(d.strap), C.green),
                    (l?.dayStepsYourPhone ?? 'Your phone', thousands(d.phone), C.teal),
                  ]
                : [
                    (
                      d.strap > 0
                          ? d.bandLabel
                          : (l?.dayStepsYourPhone ?? 'Your phone'),
                      thousands(d.total),
                      d.strap > 0 ? C.green : C.teal,
                    ),
                  ],
          ),
        ],
      ),
    );
  }

  /// THE line. One sentence, once, about why these two counts are not the same
  /// kind of number — and only about the sensors that actually counted today.
  ///
  /// It states each counter's own failure and no figure. Both halves are
  /// measured (OXWALK_VALIDATION §1, §5): at the wrist the error runs both ways
  /// — a real walk under-counts, and rhythmic arm work with still feet can
  /// over-count — while a trunk-carried counter's error is one-sided, so the
  /// phone's honest caveat is the steps it never saw rather than the ones it
  /// invented.
  String _honesty(BuildContext c, DayStepsData d) {
    final l = AppLocalizations.of(c);
    return d.mixed
        ? (l?.dayStepsHonestyMixed ??
              'Counted by your wrist and your phone. A wrist can read a walk low and hand work as walking; a phone only counts steps while you carry it.')
        : d.strap > 0
        ? (l?.dayStepsHonestyStrap ??
              'Counted at your wrist, where a real walk tends to read low and '
                  'rhythmic hand work can read as walking.')
        : _withNoCounterHint(
            c,
            d,
            l?.dayStepsHonestyPhone ??
                'Counted by your phone, so only the steps you had it on you '
                    'for are here.',
          );
  }

  /// [text], followed by why the band added nothing when it has no counter of
  /// its own. Only ever on a day the band did not count: a day it did count
  /// already shows that it can.
  String _withNoCounterHint(BuildContext c, DayStepsData d, String text) {
    // A day whose total came off a strap's own counter was counted by a
    // band that HAS one (an earlier WHOOP 5.0 / MG): the hint would be false.
    // The band can be unpaired or swapped after the day was loaded, so the
    // live answer wins whenever the app state is reachable.
    if (!bandStillHasNoCounter(d.bandHasNoCounter, liveBandHasNoCounter(c)) ||
        d.daySource == 'strap_counter') {
      return text;
    }
    final hint = AppLocalizations.of(c)?.dayStepsWhoop4NoCounter ??
        'A WHOOP 4.0 has no step counter of its own, so it only counts steps '
            'while this app is receiving its live data.';
    return '$text $hint';
  }

  // ── the stretches themselves ───────────────────────────────────────────────
  Widget _rows(BuildContext c, P p, DayStepsData d) {
    final l = AppLocalizations.of(c);
    return Surface(
      child: Column(
        children: [
          for (final s in mergeAdjacent(d.spans))
            MetricRow(
              // The device is the icon and the colour, and it is said in words
              // on the line below — the same three channels the chart uses.
              s.fromBand ? LucideIcons.watch : LucideIcons.smartphone,
              s.fromBand ? C.green : C.teal,
              '${clockOfTs(s.startTs)} – ${clockOfTs(s.endTs)}',
              // No `steps` unit on the row. A clock range is already a long
              // name, and at 3× text the unit pushed the measurement out of
              // the card — the screen is titled Steps and the chart's own unit
              // says so, which is the one place it has to be said.
              thousands(s.steps),
              sub: [
                s.fromBand ? d.bandLabel : (l?.dayStepsYourPhone ?? 'Your phone'),
                // The session's own name, when the stretch sat inside one.
                // Never invented for a stretch that did not: steps in an hour
                // are steps, not a walk we watched.
                ?activityByName(s.activity)?.displayName(c),
              ].join(' · '),
            ),
        ],
      ),
    );
  }
}

/// The paired band's name, in the Devices screen's own words — or null when
/// nothing is paired or the link has not said which generation it is.
///
/// It names the band that is paired NOW. A day's coverage rows do not record
/// which strap wrote them, so on the (rare) day someone swaps bands mid-day
/// this is the current one's name for both. The alternative is to name none of
/// them, which loses the thing the screen exists to say.
String bandLabel(BuildContext c) {
  final fallback =
      AppLocalizations.of(c)?.dayStepsYourBand ?? DayStepsData._defaultBand;
  try {
    final app = c.read<AppState>();
    if (!app.isPaired) return fallback;
    // The registry's own label for the band that is paired. A family with no
    // entry — an import, a pre-stamp row, an adapter this build does not carry
    // — is NOT a WHOOP 4, which is what the ternary here used to publish.
    return bandLabelFor(app.device.generation) ?? fallback;
  } catch (_) {
    return fallback;
  }
}

/// Whether a band of [generation] has no on-chip step counter: a WHOOP 4.0
/// (`gen4`, see `derivation_engine.dart`'s v101→102 note).
bool generationHasNoCounter(String? generation) => generation == 'gen4';

/// The answer to show: the live one when the app state could be read, else
/// what was loaded with the day.
bool bandStillHasNoCounter(bool loaded, bool? live) => live ?? loaded;

/// Whether the band paired NOW has no on-chip step counter. False when
/// nothing is paired or the generation is not known, so the hint never names
/// a band we were not told about.
bool pairedBandHasNoCounter(BuildContext c) =>
    _bandHasNoCounter(c, listen: false) ?? false;

/// [pairedBandHasNoCounter] for a build: listens, so the hint follows an
/// unpair or a swap. Null when there is no app state to ask (a golden).
bool? liveBandHasNoCounter(BuildContext c) =>
    _bandHasNoCounter(c, listen: true);

bool? _bandHasNoCounter(BuildContext c, {required bool listen}) {
  try {
    bool f(AppState app) =>
        app.isPaired &&
        generationHasNoCounter(app.paired?.generation ?? app.device.generation);
    return listen ? c.select<AppState, bool>(f) : f(c.read<AppState>());
  } catch (_) {
    return null;
  }
}

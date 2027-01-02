import '../../l10n/presentation_text.dart';
// READINESS — the one composite, taken apart.
//
// Two producers meet on this screen and the copy says so rather than blending
// them: the headline number is the weighted composite, and the breakdown is a
// parallel percentile view of the same four inputs. Presenting the second as
// if it decomposed the first would be a small lie that is very hard to catch.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_analytics/onehz.dart' show readinessCompositeMinBaseline;

import '../../compute/onehz_pipeline.dart'
    show readinessInputShortfallNote, readinessUnstableBaselineNote;
import '../../data/day_label.dart';
import '../../data/db.dart';
import '../../data/local_repository.dart';
import '../../l10n/decimal_text.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart' show displayDay;
import '../../models/metric.dart';
import '../../models/payloads.dart' show todayHeadlineOf;
import '../ui2.dart';
import 'coach.dart' show AskCoachRow;
import 'driver_breakdown.dart' show driverAbsenceCard;
import 'detail_load.dart';
import 'home_screen.dart';
import 'investigate.dart';
import 'metric_detail.dart';

class ReadinessData {
  final Metric readiness;
  final List<Map<String, dynamic>> breakdown;
  final int inputsUsed;

  /// `readiness_absent_diag` off the stored bundle — per input `{value,
  /// baseline_n}` plus the composite's own `note`. Produced on
  /// EVERY day readiness comes back absent, and until now its only destination
  /// was a Firebase breadcrumb: the app told its developer why the number was
  /// missing and never told the person looking at the gap.
  ///
  /// Null when readiness scored, which is the same fact as the number existing.
  final Map<String, dynamic>? absentDiag;

  /// The last night that scored, when that is NOT today's.
  ///
  /// It is no longer the source of the number above — [overnightMetric]
  /// refuses an older night, so the headline is today's or it is absent, and
  /// the screen no longer wears a date in its nav bar claiming otherwise. What
  /// is left is coverage: naming the night the data stops at, inside the
  /// absence.
  final String? heldOverNight;

  /// DENSE — one slot per calendar day, `null` where no score was stored. The
  /// chart under it is dated, and `seriesOf` (values only) cannot date
  /// anything: a five-point series from five scattered weeks used to be drawn
  /// as five consecutive days.
  final List<double?> series;

  /// The calendar day [series] ends on: the day it was densified, not the day
  /// it is drawn. A screen left open across midnight keeps dating its scores
  /// with the days they are from. Null (a fixture) reads the day it is drawn.
  final DateTime? anchor;

  /// `todayHeadlineOf` off the same `getToday()`: the state and update note
  /// Home shows beside this number.
  final Map<String, dynamic> head;

  /// Why `getInsights()` withheld the cross-day rollup, or null when it did
  /// not (`staleReasonOf`). A withheld rollup is why the breakdown is empty,
  /// and "takes about two weeks of nights" is the wrong reason to give then.
  final Map<String, dynamic>? insightsStale;

  /// Whether any of the last [readinessCompositeMinBaseline] nights was
  /// measured. Read only while [series] is empty: an unscored history is then
  /// a baseline still filling, not a band left off.
  final bool measuredLately;

  bool get provisional => head['recovery_state'] == 'provisional';

  /// The past day this was read for, or null for today. Set only by
  /// [loadForDay].
  final String? day;

  const ReadinessData({
    this.day,
    this.head = const {},
    this.readiness = Metric.empty,
    this.breakdown = const [],
    this.inputsUsed = 0,
    this.heldOverNight,
    this.series = const [],
    this.anchor,
    this.absentDiag,
    this.insightsStale,
    this.measuredLately = false,
  });

  /// Off time asleep, which every measured night has. Resting heart rate is
  /// left out of a night under three hours, and that night was worn too.
  /// [series] scored anywhere means the empty-history card is not drawn, so
  /// nothing is read.
  static Future<bool> _measuredLately(
      LocalRepository repo, List<double?> series) async {
    if (series.any((v) => v != null)) return false;
    try {
      final asleep = pointsOf(await repo.getChart('tst'));
      return denseDays(asleep, readinessCompositeMinBaseline)
          .any((v) => v != null && v > 0);
    } catch (_) {
      // It decides one hint, so it never costs the page. Unknown counts as
      // worn: the hint must not be said to someone who did wear it.
      return true;
    }
  }

  /// A past day, as Home's day switcher shows it: the stored score for
  /// [date] and that day's own absence diagnostic. No breakdown — the
  /// percentile view only exists in today's insights, and borrowing today's
  /// would put this morning's ranking under last Tuesday's number.
  static Future<ReadinessData> loadForDay(
      LocalRepository repo, String date) async {
    final overview = await repo.getDayOverview(date);
    final chart = await repo.getChart('recovery');
    final readiness = metricOf(overview['readiness']);
    final anchor = DateTime.now();
    final series = denseDays(pointsOf(chart), 90);
    return ReadinessData(
      day: date,
      readiness: readiness,
      series: series,
      measuredLately: await _measuredLately(repo, series),
      anchor: anchor,
      absentDiag: readiness.value != null
          ? null
          : await LocalDb.readinessAbsentDiag(date),
    );
  }

  static Future<ReadinessData> load(LocalRepository repo,
      [AppLocalizations? l]) async {
    final today = await repo.getToday();
    final cd = await repo.getInsights();
    final chart = await repo.getChart('recovery');

    // The same 90 days History counts, so the dated night is one it shows.
    final scored = [
      for (final p in pointsOf(chart))
        if ((daysBehind(p.t) ?? -1) case >= 0 && < 90) p,
    ];

    final daily = today['daily'];
    final gb = cd['readiness_glassbox'];
    final v = envValue(gb) ?? const <String, dynamic>{};
    final bd = v['breakdown'];

    // Same rule as Home: a provisional night shows its own number, greyed.
    final head = todayHeadlineOf(today);
    final readiness = head['recovery_state'] == 'provisional'
        ? metricOf(daily is Map ? daily['readiness_provisional'] : null)
        : overnightMetric(
            today, daily is Map ? daily['readiness'] : null, l);

    final series = denseDays(pointsOf(chart), 90);
    return ReadinessData(
      head: head,
      readiness: readiness,
      // `narrative` and the glass-box `score` are DELIBERATELY not read. Both
      // belong to the deprecated percentile score, which bands at 70/40 while
      // the headline composite bands at 61/37/26 (see `readinessBand`) —
      // printing its verdict under the ring put "You're ready" directly
      // beneath "45 · Take it easy". The
      // breakdown below IS worth keeping; it is a parallel ranking of the same
      // four inputs, and the footer now says so.
      breakdown: [
        for (final e in (bd is List ? bd : const []))
          if (e is Map) e.cast<String, dynamic>(),
      ],
      inputsUsed: (v['inputs_used'] as num?)?.toInt() ?? 0,
      insightsStale: staleReasonOf(cd),
      // The held-over night is the last one with SLEEP, which need not have a
      // score. Date the sentence from the history below it, so the two agree.
      heldOverNight: heldOverNightOf(today) == null || scored.isEmpty
          ? null
          : dayLabelOf(DateTime.fromMillisecondsSinceEpoch(scored.last.t * 1000)),
      series: series,
      measuredLately: await _measuredLately(repo, series),
      anchor: DateTime.now(),
      // Only read when there is nothing to explain away — a scored day has no
      // diag in its bundle anyway, and this is one more day_result decode.
      //
      // TODAY'S DAY, never the held-over one. The held-over night usually
      // scored fine, so its diagnostic explains an absence that is not the one
      // on screen: it would list four measured inputs under a card saying the
      // number is missing. A day with no bundle has no diag and this comes back
      // null, which is correct — the note on the metric is the reason then.
      absentDiag: readiness.value != null
          ? null
          : await LocalDb.readinessAbsentDiag(
              (today['status'] as Map?)?['today_day']?.toString()),
    );
  }
}

class ReadinessDetail extends StatefulWidget {
  final ReadinessData? data;

  /// The day to read, as a local label. Null means today.
  final String? day;
  const ReadinessDetail({super.key, this.data, this.day});

  @override
  State<ReadinessDetail> createState() => _ReadinessDetailState();
}

class _ReadinessDetailState extends DetailState<ReadinessDetail, ReadinessData> {
  _ReadinessDetailState() : super('readiness_detail');

  @override
  ReadinessData? get handed => widget.data;
  @override
  String? get initialDay => widget.day ?? todayLabel();
  @override
  Future<ReadinessData> read(LocalRepository repo) =>
      requestedDay == todayLabel()
          ? ReadinessData.load(repo, AppLocalizations.of(context))
          : ReadinessData.loadForDay(repo, requestedDay!);

  // Opened with no day: every read is today's, so a retry after midnight reads
  // the new today and publishes it as such. Stepping to a date fixes the
  // screen on it.
  late bool _followsToday = widget.day == null;

  @override
  void didUpdateWidget(ReadinessDetail old) {
    super.didUpdateWidget(old);
    if (old.day != widget.day) _followsToday = widget.day == null;
  }

  @override
  Future<RefreshOutcome> load(LoadCause cause) {
    if (_followsToday) requestedDay = todayLabel();
    return super.load(cause);
  }

  @override
  void showDay(String next) {
    _followsToday = false;
    super.showDay(next);
  }

  /// A notifier, so a scrub rebuilds only the history chart and its panel.
  final _pick = ValueNotifier<int?>(null);

  @override
  void dispose() {
    _pick.dispose();
    super.dispose();
  }

  // A dated score with no inputs, so the ring card and its sections mount.
  // The figure is a placeholder under the mask, never a score.
  @override
  ReadinessData shape(ReadinessData? last) => ReadinessData(
    day: todayLabel(),
    readiness: const Metric(value: 0, confidence: 1),
  );

  /// The accepted reading, never [shape]: the ring holds it through a refresh.
  RingReading _ringReading(ReadinessData? d) {
    final v = d?.readiness.value;
    return RingReading(
      color: readinessBand(v).color,
      frac: v == null ? null : d!.readiness.normalized(100),
      muted: d?.provisional ?? false,
    );
  }

  @override
  Widget detail(BuildContext c, ReadinessData? value) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    if (Shown.failed(c, model.key)) {
      return detailScaffold(c, l?.readinessDetailTitle ?? 'Recovery', [
        const SizedBox(height: S.x4),
        StatusCard(
          l?.wellnessLoadFailedTitle ?? 'This could not be read',
          l?.wellnessLoadFailedBody ??
              'Nothing was deleted.',
          fix: l?.homeTryAgain ?? 'Try again',
          icon: LucideIcons.databaseZap,
          onFix: () => load(LoadCause.retry),
        ),
      ]);
    }
    final d = value ?? const ReadinessData();

    // No date in the nav bar. It named the held-over night, and the headline
    // can no longer BE that night — a date up here now would be labelling
    // today's number with somebody else's day.
    // A day the person stepped back to IS named: the number below is that
    // day's, not a held-over stand-in for today.
    return detailScaffold(c, l?.readinessDetailTitle ?? 'Recovery',
        sub: d.day == null ? '' : prettyDay(d.day, l), [
      detailBody(c, (d) {
        final v = d.readiness.value;
        final band = readinessBand(v, l);
        return [
        if (v == null) ...[
          // No `why:`. The pipeline records why readiness abstained on every
          // day it does, and the per-input section directly below
          // shows the same record in more detail. `why:` below reuses the
          // EXACT SAME computed reason as that section (readinessInputShortfallNote
          // off d.absentDiag) rather than a second, independently-guessed one
          // — the two must never be able to disagree, only one be shorter.
          // readinessUnstableBaselineNote covers the OTHER absence shape
          // (PR #510): a z-cap withhold has no baseline shortfall to report
          // (every input already cleared its floor), so the first function
          // alone fell straight to the generic fallback for it.
          Builder(builder: (c) {
            final diagReason = readinessInputShortfallNote(d.absentDiag,
                    metricName: 'recovery') ??
                readinessUnstableBaselineNote(
                    d.absentDiag?['note']?.toString(),
                    metricName: 'recovery');
            // StatusCard.forMetric prefers a prose note already ON the
            // metric (`told`, via whyFromNote) over `why:` — deliberately,
            // for screen-authored text like the held-over "nothing synced
            // yet" sentence [overnightMetric] attaches. When that wins, the
            // diagnostic reason above never reaches the banner at all
            // (PR #510 follow-up) — _absence below shows it in that one
            // case so it is not lost from the screen entirely, without
            // reintroducing the general "says it twice" duplication fixed
            // earlier in this same PR. Mirrors forMetric's precedence
            // exactly: a need_baseline note is rendered as the fix, not
            // `told`, so `why:` still wins there; a `gap` replaces `why:`.
            final note = d.readiness.note;
            final bannerShowsDiag = d.heldOverNight == null &&
                (needMessageFromNote(note) != null ||
                    whyFromNote(note) == null);
            return Column(children: [
              StatusCard.forMetric(
                      l?.readinessDetailNotScoredTitle ??
                          'Recovery is not scored',
                      d.readiness,
                      why: diagReason ?? '',
                      // Where the data stops, appended to whatever the
                      // pipeline said. Not a substitute for the reason and
                      // not a reading — "the last one was Saturday" is a
                      // fact about coverage.
                      gap: d.heldOverNight == null
                          ? null
                          : (l?.readinessDetailLastNightScored(
                                  prettyDay(d.heldOverNight, l)) ??
                              'The last night scored was '
                                  '${prettyDay(d.heldOverNight, l)}.')) ??
                  const SizedBox.shrink(),
              if (d.absentDiag != null)
                _absence(
                  c,
                  p,
                  d.absentDiag!,
                  fallbackReason: bannerShowsDiag ? null : diagReason,
                ),
            ]);
          }),
        ] else
          OwnLoading(child: Surface(
            child: Column(children: [
              SizedBox(
                width: 150,
                height: 150,
                child: Stack(alignment: Alignment.center, children: [
                  RingDial(
                    _ringReading(value),
                    section: model.key,
                    // Before anything is known the band is that of an empty score,
                    // which would read as a poor one.
                    placeholder: C.green,
                    stroke: 14,
                    size: 150,
                  ),
                  // The ring is a fixed 150 pt; at large text the score and
                  // its band label were 260 pt taller than its inside and ran
                  // out of it. They scale down to the ring's inner width
                  // instead (stroke 14 each side, plus breathing room).
                  Padding(
                    padding: const EdgeInsets.all(22),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Slow(
                        section: model.key,
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Figure('${v.round()}',
                              style: F.n48.copyWith(
                                  color: d.provisional ? p.ink3 : p.ink)),
                          Text(band.label,
                              style: F.cap.copyWith(color: p.ink3)),
                        ]),
                      ),
                    ),
                  ),
                ]),
              ),
              // Mounted without a line too: a region that came with the line
              // would show it at once, while the score is still under ink.
              Slow(
                section: model.key,
                child: switch (recoveryStateLine(d.head, l)) {
                  null => const SizedBox.shrink(),
                  final note => Padding(
                      padding: const EdgeInsets.only(top: S.x2),
                      child: Text(note, style: F.cap.copyWith(color: p.ink3)),
                    ),
                },
              ),
            ]),
          )),

        AskCoachRow(d.day != null
            ? v == null
                ? (l?.askCoachNoRecoveryDay(displayDay(d.day, l)) ??
                    'Why was my recovery not scored on ${displayDay(d.day, l)}?')
                : (l?.askCoachRecoveryDay(v.round(), displayDay(d.day, l)) ??
                    'Why was my recovery ${v.round()} on ${displayDay(d.day, l)}?')
            : v == null
                ? (l?.askCoachNoRecovery ?? 'Why is my recovery not scored?')
                : (l?.askCoachRecovery(v.round()) ??
                    'Why is my recovery ${v.round()}?')),

        if (d.breakdown.isNotEmpty) ...[
          Section(l?.readinessDetailWhatWentIntoIt ?? 'What went into it',
              _breakdown(c, p, d)),
          // Only when the headline above is absent: the footer's "figures don't
          // add up to your score" caveat sits BELOW four rows of real-looking
          // numbers and is easy to skim past — exactly the gap this file's own header comment
          // warns about ("presenting the second as if it decomposed the
          // first would be a small lie that is very hard to catch"). When
          // there is no score to misread this against, say so up front too.
          if (v == null) ...[
            const SizedBox(height: S.x2),
            Text(
              l?.readinessDetailBreakdownNoScoreNote ??
                  'A looser view of the same four inputs. They don’t add up to today’s score, which is missing for the reason above.',
              style: F.cap.copyWith(color: p.ink3, height: 1.5),
            ),
          ],
          if (v != null) ...[
            const SizedBox(height: S.x2),
            Text(
              l?.readinessDetailInputsFooter(
                      d.inputsUsed, d.breakdown.length) ??
                  '${d.inputsUsed} of ${d.breakdown.length} inputs, each '
                      'compared with your own history. The figures don’t add '
                      'up to your score.',
              style: F.cap.copyWith(color: p.ink3, height: 1.5),
            ),
          ],
        ] else if (v != null && d.day == null)
          Section(
            l?.readinessDetailWhatWentIntoIt ?? 'What went into it',
            d.insightsStale != null
                ? driverAbsenceCard(c,
                    stale: d.insightsStale, onSync: syncOf(c))
                : StatusCard(
                    l?.readinessDetailNoBreakdownTitle ?? 'No breakdown yet',
                    l?.readinessDetailNoBreakdownBody ??
                        'Ranking each input against your own history takes '
                            'about two weeks of nights.',
                    icon: LucideIcons.listTree,
                  ),
          ),

        // The header used to say "Last 90 days" over a chart of five points.
        // It says what is drawn.
        Section(
          _historyTitle(c, d),
          !d.series.any((v) => v != null)
              ? StatusCard(
                  l?.readinessDetailNoHistoryTitle ?? 'No recovery history',
                  l?.readinessDetailNoHistoryBody ?? '0 days scored.',
                  // Not said to someone who did wear it: their nights are
                  // counted above, and there is nothing to do but wait.
                  fix: d.measuredLately
                      ? ''
                      : l?.readinessDetailWearOvernight ??
                          'Wear your device overnight',
                  icon: LucideIcons.chartLine,
                )
              : Surface(child: _history(c, d)),
        ),
        const SizedBox(height: S.x5),
        // A past day opened from Home has to carry its day into Nerd stats;
        // without it Investigate falls back to the newest derived day and its
        // inputs stop matching the score above. d.day is null for today.
        investigateRow(c, () => go(c, Investigate('readiness', day: d.day))),
      ];
      }),
    ]);
  }

  /// The last 90 CALENDAR days, trimmed to start at the first day that
  /// actually has a score — so the x labels span real dates and the empty run
  /// before the first sync is not drawn as ninety missing days.
  List<double?> _window(ReadinessData d) {
    final first = d.series.indexWhere((v) => v != null);
    return first <= 0 ? d.series : d.series.sublist(first);
  }

  String _historyTitle(BuildContext c, ReadinessData d) {
    final l = AppLocalizations.of(c);
    final n = d.series.any((v) => v != null) ? _window(d).length : 0;
    return n == 0
        ? (l?.readinessDetailHistoryTitle ?? 'History')
        : (l?.readinessDetailLastNDays(n) ??
            'Last $n day${n == 1 ? '' : 's'}');
  }

  /// One bar a day, each in its own band's colour, the same colour the ring
  /// uses for that score. It used to be one green line, so a "Rest today"
  /// morning was red on the ring and green on its own history two cards down.
  Widget _history(BuildContext c, ReadinessData d) {
    final win = _window(d);
    // Readiness is a 0–100 score and the axis says so — auto-scaling turned a
    // 71-to-76 week into a chart that looked like a collapse and a recovery.
    const axis = AxisSpec(min: 0, max: 100, ticks: 3, format: axisInt);
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final scored = [for (final v in win) ?v];
    // "Steady" is the usual band; abstains under two weeks of scored days.
    final band = usualRangeFor('readiness', scored, null);
    int? picked() =>
        (_pick.value ?? win.length) < win.length ? _pick.value : null;
    // The day the series was built for, never the day it is drawn.
    final n = d.anchor ?? DateTime.now();
    final behindToday = calendarDaysBetween(n, DateTime.now());
    String dayOf(int i) => prettyDay(
        dayLabelOf(DateTime(n.year, n.month, n.day - (win.length - 1 - i))), l);
    String says(int i) {
      final v = win[i];
      if (v == null) {
        return '${dayOf(i)} · ${l?.metricDetailNoRecordLabel ?? 'No record'}';
      }
      return '${dayOf(i)} · ${v.round()} · ${readinessBand(v, l).label}';
    }

    String dayName(int k) => dayNavLabel(
        dayLabelOf(DateTime(n.year, n.month, n.day - (win.length - 1 - k))), l);
    // Built once per screen build, not on every scrubbed day.
    final span = [for (var k = 0; k < win.length; k++) dayName(k)];

    // A bar owns its whole column, so the finger picks the column it is in.
    int slot(double v) => (v * win.length).floor().clamp(0, win.length - 1);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      ChartFrame(
        section: model.key,
        title: l?.readinessDetailTitle ?? 'Recovery',
        unit: l?.readinessDetailUnit ?? '/100',
        height: 120,
        yAxis: axis,
        band: band,
        // Slot 0 is `length - 1` days behind today, not `length` — the last
        // slot IS today. MetricDetail draws the same `recovery` series and
        // already counts it this way; the two screens dated one chart
        // differently.
        xLabels: [
          l?.readinessDetailDaysAgo(win.length - 1 + behindToday) ??
              '${win.length - 1 + behindToday} day'
                  '${win.length - 1 + behindToday == 1 ? '' : 's'} ago',
          behindToday <= 0
              ? (l?.readinessDetailToday ?? 'Today')
              : dayOf(win.length - 1),
        ],
        series: win,
        legend: [
          // Steady is green on the ring too, so the green key names both:
          // a 45 inside the band is not "Good to go".
          (
            '${l?.homeReadinessGoodToGo ?? 'Good to go'} / '
                '${l?.homeReadinessSteady ?? 'Steady'}',
            p.on(C.green)
          ),
          (l?.homeReadinessTakeItEasy ?? 'Take it easy', p.on(C.orange)),
          (l?.homeReadinessRestToday ?? 'Rest today', p.on(C.red)),
        ],
        footnote: band == null ? usualNeedsDaysText(l, scored.length) : null,
        child: win.length < 2
            ? CustomPaint(
                size: Size.infinite,
                painter: Bars(win, p.on(C.green),
                    t: animate(c, 1),
                    axis: axis,
                    colorOf: (v) => p.on(readinessBand(v, l).color)),
              )
            : ValueListenableBuilder<int?>(
                valueListenable: _pick,
                builder: (c, _, _) {
                  final pick = picked();
                  return Scrubber(
                value: pick == null ? null : (pick + .5) / win.length,
                step: 1 / win.length,
                label: l?.readinessDetailTitle ?? 'Recovery',
                describe: (v) => says(slot(v)),
                onChanged: (v) {
                  _pick.value = slot(v);
                  // Past midnight: the axis labels move with the panel.
                  if (calendarDaysBetween(n, DateTime.now()) != behindToday) {
                    setState(() {});
                  }
                },
                child: CustomPaint(
                  size: Size.infinite,
                  painter: Bars(win, p.on(C.green),
                      highlight: pick ?? -1,
                      t: animate(c, 1),
                      axis: axis,
                      colorOf: (v) => p.on(readinessBand(v, l).color)),
                ),
              );
                },
              ),
      ),
      // Always there: the newest scored day at rest, the touched one while a
      // finger is on the chart. The slider speaks the selection; the panel is
      // the same reading in print.
      if (win.length >= 2) ...[
        const SizedBox(height: S.x3),
        ValueListenableBuilder<int?>(
            valueListenable: _pick,
            builder: (c, _, _) {
          final pick = picked();
          var latest = win.length - 1;
          while (latest > 0 && win[latest] == null) {
            latest--;
          }
          final i = pick ?? latest;
          final v = win[i];
          final band = v == null ? null : readinessBand(v, l);
          return ChartPanel(
            time: pick == null && v == null ? null : dayName(i),
            timeSpan: span,
            scrubbed: pick != null,
            color: p.on(C.green),
            cells: [
              ChartPanelCell(l?.readinessDetailTitle ?? 'Recovery',
                  color: band == null ? null : p.on(band.color),
                  reserveSwatch: true,
                  value: v == null ? null : '${v.round()} · ${band!.label}',
                  valueColor: band == null ? null : p.on(band.color)),
            ],
          );
        }),
      ],
    ]);
  }

  /// The pipeline's own absence diagnostic, one row per input: did last night
  /// produce this input, and how many of your own nights are behind it
  /// against the floor every input needs ([readinessCompositeMinBaseline]).
  ///
  /// The heading follows the rows. "What was missing" is only true when an
  /// input was not measured; with all of them measured the wait is for more
  /// nights, and with enough nights too (an `unstable_baseline:` withhold)
  /// there is nothing to list. A count that met its floor is not printed:
  /// "30 of 14 nights" answers nothing.
  ///
  /// The genuine "why" sentence lives ONLY in the banner above this section
  /// now (built from the same [readinessInputShortfallNote] off the same
  /// [diag]) — this used to repeat a second copy of it here, which read as
  /// the screen saying the same thing twice.
  /// [fallbackReason] is non-null ONLY in the one case the banner above this
  /// section does not already show the diagnostic reason itself: a held-over
  /// night (the `gap` sentence replaces `why:`), or a prose note on the
  /// metric that `StatusCard.forMetric` prefers over it. Null in the ordinary case — the banner
  /// already said it once, and repeating it here is the exact duplication a
  /// prior pass of this same PR removed.
  Widget _absence(
    BuildContext c,
    P p,
    Map<String, dynamic> diag, {
    String? fallbackReason,
  }) {
    final l = AppLocalizations.of(c);
    final inputs = [
      for (final k in const ['hrv', 'rhr', 'resp', 'temp'])
        if (diag[k] case final Map e)
          (
            label: driverLabel(k, l),
            measured: e['value'] == true,
            nights: (e['baseline_n'] as num?)?.toInt() ?? 0,
          ),
    ];
    bool short(int n) => n < readinessCompositeMinBaseline;
    final missing = inputs.any((e) => !e.measured);
    final rows = [
      if (missing || inputs.any((e) => short(e.nights)))
        for (final e in inputs)
          (
            e.label,
            [
              if (missing || !short(e.nights))
                e.measured
                    ? (l?.readinessDetailMeasured ?? 'Measured')
                    : (l?.readinessDetailNotMeasured ?? 'Not measured'),
              if (short(e.nights))
                l?.readinessDetailNightsOfTarget(
                        e.nights, readinessCompositeMinBaseline) ??
                    '${e.nights} of $readinessCompositeMinBaseline nights',
            ].join(' · '),
          ),
    ];

    final reason = fallbackReason == null
        ? null
        : Text(
            presentationText(l, fallbackReason),
            style: F.cap.copyWith(color: p.ink3, height: 1.5),
          );
    if (rows.isEmpty) {
      return reason == null
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.only(top: S.x3),
              child: Align(
                  alignment: AlignmentDirectional.centerStart, child: reason),
            );
    }
    return Section(
      missing
          ? (l?.readinessDetailWhatWasMissing ?? 'What was missing')
          : (l?.homeCalibrating ?? 'Learning your usual'),
      _inputRows(p, rows, reason),
    );
  }

  Widget _inputRows(P p, List<(String, String)> rows, Widget? reason) {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x4),
        child: Column(
          // Explicit, not the default `center`: each row's inner Column
          // shrink-wraps to its own (narrow) text width, same as every row
          // in `_breakdown` below it — the difference is that `_breakdown`'s
          // rows are a `Row` (fills the full width by default regardless of
          // the parent's alignment), so only this Column needed the
          // alignment said out loud for the two sections to actually match.
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0) Divider(color: p.line, height: 1),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: S.x3),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(rows[i].$1, style: F.body.copyWith(color: p.ink)),
                      Text(rows[i].$2,
                          style: F.over.copyWith(color: p.ink3)),
                    ]),
              ),
            ],
          ],
          ),
        ),
        if (reason != null) ...[
          const SizedBox(height: S.x3),
          reason,
        ],
      ],
    );
  }

  Widget _breakdown(BuildContext c, P p, ReadinessData d) {
    final rows = d.breakdown;
    // THE WEIGHT THAT WAS USED, not the catalog weight. The score is
    // `wpsum / wsum` over the USABLE inputs only, so the raw .40/.30/.18/.12
    // are what each input would have carried had everything been present — with
    // skin temperature missing, HRV's 40% actually carried 45.5%.
    final wsum = rows
        .where((r) => r['used'] == true)
        .fold<double>(0, (a, r) => a + ((r['weight'] as num?)?.toDouble() ?? 0));
    return Surface(
      pad: const EdgeInsets.symmetric(horizontal: S.x4),
      child: Column(children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) Divider(color: p.line, height: 1),
          _row(c, p, rows[i], wsum),
        ],
      ]),
    );
  }

  Widget _row(BuildContext c, P p, Map<String, dynamic> r, double wsum) {
    final l = AppLocalizations.of(c);
    final key = r['label']?.toString() ?? '';
    final raw = (r['weight'] as num?)?.toDouble();
    final contribution = (r['weighted_contribution'] as num?);
    final used = r['used'] == true;
    final pastMdc = r['past_mdc'] == true;
    // No weight, or an input that carried none, means no percentage — `?? 0`
    // printed a confident "0% weight" for a number nobody reported.
    final share = !used || raw == null || wsum <= 0 ? null : raw / wsum;

    // The row is a question, so the answer comes first: yes inside the usual
    // range (the smallest-worthwhile-change gate), no outside it, and which
    // way it moved the score.
    final parts = [
      if (used && !pastMdc)
        l?.readinessDetailWithinSpread ?? 'yes, within your usual range',
      if (used && pastMdc)
        l?.readinessDetailOutsideRange ?? 'no, outside your usual range',
      if (used && pastMdc && contribution != null)
        contribution >= 0
            ? (l?.readinessDetailLiftingScore ?? 'lifting your score')
            : (l?.readinessDetailLoweringScore ?? 'pulling your score down'),
      if (share != null)
        l?.readinessDetailWeightPercent((share * 100).round()) ??
            '${(share * 100).round()}% weight',
      if (!used) l?.readinessDetailNotAvailable ?? 'not available',
      if (used && contribution == null)
        l?.readinessDetailContributionNotReported ?? 'contribution not reported',
      // The temperature input is a raw sensor deviation, not a calibrated
      // temperature. It gets said, every time.
      if (key == 'temp')
        l?.readinessDetailRelativeUncalibrated ?? 'relative, uncalibrated',
      // PE-1: the HRV ranked here was the wearable's own readings.
      if (r['source'] == 'device_rmssd')
        l?.readinessDetailFromDeviceReadings ??
            "from your device's own readings",
    ];

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x3),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_ask(key, l), style: F.body.copyWith(color: p.ink)),
            Text(parts.join(' · '),
                style: F.over.copyWith(color: p.ink3)),
          ]),
        ),
        // No contribution number means no number — never a bare em-dash. The
        // sub-line above says which case it is.
        if (used && contribution != null) ...[
          const SizedBox(width: S.x3),
          Text(
            '${contribution >= 0 ? '+' : '−'}'
            '${displayFixed(contribution.abs(), 1)}',
            style: F.n17.copyWith(
                color: p.on(contribution >= 0 ? C.green : C.orange)),
          ),
        ],
        ],
      ),
    );
  }
}

/// A breakdown row as the plain question it answers. An input the map does
/// not cover keeps its name.
String _ask(String key, AppLocalizations? l) => switch (key) {
      'hrv' => l?.readinessDetailAskHrv ?? 'Is your HRV in its usual range?',
      'rhr' => l?.readinessDetailAskRhr ??
          'Is your resting heart rate in its usual range?',
      'resp' => l?.readinessDetailAskResp ??
          'Is your breathing rate in its usual range?',
      'temp' => l?.readinessDetailAskTemp ??
          'Is your skin temperature in its usual range?',
      _ => driverLabel(key, l),
    };

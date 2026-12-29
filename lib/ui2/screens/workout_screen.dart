import '../guides/guide_navigation.dart';
import '../../l10n/display_text.dart';
// WORKOUT — the interaction domain. Not "here are your numbers", but "what do
// you want to do, and what did you do".
//
// Three tabs. There is deliberately no Programs tab: a training programme is a
// data model this app does not have (UI_WIRING §2c), and a tab of four fake
// plans with fake progress bars is the exact thing the absence contract
// exists to stop.
//
// Everything numeric here comes from `AppState.repo`. Where the repo has
// nothing — and for training load it very often has nothing, because CTL/ATL
// need fourteen days — the card is a StatusCard that says which, why and what
// fixes it.

import 'dart:async' show unawaited;
import 'dart:convert' show utf8;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:provider/provider.dart';

import '../../data/db.dart';
import '../../gps/gps_source.dart';
import '../../gps/ghost_math.dart' show ghostUnusableReason;
import '../../gps/route_math.dart' show kMetersPerMile, totalDistanceMeters;
import '../../gps/route_models.dart';
import '../../gps/route_tracker.dart' show RouteTracker;
import '../../health/health_import_state.dart';
import '../../health/auto_workout_import.dart';
import '../../health/health_workout_import.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/decimal_text.dart';
import '../../models/metric.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart' show formatClockOf;
import '../../state/prefs.dart';
import '../../state/units_controller.dart';
import '../../telemetry/telemetry_service.dart';
import '../activity/catalogue.dart';
import '../activity/day_strain.dart';
import '../activity/favorites.dart';
import '../activity/ghost.dart' show GhostCandidate;
import '../activity/live.dart';
import '../activity/picker.dart';
import '../activity/poster.dart' show PosterStatRow;
import '../activity/setup.dart';
import '../activity/stopwatch.dart';
import '../activity/strength_progress.dart';
import '../activity/summary.dart';
import '../activity/zones.dart' show ZonesDetail;
import 'slot_scrub.dart';
import '../charts.dart';
import '../profile/profile.dart' show ProfileAvatar, openProfile;
import '../grammar.dart';
import '../guides/help_entry.dart';
import '../revision.dart';
import '../theme.dart';
import '../../data/day_label.dart' show calendarDaysBetween, dayLabelOf, todayLabel;
import '../../state/vitals_only.dart';
import '../streak/streak_loader.dart';
import '../streak/streak_logic.dart';
import '../streak/streak_sheet.dart';
import '../streak/streak_tile.dart';
import '../streak/streak_unlock.dart';
import 'detail_load.dart';
import 'home_screen.dart' show staleInsightsCard, staleReasonOf, unitsOf;
import 'history_filter.dart';
import 'log_workout.dart';
import 'metric_detail.dart' show MetricDetail, detailLinkRow;
import 'nutrition_screen.dart';
import 'start_card.dart';

class WorkoutScreen extends StatefulWidget {
  const WorkoutScreen({super.key});

  @override
  State<WorkoutScreen> createState() => _WorkoutScreenState();
}

class _WorkoutScreenState extends State<WorkoutScreen> with RevisionReload {
  int tab = 0;
  List<String> _tabs(AppLocalizations? loc) => [
        loc?.workoutTabForYou ?? 'For you',
        loc?.workoutTabActivities ?? 'Activities',
        loc?.workoutTabHistory ?? 'History',
      ];

  final _model = DetailLoad<_WorkoutData>('workout');
  String _units = 'metric';

  /// The activity streak, read beside the workout data (see `streak_loader`).
  /// Null until it loads, and stays null if the database cannot be read, in
  /// which case the tile is simply not drawn.
  StreakData? _streak;

  /// History's period, remembered; the type filter (null = All) is not.
  HistoryPeriod _period = historyPeriodFromPref(
      Prefs.getString(Prefs.workoutsRange, HistoryPeriod.days30.pref));
  Activity? _type;

  /// The month read covers every period but 12 months, which reads the year.
  Future<_WorkoutData> _read() => _loadWorkoutData(context.read<AppState>(),
      range: _period.needsYear ? 'year' : 'month');

  void _setPeriod(HistoryPeriod next) {
    Prefs.setString(Prefs.workoutsRange, next.pref);
    final reread = next.needsYear != _period.needsYear;
    setState(() => _period = next);
    if (reread) _load(LoadCause.range);
  }

  About get _about => About.day(_model.key, todayLabel(), [
    VitalsOnlyMode.instance.on, _units, Localizations.localeOf(context),
    _period.needsYear,
  ]);

  void _onNoScores() => _load(LoadCause.dependencies);

  void _onFavorites() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    VitalsOnlyMode.instance.removeListener(_onNoScores);
    FavoriteActivities.instance.removeListener(_onFavorites);
    _lifecycle?.dispose();
    _model.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _units = unitsOf(context)?.system.name ?? 'metric';
    final current = _model.section(_model.key);
    if (current?.about != _about) {
      _load(current == null ? LoadCause.initial : LoadCause.dependencies);
    }
    if (_streak == null) _loadStreak();
    // A tier reached while a route covered this screen (a workout summary opens
    // over it as the save lands) is offered when it is uncovered. Reading
    // TickerMode here is what runs this again when that route pops.
    final visible = TickerMode.valuesOf(context).enabled;
    if (_unlockDeferred && visible) {
      _unlockDeferred = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadStreak();
      });
    }
  }

  bool _unlockDeferred = false;

  /// The streak rolls over at midnight with no database change to say so, so it
  /// is re-read when the app comes back to the foreground.
  AppLifecycleListener? _lifecycle;

  /// Reads the streak, then offers the unlock sheet when a new tier was
  /// reached. A reload (a workout just saved) comes through here too.
  void _loadStreak() {
    loadStreak(context.read<AppState>().repo).then((d) {
      if (!mounted || d == null) return;
      setState(() => _streak = d);
      _unlockDeferred = maybeShowStreakUnlock(context, d);
    });
  }

  @override
  void reload() {
    _load(LoadCause.background);
    _loadStreak();
  }

  void _load(LoadCause cause) {
    final about = _about;
    _model.refresh(about, cause,
        _read, (_) => about);
  }

  Widget _items(List<Widget> body) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final item in body)
            if (item is StartCard) item else Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: item,
            ),
        ],
      );

  @override
  Widget build(BuildContext c) {
    return GuideLocation(
      node: [
        GuideNode.activityOverview,
        GuideNode.activityActivities,
        GuideNode.activityHistory,
      ][tab],
      child: ShownScope(
      source: _model,
      builder: (c) {
        final loc = AppLocalizations.of(c);
        final d = Shown.data<_WorkoutData>(c, _model.key);
        List<Widget> tabBody(_WorkoutData d) => switch (tab) {
          0 => _forYou(c, d),
          1 => _activities(c, d),
          _ => _history(c, d),
        };
        // THE LIST DROPS ITS SIDE PADDING and hands it to each child instead,
        // so the hero card can be the one child that does not get it and runs
        // edge to edge. Two earlier attempts had the CARD escape its parent —
        // a negative margin (which Flutter asserts against) and an OverflowBox
        // (which takes an unbounded height inside a scroll view and blanked
        // this whole tab on device). Padding the siblings is ordinary layout
        // and cannot do either.
        return ListView(
          padding: const EdgeInsets.fromLTRB(0, S.x2, 0, S.x16),
          children: [
            for (final w in <Widget>[
              ScreenTitle(loc?.tabActivity ?? 'Activity',
                  trailing: const ProfileAvatar(accent: C.domMove)),
              SubTabs(_tabs(loc), tab, (i) => setState(() => tab = i),
                  color: C.domMove),
              const SizedBox(height: S.x5),
              // Guide navigation must leave preferences untouched, including
              // layout samples saved when the tab first opens.
              if (Shown.failed(c, _model.key))
                Slow(
                  section: _model.key,
                  child: _items([
                    // The period is remembered, so a 12-month read that keeps
                    // failing must leave the way back to the month read.
                    if (tab == 2) ...[
                      _periodChips(c),
                      const SizedBox(height: S.x3),
                    ],
                    StatusCard(
                      loc?.workoutLoadFailedTitle ??
                          'Activity could not be read',
                      loc?.workoutLoadFailedBody ??
                          'Nothing was deleted.',
                      icon: LucideIcons.triangleAlert,
                      fix: loc?.homeTryAgain ?? 'Try again',
                      onFix: () => _load(LoadCause.retry),
                    ),
                  ]),
                )
              else
                // Held, the tab's own cards with nothing read are the
                // placeholder.
                detailRegion<_WorkoutData>(c, _model.key,
                    value: Shown.waiting(c, _model.key) ? null : d,
                    shape: () => const _WorkoutData(),
                    body: (d) => _items(tabBody(d)),
                    rememberSize: false),
              const HelpEntry(topic: GuideTopic.activity),
            ])
              if (w is Slow)
                w
              else
                Padding(
                    padding: const EdgeInsets.symmetric(horizontal: S.x4),
                    child: w),
          ],
        );
      },
    ),
    );
  }

  void _openPicker(BuildContext c, _WorkoutData d) =>
      Navigator.of(c).push(MaterialPageRoute(
          builder: (_) => ActivityPicker(
              weightKg: d.weightKg, host: _host(d), mostUsed: d.mostUsed)));

  ActivityHost _host(_WorkoutData d) =>
      activityHost(context.read<AppState>(), history: d.setHistory);

  // ─────────────── FOR YOU ───────────────
  List<Widget> _forYou(BuildContext c, _WorkoutData d) {
    final p = P.of(c);
    final loc = AppLocalizations.of(c);
    return [
      StartCard(
        label: loc?.workoutStartSessionLabel ?? 'START A SESSION',
        count: allActivities.length,
        noun: loc?.workoutActivitiesNoun ?? 'activities',
        asset: 'mascot_workout.png',
        accent: C.purple,
        deep: C.indigo,
        onTap: () => _openPicker(c, d),
      ),
      const SizedBox(height: S.x3),
      Builder(builder: (_) {
        final forYouTiles =
            forYouQuickActivities(FavoriteActivities.instance.activities);
        return Row(
          children: [
            for (var i = 0; i < forYouTiles.length; i++) ...[
              if (i > 0) const SizedBox(width: S.x3),
              Expanded(
                child: WorkoutQuickTile(
                  forYouTiles[i],
                  () => Navigator.of(c).push(MaterialPageRoute(
                      builder: (_) => ActivitySetup(forYouTiles[i],
                          weightKg: d.weightKg, host: _host(d)))),
                ),
              ),
            ],
          ],
        );
      }),
      if (_streak != null) ...[
        const SizedBox(height: S.x3),
        StreakTile(_streak!, onTap: () => openStreak(c, _streak!)),
      ],
      // Steps and food, which used to be a Home tile and a tab of their own.
      // Doors, not cards: the numbers live one tap down.
      Section(
        loc?.activityStepsFoodTitle ?? 'Steps and food',
        Column(children: [
          detailLinkRow(
              c,
              LucideIcons.footprints,
              loc?.homeSteps ?? 'Steps',
              loc?.activityStepsSub ?? 'Today and every day before it',
              () => Navigator.of(c).push(MaterialPageRoute<void>(
                  builder: (_) => const MetricDetail('steps')))),
          const SizedBox(height: S.x3),
          detailLinkRow(
              c,
              LucideIcons.utensils,
              loc?.nutritionTitle ?? 'Nutrition',
              loc?.activityNutritionSub ?? 'Log food and see today\'s protein',
              () => Navigator.of(c).push(MaterialPageRoute<void>(
                  builder: (_) => const NutritionScreen(page: true)))),
          const SizedBox(height: S.x3),
          // A plain stopwatch for the things structured workouts don't cover —
          // laps, a plank hold, rest between sets.
          detailLinkRow(
              c,
              LucideIcons.timer,
              loc?.stopwatchTitle ?? 'Stopwatch',
              loc?.stopwatchSub ?? 'Time laps, planks and rests',
              () => Navigator.of(c).push(MaterialPageRoute<void>(
                  builder: (_) => const StopwatchScreen()))),
        ]),
      ),
      Section(
        loc?.workoutThisWeek ?? 'This week',
        Surface(
          child: Row(
            children: List.generate(7, (i) {
              final days = [
                loc?.workoutWeekdayLetterMon ?? 'M',
                loc?.workoutWeekdayLetterTue ?? 'T',
                loc?.workoutWeekdayLetterWed ?? 'W',
                loc?.workoutWeekdayLetterThu ?? 'T',
                loc?.workoutWeekdayLetterFri ?? 'F',
                loc?.workoutWeekdayLetterSat ?? 'S',
                loc?.workoutWeekdayLetterSun ?? 'S',
              ];
              final today = DateTime.now().weekday - 1;
              final done = d.weekDays.contains(i);
              return Expanded(
                child: Semantics(
                  // 2024-01-01 was a Monday.
                  label: [
                    DateFormat.EEEE(loc?.localeName)
                        .format(DateTime(2024, 1, 1 + i)),
                    if (done) loc?.workoutDayDoneLabel ?? 'workout done',
                  ].join(', '),
                  selected: i == today,
                  excludeSemantics: true,
                  child: Column(children: [
                    Text(days[i], style: F.over.copyWith(color: p.ink3)),
                    const SizedBox(height: S.x2),
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: done
                              ? p.wash(C.green, strength: 1.5)
                              : (i == today ? p.fill(C.purple) : p.card2)),
                      child: Icon(
                          done
                              ? LucideIcons.check
                              : (i == today ? LucideIcons.play : null),
                          size: 14,
                          color: done ? p.on(C.green) : p.inkOnFill),
                    ),
                  ]),
                ),
              );
            }),
          ),
        ),
      ),
      if (VitalsOnlyMode.instance.on)
        Section(
          loc?.workoutTimeInZonesTitle ?? 'Time in zones',
          Column(children: [
            _zonesCard(c, p, d),
            if (d.tonnage7.any((v) => v != null)) ...[
              const SizedBox(height: S.x3),
              _tonnageCard(c, p, d),
            ],
          ]),
          // The zones screen's other door is Today's Strain ring, which
          // Vitals only does not show. Same words as that screen's link.
          action: loc?.dayStrainHowSet ?? 'How these are set',
          // _push reloads on return: setting zone bounds there changes the
          // card's "needs an age" state, and no revision moves for it.
          onAction: () => _push(c, const ZonesDetail()),
        )
      else
      Section(
        loc?.workoutTrainingLoad ?? 'Training load',
        Column(children: [
          _loadCard(c, p, d),
          // TS-12 — two facts and no verb, directly under the card that holds
          // one of them. Rendered only on the coincidence; there is no "all
          // clear" variant, because the quiet state is the absence of a card
          // and not a reassurance we can make.
          if (d.overreach != null) ...[
            const SizedBox(height: S.x3),
            _overreachCard(c, d.overreach!),
          ],
          // TS-08 — a SECOND axis, beside the cardiovascular one and never
          // inside it. Its own card because that is what "not fused" means:
          // one bar is heartbeats over time, the other is kilos off the floor,
          // and they do not add up to anything. Drawn only when the week has
          // any, so a runner never sees an empty kilo chart.
          if (d.tonnage7.any((v) => v != null)) ...[
            const SizedBox(height: S.x3),
            _tonnageCard(c, p, d),
          ],
        ]),
        // TS-02 — the door onto the day's own strain trace. `getDayStrain` and
        // `series.strain_curve` were both fully implemented and read by no
        // screen. A link, not a card: this tab is about the fortnight, and the
        // shape of one day belongs behind a tap.
        action: loc?.workoutTodaysStrainAction ?? "Today's strain",
        onAction: () => Navigator.of(c)
            .push(MaterialPageRoute(builder: (_) => const DayStrainDetail())),
      ),
    ];
  }

  /// Kilos moved per day over the same seven slots the TRIMP chart uses.
  ///
  /// INCOMPLETE BY DESIGN, and the footnote says so: `load_kg` is deliberately
  /// nullable so a bodyweight set is not a zero-kilo set, which means a week of
  /// pull-ups contributes nothing here and must not be read as an easy week.
  /// No records, no bests, no comparison with last week.
  Widget _tonnageCard(BuildContext c, P p, _WorkoutData data) {
    final loc = AppLocalizations.of(c);
    final end = data.trimpEnd ?? DateTime.now();
    // Stored in kg; drawn and read out in the unit the sets were logged in.
    final u = unitsOf(c);
    final d = (
      trimpEnd: data.trimpEnd,
      tonnagePartial: data.tonnagePartial,
      tonnage7: <double?>[
        for (final v in data.tonnage7)
          v == null ? null : u?.weightValue(v) ?? v,
      ],
    );
    final axis = AxisSpec.of([for (final v in d.tonnage7) ?v], floor: 0);
    final title = loc?.workoutMechanicalLoadTitle ?? 'Mechanical load';
    final unit = u?.isImperial == true
        ? (loc?.workoutLbLiftedUnit ?? 'lb lifted')
        : (loc?.workoutKgLiftedUnit ?? 'kg lifted');
    return Surface(
      child: SlotScrub(
        series: d.tonnage7,
        anchor: end,
        bars: true,
        label: title,
        color: p.on(C.orange),
        format: (v) => '${v.round()} $unit',
        builder: (c, pick, scrub, panel) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ChartFrame(
              section: _model.key,
              title: title,
              unit: unit,
              height: 88,
              yAxis: axis,
              xLabels: [
                for (var i = 6; i >= 0; i--)
                  _weekdayLetter(c, DateTime(end.year, end.month, end.day - i)),
              ],
              footnote: (loc?.workoutTonnageFootnoteIntro ??
                      'Reps × load over the sets you logged with a weight. ') +
                  (d.tonnagePartial
                      ? (loc?.workoutTonnageFootnotePartial ??
                          'Sets logged without a weight are not counted, so the real '
                              'total is higher. ')
                      : '') +
                  (VitalsOnlyMode.instance.on
                      ? (loc?.workoutTonnageFootnoteOutroNoScores ??
                          "Don't compare totals between different exercises.")
                      : (loc?.workoutTonnageFootnoteOutro ??
                          "Don't compare totals between different exercises. "
                              'Not counted in Strain or Recovery.')),
              series: d.tonnage7,
              child: scrub(CustomPaint(
                size: Size.infinite,
                painter: Bars(d.tonnage7, p.on(C.orange),
                    highlight: pick ?? -1, axis: axis, t: animate(c, 1)),
              )),
            ),
            const SizedBox(height: S.x3),
            panel,
          ],
        ),
      ),
    );
  }

  /// TS-12 — the conjunction, as the two measurements it is made of.
  ///
  /// EVERY WORD HERE IS LOAD-BEARING. It is a coincidence detector, not a
  /// diagnosis: functional overreaching is defined by a performance decrement
  /// measured over weeks under controlled load, which no wrist can see. So no
  /// "you are overtraining", no score, no rest-day instruction, and no verb at
  /// all — the second sentence names the other things that produce this exact
  /// pair rather than pretending we ruled them out.
  ///
  /// In-app only, by construction: nothing here schedules a notification, and
  /// the pipeline deliberately keeps `overreaching` out of the keys
  /// `_runNotifications` reads.
  Widget _overreachCard(BuildContext c, Overreach o) {
    final loc = AppLocalizations.of(c);
    final ratio = displayFixed(o.ratio, 1);
    return InsightCard(
      loc?.workoutOverreachHeadline(
              ratio, o.nightsElevated, o.nightsConsidered) ??
          'Your last 7 days of load are $ratio× your usual six weeks, and resting heart rate ran high on ${o.nightsElevated} of ${o.nightsConsidered} nights.',
      loc?.workoutOverreachBody ??
          'Two measurements pointing the same way. Illness, travel, altitude, alcohol or poor sleep can all cause this, and nothing here tells them apart.',
      icon: LucideIcons.activity,
      color: C.orange,
    );
  }

  /// Minutes in zones over the seven days, or null when none has a split.
  static int? _zoneWeekTotal(_WorkoutData d) {
    final days = d.zones7.whereType<List<int>>();
    if (days.isEmpty) return null;
    return days.fold<int>(0, (a, m) => a + m.fold<int>(0, (b, v) => b + v));
  }

  /// The week's total as text; a trailing + when a day's read failed, so a
  /// partial week is not passed off as the whole one.
  static String? _zoneWeekTotalText(_WorkoutData d) {
    final t = _zoneWeekTotal(d);
    return t == null ? null : (d.zoneReadFailed ? '$t+' : '$t');
  }

  /// Vitals only: the training-load card's place and shape, built from
  /// minutes in each heart-rate zone instead of fitness, fatigue and form.
  /// Each day's bar is split by zone; the rows under it are the week's split.
  Widget _zonesCard(BuildContext c, P p, _WorkoutData d) {
    final loc = AppLocalizations.of(c);
    final days = d.zones7;
    final recorded = days.whereType<List<int>>().toList();
    if (recorded.isEmpty) {
      // null = the boundaries could not be read, and a failed day read is
      // not a day without minutes: either way neither prompt below is true.
      if (d.zonesConfigured == null || d.zoneReadFailed) {
        return StatusCard(
          loc?.workoutZonesUnreadableTitle ??
              'Heart-rate zones could not be read',
          loc?.workoutZonesUnreadableBody ??
              'Nothing was deleted.',
          icon: LucideIcons.triangleAlert,
          fix: loc?.homeTryAgain ?? 'Try again',
          onFix: () => _load(LoadCause.retry),
        );
      }
      // Wearing the band cannot fix a missing ceiling, so say what is missing.
      final noBounds = d.zonesConfigured == false;
      return StatusCard(
        loc?.workoutNoZonesTitle ?? 'No zone minutes yet',
        noBounds
            ? (loc?.workoutNoZonesNeedAgeBody ??
                'Heart-rate zones need your age, a maximum heart rate the band '
                    'has measured, or zones you set yourself. Add your age in '
                    'Profile, or set your own zones under "How these are set", to '
                    'see minutes in each zone here.')
            : (loc?.workoutNoZonesBody ??
                'Wear the band while you are awake and the minutes in each '
                    'heart-rate zone show up here, one bar a day.'),
        icon: LucideIcons.heartPulse,
      );
    }
    final total = _zoneWeekTotal(d)!;
    final totals = [
      for (final m in days) m?.fold<double>(0, (a, v) => a + v),
    ];
    final split = [
      for (final m in days) m == null ? null : [for (final v in m) v.toDouble()],
    ];
    // At rest the panel reads the newest day with a figure, so the bar and
    // the split under it start on that same day.
    final rest = split.lastIndexWhere((m) => m != null);
    final ink = ZoneRows.cols(p);
    final end = d.trimpEnd ?? DateTime.now();
    final axis = AxisSpec.of([for (final v in totals) ?v], floor: 0);
    final title = loc?.workoutZonesByDayTitle ?? 'Zone minutes by day';
    String minutes(num v) =>
        loc?.zoneRowsMinutes(v.round()) ?? '${v.round()} min';
    bool failedOn(int i) => i < d.zoneFailed7.length && d.zoneFailed7[i];
    final failedDays = d.zoneFailed7.where((f) => f).length;
    final chart = Surface(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(minutes(total), style: F.n34.copyWith(color: p.ink)),
              const SizedBox(width: S.x2),
              Flexible(
                child: Text(loc?.workoutZonesWeekLabel ?? 'in zones, last 7 days',
                    style: F.cap.copyWith(color: p.ink3)),
              ),
            ]),
        const SizedBox(height: S.x4),
        SlotScrub(
          series: totals,
          anchor: end,
          bars: true,
          label: title,
          color: ink[2],
          format: minutes,
          builder: (c, pick, scrub, panel) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ChartFrame(
                section: _model.key,
                title: title,
                unit: 'min',
                height: 88,
                yAxis: axis,
                xLabels: [
                  for (var i = 6; i >= 0; i--)
                    _weekdayLetter(
                        c, DateTime(end.year, end.month, end.day - i)),
                ],
                footnote: (loc?.workoutZonesByDayFootnote ??
                        'Minutes awake in each heart-rate zone, zone 1 at the '
                            'bottom of each bar. ') +
                    (recorded.length == 7
                        ? (loc?.workoutDailyLoadAllDays ?? 'Last seven days.')
                        : (loc?.workoutDailyLoadPartialDays(recorded.length) ??
                            'Data for ${recorded.length} of the last 7 days.')),
                series: totals,
                child: scrub(CustomPaint(
                  size: Size.infinite,
                  painter: ZoneStackBars(split, ink,
                      highlight: pick ?? rest, axis: axis, t: animate(c, 1)),
                )),
              ),
              const SizedBox(height: S.x3),
              panel,
              const SizedBox(height: S.x4),
              _dayZones(c, p, split[pick ?? rest], split[rest]!,
                  failed: failedOn(pick ?? rest)),
            ],
          ),
        ),
      ]),
    );
    if (failedDays == 0) return chart;
    // Some days read and some threw: keep the days that read, but the total
    // above leaves the failed ones out, so say so and offer the retry.
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      chart,
      const SizedBox(height: S.x3),
      StatusCard(
        loc?.workoutZonesPartialTitle ?? 'Some days could not be read',
        loc?.workoutZonesPartialBody(failedDays) ??
            'Zone data for $failedDays of the last seven days failed to load, '
                'so the total leaves those days out. Nothing was deleted.',
        icon: LucideIcons.triangleAlert,
        fix: loc?.homeTryAgain ?? 'Try again',
        onFix: () => _load(LoadCause.retry),
      ),
    ]);
  }

  /// The split of the day the panel above is showing. A day with no zone
  /// block says so in the space its rows would take, so scrubbing across a
  /// gap does not make the card jump.
  Widget _dayZones(
      BuildContext c, P p, List<double>? day, List<double> placeholder,
      {bool failed = false}) {
    if (day != null) return ZoneRows(day, compact: true);
    final loc = AppLocalizations.of(c);
    return Stack(alignment: Alignment.center, children: [
      Visibility(
        visible: false,
        maintainSize: true,
        maintainAnimation: true,
        maintainState: true,
        child: ZoneRows(placeholder, compact: true),
      ),
      Text(
          failed
              ? (loc?.workoutZonesDayFailed ??
                  "This day's zone data failed to load")
              : (loc?.workoutZonesDayNone ?? 'No zone minutes for this day'),
          style: F.cap.copyWith(color: p.ink3)),
    ]);
  }

  Widget _loadCard(BuildContext c, P p, _WorkoutData d) {
    final loc = AppLocalizations.of(c);
    if (d.load == null) {
      // Trends withheld for a rebuild is not the same as too little history.
      final stale = staleInsightsCard(d.stale, null, loc);
      if (stale != null) return stale;
      return StatusCard(
        loc?.workoutNoLoadTitle ?? 'No training load yet',
        d.loadNote ??
            (loc?.workoutNoLoadBody ??
                'Fitness and fatigue are 42-day and 7-day averages. They need '
                    'about two weeks of sessions.'),
        icon: LucideIcons.trendingUp,
      );
    }
    final ld = d.load!;
    final notYet = loc?.workoutNotYet ?? 'Not yet';
    return Surface(
      child: Column(children: [
        Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(ld.ctl.round().toString(),
                  style: F.n34.copyWith(color: p.ink)),
              const SizedBox(width: S.x2),
              Expanded(
                child: Text(loc?.workoutFitnessLabel ?? 'fitness',
                    style: F.cap.copyWith(color: p.ink3)),
              ),
            ]),
        // Their own line: sharing the headline's row, the form word (the
        // card's verdict) got a third of what was left and ellipsized.
        if (ld.estimated || ld.tsb != null) ...[
          const SizedBox(height: S.x2),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Wrap(spacing: S.x2, runSpacing: S.x2, children: [
              if (ld.estimated)
                Pill(loc?.wearableEstimated ?? 'Estimated', C.purple,
                    wrap: true),
              if (ld.tsb != null)
                Pill(_form(c, ld.tsb!), ld.tsb! >= 0 ? C.green : C.orange,
                    wrap: true),
            ]),
          ),
        ],
        if (d.trimp7.any((v) => v != null)) ...[
          const SizedBox(height: S.x4),
          Builder(builder: (_) {
            final end = d.trimpEnd ?? DateTime.now();
            final axis = AxisSpec.of([for (final v in d.trimp7) ?v], floor: 0);
            final days = d.trimp7.where((v) => v != null).length;
            final title = loc?.workoutDailyLoadTitle ?? 'Heart effort by day';
            final unit = loc?.workoutTrimpUnit ?? 'points';
            return SlotScrub(
              series: d.trimp7,
              anchor: end,
              bars: true,
              label: title,
              color: p.on(C.purple),
              format: (v) => '${v.round()} $unit',
              builder: (c, pick, scrub, panel) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ChartFrame(
                    section: _model.key,
                    title: title,
                    unit: unit,
                    height: 88,
                    yAxis: axis,
                    // Seven slots, seven real dates. A day with nothing keeps
                    // its place and its letter, and draws as the gap it is.
                    xLabels: [
                      for (var i = 6; i >= 0; i--)
                        _weekdayLetter(
                            c, DateTime(end.year, end.month, end.day - i)),
                    ],
                    footnote: (loc?.workoutDailyLoadFootnoteIntro ??
                            'Minutes in each heart-rate zone, with harder zones counting more. No upper limit, unlike Strain (0–21). ') +
                        (days == 7
                            ? (loc?.workoutDailyLoadAllDays ??
                                'Last seven days.')
                            : (loc?.workoutDailyLoadPartialDays(days) ??
                                'Data for $days of the last 7 days.')),
                    series: d.trimp7,
                    child: scrub(CustomPaint(
                      size: Size.infinite,
                      // Today is the last slot at rest — not "the newest
                      // value"; a touch moves the highlight.
                      painter: Bars(d.trimp7, p.on(C.purple),
                          highlight:
                              pick ?? (d.trimp7.last == null ? -1 : 6),
                          axis: axis,
                          t: animate(c, 1)),
                    )),
                  ),
                  const SizedBox(height: S.x3),
                  panel,
                ],
              ),
            );
              },
            ),
          ],
          const SizedBox(height: S.x4),
          // Absent is absent. `?? 0` used to render "Fatigue 0" — a rest week —
          // for a pipeline that had simply not produced the number.
          //
          // No 'Fitness' entry: it is `ld.ctl`, which the headline two rows up is
          // already printing at 34 pt under the word "fitness". One number, once.
        InlineMetrics([
          (loc?.workoutFatigueLabel ?? 'Fatigue',
              ld.atl?.round().toString() ?? notYet, C.orange),
          (
            loc?.workoutFormLabel ?? 'Form',
            ld.tsb == null
                ? notYet
                : '${ld.tsb! >= 0 ? '+' : '−'}${ld.tsb!.abs().round()}',
            C.purple
          ),
        ]),
        ],
      ),
    );
  }

  /// Coggan's form bands, named rather than numbered.
  String _form(BuildContext c, double tsb) {
    final loc = AppLocalizations.of(c);
    return tsb > 5
        ? (loc?.workoutFormFresh ?? 'Fresh')
        : tsb >= -10
            ? (loc?.workoutFormSteady ?? 'Steady')
            : tsb >= -30
                ? (loc?.workoutFormBuilding ?? 'Building')
                : (loc?.workoutFormOverreaching ?? 'Overreaching');
  }

  // ─────────────── ACTIVITIES ───────────────
  List<Widget> _activities(BuildContext c, _WorkoutData d) {
    final p = P.of(c);
    final loc = AppLocalizations.of(c);
    return [
      Pressable(
        onTap: () => _openPicker(c, d),
        semanticLabel: loc?.workoutSearchActivitiesLabel ?? 'Search activities',
        child: Container(
          constraints: const BoxConstraints(minHeight: S.tap),
          padding: const EdgeInsets.symmetric(horizontal: S.x4),
          decoration: BoxDecoration(color: p.card2, borderRadius: R.rMd),
          child: Row(children: [
            Icon(LucideIcons.search, size: 17, color: p.ink3),
            const SizedBox(width: S.x2),
            Expanded(
              child: Text(
                  loc?.workoutSearchActivitiesCount(allActivities.length) ??
                      'Search ${allActivities.length} activities',
                  style: F.body.copyWith(color: p.ink3)),
            ),
          ]),
        ),
      ),
      const SizedBox(height: S.x5),
      ...() {
        final favs = FavoriteActivities.instance.activities;
        final favKeys = {for (final a in favs) a.typeKey};
        final hasFavs = favs.isNotEmpty;
        final tiles = hasFavs ? favs : quickStart;
        final rows = (tiles.length + 2) ~/ 3;
        return <Widget>[
          Text(
            hasFavs
                ? (loc?.workoutFavoritesHeader ?? 'FAVORITES')
                : (loc?.workoutQuickStartHeader ?? 'QUICK START'),
            style: F.over.copyWith(color: p.ink3),
          ),
          const SizedBox(height: S.x3),
          for (var row = 0; row < rows; row++) ...[
            if (row > 0) const SizedBox(height: S.x3),
            Row(
              children: [
                for (var col = 0; col < 3; col++) ...[
                  if (col > 0) const SizedBox(width: S.x3),
                  if (row * 3 + col < tiles.length)
                    Expanded(
                      child: WorkoutQuickTile(
                        tiles[row * 3 + col],
                        () => Navigator.of(c).push(MaterialPageRoute(
                            builder: (_) => ActivitySetup(
                                tiles[row * 3 + col],
                                weightKg: d.weightKg,
                                host: _host(d)))),
                      ),
                    )
                  else
                    const Expanded(child: SizedBox.shrink()),
                ],
              ],
            ),
          ],
          for (final g in activityLibrary)
            Section(
              g.displayName(c),
              Surface(
                pad: const EdgeInsets.symmetric(horizontal: S.x4),
                child: Column(children: [
                  for (var i = 0; i < g.items.length; i++) ...[
                    ActivityRow(
                      g.items[i],
                      weightKg: d.weightKg,
                      favorite: favKeys.contains(g.items[i].typeKey),
                      onToggleFavorite: () =>
                          FavoriteActivities.instance.toggle(g.items[i]),
                      onTap: () => Navigator.of(c).push(MaterialPageRoute(
                          builder: (_) => ActivitySetup(g.items[i],
                              weightKg: d.weightKg, host: _host(d)))),
                    ),
                    if (i < g.items.length - 1) Divider(color: p.line, height: 1),
                  ],
                ]),
              ),
            ),
        ];
      }(),
      // Title and action, no body. Losing the prose is right; losing the door
      // to the profile is not — without a weight there is no calorie estimate
      // at all, and this is the only place that says so and offers the fix.
      if (d.weightKg == null)
        StatusCard(
          loc?.workoutCalorieNeedWeightTitle ??
              'Calorie estimates need your weight',
          '',
          fix: loc?.workoutAddWeightFix ?? 'Add weight in profile',
          onFix: () => openProfile(c),
          icon: LucideIcons.flame,
        ),
      if (d.weightKg != null) ...[
        const SizedBox(height: S.x5),
        Text(uiText(c, kCalorieWhy),
            style: F.cap.copyWith(color: p.ink3)),
      ],
    ];
  }

  // ─────────────── HISTORY ───────────────

  /// Open a screen that can write a session, then re-read. Every write path on
  /// this tab goes through here: `RevisionReload` covers the writers that bump
  /// `AppState.insightsRevision`, and this covers the ones that do not.
  Future<void> _push(BuildContext c, Widget w) async {
    await Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => w));
    if (mounted) reload();
  }

  /// The detector's unreviewed bouts, at the top of History where the sessions
  /// they might become are listed.
  ///
  /// This is the surface that was missing, not a second copy of one: for the
  /// whole time the notification was emitted on the `recovery` channel it was
  /// dropped by `classOf` and never fired, so these rows accumulated unseen.
  /// It fires now (reminders channel, NotifClass.prompt) and lands on the one
  /// bout it is about — but only for a bout detected in the last ~2 h, so
  /// everything drained later still has to be reviewable here.
  List<Widget> _suggestionCards(BuildContext c, _WorkoutData d) {
    if (d.suggestions.isEmpty) return const [];
    final loc = AppLocalizations.of(c);
    final n = d.suggestions.length;
    return [
      StatusCard(
        loc?.workoutSuggestionsTitle(n) ??
            (n == 1
                ? '$n effort we spotted but did not log'
                : '$n efforts we spotted but did not log'),
        loc?.workoutSuggestionsBody ??
            'The band saw sustained work and nothing was started for it. Nothing '
                'is logged until you say so.',
        fix: loc?.workoutReviewFix(n) ?? 'Review ${n == 1 ? 'it' : 'them'}',
        icon: LucideIcons.radar,
        onFix: () =>
            _push(c, WorkoutSuggestionScreen()),
      ),
      const SizedBox(height: S.x5),
    ];
  }

  /// Back-log a session the band never saw, or never saw the whole of. The
  /// full card is for an empty History; with sessions it is [_logPastRow].
  Widget _logPastCard(BuildContext c) {
    final loc = AppLocalizations.of(c);
    return StatusCard(
      loc?.workoutLogPastTitle ?? 'Did something the band missed?',
      VitalsOnlyMode.instance.on
          ? (loc?.workoutLogPastBodyNoScores ??
              'Enter the times yourself and it is measured from the heart '
                  'rate recorded across them, like any other session.')
          : (loc?.workoutLogPastBody ??
              'Enter the times yourself and it is scored from the heart rate '
                  'recorded across them, like any other session.'),
      fix: loc?.workoutLogPastFix ?? 'Log a past workout',
      icon: LucideIcons.calendarPlus,
      onFix: () => _push(c, const LogWorkout()),
    );
  }

  /// The same entry as one row under the numbers. As the full card it sat
  /// below every session, and a month of them hid it (#1340).
  Widget _logPastRow(BuildContext c) {
    final p = P.of(c);
    final loc = AppLocalizations.of(c);
    return Surface(
      onTap: () => _push(c, const LogWorkout()),
      child: Row(
        children: [
          Icon(LucideIcons.calendarPlus, size: 22, color: p.on(C.domMove)),
          const SizedBox(width: S.x3),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  loc?.workoutLogPastFix ?? 'Log a past workout',
                  style: F.body.copyWith(
                    color: p.ink,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  loc?.workoutLogPastRowLine ?? 'For a session the band missed',
                  style: F.cap.copyWith(color: p.ink2),
                ),
              ],
            ),
          ),
          Icon(LucideIcons.chevronRight, size: 18, color: p.ink3),
        ],
      ),
    );
  }

  /// The list under it holds a month of sessions; the sets go back further, so
  /// this shows after a longer break too.
  List<Widget> _strengthProgressLink(BuildContext c, _WorkoutData d) {
    if (!d.hasStrengthProgress) return const [];
    final loc = AppLocalizations.of(c);
    return [
      const SizedBox(height: S.x3),
      detailLinkRow(
          c,
          LucideIcons.dumbbell,
          loc?.strengthProgressTitle ?? 'Strength progress',
          loc?.strengthProgressSub ??
              'History, volume and records for each exercise',
          () => _push(c, const StrengthProgressScreen())),
    ];
  }

  Widget _summaryTiles(BuildContext c, _WorkoutData d) {
    final p = P.of(c);
    final loc = AppLocalizations.of(c);
    return _sumTiles(c, [
        Expanded(child: _sum(p, '${d.workoutsTracked ?? d.workouts.length}',
            loc?.workoutTrackedLabel ?? 'Tracked')),
        Expanded(child: _sum(p, '${d.weekCount}',
            loc?.workoutThisWeek ?? 'This week')),
        // Vitals only: the For you headline's figure, in place of summed
        // strain.
        if (VitalsOnlyMode.instance.on)
          Expanded(
              child: _sum(
                  p,
                  _zoneWeekTotalText(d) ??
                      (d.zoneReadFailed || !d.zonesRead
                          ? '–' // not read, or reads failed: not "None"
                          : (loc?.workoutNoneLabel ?? 'None')),
                  loc?.workoutZoneMinutesTileLabel ?? 'Zone min, 7 days'))
        else
        Expanded(
            child: _sum(
                p,
                d.weekLoad == null
                    ? (loc?.workoutNoneLabel ?? 'None')
                    : d.weekLoad!.round().toString(),
                loc?.workoutWeeklyLoadLabel ?? 'Weekly load')),
      ]);
  }

  List<Widget> _history(BuildContext c, _WorkoutData d) {
    final p = P.of(c);
    final loc = AppLocalizations.of(c);
    if (d.history.isEmpty) {
      // An empty month is not an empty history: keep 12 months reachable, and
      // keep "No sessions recorded yet" for the user who has none at all (an
      // unknown count is not none).
      final never = d.workoutsTracked == 0;
      final type = _type;
      return [
        ..._suggestionCards(c, d),
        _periodChips(c),
        // A chosen type stays visible, so "All" can still clear it.
        if (type != null) ...[
          const SizedBox(height: S.x2),
          _typeChips(c, [type]),
        ],
        const SizedBox(height: S.x3),
        // The same tiles 12 months shows: the filters don't change them.
        if ((d.workoutsTracked ?? 0) > 0) ...[
          _summaryTiles(c, d),
          const SizedBox(height: S.x3),
        ],
        if (!never)
          Text(_emptyLine(c), style: F.cap.copyWith(color: p.ink2))
        else
          StatusCard(
            loc?.workoutNoSessionsTitle ?? 'No sessions recorded yet',
            loc?.workoutNoSessionsBody ??
                'Sessions appear here once you start one.',
            fix: loc?.workoutStartWorkoutFix ?? 'Start a workout',
            onFix: () => _openPicker(c, d),
            icon: LucideIcons.dumbbell,
          ),
        ..._yearNote(c),
        ..._strengthProgressLink(c, d),
        const SizedBox(height: S.x5),
        _logPastCard(c),
        const SizedBox(height: S.x5),
        ..._importCard(c, d),
      ];
    }
    final importedThisWeek = d.weekImported;
    final now = DateTime.now();
    final from = historyPeriodStart(_period, now);
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    final inPeriod = [
      for (final w in d.history)
        if (!w.start.isBefore(from) && w.start.isBefore(tomorrow)) w,
    ];
    // Type chips: the types in the period, most sessions first, plus the
    // chosen one when the period has none of it (the selection is kept).
    final type = _type;
    final byName = <String, List<_PastWorkout>>{};
    for (final w in inPeriod) {
      (byName[w.activity.name] ??= []).add(w);
    }
    final types = [
      for (final ws in byName.values.toList()
        ..sort((a, b) => b.length != a.length
            ? b.length.compareTo(a.length)
            : a.first.activity.name.compareTo(b.first.activity.name)))
        ws.first.activity,
      if (type != null && !byName.containsKey(type.name)) type,
    ];
    final shown = type == null ? inPeriod : (byName[type.name] ?? const []);
    final day = DateFormat.MMMd(loc?.localeName);
    String header(HistoryWeek<_PastWorkout> wk) {
      final f = day.format(wk.from), t = day.format(wk.to);
      return '$f – $t · ${wk.items.length}';
    }

    final n = shown.length;
    final sessions = loc?.historySessionCount(n) ??
        (n == 1 ? '1 session' : '$n sessions');
    // Large text stacks the tiles, which would push this row off the screen.
    final stacked = MediaQuery.textScalerOf(c).scale(1) >= 1.3;
    return [
      ..._suggestionCards(c, d),
      if (stacked) ...[_logPastRow(c), const SizedBox(height: S.x3)],
      _summaryTiles(c, d),
      // The seam, said where the two numbers sit next to each other. "This
      // week" counts every session you did; "Weekly load" counts only the ones
      // this band watched — and without this line the gap between them reads
      // as a bug rather than as the limit it is.
      if (importedThisWeek > 0 && !VitalsOnlyMode.instance.on) ...[
        const SizedBox(height: S.x3),
        Text(
          loc?.workoutImportedThisWeekNote(importedThisWeek, storeName) ??
              '$importedThisWeek of this week’s sessions came from $storeName. '
                  'They count here, but not in weekly load: they arrived '
                  'without heart rate.',
          style: F.cap.copyWith(color: p.ink3, height: 1.5),
        ),
      ],
      if (!stacked) ...[const SizedBox(height: S.x3), _logPastRow(c)],
      // The import card lives UP HERE, under the numbers it feeds — at the
      // bottom of a long list nobody reached it without scrolling past every
      // session it exists to fill.
      const SizedBox(height: S.x3),
      ..._importCard(c, d),
      ..._morningAfter(c, p, d),
      ..._strengthProgressLink(c, d),
      const SizedBox(height: S.x5),
      _periodChips(c),
      const SizedBox(height: S.x2),
      _typeChips(c, types),
      const SizedBox(height: S.x3),
      Text(
          shown.isEmpty
              ? _emptyLine(c)
              : type == null
                  ? sessions
                  : (loc?.historySessionCountType(n, type.displayName(c)) ??
                      '$sessions · ${type.displayName(c)}'),
          style: F.cap.copyWith(color: p.ink2)),
      ..._yearNote(c),
      for (final wk in groupHistoryByWeek(shown, (w) => w.start,
          windowStart: from, today: DateTime(now.year, now.month, now.day))) ...[
        const SizedBox(height: S.x4),
        Text(header(wk), style: F.over.copyWith(color: p.ink3)),
        const SizedBox(height: S.x2),
        for (final w in wk.items) ...[
          _HistoryRow(w,
              weightKg: d.weightKg,
              onChanged: () {
                if (mounted) reload();
              },
              onDelete: w.id.isEmpty
                  ? null
                  : () => _confirmDeleteWorkout(c, w),
              onScore: w.importedFrom != null && w.id.isNotEmpty
                  ? () async {
                      await scoreImportedWorkout(c,
                          uuid: w.id,
                          start: w.start,
                          end: w.start.add(w.duration),
                          activity: w.activity);
                      if (mounted) reload();
                    }
                  : null,
              // A retime is a re-score over the new window, so it is offered
              // only where there is something of ours to re-score: an imported
              // row's times belong to the app that recorded it, and this band
              // measured nothing across them.
              onRetime: w.importedFrom == null && w.id.isNotEmpty
                  ? () => _push(
                        c,
                        LogWorkout(
                          sessionId: w.id,
                          start: w.start,
                          // The stored end, not start + duration: duration
                          // leaves pauses out, so that would cut the window short.
                          end: (w.end?.isAfter(w.start) ?? false)
                              ? w.end
                              : w.start.add(w.duration),
                          activity: w.activity,
                          title: loc?.workoutFixTimes ?? 'Fix the times',
                        ),
                      )
                  : null),
          const SizedBox(height: S.x3),
        ],
      ],
    ];
  }

  /// The type chips: All, then [types]; the chosen one is among them.
  Widget _typeChips(BuildContext c, List<Activity> types) {
    final type = _type;
    return SubTabs(
        key: const ValueKey('history-type'),
        [
          AppLocalizations.of(c)?.historyTypeAll ?? 'All',
          for (final a in types) a.displayName(c),
        ],
        type == null ? 0 : 1 + types.indexWhere((a) => a.name == type.name),
        (i) => setState(() => _type = i == 0 ? null : types[i - 1]),
        color: C.domMove);
  }

  String _emptyLine(BuildContext c) {
    final loc = AppLocalizations.of(c);
    return _type != null
        ? (loc?.historyNoMatch ?? 'No sessions match these filters')
        : (loc?.historyNothingInPeriod ?? 'No sessions in this period');
  }

  /// 12 months: imports reach back only to the first sync (ingest reads 90
  /// days back on Apple, 30 on Android), so say so rather than imply a gap.
  List<Widget> _yearNote(BuildContext c) => [
        if (_period.needsYear) ...[
          const SizedBox(height: S.x2),
          Text(
              AppLocalizations.of(c)?.historyImportsPartial ??
                  'Workouts from other apps may be incomplete: only what has '
                      'been synced shows here',
              style: F.cap.copyWith(color: P.of(c).ink3, height: 1.5)),
        ],
      ];

  Widget _periodChips(BuildContext c) {
    final loc = AppLocalizations.of(c);
    return SubTabs(
        key: const ValueKey('history-period'),
        [
          loc?.historyPeriodToday ?? 'Today',
          loc?.historyPeriod7d ?? '7 days',
          loc?.historyPeriod30d ?? '30 days',
          loc?.historyPeriod12m ?? '12 months',
        ],
        _period.index,
        (i) => _setPeriod(HistoryPeriod.values[i]),
        color: C.domMove);
  }

  /// Delete one session — recorded or imported. For an IMPORTED session the
  /// health-store uuid goes onto a tombstone list first, or the next import
  /// (manual, or the hourly auto path) would bring the very row the user just
  /// removed straight back. A copy in Apple Health / Health Connect itself is
  /// out of our reach by design and the confirm says so.
  Future<void> _confirmDeleteWorkout(BuildContext c, _PastWorkout w) async {
    final loc = AppLocalizations.of(c);
    final ok = await confirmRemove(
      c,
      title:
          loc?.workoutConfirmDeleteTitle(
            w.activity.displayName(context).toLowerCase(),
          ) ??
          'Delete this ${w.activity.displayName(context).toLowerCase()}?',
      body: w.importedFrom == null
          ? (loc?.workoutDeleteBodyOwn(storeName) ??
              'It disappears from OpenStrap. A copy in $storeName, if there is '
                  'one, stays where it is.')
          : (loc?.workoutDeleteBodyImported(storeName) ??
              'It disappears from OpenStrap and will not be re-imported. '
                  'The original in $storeName stays.'),
    );
    if (!ok || !mounted) return;
    if (w.importedFrom != null && w.id.isNotEmpty) {
      await rememberDeletedUuid(w.id);
      await LocalDb.deleteImportedWorkout(w.id);
    } else {
      // Through AppState: if this row is the session still running, its
      // timer, route and Live Activity stop too, or stopWorkout would write
      // the deleted row straight back.
      await context.read<AppState>().deleteWorkout(w.id);
    }
    if (!mounted) return;
    reload();
  }

  /// Bring in what another app recorded. On History because that is the list
  /// it joins — it used to live three taps deep under More settings, next to a
  /// database export, which is not where anybody looks for their Sunday run.
  List<Widget> _importCard(BuildContext c, _WorkoutData d) {
    final p = P.of(c);
    final loc = AppLocalizations.of(c);
    return [
      Surface(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // ONE ROW in the parent card — no nested box: tick = hourly sweep,
          // ↻ = fetch NOW (only meaningful while the tick is on). The
          // refresh tap is the only thing that ever prompts for access.
          Row(
            children: [
              Pressable(
                semanticLabel: _autoImport
                    ? (loc?.workoutAutoImportOnLabel ??
                        'Auto-import on. Tap to turn off.')
                    : (loc?.workoutAutoImportOffLabel ??
                        'Auto-import off. Tap to turn on.'),
                onTap: () => _setAutoImport(!_autoImport),
                child: Icon(
                  _autoImport ? LucideIcons.circleCheckBig : LucideIcons.circle,
                  size: 22,
                  color: _autoImport ? p.on(C.domMove) : p.ink3,
                ),
              ),
              const SizedBox(width: S.x3),
              Expanded(
                child: Text(
                    loc?.workoutImportFromStore(storeName) ??
                        'Import from $storeName',
                    style: F.body.copyWith(
                        color: p.ink, fontWeight: FontWeight.w600)),
              ),
              Pressable(
                semanticLabel: loc?.workoutFetchNowLabel ?? 'Fetch workouts now',
                onTap: _importing ? null : () => unawaited(_importWorkouts()),
                child: Padding(
                  padding: const EdgeInsets.all(S.x2),
                  child: _importing
                      ? Icon(LucideIcons.refreshCw, size: 18, color: p.ink3)
                      : Icon(LucideIcons.refreshCw,
                          size: 18, color: p.on(C.domMove)),
                ),
              ),
            ],
          ),
          if (_importNote != null) ...[
            const SizedBox(height: S.x3),
            Text(
              _importNote!,
              style: F.cap.copyWith(
                  color: _importFailed ? p.on(C.red) : p.ink2, height: 1.5),
            ),
          ],
        ]),
      ),
    ];
  }

  bool _importing = false;
  bool _autoImport = false;
  String? _importNote;
  bool _importFailed = false;

  /// Bumped as a tapped import starts and ends: an automatic one that
  /// overlaps it stays quiet.
  int _importRun = 0;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onRestart: _loadStreak);
    VitalsOnlyMode.instance.addListener(_onNoScores);
    FavoriteActivities.instance.addListener(_onFavorites);
    () async {
      final on = await AutoWorkoutImport.isEnabled();
      if (!mounted) return;
      setState(() => _autoImport = on);
      if (on) await _autoImportNow();
    }();
  }

  /// The hourly import, and the signal that makes this tab and the others read
  /// the rows it stored.
  Future<AutoImportOutcome> _autoImportNow() async {
    final res = await AutoWorkoutImport.maybeRun();
    if (res == AutoImportOutcome.ran && mounted) {
      appOf(context)?.bumpInsights();
    }
    return res;
  }

  Future<void> _setAutoImport(bool v) async {
    // An import the user starts from here on owns the note.
    final run = _importRun;
    setState(() => _autoImport = v);
    await AutoWorkoutImport.setEnabled(v);
    if (!v) {
      if (mounted && run == _importRun) setState(() => _importNote = null);
      return;
    }
    // Never prompts: the tick only arms the hourly sweep. The refresh icon
    // beside it is what asks for access, so say so when it is still needed.
    final res = await _autoImportNow();
    if (!mounted || !_autoImport || _importing || run != _importRun) return;
    final failed = res == AutoImportOutcome.failed;
    if (!failed && res != AutoImportOutcome.skipped) return;
    final loc = AppLocalizations.of(context);
    setState(() {
      _importNote = failed
          ? (loc?.workoutImportFailedRetry(storeName) ??
              'Could not import from $storeName. Try again.')
          : (loc?.workoutAutoImportNeedsAccess(storeName) ??
              'Tap the refresh arrow once to allow access to $storeName.');
      _importFailed = failed;
    });
  }

  /// Read the store, then reload the tab so the new rows are in the list the
  /// user is looking at.
  ///
  /// Re-reading the WHOLE window every time rather than only what is new: the
  /// table is keyed on the health store's own uuid and the write replaces, so
  /// a second pass over the same run updates that one row instead of stacking
  /// a copy. It also picks up a workout the source app edited or back-dated
  /// after the fact, which a "since last time" cursor would miss forever.
  Future<void> _importWorkouts({bool silent = false}) async {
    if (_importing) return;
    _importRun++;
    setState(() {
      _importing = true;
      // The auto path shares this body but must not speak over it: no note
      // clearing, and its outcomes are silent by design.
      if (!silent) _importNote = null;
    });
    final importer = HealthWorkoutImporter();
    try {
      // Asked HERE, on the tap, and for WORKOUT alone. Nothing at launch and
      // nothing in onboarding — a sheet asking for data the user has not asked
      // us to read is how the whole set gets denied in one go.
      if (!await importer.requestPermission()) {
        if (!mounted) return;
        final loc = AppLocalizations.of(context);
        setState(() {
          _importNote = loc?.workoutImportDenied(storeName) ??
              'Allow OpenStrap to read workouts in $storeName, then tap '
                  'refresh.';
          _importFailed = true;
        });
        return;
      }
      final res = await importer.sync(prompt: true);
      if (res.workouts == 0) {
        if (!mounted) return;
        final loc = AppLocalizations.of(context);
        setState(() {
          _importNote = loc?.workoutImportEmpty(storeName) ??
              'No workouts found in $storeName. If you expected some, check '
                  'that OpenStrap is allowed to read them.';
          _importFailed = false;
        });
        return;
      }
      // Only now. A denied read on iOS comes back as an empty list rather than
      // as an error, so marking a zero-row read as done would put "Refresh" on
      // the button for someone who said no.
      await markImported(HealthImport.workouts);
      if (!mounted) return;
      final loc = AppLocalizations.of(context);
      final route = !res.routesSupported
          // Said with the result rather than near it: this is the moment the
          // user is looking for their map.
          ? (loc?.workoutImportNoRoutes(storeName) ??
              ' $storeName will not share routes, so none have coordinates.')
          : res.withRoutes == 0
              ? (loc?.workoutImportNoneWithRoute ??
                  ' None of them had a route recorded.')
              : (loc?.workoutImportSomeWithRoute(res.withRoutes) ??
                  ' ${res.withRoutes} came with a route.');
      if (!mounted) return;
      setState(() {
        _importNote = (loc?.workoutImportBroughtIn(res.workouts) ??
                '${res.workouts} workout'
                    '${res.workouts == 1 ? '' : 's'} brought in.') +
            route;
        _importFailed = false;
      });
    } catch (e) {
      debugPrint('workout import: $e');
      if (!mounted) return;
      final loc = AppLocalizations.of(context);
      setState(() {
        _importNote = loc?.workoutImportFailedRetry(storeName) ??
            'Could not import from $storeName. Try again.';
        _importFailed = true;
      });
    } finally {
      _importRun++;
      if (mounted) {
        setState(() => _importing = false);
        reload();
      }
    }
  }

  /// TS-11 — what each session type actually cost you the next morning.
  ///
  /// A description of this user's own history and nothing else. The sample size
  /// sits under every row because a median over fourteen mornings and a median
  /// over eleven are different claims, and because the confounding is total:
  /// hard sessions cluster with late nights, alcohol, stress and travel, and no
  /// row here separates the session from the evening around it.
  ///
  /// The refusals are upstream and absolute — a day with more than one session
  /// is dropped rather than split, a morning after a half-observed night is
  /// dropped, and a type under ten mornings is refused outright rather than
  /// shown with a small n. So this section simply does not exist for months,
  /// which is the honest state and not an empty card.
  List<Widget> _morningAfter(BuildContext c, P p, _WorkoutData d) {
    if (d.morningAfter.isEmpty) return const [];
    final loc = AppLocalizations.of(c);
    return [
      Section(
        loc?.workoutMorningAfterTitle ?? 'The morning after',
        Surface(
          child: Column(children: [
            for (final e in d.morningAfter) _morningRow(c, e),
            const SizedBox(height: S.x3),
            Text(
              loc?.workoutMorningAfterBody ??
                  'Your own history, not a rule about the activity — these '
                      'mornings also had whatever evening came with them. Nothing '
                      'here is a reason to skip a session.',
              style: F.cap.copyWith(color: p.ink3, height: 1.5),
            ),
          ]),
        ),
      ),
    ];
  }

  Widget _morningRow(BuildContext c, MorningEffect e) {
    final loc = AppLocalizations.of(c);
    final a = activityByName(e.type);
    final rhr = e.metric == 'rhr';
    // Inside the metric's own minimal detectable change is not a finding, and
    // printing the number anyway would dress noise as an effect.
    final sign = e.delta >= 0 ? '+' : '−';
    return MetricRow(
      a?.icon ?? LucideIcons.activity,
      a?.color ?? C.purple,
      loc?.workoutAfterActivity(a?.displayName(c) ?? e.type) ??
          'After ${a?.name ?? e.type}',
      e.exceedsMdc
          ? '$sign${displayFixed(e.delta.abs(), 1)}'
          : (loc?.workoutUnchangedLabel ?? 'Unchanged'),
      unit: e.exceedsMdc ? (rhr ? 'bpm' : 'ms') : '',
      sub: () {
        final metricLabel = rhr
            ? (loc?.workoutRestingHeartRateLabel ?? 'Resting heart rate')
            : (loc?.workoutHrvLabel ?? 'HRV');
        final morningCount = loc?.workoutMorningCount(e.n) ??
            '${e.n} morning${e.n == 1 ? '' : 's'}';
        final insideRangeSuffix = e.exceedsMdc
            ? ''
            : (loc?.workoutInsideRangeSuffix ??
                ' · inside your night-to-night range');
        return '$metricLabel · $morningCount$insideRangeSuffix';
      }(),
    );
  }

  /// Three across; stacked at large text, where a third of a phone splits a
  /// one-word label down the middle. Each child is an [Expanded].
  Widget _sumTiles(BuildContext c, List<Expanded> tiles) =>
      MediaQuery.textScalerOf(c).scale(1) >= 1.3
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, t) in tiles.indexed) ...[
                  if (i > 0) const SizedBox(height: S.x3),
                  t.child,
                ],
              ])
          : Row(children: [
              for (final (i, t) in tiles.indexed) ...[
                if (i > 0) const SizedBox(width: S.x3),
                t,
              ],
            ]);

  Widget _sum(P p, String v, String l) => Surface(
        pad: const EdgeInsets.symmetric(vertical: S.x4, horizontal: S.x1),
        child: Column(children: [
          FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(v,
                  style: F.n24.copyWith(color: p.ink), maxLines: 1)),
          const SizedBox(height: S.x1),
          Text(l,
              style: F.over.copyWith(color: p.ink3),
              textAlign: TextAlign.center),
        ]),
      );
}

class WorkoutQuickTile extends StatelessWidget {
  final Activity a;
  final VoidCallback onTap;
  const WorkoutQuickTile(this.a, this.onTap, {super.key});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Surface(
      pad: const EdgeInsets.symmetric(vertical: S.x4, horizontal: S.x2),
      onTap: onTap,
      semanticLabel: a.displayName(c),
      child: Column(
        children: [
        Container(
          width: 40,
          height: 40,
          decoration:
              BoxDecoration(color: p.wash(a.color), borderRadius: R.rMd),
          child: Icon(a.icon, size: 19, color: p.on(a.color)),
        ),
          const SizedBox(height: S.x2),
          Text(
            a.displayName(c),
            style: F.over.copyWith(color: p.ink2),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}

/// A summary is being read for [_HistoryRow._open]: repeat taps are ignored.
bool _openingSession = false;

/// One past session. Taps through to the same summary a live session lands
/// on, built from the stores rather than from the six columns in this row —
/// the heart-rate curve, the sets and the route are all read on open.
class _HistoryRow extends StatelessWidget {
  final _PastWorkout w;
  final double? weightKg;

  /// Widen or correct this session's window. Null for an imported row, and for
  /// a session with no id to retime.
  final VoidCallback? onRetime;

  /// Remove this session locally. Null hides the control (no id to delete).
  final VoidCallback? onDelete;

  /// An imported row's tap: score its window from the band (#325).
  final VoidCallback? onScore;

  /// Called after returning from the session's summary in case it changed.
  final VoidCallback? onChanged;

  const _HistoryRow(this.w,
      {this.weightKg,
      this.onRetime,
      this.onDelete,
      this.onScore,
      this.onChanged});

  Future<void> _open(BuildContext c) async {
    if (_openingSession) return;
    _openingSession = true;
    final nav = Navigator.of(c);
    final ActivityResult r;
    try {
      r = await _detailOf(c.read<AppState>(), w);
    } finally {
      _openingSession = false;
    }
    await nav.push(MaterialPageRoute(
        builder: (_) => ActivitySummary(r, weightKg: weightKg)));
    onChanged?.call();
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final loc = AppLocalizations.of(c);
    final a = w.activity;
    final stats = _stats(c);
    final scoreLabel = VitalsOnlyMode.instance.on
        ? (loc?.logWorkoutUseBandHr ?? 'Use band heart rate')
        : (loc?.logWorkoutScoreWithBand ?? 'Score with band heart rate');
    return Surface(
      // An imported row does not open the summary: that screen shows a
      // session THIS band measured and has nowhere to say whose workout it is.
      // Its tap offers to score the window from the band's own heart rate
      // instead, which makes it one of ours and replaces the import (#325).
      onTap: w.importedFrom == null ? () => _open(c) : onScore,
      child: Column(children: [
        Row(children: [
          Container(
            width: 40,
            height: 40,
            decoration:
                BoxDecoration(color: p.wash(a.color), borderRadius: R.rMd),
            child: Icon(a.icon, size: 19, color: p.on(a.color)),
          ),
              const SizedBox(width: S.x3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          // An imported type the catalogue lacks is named after
                          // the store's own word, so this covers both.
                          child: Text(
                            a.displayName(c),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          style: F.body.copyWith(
                              color: p.ink, fontWeight: FontWeight.w600)),
                    ),
                    // The flag the setup screen promised, visible on the one
                    // list this session shows up in.
                    if (w.private) ...[
                      const SizedBox(width: S.x2),
                      Icon(LucideIcons.lock,
                          size: 13,
                          color: p.ink3,
                          semanticLabel:
                              loc?.activitySummaryPrivate ?? 'Private'),
                    ],
                  ]),
                  // "Apple Watch · Today, 07:12". The source is not decoration
                  // and it is not the word "imported": a band-measured session
                  // and an Apple Watch session are different measurements, and
                  // the name of the thing that took it is the difference.
                  Text(
                      w.importedFrom == null
                          ? w.when(loc)
                          : '${w.importedFrom} · ${w.when(loc)}',
                      style: F.over.copyWith(color: p.ink3)),
                ]),
          ),
          if (w.strain != null && !VitalsOnlyMode.instance.on) ...[
            Text(displayFixed(w.strain!, 1),
                style: F.n17.copyWith(color: p.ink)),
            const SizedBox(width: S.x1),
            Padding(
              padding: const EdgeInsets.only(top: S.x1),
              // "strain", not "load". Training load is CTL/ATL over weeks;
              // this is one session's 0–21 strain, and the two were being
              // shown under the same word on the same screen.
              child: Text(loc?.workoutStrainLabel ?? 'strain',
                  style: F.over.copyWith(color: p.ink3)),
            ),
          ],
          if (onDelete != null) ...[
            const SizedBox(width: S.x2),
            Pressable(
              semanticLabel: loc?.workoutDeleteSessionLabel ?? 'Delete this session',
              onTap: onDelete,
              child: Padding(
                padding: const EdgeInsets.all(S.x1),
                child:
                    Icon(LucideIcons.trash2, size: 17, color: p.ink3),
              ),
            ),
          ],
            ],
          ),
        if (w.zoneMinutes.length == 5) ...[
          const SizedBox(height: S.x4),
          ZoneRows(w.zoneMinutes,
              compact: true,
              title: loc?.workoutTimeInZonesTitle ?? 'Time in zones'),
        ],
          const SizedBox(height: S.x4),
        for (var i = 0; i < stats.length; i++) ...[
          if (i > 0) Divider(color: p.line, height: S.x5),
          PosterStatRow(
            icon: stats[i].$4,
            label: stats[i].$1,
            value: stats[i].$2,
            unit: stats[i].$3,
            accent: p.on(a.color),
          ),
        ],
        // The way to correct a window the detector clipped, or one a session
        // started late. Nested inside the card's own tap: the inner Pressable
        // wins, so the row still opens the summary everywhere else.
        // An imported row's one action is named the same way.
        if (onRetime != null || onScore != null) ...[
          Divider(color: p.line, height: S.x5),
          Pressable(
            onTap: onRetime ?? onScore,
            semanticLabel: onScore != null
                ? scoreLabel
                : (loc?.workoutFixTimesOnSessionLabel ??
                    'Fix the times on this session'),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(
                  onScore != null ? LucideIcons.heartPulse : LucideIcons.clock,
                  size: 14,
                  color: p.on(C.blue)),
              const SizedBox(width: S.x2),
              Flexible(
                child: Text(
                    onScore != null
                        ? scoreLabel
                        : (loc?.workoutFixTimes ?? 'Fix the times'),
                    textAlign: TextAlign.center,
                    style: F.cap.copyWith(
                        color: p.on(C.blue), fontWeight: FontWeight.w600)),
              ),
            ]),
          ),
        ],
      ]),
    );
  }

  /// `(name, value, unit)`. Absence is a WORD here rather than a dropped row,
  /// which is the one place this differs from the summary's own stat block:
  /// this is a LIST of sessions read against each other, and a card that
  /// quietly loses its calorie line reads as a lighter session rather than an
  /// uncosted one. The unit is null in that case — 'Not costed kcal' is not a
  /// sentence.
  List<(String, String, String?, IconData)> _stats(BuildContext c) {
    final loc = AppLocalizations.of(c);
    final units = c.watch<UnitsController>();
    final timeLabel = loc?.workoutTimeStatLabel ?? 'Time';
    final caloriesLabel = loc?.workoutCaloriesStatLabel ?? 'Calories';
    return w.importedFrom != null
      ? [
          // An imported row prints only what the recording app actually
          // recorded, and drops the rest rather than saying "No reading": this
          // band was not on the wrist, so there is no reading it could have
          // taken and nothing was lost. The calories are the SOURCE's figure,
          // shown under the source's name a line above — never added to ours,
          // because two devices' calorie models summed is a number neither of
          // them would stand behind.
          (timeLabel, hms(w.duration), null, statIcon('Time')),
          if (w.distanceM != null && w.distanceM! > 0)
            (loc?.workoutDistanceStatLabel ?? 'Distance',
                displayFixed(units.distanceValue(w.distanceM!), 2),
                units.distanceUnit,
                statIcon('Distance')),
          if (w.calories != null)
            (caloriesLabel, grouped(w.calories!), 'kcal', statIcon('Calories')),
        ]
      : [
          (timeLabel, hms(w.duration), null, statIcon('Time')),
          if (w.distanceM != null && w.distanceM! > 0)
            (loc?.workoutDistanceStatLabel ?? 'Distance',
                displayFixed(units.distanceValue(w.distanceM!), 2),
                units.distanceUnit,
                statIcon('Distance')),
          if (w.calories == null)
            (
              caloriesLabel,
              loc?.workoutNotCostedValue ?? 'Not calculated',
              null,
              statIcon('Calories'),
            )
          else
            (caloriesLabel, grouped(w.calories!), 'kcal', statIcon('Calories')),
          if (w.maxHr == null)
            (loc?.workoutMaxHrStatLabel ?? 'Max HR',
                loc?.workoutNoReadingValue ?? 'No reading', null,
                statIcon('Max HR'))
          else
            (loc?.workoutMaxHrStatLabel ?? 'Max HR', '${w.maxHr}', 'bpm',
                statIcon('Max HR')),
        ];
  }
}

/// One day's initial. Taken from the date the point carries — deriving it from
/// the point's position in the list is how a chart comes to name days its data
/// did not come from.
String _weekdayLetter(BuildContext c, DateTime d) {
  final loc = AppLocalizations.of(c);
  final letters = [
    loc?.workoutWeekdayLetterMon ?? 'M',
    loc?.workoutWeekdayLetterTue ?? 'T',
    loc?.workoutWeekdayLetterWed ?? 'W',
    loc?.workoutWeekdayLetterThu ?? 'T',
    loc?.workoutWeekdayLetterFri ?? 'F',
    loc?.workoutWeekdayLetterSat ?? 'S',
    loc?.workoutWeekdayLetterSun ?? 'S',
  ];
  return letters[d.weekday - 1];
}

/// Which of the seven slots [at] falls in — 6 being [end]'s own day — or null
/// when it is outside the window.
///
/// UTC midnights for the same reason [lastSevenDays] uses them: the day after a
/// spring-forward is 23 h long, and `inDays` floors that into the neighbouring
/// slot.
int? _daySlot(DateTime at, DateTime end) {
  final slot = 6 -
      DateTime.utc(end.year, end.month, end.day)
          .difference(DateTime.utc(at.year, at.month, at.day))
          .inDays;
  return slot < 0 || slot > 6 ? null : slot;
}

/// `getChart` points → one slot per calendar day for the seven ending [end],
/// index 6 being [end] itself. A day with no point is null, which the painter
/// draws as a hole.
///
/// The alternative — "the last seven stored points" — is what made the axis
/// lie: `metric_series` only gains a row on a day that derives, so a sync gap
/// slid the whole week left and stamped today's letter on a week-old bar.
List<double?> lastSevenDays(Object? points, DateTime end) {
  final out = List<double?>.filled(7, null);
  if (points is! List) return out;
  for (final e in points) {
    if (e is! Map || e['v'] is! num || e['t'] is! num) continue;
    // `t` is noon local on the day the value belongs to.
    final at =
        DateTime.fromMillisecondsSinceEpoch((e['t'] as num).toInt() * 1000);
    // CALENDAR days, not elapsed hours: the day after a spring-forward is 23 h
    // long, `inDays` floored that to 0, and Sunday landed in Monday's slot
    // where Monday overwrote it. UTC midnights have no DST to floor.
    final slot = 6 -
        DateTime.utc(end.year, end.month, end.day)
            .difference(DateTime.utc(at.year, at.month, at.day))
            .inDays;
    if (slot < 0 || slot > 6) continue;
    out[slot] = (e['v'] as num).toDouble();
  }
  return out;
}

// ── the app seam ───────────────────────────────────────────────────────────
// Top-level, not methods: the live-session bar in `app.dart` reopens a
// minimised workout from outside this screen, and it needs the same session
// lifecycle rather than a second copy of it.

/// Everything the activity screens need from the app.
///
/// [history] is the user's own previous/best per lift. Absent is honest — the
/// live screen says "First time on this lift" — so the resume path passes what
/// it has rather than blocking on a query.
ActivityHost activityHost(AppState app,
    {Map<String, SetHistory> history = const {}}) {
  // The id of the session this host opened, remembered across calls.
  //
  // `stopWorkout` clears `activeWorkout`, so a RETRY after a failed write —
  // the strength log throwing, say, which leaves the sessions row saved and
  // the sets lost — used to read a null id, return the draft untouched, throw
  // nothing, and be reported to the user as saved.
  String? sessionId;
  // The session this host started or reopened. A stop from the lock screen or
  // the band has already cleared `activeWorkout` when the live screen asks.
  // Its tallies outlive the stop, so the summary of a session ended elsewhere
  // still has them.
  var opened = app.activeWorkout;
  return ActivityHost(
    feed: () {
      // A session that began after this screen's draft is not this screen's.
      final running = app.activeWorkout;
      final d = LiveDraft.current;
      final newer = running != null &&
          d != null &&
          d.startedAt.isBefore(running.startTime);
      return newer
          ? _feedOf(app, opened, ownRoute: false)
          : _feedOf(app, running ?? opened);
    },
    onStart: (a) async {
      final ok = await _startSession(app, a);
      if (ok) {
        opened = app.activeWorkout;
        // The last session's id: a finish of this one must not write there.
        sessionId = null;
      }
      return ok;
    },
    onFinish: (draft) {
      // Kept on the draft too: a retry from a reopened draft has a new host.
      // This host's own session before whatever is running now: a session
      // started since is not the one being finished.
      final running = app.activeWorkout?.workoutId;
      sessionId = LiveDraft.current?.data['session_id'] as String? ??
          sessionId ??
          opened?.workoutId ??
          running;
      // Writing to an old draft would persist it over the newer session's.
      final newer =
          opened != null && running != null && running != opened!.workoutId;
      if (sessionId != null && !newer) {
        LiveDraft.current?.put('session_id', sessionId);
      }
      return _finishSession(app, draft, sessionId,
          opened?.workoutId == sessionId ? opened : null);
    },
    onSets: (sets) => _bankSets(app, sets),
    countReps: app.countReps,
    onPlan: (keys) => app.syncExerciseClips(also: keys),
    history: history,
    bandConnected: app.isConnected,
    bandPaired: app.isPaired,
    connection: app,
    connectedNow: () => app.isConnected,
    runningType: () => app.activeWorkout?.type,
    prepareResume: (d) => fillDraftSets(d, app.activeWorkout?.workoutId),
    runningStart: () {
      // Asked when reopening: with no draft, or one begun in the running
      // session, that session is the one this host will finish, whatever ran
      // when it was built.
      final running = app.activeWorkout, d = LiveDraft.current;
      if (d == null ||
          (running != null && !d.startedAt.isBefore(running.startTime))) {
        opened = running;
        sessionId = null;
      }
      return running?.startTime;
    },
    buzz: app.buzzBand,
    ghostCandidates: ghostCandidatesFor,
    ghostRoute: ghostRouteOf,
  );
}

/// Earlier sessions of [typeKey] that have a stored route, newest first, for
/// the ghost picker. Unusable ones are kept and carry their reason, so the
/// picker can say why instead of leaving a run out. Capped: a picker of
/// forty rows is not a choice.
Future<List<GhostCandidate>> ghostCandidatesFor(String typeKey) async {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final rows = await LocalDb.sessionsInRange(now - 730 * 86400, now);
  // Slots go to routes the user can race first; refusals only explain what
  // is left, so a pile of unusable newer runs can not hide a usable one.
  final out = <GhostCandidate>[];
  final refused = <GhostCandidate>[];
  // Each load reads a whole route: cap them so a pile of unusable runs can
  // not stall the picker.
  var loaded = 0;
  for (final r in rows) {
    if (out.length >= 25 || loaded >= 60) break;
    final id = r['id'] as String?;
    if (id == null || r['status'] == 'live') continue;
    if ((r['type'] as String?)?.toLowerCase() != typeKey) continue;
    if (!await LocalDb.sessionHasRoute(id)) continue;
    loaded++;
    final pts = await ghostRouteOf(id);
    if (pts == null || pts.length < 2) continue;
    final why = ghostUnusableReason(pts);
    if (why != null && refused.length >= 5) continue;
    (why == null ? out : refused).add(GhostCandidate(
        id: id,
        start: DateTime.fromMillisecondsSinceEpoch(pts.first.tsMs),
        durationSec: (pts.last.tsMs - pts.first.tsMs) ~/ 1000,
        distanceM: totalDistanceMeters(pts),
        refusal: why));
  }
  return [...out, ...refused];
}

/// A session's stored route points in order, or null when it has none.
Future<List<RoutePoint>?> ghostRouteOf(String sessionId) async {
  final rows = await LocalDb.routePoints(sessionId);
  if (rows.length < 2) return null;
  return [for (final r in rows) RoutePoint.fromRow(r)];
}

/// The band, as the live screens see it. Read on every tick rather than
/// subscribed to: there is no stream on `AppState` — `AppState.liveHr` is a
/// getter over the field the engine writes and the UI pulls.
///
/// Six of these ten fields used to be left unset, which is why the zone
/// pill, the zone bar, the live distance and the session average heart rate
/// were all inert. They all have producers; none of them needed new science.
LiveFeed _feedOf(AppState app, LiveWorkoutState? w, {bool ownRoute = true}) {
  // The recorder and the step count belong to whichever session is running.
  final rf = routeFeedOf(ownRoute ? app.routeTracker : null);
  return LiveFeed(
    // The freshness-checked getter, not `device.liveHr`: the raw field keeps
    // its last value forever after an unintentional drop, which suppressed
    // LiveHeart's "The band is not connected" card exactly when it was true.
    hr: app.liveHr,
    warmupNudge: w?.warmupNudge ?? false,
    maxHr: (w?.maxHrSeen ?? 0) > 0 ? w!.maxHrSeen : null,
    zone: app.liveZone,
    calories: w?.caloriesOrNull,
    strain: w?.strain,
    steps: ownRoute ? app.workoutStepsMeasured : null,
    zoneMinutes: w?.zoneMinutes() ?? const [],
    // The SET those minutes were binned with, not a second resolution of the
    // anchors: `zoneSet` is pinned at session start precisely so a mid-session
    // anchor change cannot rebrand a split already on screen.
    zoneSource: w?.zoneSet?.source,
    zoneMaxHr: w?.zoneSet?.maxHr,
    zoneLowerBpm: w?.zoneSet == null
        ? null
        : [for (final z in w!.zoneSet!.zones) z.lower.round()],
    // DENSE, not the hole-free variant: this feeds the summary's chart, whose
    // x axis is the session clock. `perMinuteHr()` is for statistics.
    hrCurve: _curveOverSession(w),
    route: rf.route,
    points: rf.points,
    routeGaps: rf.gaps,
    vertices: rf.vertices,
    distanceKm: ownRoute ? app.liveDistanceKm : null,
    position: rf.position,
    // A recorder whose stream errored still runs, but no fixes arrive.
    gpsActive: app.routeTracking && app.routeLocationIssue == null,
    bandConnected: app.isConnected,
    // Both were implemented at the state layer and read by nothing, so a
    // location denial showed as an absent map and no sentence at all.
    routeIssue: app.routeLocationIssue,
    onFixRoute: () {
      final issue = app.routeLocationIssue;
      if (issue == null) return;
      // A plain denial can be asked again and a failed recorder tried again;
      // the rest can only be fixed in Settings.
      if (issue == GpsPermissionStatus.denied ||
          issue == GpsPermissionStatus.error) {
        app.retryRouteTracking();
      } else {
        GpsSource.openSettingsFor(issue);
      }
    },
  );
}

/// The route half of the live feed, straight from the recorder.
// Read about once a second by several live widgets, so the per-fix lists are
// cached on the fix count (fixes are only ever appended).
final _routeCache =
    Expando<({int n, List<Offset> route, List<bool> gaps})>();

@visibleForTesting
({
  List<Offset> route,
  List<RoutePoint> points,
  List<bool> gaps,
  List<RouteVertex> vertices,
  LatLng? position,
}) routeFeedOf(RouteTracker? t) {
  final points = t?.points ?? const <RoutePoint>[];
  var half = t == null ? null : _routeCache[t];
  if (t != null && half?.n != points.length) {
    half = _routeCache[t] =
        (n: points.length, route: _normalise(points), gaps: t.gaps);
  }
  return (
    route: half?.route ?? const [],
    points: points,
    gaps: half?.gaps ?? const [],
    vertices: t?.path.value ?? const [],
    // No fix while the stream is stalled: `current` keeps the last accepted
    // fix, and a frozen runner against a moving ghost is a false gap.
    position: t?.stalled.value == true ? null : t?.current.value,
  );
}

/// The per-minute curve, padded out to the session's OWN length.
///
/// `perMinuteHrDense` can only pad up to a minute that has a sample in it, and
/// the 1 Hz tick skips `accrueHr` entirely while the band is silent — so a
/// band that dropped at minute 30 of a 45-minute run hands back 30 slots. The
/// summary labels that chart's x axis `Start … 45:00` and spreads whatever it
/// is given across the whole width, so the reading taken at minute 15 was
/// painted under 22:30 and the fifteen-minute dropout was invisible. The tail
/// has to be there as nulls, which is what the painter breaks its line on.
List<double?> _curveOverSession(LiveWorkoutState? w) {
  if (w == null) return const [];
  final out = w.perMinuteHrDense();
  if (out.isEmpty) return out;
  final minutes = w.elapsed.inMinutes + 1;
  // Same sanity bound `_denseMinutes` uses: a clock that is not what we think
  // it is must not allocate a nonsense array.
  if (minutes <= out.length || minutes > 24 * 60) return out;
  return [...out, ...List<double?>.filled(minutes - out.length, null)];
}

/// Open a real session. Until this existed the live screens ran their own
/// clock over an app that had recorded nothing: no `sessions` row, no zone
/// tally, no calorie scoring, no GPS.
Future<bool> _startSession(AppState app, Activity a) async {
  if (app.activeWorkout != null) return false;
  app.startWorkout(type: a.typeKey);
  return app.activeWorkout != null;
}

/// `strength_set` rows for one log. `set_index` counts per exercise; `seq` is
/// the position in the whole session and is [LocalDb.saveStrengthSets]'s own
/// key, which is why re-sending the same log is idempotent.
List<Map<String, Object?>> _setRows(List<LoggedSet> sets) =>
    strengthSetsToRows(sets);

/// Bank the sets logged so far against the OPEN session. Called on every set,
/// because a typed set is the one thing in a session no sensor can reproduce
/// and it used to live in widget state until the user pressed stop.
Future<void> _bankSets(AppState app, List<LoggedSet> sets) async {
  final id = app.activeWorkout?.workoutId;
  if (id == null) return;
  try {
    await LocalDb.replaceStrengthSets(id, _setRows(sets));
  } catch (_) {
    // The draft still holds them, and finish writes the whole log again.
  }
}

/// A draft opened on a session that was already running (a restore, a band
/// start) has no sets. Without the stored ones the live screen opens on an
/// empty log, and its next write replaces them. [d] is the draft of session
/// [id]: one opened since is another session's and is left alone.
Future<void> fillDraftSets(LiveDraft? d, String? id) async {
  if (d == null || id == null || d.data.containsKey('sets')) return;
  if (!identical(LiveDraft.current, d)) return;
  final sets = _logFrom(await LocalDb.strengthSets(id)).sets;
  if (sets.isEmpty ||
      !identical(LiveDraft.current, d) ||
      d.data.containsKey('sets')) {
    return;
  }
  d.put('sets', loggedSetsToDraft(sets));
}

/// Close it: finalize the session, persist the sets the user typed and the
/// privacy flag against its id, then hand back the result with the recorded
/// route folded in.
///
/// [id] is passed rather than read here so a retry still has one — see
/// [activityHost].
Future<ActivityResult> _finishSession(AppState app, ActivityResult draft,
    String? id, LiveWorkoutState? session) async {
  // Idempotent: on a retry the session is already stopped and this is a no-op,
  // and a session started since is not this one's to stop.
  final running = app.activeWorkout?.workoutId;
  if (id == null || running == null || running == id) await app.stopWorkout();
  if (id == null) return draft;
  // Under a minute with nothing typed, the stop dropped the session: nothing
  // below has a row to write against, and the live screen shows a notice
  // instead of a summary.
  if (app.wasDropped(id)) return draft.copyWith(dropped: true);
  // The row is the record. A failed read leaves the draft's figures; no row
  // at all means the session was deleted, and nothing is written for it.
  Map<String, dynamic>? row;
  var read = false;
  try {
    row = await LocalDb.session(id);
    read = true;
  } catch (_) {}
  if (read && row == null) return draft;
  // The row exists from here on, so the summary can carry its id — which is
  // what TS-09's rating is written against. A draft that never reached the
  // database keeps a null id and is never offered the prompt. The clock is the
  // stop's, not this screen's: the two differ when it was ended elsewhere.
  draft = draft.copyWith(
      sessionId: id,
      duration: session?.elapsed,
      steps: (row?['steps'] as num?)?.toInt());

  // A pack weight corrected on the row while the session was live is newer
  // than the draft's and `stopWorkout` kept it, so the summary shows that one
  // and its stepper starts from what is stored. A distance typed on the row is
  // not on the draft at all.
  final name = draft.activity.name;
  if (loadCarried.contains(name) || distanceEntered.contains(name)) {
    draft = draft.copyWith(
        loadKg: (row?['load_kg'] as num?)?.toDouble(),
        bodyKg: (row?['body_kg'] as num?)?.toDouble());
    final enteredM = (row?['entered_distance_m'] as num?)?.toDouble();
    if (enteredM != null) draft = draft.copyWith(enteredKm: enteredM / 1000);
  }

  // The privacy toggle, finally landing somewhere. `putSession` is
  // INSERT-OR-REPLACE over the whole row and does not carry the flag, so this
  // is its own narrow UPDATE and it has to run AFTER stopWorkout, not before.
  if (draft.private) {
    await app.repo?.setWorkoutPrivate(id, true);
  }

  // Written on every set already; written again here because the last one
  // may have landed while the app was being torn down.
  await LocalDb.replaceStrengthSets(id, _setRows(draft.strength.sets));
  // `stopWorkout` told open screens to re-read before that write landed.
  app.insightsRevision.value++;
  if (draft.strength.sets.isNotEmpty) unawaited(app.syncExerciseClips());

  // The GPS tail is flushed by stopWorkout before it returns, so the route
  // read here is the whole route.
  try {
    final route = await app.repo?.getWorkoutRoute(id);
    if (route != null && route.hasPath) return _withRoute(draft, route);
  } catch (_) {
    // A missing map is a missing map; the session itself is already banked.
  }
  return draft;
}

/// Previous and best per lift, from this user's own log.
Future<Map<String, SetHistory>> loadSetHistory() async {
  final history = <String, SetHistory>{};
  try {
    final candidates = await LocalDb.strengthHistoryCandidates();
    final previous = <String, LoggedSet>{};
    final best = <String, LoggedSet>{};
    for (final row in candidates.previous) {
      final key = row['exercise_key'] as String?;
      if (key == null || previous.containsKey(key)) continue;
      previous[key] = _logFrom([row]).sets.single;
    }
    for (final row in candidates.best) {
      final key = row['exercise_key'] as String?;
      if (key == null || best.containsKey(key)) continue;
      best[key] = _logFrom([row]).sets.single;
    }
    for (final key in {...previous.keys, ...best.keys}) {
      history[key] = SetHistory(previous: previous[key], best: best[key]);
    }
  } catch (_) {
    // No history is the normal state on day one.
  }
  return history;
}

// ── the route seam ─────────────────────────────────────────────────────────

/// Fold a recorded route into a session: the line, the distance, the climb
/// and the per-kilometre splits. All of this already sat in `workout_route`
/// and `getWorkoutRoute`; none of it had ever reached the summary screen.
ActivityResult _withRoute(ActivityResult r, WorkoutRoute route) {
  final pts = route.points;
  final climb = routeClimb(pts);
  final speeds = [for (final p in pts) p.speed];
  final haveSpeed = speeds.every((s) => s != null && s >= 0);
  return r.copyWith(
    route: _normalise(pts),
    geo: [for (final p in pts) (p.lat, p.lng)],
    routePace: haveSpeed ? _spread([for (final s in speeds) s!]) : null,
    routeEffort: routeEffortAlong(pts, route.hr),
    distanceKm: route.distanceMeters / 1000,
    elevationM: climb?.alt ?? const [],
    gainM: climb?.up,
    lossM: climb?.down,
    splits: [
      for (final s in route.splitsKm)
        KmSplit(s.meters / 1000, s.durationSec, avgHr: s.avgHr?.round()),
    ],
    splitsMi: [
      for (final s in route.splitsMi)
        KmSplit(s.meters / kMetersPerMile, s.durationSec,
            avgHr: s.avgHr?.round()),
    ],
  );
}

/// How far the altitude must move from the last counted height before it is
/// climb or descent.
// ponytail: a judgement, not measured. Tune on real routes: lower counts
// drift as climb, higher loses small rollers.
const double _kClimbStepM = 3;

/// The route's altitudes with the metres climbed and descended, or null with
/// fewer than two. A fix that carried no altitude is skipped: one of them must
/// not hide the climb of the whole route.
@visibleForTesting
({List<double> alt, double up, double down})? routeClimb(
    List<RoutePoint> pts) {
  final alt = [for (final p in pts) ?p.alt];
  if (alt.length < 2) return null;
  var up = 0.0, down = 0.0;
  // Measured from the last counted height, not the last fix: fixes land a few
  // metres apart, so a steady hill rises well under a metre between two.
  var ref = alt.first;
  for (final a in alt.skip(1)) {
    final d = a - ref;
    if (d.abs() < _kClimbStepM) continue;
    if (d > 0) {
      up += d;
    } else {
      down -= d;
    }
    ref = a;
  }
  return (alt: alt, up: up, down: down);
}

/// Latitude/longitude → the 0…1 box `RouteMap` draws in, origin top-left.
/// One shared span for both axes so the shape is the shape you ran, and a
/// cosine on longitude because a degree of it is not a degree of latitude.
List<Offset> _normalise(List<RoutePoint> pts) {
  if (pts.length < 2) return const [];
  var loLat = pts.first.lat, hiLat = loLat;
  var loLng = pts.first.lng, hiLng = loLng;
  for (final p in pts) {
    loLat = math.min(loLat, p.lat);
    hiLat = math.max(hiLat, p.lat);
    loLng = math.min(loLng, p.lng);
    hiLng = math.max(hiLng, p.lng);
  }
  final k = math.cos((loLat + hiLat) / 2 * math.pi / 180).abs().clamp(.01, 1.0);
  final w = (hiLng - loLng) * k, h = hiLat - loLat;
  final span = math.max(w, h);
  if (span <= 0) return const [];
  final dx = (1 - w / span) / 2, dy = (1 - h / span) / 2;
  return [
    for (final p in pts)
      Offset(dx + (p.lng - loLng) * k / span, dy + (hiLat - p.lat) / span),
  ];
}

/// Heart rate at each route point, 0…1 across the range of the heart-rate
/// samples [hr] holds, or null when under half the points have a reading within
/// 30 s, when the route STARTS without one (a dense list cannot hold a leading
/// gap, and a later reading is not the answer for an earlier point), or when
/// the strap goes quiet for more than two minutes mid-route (the line would
/// show a stale reading as if it were live). Each point
/// takes the sample nearest its OWN time, whatever order the fixes arrived in.
/// A gap after a valid reading carries that reading forward.
List<double>? routeEffortAlong(List<RoutePoint> pts, List<HrSample> hr) {
  final live = [for (final h in hr) if (h.hr > 0) h]
    ..sort((a, b) => a.tsMs.compareTo(b.tsMs));
  if (pts.length < 2 || live.isEmpty) return null;
  final vals = <double?>[];
  final stamps = <int?>[]; // the matched sample's OWN time, for the carry limit
  var seen = 0;
  for (final p in pts) {
    // First sample at or after this point's time, then the nearer neighbour.
    var lo = 0, hi = live.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (live[mid].tsMs < p.tsMs) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    HrSample? best;
    for (final i in [lo - 1, lo]) {
      if (i < 0 || i >= live.length) continue;
      if (best == null ||
          (live[i].tsMs - p.tsMs).abs() < (best.tsMs - p.tsMs).abs()) {
        best = live[i];
      }
    }
    final ok = best != null && (best.tsMs - p.tsMs).abs() <= 30000;
    if (ok) seen++;
    vals.add(ok ? best.hr.toDouble() : null);
    stamps.add(ok ? best.tsMs : null);
  }
  if (seen * 2 < pts.length || vals.first == null) return null;
  var last = vals.first!, lastAt = stamps.first!;
  final filled = <double>[];
  for (var i = 0; i < vals.length; i++) {
    final v = vals[i];
    if (v != null) {
      last = v;
      lastAt = stamps[i]!;
    } else if ((pts[i].tsMs - lastAt).abs() > 120000) {
      return null;
    }
    filled.add(last);
  }
  var lo = live.first.hr, hi = live.first.hr;
  for (final h in live) {
    if (h.hr < lo) lo = h.hr;
    if (h.hr > hi) hi = h.hr;
  }
  if (hi == lo) return [for (var i = 0; i < filled.length; i++) .5];
  return [for (final v in filled) (v - lo) / (hi - lo)];
}

/// Spread a series across 0…1 for a colour ramp. A flat series lands in the
/// middle rather than at an extreme it never reached.
List<double> _spread(List<double> v) {
  final lo = v.reduce(math.min), hi = v.reduce(math.max);
  if (hi - lo < 1e-9) return [for (var i = 0; i < v.length; i++) .5];
  return [for (final x in v) (x - lo) / (hi - lo)];
}

/// The stored `[{t, v}]` heart-rate curve as one slot per MINUTE of the
/// session, `null` where nothing was recorded.
///
/// The store emits a point only for minutes that had samples, so dropping `t`
/// and keeping the values closed every dropout up: a band that lost the link
/// for ten minutes drew a trace that ran straight across them, under an axis
/// labelled `Start … 47:20`. The x position of a sample is its index, so the
/// index has to be the minute.
/// [session] pads the TAIL out to the session's own length, for the same
/// reason [_curveOverSession] does on the live path: the store's last point is
/// the last minute that had samples, so a band that dropped at minute 30 of a
/// 45-minute session ends the line there and the chart stretches it across an
/// axis that says 45:00.
List<double?> _denseMinutes(Object? hr, [Duration? session]) {
  final pts = <(int, double)>[
    for (final e in (hr as List? ?? const []))
      if (e is Map && e['t'] is num && e['v'] is num)
        ((e['t'] as num).toInt(), (e['v'] as num).toDouble()),
  ];
  if (pts.isEmpty) return const [];
  final t0 = pts.first.$1;
  final n = (pts.last.$1 - t0) ~/ 60 + 1;
  // A session longer than a day, or timestamps that are not what we think they
  // are: fall back to the values rather than allocating a nonsense array.
  if (n < 1 || n > 24 * 60) return [for (final p in pts) p.$2];
  final want = session == null ? n : session.inMinutes + 1;
  final out = List<double?>.filled(
      want > n && want <= 24 * 60 ? want : n, null);
  for (final p in pts) {
    final i = (p.$1 - t0) ~/ 60;
    if (i >= 0 && i < n) out[i] = p.$2;
  }
  return out;
}

/// Zone 5 of a persisted `zone_bands` list — the row carrying the set's own
/// `source` stamp and, as its `hi`, the ceiling the whole set is a percentage
/// of. Null for a session that banked no split, and then the footnote says the
/// estimate: the one claim that stands with no ceiling to name.
Map<String, dynamic>? _topBand(Object? bands) {
  if (bands is! List || bands.length != 5) return null;
  final top = bands.last;
  return top is Map ? top.cast<String, dynamic>() : null;
}

/// The five `lo` edges off `zone_bands`, or null unless all five are numbers.
List<num>? _lowerEdges(Object? bands) {
  if (bands is! List || bands.length != 5) return null;
  final out = [
    for (final b in bands)
      if (b is Map && b['lo'] is num) b['lo'] as num,
  ];
  return out.length == 5 ? out : null;
}

/// `zone_min` comes back from the repo as raw decoded JSON — guard the type
/// once here so a non-`List` value (or a non-numeric entry) never throws in
/// either read path.
List<double> _decodeZoneMinutes(Object? raw) => [
      for (final z in (raw is List ? raw : const []))
        if (z is num) z.toDouble(),
    ];

/// One past session, opened from history — built from what the stores hold
/// rather than from the six columns the list row carries.
Future<ActivityResult> _detailOf(AppState app, _PastWorkout w) async {
  var out = w.toResult();
  final repo = app.repo;
  if (repo == null) return out;
  try {
    final b = await repo.getWorkout(w.id);
    final band = _topBand(b['zone_bands']);
    // The bundle's own split — and whether it is the one that ends up on
    // screen. A short or absent `zone_min` falls back to the list row's split
    // rather than blanking the bars, but that is a different read from a
    // different moment, so it is one more case where the bands beside it
    // describe a different set.
    final decoded = _decodeZoneMinutes(b['zone_min']);
    final usedBundleSplit = decoded.length == 5;
    // …and whether that split was binned by the pass that produced the bands.
    final rebinned = usedBundleSplit && b['zone_min_rebinned'] != false;
    out = out.copyWith(
      hr: _denseMinutes(b['hr'], w.duration),
      // The session's own mean, computed over its heart-rate stream.
      avgHr: (b['avg_hr'] as num?)?.round(),
      maxHr: (b['max_hr'] as num?)?.round(),
      // How much of the window the trace behind those numbers actually covers.
      // Sessions past `rawRetentionDays` are served from the frozen trace, and
      // one frozen mid-dropout has to read as partial rather than draw a
      // confident line across the gap.
      traceCoveragePct: (b['trace_coverage_pct'] as num?)?.toInt(),
      // The VO2max estimate from the same read: opening a session can score
      // it for the first time (a fast run rated on joined kms), and the list
      // row loaded before that still has none.
      vo2max: b['vo2max_estimate'] is num
          ? (b['vo2max_estimate'] as num).toDouble()
          : null,
      // TS-04 — the anchors the bands on this card were binned against, read
      // off the bands themselves. `_zoneBands` stamps every row with the set's
      // `source`, and zone 5's `hi` IS the ceiling (both `zonesFromMaxHr` and
      // `reserveZones` put 100 % of the anchor there), so the footnote needs no
      // second read and cannot describe a different set from the bars.
      //
      // …EXCEPT WHEN IT WOULD. The bands are recomputed from the current
      // anchors on every open, while the minutes below can be a KEPT LIVE
      // split: a session the band only partly handed over keeps whichever side
      // saw more minutes, and that side was binned against whatever ceiling was
      // current when it was written. `zone_min_rebinned` is false exactly
      // there, and then this card has no ceiling it can name for these bars —
      // so it names none, and the footnote falls back to the estimate, the one
      // claim that stands without one. Understating the bars to match the
      // bands instead would put them at odds with the strain, calories and
      // duration beside them, which are the kept values too.
      // `band?['source'] as String?` / `as num?` would THROW on a
      // wrong-typed (not just missing) field, and the catch below is
      // best-effort for the WHOLE enrichment — one bad band field must not
      // also blank the hr/avgHr/zoneMinutes reads beside it. `is`-checks
      // degrade to null instead of throwing.
      zoneSource:
          rebinned && band?['source'] is String ? band!['source'] as String : null,
      zoneMaxHr: rebinned && band?['hi'] is num ? band!['hi'] as num : null,
      // The edges the bands were cut at, under the same rebinned rule.
      zoneLowerBpm: rebinned ? _lowerEdges(b['zone_bands']) : null,
      // …and the MINUTES from the same read, not from the list row. Opening a
      // session rescores it (`_rescoreSessionFromSubstrate`), so the row loaded
      // with the month list can be a split binned before that correction — and
      // pairing those bars with the provenance of the bands just recomputed
      // beside them is the exact mismatch this card is being fixed for.
      //
      // The list row is still the fallback for a split this read could not
      // produce: five zones or nothing, because a partial vector would draw
      // bars for the zones it has and silently drop the rest. When it fires,
      // `rebinned` is false above and no ceiling is named — which is what the
      // objection to falling back here was actually about.
      zoneMinutes: usedBundleSplit ? decoded : out.zoneMinutes,
    );
  } catch (_) {
    // Enrichment is best-effort; the scalars on the row still render.
  }
  // TS-09 — the session's own rating. `getWorkout` is the derived bundle and
  // does not carry the column, so this is one primary-key read of the row.
  try {
    final row = await LocalDb.session(w.id);
    final rpe = row?['rpe'] as num?;
    if (rpe != null) out = out.copyWith(rpe: rpe.toDouble());
    // The pack weight is on the same row, for the same reason.
    out = out.copyWith(
        loadKg: (row?['load_kg'] as num?)?.toDouble(),
        bodyKg: (row?['body_kg'] as num?)?.toDouble());
    final enteredM = (row?['entered_distance_m'] as num?)?.toDouble();
    if (enteredM != null) out = out.copyWith(enteredKm: enteredM / 1000);
  } catch (_) {
    // An unrated session and an unreadable row both render as unrated.
  }
  try {
    final sets = await LocalDb.strengthSets(w.id);
    if (sets.isNotEmpty) out = out.copyWith(strength: _logFrom(sets));
  } catch (_) {
    /* no sets is a normal session */
  }
  try {
    final route = await repo.getWorkoutRoute(w.id);
    if (route != null && route.hasPath) out = _withRoute(out, route);
  } catch (_) {
    /* no route is a normal session */
  }
  return out;
}

String _parseNote(Object? val) {
  if (val == null) return '';
  if (val is String) return val;
  if (val is List<int>) {
    try {
      return utf8.decode(val, allowMalformed: true);
    } catch (_) {
      return '';
    }
  }
  return '$val';
}

/// `strength_set` rows → the log the summary renders. `load_kg` stays null
/// when it was null: a bodyweight set is not a zero-kilo set.
StrengthLog _logFrom(List<Map<String, Object?>> rows) => StrengthLog([
      for (final r in rows)
        LoggedSet(
          (r['exercise_key'] as String?) ?? '',
          (r['reps'] as num?)?.toInt() ?? 0,
          loadKg: (r['load_kg'] as num?)?.toDouble(),
          rpe: (r['rpe'] as num?)?.toInt(),
          restSec: (r['rest_sec'] as num?)?.toInt(),
          holdSec: (r['hold_sec'] as num?)?.toInt(),
          note: _parseNote(r['note']),
          at: DateTime.fromMillisecondsSinceEpoch(
              ((r['at_ts'] as num?)?.toInt() ?? 0) * 1000),
        ),
    ]);

// ── the data this screen reads ─────────────────────────────────────────────

class _Load {
  final double ctl;

  /// Nullable: the pipeline can produce fitness without fatigue and form, and
  /// zero is a real training state that must not stand in for "not computed".
  final double? atl, tsb;

  /// A wearable's estimated TRIMP is in its span: labelled, not dropped.
  final bool estimated;
  const _Load(this.ctl, this.atl, this.tsb, {this.estimated = false});
}

/// TS-12 — the two facts, carried only when they point the same way.
///
/// There is deliberately no combined number and no severity: the analytics
/// emits `both_point_same_way` and the screen either says both sentences or
/// says nothing. A quiet week is the normal state.
class Overreach {
  /// Acute (7-day EWMA) over chronic (42-day EWMA) training load. The IDEAS
  /// wording said "your last 28" — `ctlAtlTsb`'s chronic constant is 42 days,
  /// so the copy says six weeks.
  final double ratio;
  final int nightsElevated, nightsConsidered;
  const Overreach(this.ratio, this.nightsElevated, this.nightsConsidered);
}

/// TS-11 — one session type's typical next-morning move on one daily metric.
///
/// `n` is not optional decoration: it is the difference between a description
/// of fourteen mornings and a claim about football. The analytics already
/// refuses under ten mornings, drops multi-session days and drops thin nights,
/// so every row that arrives here has survived those; the screen's job is to
/// print the count beside the number and never turn it into a verb.
class MorningEffect {
  final String type, metric;
  final int n;
  final double delta;
  final bool exceedsMdc;
  const MorningEffect(
      this.type, this.metric, this.n, this.delta, this.exceedsMdc);
}

/// TS-12 — read ONLY the conjunction the analytics already decided.
///
/// The thresholds (1.5× load, 4 of 5 elevated nights, and the MDC gate under
/// "elevated") live beside the maths in `overreachingConjunction`. A screen
/// that re-derived the verdict from `load_ratio` would be a second copy of them
/// that drifts the first time either moves — so the only question asked here is
/// `both_point_same_way`, and false means render nothing.
@visibleForTesting
Overreach? overreachFrom(Map<String, dynamic> insights) {
  final ov = insights['overreaching'];
  if (ov is! Map) return null;
  final v = ov['value'];
  if (v is! Map) return null; // absent metric — no load history, or quiet
  if (v['both_point_same_way'] != true || v['load_ratio'] is! num) return null;
  return Overreach(
    (v['load_ratio'] as num).toDouble(),
    (v['nights_elevated'] as num?)?.toInt() ?? 0,
    (v['nights_considered'] as num?)?.toInt() ?? 0,
  );
}

/// TS-11 — `session_cost.<metric>` is a Metric whose value is a list of
/// per-type rows. Absent (the state for months, and after every refusal) leaves
/// the list empty and the section unrendered.
@visibleForTesting
List<MorningEffect> morningEffectsFrom(Map<String, dynamic> insights) {
  final out = <MorningEffect>[];
  final cost = insights['session_cost'];
  if (cost is! Map) return out;
  for (final metric in const ['rhr', 'rmssd']) {
    final m = cost[metric];
    final rows = m is Map ? m['value'] : null;
    if (rows is! List) continue;
    for (final r in rows) {
      if (r is! Map) continue;
      final t = r['session_type']?.toString();
      final n = (r['n'] as num?)?.toInt();
      final d = (r['median_delta'] as num?)?.toDouble();
      // No n, no row. A claim without its sample size is the one shape this
      // item exists to prevent, so an unparseable count drops the row rather
      // than printing the median on its own.
      if (t == null || t.isEmpty || n == null || d == null) continue;
      out.add(MorningEffect(t, metric, n, d, r['exceeds_mdc'] == true));
    }
  }
  // Biggest sample first: the best-evidenced description of this user's own
  // history leads. It is a sample size, not a ranking of severity.
  out.sort((a, b) => b.n.compareTo(a.n));
  return out;
}

class _PastWorkout {
  final String id;
  final Activity activity;
  final DateTime start;
  final Duration duration;

  /// `sessions.end_ts` for a session of ours. [duration] is active time, so
  /// `start + duration` falls short of this by every pause.
  final DateTime? end;
  final double? strain;
  final int? calories, avgHr, maxHr;

  /// `sessions.hrr_bpm` — the bpm drop in the 60 s after the session. Carried
  /// from the list row because that is where the repository already serves it.
  final int? hrr60;

  /// `sessions.vo2max_estimate` — submax estimate from one completed km route
  /// split or a few consecutive steady ones. Carried for the same reason
  /// [hrr60] is: opening the detail screen converts this row straight to an
  /// `ActivityResult` (then `_detailOf` takes a newer estimate from the
  /// session read).
  final double? vo2max;

  /// `sessions.steps` — banked at finish from the live 100 Hz pedometer and
  /// never recomputed. It is a COLUMN, so unlike the trace it does not depend
  /// on the 1 Hz substrate and does not go blank when that is pruned; a session
  /// that never measured one reads NULL forever, which is the truth for it.
  final int? steps;
  final List<double> zoneMinutes;

  /// The user's "keep this one off the shared surfaces" flag, read back from
  /// `sessions.private`.
  final bool private;

  /// The app or watch that recorded this, when it was not us — "Apple Watch",
  /// "Strava". Null for a session this band measured, and that null is the ONE
  /// test everything below reads: what a row may be counted in, whether it
  /// opens, and what is printed under its name all come off this field.
  final String? importedFrom;

  /// Metres, from the recording app. Only imported rows carry it — a band
  /// session's distance is read on open with its route.
  final double? distanceM;

  const _PastWorkout(this.id, this.activity, this.start, this.duration,
      {this.end,
      this.strain,
      this.calories,
      this.avgHr,
      this.maxHr,
      this.hrr60,
      this.vo2max,
      this.steps,
      this.zoneMinutes = const [],
      this.private = false,
      this.importedFrom,
      this.distanceM});

  String when(AppLocalizations? loc) {
    final days = calendarDaysBetween(start, DateTime.now());
    final names = [
      loc?.workoutWeekdayAbbrMon ?? 'Mon',
      loc?.workoutWeekdayAbbrTue ?? 'Tue',
      loc?.workoutWeekdayAbbrWed ?? 'Wed',
      loc?.workoutWeekdayAbbrThu ?? 'Thu',
      loc?.workoutWeekdayAbbrFri ?? 'Fri',
      loc?.workoutWeekdayAbbrSat ?? 'Sat',
      loc?.workoutWeekdayAbbrSun ?? 'Sun',
    ];
    final t = formatClockOf(start);
    if (days == 0) return loc?.workoutWhenToday(t) ?? 'Today, $t';
    if (days == 1) return loc?.workoutWhenYesterday(t) ?? 'Yesterday, $t';
    if (days < 7) return '${names[start.weekday - 1]}, $t';
    return '${DateFormat.Md(loc?.localeName).format(start)}, $t';
  }

  ActivityResult toResult() => ActivityResult(
        activity,
        start: start,
        duration: duration,
        private: private,
        // TS-09 — the id travels so the summary can write a rating against
        // it; the rating itself is read on open by `_detailOf`, not carried on
        // this row (the list does not show it).
        sessionId: id,
        strain: strain,
        calories: calories,
        avgHr: avgHr,
        maxHr: maxHr,
        hrr60: hrr60,
        vo2max: vo2max,
        steps: steps,
        zoneMinutes: zoneMinutes,
      );
}

class _WorkoutData {
  final double? weightKg;
  final _Load? load;
  final String? loadNote;

  /// Why the cross-day rollup was withheld, if it was.
  final Map<String, dynamic>? stale;

  /// Daily TRIMP, one slot per calendar day for the seven ending [trimpEnd].
  /// Null is a day that derived nothing — a hole the painter draws as a hole,
  /// rather than a value that silently shifts the whole week along.
  final List<double?> trimp7;

  /// The day slot 6 belongs to. Carried so the x labels are read off the same
  /// anchor the buckets were built with, not off a second `DateTime.now()`.
  final DateTime? trimpEnd;

  /// Kilos moved per day over the SAME seven slots as [trimp7]. Null is a day
  /// with nothing logged; a bodyweight-only day is also null, because a set
  /// with no `load_kg` has a volume nobody measured — not a volume of zero.
  final List<double?> tonnage7;

  /// Vitals only: waking minutes in zones 1–5 per day over the SAME seven
  /// slots as [trimp7]; null is a day with no zone block. Empty when the
  /// setting is off, because nothing else reads it.
  final List<List<int>?> zones7;

  /// Vitals only: false when no zone boundaries exist (no age, no measured
  /// maximum, no thresholds of the user's own), so wearing the band alone
  /// cannot fill [zones7]. Null when unknown or the setting is off.
  final bool? zonesConfigured;

  /// Whether the zone reads ran for this snapshot (Vitals only was on when it
  /// loaded). False is "not asked yet", never "asked and failed".
  final bool zonesRead;

  /// Vitals only: which of the seven day reads behind [zones7] threw, oldest
  /// first. Those days are null in [zones7] too, but a failed read is not a
  /// day without minutes: an all-empty week must not read as "wear the band",
  /// and a week with some days read must not pass the rest off as empty.
  final List<bool> zoneFailed7;

  bool get zoneReadFailed => zoneFailed7.contains(true);

  /// Whether any set in that week was logged without a load, which makes every
  /// bar above a floor rather than a total.
  final bool tonnagePartial;
  final List<_PastWorkout> workouts;

  /// History's list: [workouts], or the year read when 12 months is chosen.
  final List<_PastWorkout> history;
  final Set<int> weekDays; // 0 = Monday
  final int weekCount;

  /// How many of [weekCount] came from the phone's health store. Carried so
  /// the gap between "This week" and "Weekly load" can be explained where the
  /// two sit side by side, rather than left to look like a bug.
  final int weekImported;
  final double? weekLoad;
  final int? workoutsTracked;

  /// The activities this user does most, most-used first — the picker's quick
  /// row, counted over the last 90 days (see [_load]).
  final List<Activity> mostUsed;

  /// Previous and best set per exercise, from this user's own log.
  final Map<String, SetHistory> setHistory;

  /// Whether the strength progress screen has something to show, or might.
  final bool hasStrengthProgress;

  /// TS-12. Null whenever the two facts do NOT coincide — including every day
  /// the load history is too short to have an opinion. Silence is the output.
  final Overreach? overreach;

  /// TS-11. Empty until some session type has ten clean mornings behind it,
  /// which takes months, and that is the honest state until then.
  final List<MorningEffect> morningAfter;

  /// The detector's active bouts — every "did you work out?" that has neither
  /// been logged nor dismissed. Empty when auto-detection is switched off.
  ///
  /// These rows have been written on every derive since the detector shipped
  /// and read by nothing, so a detected effort was invisible unless a
  /// notification happened to catch you — and until the emit moved off the
  /// dropped `recovery` channel, no notification ever did.
  final List<Suggestion> suggestions;

  const _WorkoutData({
    this.weightKg,
    this.load,
    this.loadNote,
    this.stale,
    this.trimp7 = const [],
    this.trimpEnd,
    this.tonnage7 = const [],
    this.zones7 = const [],
    this.zonesConfigured,
    this.zonesRead = false,
    this.zoneFailed7 = const [],
    this.tonnagePartial = false,
    this.workouts = const [],
    this.history = const [],
    this.weekDays = const {},
    this.weekCount = 0,
    this.weekImported = 0,
    this.weekLoad,
    this.workoutsTracked,
    this.mostUsed = const [],
    this.setHistory = const {},
    this.hasStrengthProgress = false,
    this.overreach,
    this.morningAfter = const [],
    this.suggestions = const [],
  });

  const _WorkoutData.empty() : this();
}

/// One pass over the repo. Every call is defensive: this screen must render on
/// a device that has never synced, and a throw in any one of them must not
/// take the whole tab down.
Future<_WorkoutData> _loadWorkoutData(AppState app,
    {String range = 'month'}) async {
    final repo = app.repo;
    if (repo == null) return const _WorkoutData.empty();

    double? weight;
    try {
      weight = (await repo.getProfile())['weight_kg'] as double?;
    } catch (_) {
      weight = null;
    }

    // ONE crossday read for the three blocks that come out of it: `load`
    // (CTL/ATL/TSB), `overreaching` (TS-12) and `session_cost` (TS-11). The
    // repo already gates it for staleness and returns `{stale: …}` instead of
    // the artifact, in which case every key below is simply absent.
    Map<String, dynamic> insights = const {};
    try {
      insights = await repo.getInsights();
    } catch (_) {
      insights = const {};
    }

    _Load? load;
    String? note;
    final raw = insights['load'];
    if (raw is Map) {
      note = needMessageFromNote(raw['note'] as String?, unit: 'days');
      final v = raw['value'];
      if (v is Map && v['ctl'] is num) {
        load = _Load(
          (v['ctl'] as num).toDouble(),
          (v['atl'] as num?)?.toDouble(),
          (v['tsb'] as num?)?.toDouble(),
          estimated: raw['estimated'] == true,
        );
      }
    }

    final overreach = overreachFrom(insights);
    final morningAfter = morningEffectsFrom(insights);

    // One slot per calendar day for the last seven, ending today. A day that
    // derived nothing is a hole, not a shifted neighbour: taking the last
    // seven STORED points stamped `M T W T F S S` on whatever was there, and
    // `metric_series` only gains a row on a day that derives — so after a sync
    // gap the letters named days the data did not come from, and the bar drawn
    // as "today" could be a week old.
    final now = DateTime.now();
    final end = DateTime(now.year, now.month, now.day);
    var trimp = List<double?>.filled(7, null);
    try {
      trimp = lastSevenDays((await repo.getChart('trimp'))['points'], end);
    } catch (_) {
      trimp = List<double?>.filled(7, null);
    }

    // Vitals only: the zone split for the same seven calendar days, each read
    // for exactly its own day. A failed read draws as a hole, like a missing
    // day, but is marked so the card can say which days failed to load.
    var zones7 = const <List<int>?>[];
    var zoneFailed7 = const <bool>[];
    bool? zonesConfigured;
    var zonesRead = false;
    if (VitalsOnlyMode.instance.on) {
      zonesRead = true;
      try {
        zonesConfigured = await repo.zonesConfigured();
      } catch (_) {}
      final failed = List<bool>.filled(7, false);
      zones7 = await Future.wait([
        for (var back = 6; back >= 0; back--)
          repo
              .getDayZoneMinutes(dayLabelOf(
                  DateTime(end.year, end.month, end.day - back)))
              .then<List<int>?>((v) => v, onError: (_) {
            failed[6 - back] = true;
            return null;
          }),
      ]);
      zoneFailed7 = failed;
    }

    // Not caught: a failed read of the session history has to reach the
    // retry card, not draw as "No sessions recorded yet".
    final past = <_PastWorkout>[];
    {
      final rows = (await repo.getWorkouts(range: range))['workouts'];
      if (rows is List) {
        for (final r in rows) {
          if (r is! Map) continue;
          final ts = (r['start_ts'] as num?)?.toInt();
          if (ts == null) continue;
          // An unknown type keeps its own name: a scored import is saved
          // under the store's sport (`surfing`), which the catalogue may lack.
          final a = activityByName(r['type'] as String?) ??
              Activity(importedWorkoutTitle(r['type']), LucideIcons.activity,
                  C.purple, Track.duration, 5.0);
          final endTs = (r['end_ts'] as num?)?.toInt();
          past.add(_PastWorkout(
            (r['id'] as String?) ?? '',
            a,
            DateTime.fromMillisecondsSinceEpoch(ts * 1000),
            // duration_min is minutes; Motion.tick × 60 × n keeps the one
            // Duration literal in theme.dart.
            Motion.tick * 60 * ((r['duration_min'] as num?)?.toInt() ?? 0),
            end: endTs == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(endTs * 1000),
            strain: (r['strain'] as num?)?.toDouble(),
            calories: (r['calories'] as num?)?.round(),
            // The session's mean over its own HR stream, computed by the repo
            // — not the last sample anybody happened to see.
            avgHr: (r['avg_hr'] as num?)?.round(),
            maxHr: (r['max_hr'] as num?)?.toInt(),
            hrr60: (r['hrr60'] as num?)?.round(),
            vo2max: (r['vo2max_estimate'] as num?)?.toDouble(),
            steps: (r['steps'] as num?)?.toInt(),
            distanceM: (r['imported_distance_m'] as num?)?.toDouble(),
            zoneMinutes: _decodeZoneMinutes(r['zone_min']),
            private: r['private'] == true,
          ));
        }
      }
    }
    // Imports the month read's row limit would not reach. The year read
    // keeps them for History's list but not for the month-read summaries below.
    final pastMonthLimit = Set<_PastWorkout>.identity();
    // Workouts another app recorded, on the SAME window the band's own list
    // uses. The store is read 90 days back (30 on Android) because that is the
    // most history worth carrying, but showing three months of imports beside
    // one month of sessions would read as a band that stopped measuring.
    try {
      // 12 months: the same bound as the repo's 'year' read, and a limit a
      // year of imports cannot reach.
      final year = range == 'year';
      const monthLimit = 200;
      final since = year
          ? historyPeriodStart(HistoryPeriod.months12, now)
          : end.subtract(Motion.tick * 86400 * 31);
      final imported = await LocalDb.importedWorkouts(
          limit: year ? 5000 : monthLimit,
          sinceTs: year ? since.millisecondsSinceEpoch ~/ 1000 : null);
      for (final (i, r) in imported.indexed) {
        final ts = (r['start_ts'] as num?)?.toInt();
        final endTs = (r['end_ts'] as num?)?.toInt();
        final src = (r['source'] as String?)?.trim();
        // `source` is NOT NULL in the table for exactly this reason: a workout
        // shown without the app that recorded it is a workout this app is
        // implicitly claiming. No source, no row.
        if (ts == null || endTs == null || endTs <= ts) continue;
        if (src == null || src.isEmpty) continue;
        final at = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
        if (at.isBefore(since)) continue;
        final title = importedWorkoutTitle(r['kind']);
        past.add(_PastWorkout(
          (r['uuid'] as String?) ?? '',
          // A type the catalogue knows gets its translated name. Any other is
          // named after the store's type, not "Workout": scoring this row
          // saves `activity.typeKey`, and a generic fallback would replace
          // the import's sport with `workout`.
          activityByName(title) ??
              Activity(title, LucideIcons.activity, C.purple, Track.duration,
                  5.0),
          at,
          Motion.tick * (endTs - ts),
          // No strain, ever. It is not omitted pending a better idea — there
          // is no heart-rate series behind this row to score one from, so
          // every load surface reads null and leaves it out on its own.
          calories: (r['energy_kcal'] as num?)?.round(),
          steps: (r['steps'] as num?)?.toInt(),
          importedFrom: src,
          distanceM: (r['distance_m'] as num?)?.toDouble(),
        ));
        if (i >= monthLimit) pastMonthLimit.add(past.last);
      }
    } catch (_) {
      // Nothing imported is the normal state, and an unreadable table must not
      // take the band's own history down with it.
    }

    past.sort((a, b) => b.start.compareTo(a.start));

    // Everything but History's list (tiles, week strip, weekly load, tonnage,
    // the Tracked fallback) sees only what the month read would return, on
    // the month read's own bounds: the repo's now − 31 days for sessions, the
    // import cutoff and row limit above for imports. The 12-month list must
    // not move them.
    final month = range == 'year'
        ? [
            for (final w in past)
              if (!pastMonthLimit.contains(w) &&
                  !w.start.isBefore(w.importedFrom == null
                      ? now.subtract(Motion.tick * 86400 * 31)
                      : end.subtract(Motion.tick * 86400 * 31)))
                w,
          ]
        : past;

    // TS-08 — mechanical load, on the same seven slots the TRIMP chart uses.
    // One indexed read per session in the window, in parallel, and only for the
    // window: `strength_set` has no per-week aggregate and this is a handful of
    // rows either way.
    // ponytail: N queries per screen load. If a lifter with a session every day
    // ever feels it, the fix is a SUM(reps*load_kg) GROUP BY in LocalDb, not a
    // cache here.
    final tonnage7 = List<double?>.filled(7, null);
    var tonnagePartial = false;
    final tonnageJobs = <Future<void>>[];
    for (final w in month) {
      final slot = _daySlot(w.start, end);
      if (slot == null || w.id.isEmpty || w.importedFrom != null) continue;
      tonnageJobs.add(LocalDb.strengthSets(w.id).then((rows) {
        if (rows.isEmpty) return;
        final log = _logFrom(rows);
        if (log.hasUnloadedSets) tonnagePartial = true;
        final v = log.volumeKg;
        if (v == null) return; // bodyweight-only session: no kilos to add
        tonnage7[slot] = (tonnage7[slot] ?? 0) + v;
      }));
    }
    try {
      await Future.wait(tonnageJobs);
    } catch (_) {
      // Nobody lifting is the normal case; a partial sum is still honest.
    }

    final weekStart = DateTime(end.year, end.month, end.day - (end.weekday - 1));
    final thisWeek = [for (final w in month) if (!w.start.isBefore(weekStart)) w];

    int? tracked;
    try {
      tracked = ((await repo.getRecords())['workouts_tracked'] as num?)
          ?.toInt();
    } catch (_) {
      tracked = null;
    }

    // Imported sessions fall out here on their own: they carry no strain,
    // because there is no heart-rate series behind them to score one from.
    // Nothing filters them — there is nothing to add.
    final weekLoad = thisWeek
        .where((w) => w.strain != null)
        .fold<double?>(null, (a, w) => (a ?? 0) + w.strain!);

    // The picker's quick row: the MOST-USED activities, not the most recent
    // ones — hunting for an unusual activity is what the search and the
    // collapsed groups are for. Counted over the last 90 days so a seasonal
    // sport does not stay pinned at the top forever; newest use breaks ties.
    //
    // Band sessions only (`sessions` table), same reason the tiles used to
    // skip imports: these tiles START a session, and most imported types land
    // on the generic fallback activity — a row of "Workout" tiles that begin a
    // five-MET nothing is worse than the six real ones.
    final mostUsed = <Activity>[];
    try {
      final since90 = now.millisecondsSinceEpoch ~/ 1000 - 90 * 86400;
      // Fetch far more than the six the row shows: unknown stored types are
      // dropped below, and a small SQL-side LIMIT could hand back only those
      // and leave the picker on quickStart despite usable history.
      for (final r in await LocalDb.mostUsedActivityTypes(
          sinceTs: since90, limit: 200)) {
        final a = activityByName(r['type'] as String?);
        if (a == null) continue;
        mostUsed.add(a);
        if (mostUsed.length == 6) break;
      }
    } catch (e, st) {
      // An unreadable table must not take the screen down — record it, then
      // fall back to quickStart under its own heading.
      TelemetryService.instance
          .recordNonFatal(e, st, reason: 'most_used_activities_failed');
    }

    // The live screen has to have previous/best in hand before the first set;
    // "First time on this lift" was showing forever because nothing loaded
    // them.
    final history = await loadSetHistory();
    // The progress screen's own rows, not [history], which also holds the open
    // session. A failed read keeps the door: the screen behind it can retry.
    var hasStrengthProgress = true;
    try {
      hasStrengthProgress =
          (await LocalDb.strengthProgressRows(limit: 1)).isNotEmpty;
    } catch (_) {}

    return _WorkoutData(
      weightKg: weight,
      load: load,
      loadNote: note,
      stale: staleReasonOf(insights),
      trimp7: trimp,
      trimpEnd: end,
      tonnage7: tonnage7,
      zones7: zones7,
      zonesConfigured: zonesConfigured,
      zonesRead: zonesRead,
      zoneFailed7: zoneFailed7,
      tonnagePartial: tonnagePartial,
      workouts: month,
      history: past,
      // Imported days light a dot too. This strip says "you trained", not
      // "this band measured you", and a Sunday run left dark because the watch
      // recorded it instead of the band is wrong in a way the user can see.
      weekDays: {for (final w in thisWeek) w.start.weekday - 1},
      weekCount: thisWeek.length,
      weekImported: thisWeek.where((w) => w.importedFrom != null).length,
      weekLoad: weekLoad,
      workoutsTracked: tracked,
      mostUsed: mostUsed,
      setHistory: history,
      hasStrengthProgress: hasStrengthProgress,
      overreach: overreach,
      morningAfter: morningAfter,
      suggestions: await activeSuggestions(repo),
    );
}

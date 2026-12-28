import '../../l10n/display_text.dart';
// Wellness — softer than Health, same system.
//
// Health tells you what your body did. Wellness is where you tell it back.
// It is no longer a tab: Health pushes it (Mind, Habits, Medication, Cycle),
// and the Sleep tab shows its sleep plan on its own ([sleepPlanOnly]). The
// sub-tab indices stay logical (Mind 0, sleep plan 1, Habits 2, Medication 3,
// Cycle 4) so a deep link to [medsTab] means the same thing it always did.
//
// Three rules this screen exists to hold:
//   · Habits are a CONSISTENCY, never a streak. "5 of 7 days" cannot reset to
//     zero, so a missed day costs a day rather than costing everything.
//   · Adherence is a COUNT with its window stated, and a dose still ahead of
//     you today is in no denominator.
//   · There is no drug-interaction checking. The screen does not carry a card
//     saying so either — a disclaimer for a feature that was never offered is
//     still an advert for it.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../compute/quit_compare.dart' show quitDayNumber;
import '../../data/db.dart';
import 'package:intl/intl.dart';

import '../../data/day_label.dart';
import '../../data/habit_schedule.dart';
import '../../data/journal_fields.dart';
import '../../data/local_repository.dart';
import '../../data/med_store.dart';
import '../../l10n/decimal_text.dart' show displayFixed;
import '../../l10n/app_localizations.dart';
import '../../models/metric.dart' show whyFromNote;
import '../../notify/habit_reminders.dart';
import '../../state/app_state.dart';
import '../../state/vitals_only.dart';
import '../../state/prefs.dart';
import '../../stress/breath_phases.dart';
import '../ui2.dart';
import 'detail_load.dart';
import 'calm_breathing.dart';
import 'focus_timer.dart';
import 'driver_breakdown.dart';
import 'cycle_screen.dart';
import 'home_screen.dart'
    show
        envValue,
        hm,
        metricOf,
        staleInsightsCard,
        staleReasonOf,
        syncOf,
        weekdayShortName;
import '../profile/profile.dart' show OnOffSwitch, SetRow;
import 'journal_compose.dart';
import 'start_card.dart';
import 'metric_detail.dart' show detailScaffold;
import 'quit_tracker.dart';

class WellnessScreen extends StatefulWidget {
  /// Only the sleep plan (need, debt, bedtime, what charged and drained you),
  /// as a block inside the Sleep tab rather than a page.
  final bool sleepPlanOnly;

  /// The logical sub-tab to open on — [medsTab] from the dose reminder.
  final int? initialTab;

  const WellnessScreen({super.key, this.sleepPlanOnly = false, this.initialTab});

  /// A deep link asking for one of the sub-tabs — [medsTab] from the dose
  /// reminder. -1 for the ordinary case: open where the screen opens.
  ///
  /// NOT A CONSTRUCTOR ARGUMENT, and it cannot be one. This screen is built by
  /// the shell's IndexedStack, which keeps it alive; a tap that lands on a
  /// Wellness already on screen rebuilds nothing, so there is no constructor
  /// call to carry the index. A request the screen listens for reaches it in
  /// BOTH cases — the live state's listener when Wellness is already up, and
  /// the fresh state's `initState` when the shell re-keys to switch domain.
  ///
  /// The shell CLEARS it a frame later rather than the screen consuming it on
  /// read: on the re-key path the outgoing state's listener fires first, and a
  /// consume-on-read would eat the request before the incoming one existed.
  static final ValueNotifier<int> tabRequest = ValueNotifier<int>(-1);

  /// Cycle is LAST on purpose: it is the one tab that can be switched off
  /// (Profile → Preferences → Cycle tracking, off by default), and dropping a
  /// trailing tab leaves every other tab's index where it was.
  ///
  /// On the widget rather than the state so [medsTab] can be checked against
  /// it — a deep link that lands on the wrong tab because the list was
  /// reordered is not a failure anything else would catch.
  ///
  /// Fallback labels only — index bookkeeping uses `.length`, and the actual
  /// display labels are localized in `build`.
  static const tabs = ['Mind', 'Recovery', 'Habits', 'Medication', 'Cycle'];

  static const int habitsTab = 2;
  static const int medsTab = 3;

  @override
  State<WellnessScreen> createState() => _WellnessScreenState();
}

/// Habit days inside [since]..[until] (YYYY-MM-DD compares as text). The read
/// has no upper bound, so a tick stored on a day after the log day would
/// otherwise push the count past the window.
@visibleForTesting
Map<String, Map<String, JournalMetricValue>> habitWindow(
        Map<String, Map<String, JournalMetricValue>> h,
        String since,
        String until) =>
    {
      for (final e in h.entries)
        if (e.key.compareTo(since) >= 0 && e.key.compareTo(until) <= 0)
          e.key: e.value,
    };

typedef _WellnessData = ({
  String logDate,
  Map<String, dynamic> stress,
  Map<String, dynamic> heart,
  Map<String, dynamic> insights,
  List<DriverFacts> drivers,
  Map<String, JournalMetricValue> todayFields,
  List<JournalFieldSpec> fields,
  Map<String, Map<String, JournalMetricValue>> habitHistory,
  List<Map<String, dynamic>> breathing,
  List<MedDef> meds,
  List<MedSlot> slots,
  ({int taken, int of}) adherence,
});

class _WellnessScreenState extends State<WellnessScreen> with RevisionReload {
  int _tab = 0;
  static const _tabs = WellnessScreen.tabs;

  /// Habit consistency is read over a fortnight: long enough that one bad week
  /// does not read as collapse, short enough to still be about now.
  static const _habitDays = 14;

  /// Read on every use, never captured once: the shell keeps this tab alive in
  /// its IndexedStack, so a field initialiser would still be yesterday after
  /// midnight and habit ticks would land on yesterday's date.
  String get _date => todayLabel();

  /// Where habit ticks and journal fields land (rolls over later if set).
  String get _logDate => logDayLabel(null, Prefs.logDayRollover);
  late final _model = DetailLoad<_WellnessData>(
      widget.sleepPlanOnly ? 'sleep_plan' : 'wellness');

  /// One journal write at a time. `putJournalMetrics` deletes the day and
  /// re-inserts it, so two quick taps both read the same day and the second
  /// erased the first.
  bool _writingField = false;

  Map<String, int> _habitReminders = const {};

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab ?? 0;
    final t = WellnessScreen.tabRequest.value;
    if (t >= 0 && t < _tabs.length) _tab = t;
    WellnessScreen.tabRequest.addListener(_onTabRequest);
    VitalsOnlyMode.instance.addListener(_onNoScores);
    _load(LoadCause.initial);
  }

  /// Settings › Vitals only flipped: show or hide the score sections now.
  void _onNoScores() {
    if (mounted) setState(() {});
  }

  /// A dose reminder tapped while Wellness was already the open domain.
  void _onTabRequest() {
    final t = WellnessScreen.tabRequest.value;
    if (t < 0 || t >= _tabs.length || t == _tab || !mounted) return;
    setState(() => _tab = t);
  }

  @override
  void dispose() {
    _model.dispose();
    _boundary?.cancel();
    WellnessScreen.tabRequest.removeListener(_onTabRequest);
    VitalsOnlyMode.instance.removeListener(_onNoScores);
    super.dispose();
  }

  /// Readiness drivers, insights and journal metrics all move under this tab
  /// when a derive or an import runs — and it is one of the three the shell
  /// keeps alive forever, so it read them once and stopped.
  @override
  void reload() => _load();

  /// After a medication or journal write. The dose reminders, the strap buzz
  /// and the check-in are armed ahead of time and never look at the dose or
  /// the day when they fire — so a dose ticked at 07:56 still buzzed at 08:00
  /// until the next resume re-armed them.
  ///
  /// [shown]: the caller just published the saved value, so let it be drawn
  /// before the re-read, which would otherwise hold the value before it.
  Future<void> _wrote({bool remind = false, bool shown = false}) async {
    if (!mounted) return;
    final app = context.read<AppState>();
    // A time saved with "Remind me" on is the user asking to be reminded:
    // the master switch follows it, or the choice would do nothing.
    unawaited(remind
        ? app.enableMedicationReminders()
        : app.refreshAiReminders());
    if (shown) await WidgetsBinding.instance.endOfFrame;
    await _load();
  }

  Future<RefreshOutcome> _load(
      [LoadCause cause = LoadCause.background]) async {
    if (!mounted) return const RefreshSuperseded();
    final app = context.read<AppState>();
    final repo = app.repo;
    final now = DateTime.now();
    final date = todayLabel(now);
    final logDate = logDayLabel(now, Prefs.logDayRollover);
    final about = About.day(_model.key, date, [logDate]);
    return _model.refresh(about, cause, () async {
      final db = await LocalDb.instance;

      final meds = await MedDb.defs(db);
      final doses = await MedDb.dosesForDay(db, date);
      // The snapshot is dated by one instant: slots and adherence end on the
      // same day as the doses read above.
      var adherence = await MedDb.adherenceWindow(db, days: 7, now: now);
      final breathing = await app.breathingHistory(limit: 5);

      var stress = const <String, dynamic>{};
      var heartDay = const <String, dynamic>{};
      var insights = const <String, dynamic>{};
      var fields = <String, JournalMetricValue>{};
      var driverRows = const <DriverFacts>[];
      var specs = const <JournalFieldSpec>[];
      if (repo != null) {
        stress = await repo.getDayStress(date);
        // The baselines block: centre, spread, delta and MDC per input. Written
        // on every derive since long before anything read it.
        final heart = heartDay = await repo.getDayHeart(date);
        // Only the sleep plan draws these, and they read whole histories.
        if (widget.sleepPlanOnly) {
          insights = await repo.getInsights();
          // `readiness_glassbox.breakdown`, NOT `.drivers` — drivers is already
          // filtered to the inputs that cleared the smallest-worthwhile-change
          // gate, so an input that sat inside its usual spread was never in it and
          // the screen could not say "and this one did nothing". Same array
          // ReadinessDetail renders, so the two agree by construction.
          final gb = envValue(insights['readiness_glassbox']);
          final bd = gb?['breakdown'];
          final charts = <String, Object?>{};
          for (final k in driverChartKeys) {
            charts[k] = await repo.getChart(k);
          }
          driverRows = driverFacts(
            breakdown: [
              for (final r in (bd is List ? bd : const []))
                if (r is Map) r.cast<String, dynamic>(),
            ],
            baselines: heart['baselines'] is Map
                ? (heart['baselines'] as Map).cast<String, dynamic>()
                : null,
            charts: charts,
          );
        }
        fields = await repo.getJournalMetrics(logDate);
        specs = await repo.getJournalFields();
      }
      // Day arithmetic, not a subtracted duration: a DST day is 23 or 25 hours
      // long and `now - 13 days` lands on the wrong calendar date across one.
      // From the LOG day, so the window ends on the day the ticks land on.
      final since = dayLabelBefore(logDate, _habitDays - 1) ?? logDate;
      final history = await LocalDb.journalMetricsByDay(sinceDaysEpoch: since);

      final doneNow = DateTime.now();
      final medNow = todayLabel(doneNow) == date ? doneNow : now;
      if (medNow.hour != now.hour || medNow.minute != now.minute) {
        adherence = await MedDb.adherenceWindow(db, days: 7, now: medNow);
      }

      return (
        logDate: logDate,
        meds: meds,
        slots: slotsForDay(meds, date, doses, now: medNow),
        adherence: adherence,
        breathing: breathing,
        stress: stress,
        heart: heartDay,
        insights: insights,
        drivers: driverRows,
        todayFields: fields,
        fields: specs,
        habitHistory: habitWindow(history, since, logDate),
      );
    }, (_) {
      // Only the winning read refreshes reminders. Preferences need not
      // hold up the rest of the tab.
      unawaited(_loadHabitReminders());
      return about;
    });
  }

  // Outside the data-loading gate too: a running timer must stay reachable
  // (and stoppable) when an unrelated read fails.
  Widget _quitCard(BuildContext c, AppLocalizations? l) {
    final quit = readQuit();
    final day = quit == null ? null : quitDayNumber(quit.date, todayLabel());
    return ActionCard(
      l?.quitTitle ?? 'Quit tracker',
      day == null
          ? (l?.quitCardInvite ??
              'Count the days since you stopped smoking, vaping or drinking')
          : (l?.quitDay(day) ?? 'Day $day'),
      day == null
          ? (l?.focusTimerStart ?? 'Start')
          : (l?.wellnessOpen ?? 'Open'),
      LucideIcons.calendarDays,
      C.domMind,
      onTap: () async {
        await Navigator.of(c).push(
          MaterialPageRoute<void>(builder: (_) => const QuitTracker()),
        );
        if (mounted) setState(() {});
      },
    );
  }

  Widget _focusCard(BuildContext c, AppLocalizations? l) => ActionCard(
        l?.focusTimerTitle ?? 'Focus timer',
        l?.focusTimerMeta ??
            'You get a notification at about the end time. Your band buzzes only if the app is still running and the band is connected.',
        l?.focusTimerStart ?? 'Start',
        LucideIcons.timer,
        C.teal,
        onTap: () => Navigator.of(c).push(
          MaterialPageRoute<void>(builder: (_) => const FocusTimerScreen()),
        ),
      );

  Widget _loadFailed(AppLocalizations? l) => StatusCard(
        l?.wellnessLoadFailedTitle ?? 'This could not be read',
        l?.wellnessLoadFailedBody ??
            'Nothing was deleted.',
        fix: l?.homeTryAgain ?? 'Try again',
        icon: LucideIcons.databaseZap,
        onFix: () => _load(LoadCause.retry),
      );

  Timer? _boundary;
  int _boundaryFor = -1;

  /// Medication follows midnight even when habits roll over later.
  void _armBoundary(int rolloverMin) {
    _boundary?.cancel();
    final now = DateTime.now();
    var at = DateTime(now.year, now.month, now.day, 0, rolloverMin);
    if (!at.isAfter(now)) at = DateTime(now.year, now.month, now.day + 1, 0, rolloverMin);
    final midnight = DateTime(now.year, now.month, now.day + 1);
    if (midnight.isBefore(at)) at = midnight;
    _boundary = Timer(at.difference(now), () {
      if (!mounted) return;
      _boundaryFor = -1;
      _load(LoadCause.timer);
      setState(() {});
    });
  }

  @override
  Widget build(BuildContext c) {
    final rollover = c.select<AppState, int>((_) => Prefs.logDayRollover);
    if (rollover != _boundaryFor) {
      _boundaryFor = rollover;
      _armBoundary(rollover);
    }
    final active = _model.section(_model.key);
    if (active?.about != About.day(_model.key, _date, [_logDate])) {
      _load(LoadCause.dependencies);
    }
    return ShownScope(source: _model, builder: _build);
  }

  // The tab's cards with nothing logged. Today's fields and medicines keep
  // their definitions from the last value (structure the wearer set up, not
  // readings); every reading, log and adherence count is empty.
  _WellnessData _shape() => (
    logDate: todayLabel(),
    stress: const {},
    heart: const {},
    insights: const {},
    drivers: const [],
    todayFields: const {},
    fields: _model.last?.fields ?? const [],
    habitHistory: const {},
    breathing: const [],
    meds: _model.last?.meds ?? const [],
    slots: const [],
    adherence: (taken: 0, of: 0),
  );

  Widget _build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final data = Shown.data<_WellnessData>(c, _model.key);
    final failed = Shown.failed(c, _model.key);
    if (widget.sleepPlanOnly) {
      return failed ? _loadFailed(l) : detailRegion<_WellnessData>(c,
          _model.key, value: data, shape: _shape,
          body: (data) => _recovery(c, data));
    }
    // `select`, not `watch`: AppState ticks at ~1 Hz during a live session and
    // this screen only cares about the one bool.
    final showCycle =
        c.select<AppState, bool>((a) => a.cycleTrackingEnabled);
    final labels = [
      l?.wellnessTabMind ?? 'Mind',
      l?.wellnessTabRecovery ?? 'Sleep plan',
      l?.wellnessTabHabits ?? 'Habits',
      l?.wellnessTabMedication ?? 'Medication',
      l?.wellnessTabCycle ?? 'Cycle',
    ];
    // Logical indices on screen. The sleep plan (1) lives on the Sleep tab.
    final visible = [0, 2, 3, if (showCycle) 4];
    // Switching Cycle off while standing on it lands on Medication, not Mind.
    final tab = visible.contains(_tab) ? _tab : (_tab == 4 ? 3 : 0);
    final p = P.of(c);
    // Same rule as Workout: the LIST drops its side padding and hands it to
    // every child except the hero, which is how that one runs edge to edge.
    // The card cannot escape its own parent — a negative margin asserts and an
    // OverflowBox takes an unbounded height in a scroll view and blanks the
    // whole tab. Padding the siblings is ordinary layout and does neither.
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(l?.wellnessTitle ?? 'Wellness'),
          ),
          Expanded(child: ListView(
      padding: const EdgeInsets.fromLTRB(0, 0, 0, S.x16),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: S.x4),
          child: SubTabs([for (final i in visible) labels[i]], visible.indexOf(tab),
              (i) => setState(() => _tab = visible[i]), color: C.domMind),
        ),
        const SizedBox(height: S.x5),
        if (tab == 4)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: S.x4),
            child: CycleTab(),
          )
        else if (failed)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              _loadFailed(l),
              if (tab == 0) ...[const SizedBox(height: S.x4), _focusCard(c, l)],
            ]),
          )
        else
          detailRegion<_WellnessData>(c, _model.key,
              value: data, shape: _shape,
              body: (data) => _body(c, tab, data)),
      ],
    )),
        ]),
      ),
    );
  }

  Widget _body(BuildContext c, int tab, _WellnessData data) {
    final l = AppLocalizations.of(c);
    final last = data.breathing.firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Mind is the only tab here with something to START. The other
        // four are logs and reviews, and a "begin" card over a medication
        // list would be an invitation to nothing.
        if (tab == 0) ...[
          StartCard(
            label: l?.wellnessBreathingCard ?? 'BREATHING',
            // What the picker actually offers. Three, not the number of
            // things on this tab.
            count: kBreathPatterns.length,
            noun: l?.wellnessExercisesNoun ?? 'exercises',
            sub: last == null
                ? (l?.wellnessPickOneAndGo ?? 'Pick one and go')
                : (l?.wellnessLastMinutes(
                        (_reading(last['seconds']) ?? 0) ~/ 60) ??
                    'Last: ${(_reading(last['seconds']) ?? 0) ~/ 60} min'),
            asset: 'mascot_wellness.png',
            accent: C.domMind,
            deep: C.teal,
            // Sized so the CHARACTER matches Workout's, not the frame.
            // Two corrections got us here: the asset carried ~30%
            // transparent padding (cropped away), and what is left still
            // has a soft halo above the head, so the figure is 87% of the
            // frame height where the workout mascot is 100% of its own.
            // 145 x 0.87 puts the character at ~126, the same as Workout.
            // Not cropped tighter than this on purpose — the halo is nearly
            // opaque, so trimming it slices a hard arc through the artwork.
            // The 118 here was originally compensating for
            // ~30% transparent padding baked into the asset, which made
            // the art render a third smaller than the workout one at the
            // same height. The asset is cropped to its own alpha bounds,
            // so the height is the art's height and the two mascots read
            // as the same size. Still slightly wider than tall (1.03 vs
            // 0.93), and at 126 that is 130 px — narrower than the padded
            // asset was, so the copy has more room than before, not less.
            mascotHeight: 145,
            onTap: () async {
              await Navigator.of(c).push(
                MaterialPageRoute<void>(
                    builder: (_) => const CalmBreathing()),
              );
              await _load();
            },
          ),
          const SizedBox(height: S.x4),
        ],
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: S.x4),
          child: switch (tab) {
            0 => _mind(c, data),
            2 => _habitsTab(c, data),
            _ => _medication(c, data),
          },
        ),
      ],
    );
  }

  // ── MIND ─────────────────────────────────────────────────────────────────

  /// Vitals only's card for the night: RMSSD in ms, and where it sits against
  /// your usual range (or the nights that range still needs). No reading is
  /// said as such, never a stand-in.
  static String _nightOf(String day, AppLocalizations? l) {
    final d = DateTime.tryParse(day);
    return d == null ? day : DateFormat.MMMd(l?.localeName).format(d);
  }

  /// The heart read fell back to an older complete day: its HRV is not last
  /// night's, so neither the heading nor the card may say so.
  bool _hrvIsOlder(_WellnessData data) {
    final served = data.heart['served_day'];
    return served is String && served != _date;
  }

  Widget _hrvLastNight(AppLocalizations? l, _WellnessData data) {
    final hrv = data.heart['hrv'];
    final rmssd = _reading(hrv is Map ? hrv['rmssd'] : null);
    if (rmssd == null) {
      // A night that was measured and refused is not a night that "produced
      // no reading": say why, and what the wearer can do about it.
      final refused = !_hrvIsOlder(data) &&
          hrv is Map &&
          hrv['refusal'] == 'noisy_beats';
      return StatusCard(
        l?.wellnessNoHrvTitle ?? 'No HRV reading last night',
        refused
            ? '${l?.metricDetailHrvRefusedBody ?? "Your band's beat readings were too uneven to tell your breathing apart from measurement noise, so we left it blank rather than guess."} '
                '${l?.metricDetailHrvRefusedFix ?? "Wearing the band a little snugger, or a finger's width higher up your arm, usually helps."}'
            : (l?.wellnessNoHrvBody ??
                'HRV is read from beat timing while you sleep, and last '
                    'night produced no reading.'),
        icon: LucideIcons.activity,
      );
    }
    final b = data.heart['baselines'];
    final block = b is Map ? b['hrv'] : null;
    final z = usualZ(rmssd, block);
    final have = baselineNights(block).clamp(0, kUsualMinDays);
    final range = z == null
        ? (l?.homeCalibratingNights(have, kUsualMinDays) ??
            '$have of $kUsualMinDays nights')
        : usualWord(
            l, z < -1 ? Side.below : (z > 1 ? Side.above : Side.inside));
    // getDayHeart falls back to the latest complete day when today's is not
    // in yet: an older night's reading carries its own date, never "last
    // night" by implication.
    final served = data.heart['served_day'];
    final sub = _hrvIsOlder(data) ? '${_nightOf(served as String, l)} · $range' : range;
    return SignalCard(
      LucideIcons.activity,
      C.green,
      l?.wellnessOvernightHrv ?? 'Overnight HRV',
      rmssd.round().toString(),
      unit: 'ms',
      sub: sub.toUpperCase(),
    );
  }

  Widget _mind(BuildContext c, _WellnessData data) {
    final l = AppLocalizations.of(c);
    // Same rule as `_recovery`'s coach block, and for the same reason: this
    // runs inside `build`, so a leaf of the wrong type here costs the whole
    // screen rather than this one card. See [_reading].
    final stress = data.stress['stress'];
    // getDayStress falls back to an older day too: its score is not last
    // night's, so the card says there is none.
    final stressServed = data.stress['served_day'];
    final score = stressServed is String && stressServed != _date
        ? null
        : _reading(stress is Map ? stress['score'] : null);
    final level = stress is Map && stress['level'] is String
        ? stressLevelLabel(l, stress['level'] as String)
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The "Paced breathing / Begin" ActionCard used to sit here. It is the
        // hero card above now — same destination, same last-sitting line, one
        // door instead of two.
        MoodPicker(
          value: data.todayFields['mood']?.value.round(),
          onChanged: (v) => _setField('mood', v?.toDouble()),
        ),
        const SizedBox(height: S.x4),
        Builder(builder: (c) {
          // No AppState above this screen in a golden: the card is then off.
          bool on;
          try {
            on = c.select<AppState, bool>((a) => a.stayAwakeOn);
          } catch (_) {
            on = false;
          }
          // Armed with no band hears nothing and cannot buzz: say so.
          final unlinked =
              on && !c.select<AppState, bool>((a) => a.isConnected);
          return ActionCard(
            l?.wellnessStayAwakeTitle ?? 'Stay awake',
            unlinked
                ? (l?.wellnessStayAwakeNoBand ??
                    'On, but the band is not connected. It cannot buzz until it reconnects.')
                : on
                ? (l?.wellnessStayAwakeOnMeta ??
                    'On. Learning your awake level for 10 minutes. After that the band buzzes if your heart rate stays well below it, close to your resting rate when that is known.')
                : (l?.wellnessStayAwakeMeta ??
                    'Start it while you are awake. The band buzzes if your heart rate drops and stays low, close to your resting rate when that is known. It cannot tell if you are actually sleepy, so do not rely on it while driving.'),
            on
                ? (l?.wellnessStayAwakeStop ?? 'Stop')
                : (l?.wellnessStayAwakeStart ?? 'Start'),
            LucideIcons.eye,
            C.orange,
            onTap: () => c.read<AppState>().setStayAwake(!on),
          );
        }),
        const SizedBox(height: S.x4),
        _focusCard(c, l),
        const SizedBox(height: S.x4),
        ActionCard(
          l?.wellnessWriteTheDayDown ?? 'Write the day down',
          // Named from the field specs the journal actually holds. The old
          // literal listed four fields and went stale the moment a custom one
          // was added.
          _journalSubtitle(l, data),
          l?.wellnessOpen ?? 'Open',
          LucideIcons.notebookPen,
          C.blue,
          onTap: () async {
            await Navigator.of(c).push(
              MaterialPageRoute<void>(builder: (_) => const JournalCompose()),
            );
            await _load();
          },
        ),
        // Settings › Vitals only: the stress score's slot holds the reading it
        // is built from, last night's HRV, against your usual range.
        if (VitalsOnlyMode.instance.hides('stress'))
          Section(
              _hrvIsOlder(data)
                  ? (l?.wellnessHrvLatestNight ?? 'Latest HRV')
                  : (l?.wellnessHrvLastNight ?? 'HRV last night'),
              _hrvLastNight(l, data))
        else
        Section(
          l?.wellnessStressLastNight ?? 'Stress last night',
          score == null
              // "Last night had none" was a claim about a gate this screen
              // never read — the stress payload carries no reason, so the card
              // states what stress IS and stops there.
              ? StatusCard(
                  l?.wellnessNoStressTitle ?? 'No stress reading last night',
                  l?.wellnessNoStressBody ??
                      'Stress is read from beat timing while you were resting '
                          'overnight, and last night produced no reading.',
                  icon: LucideIcons.activity,
                )
              : SignalCard(
                  LucideIcons.activity,
                  C.purple,
                  l?.wellnessAutonomicTension ?? 'Stress level',
                  score.round().toString(),
                  unit: '/100',
                  sub: (level ?? '').toUpperCase(),
                ),
        ),
      ],
    );
  }

  /// What the journal will actually ask you, read off its own field specs.
  String _journalSubtitle(AppLocalizations? l, _WellnessData data) {
    // Not `.toLowerCase()`: these are user-entered/localized field labels
    // (acronyms like HRV, or nouns a language capitalizes) — lowercasing
    // them here would corrupt content the join has no business rewriting.
    final names = [
      for (final f in data.fields) f.custom ? f.label : localizedText(l, f.label),
    ];
    if (names.isEmpty) {
      return l?.wellnessJournalDefaultSubtitle ??
          'Anything you want to remember about today';
    }
    if (names.length <= 4) {
      final joined = names.join(', ');
      return l?.wellnessJournalSubtitleShort(joined) ?? '$joined and a note';
    }
    final joined = names.take(4).join(', ');
    final more = names.length - 4;
    return l?.wellnessJournalSubtitleLong(joined, more) ??
        '$joined and $more more, plus a note';
  }

  /// Write a journal field for [date] (default today). A habit can be ticked
  /// for a PAST day from the history strip — people forget to log the day of,
  /// and `editJournalMetrics` already keys on an arbitrary day, so backfilling
  /// is just letting the strip name the date instead of always `_date`. The
  /// window is the trailing fortnight (`_habitDays`), so there is no future day
  /// to guard against here.
  Future<void> _setField(String key, double? v, {String? date}) async {
    final repo = context.read<AppState>().repo;
    if (repo == null || _writingField) return;
    // The shown values belong to another log day than a write would hit now:
    // re-read instead of toggling the wrong day.
    if (_model.last?.logDate != _logDate) {
      final outcome = await _load();
      if (!mounted || outcome is! RefreshLoaded) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(AppLocalizations.of(context)?.wellnessDayChanged ??
              'The day changed while this was open. Reloaded; apply your edit again.')));
      return;
    }
    setState(() => _writingField = true);
    try {
      // RE-READ THE DAY, do not write from the snapshot this tab loaded with.
      //
      // `postJournalMetrics` -> `putJournalMetrics` DELETES the whole day and
      // re-inserts what it is handed, so merging with the displayed fields — a
      // copy taken when the tab last loaded — silently deleted every journal
      // field written since. Open Wellness, go and write your journal from the
      // compose screen, come back without the tab reloading, tick one habit,
      // and the journal entry was gone.
      final day = date ?? _logDate;
      await repo.editJournalMetrics(day, (next) {
        if (v == null) {
          next.remove(key);
        } else {
          next[key] = JournalMetricValue(v);
        }
      });
      if (!mounted) return;
      _showField(day, key, v);
      // Not awaited: the next tick must not wait for the whole tab.
      unawaited(_wrote(shown: true));
    } on Object catch (_) {
      _saveFailed();
    } finally {
      if (mounted) setState(() => _writingField = false);
    }
  }

  /// Draw a saved journal field now, ahead of the re-read of the tab.
  void _showField(String day, String key, double? v) {
    final d = _model.last;
    if (d == null || d.logDate != _logDate) return;
    Map<String, JournalMetricValue> put(Map<String, JournalMetricValue>? m) {
      final next = {...?m};
      if (v == null) {
        next.remove(key);
      } else {
        next[key] = JournalMetricValue(v);
      }
      return next;
    }

    _model.accept(_model.lastAbout!, LoadCause.background, (
      logDate: d.logDate,
      meds: d.meds,
      slots: d.slots,
      adherence: d.adherence,
      breathing: d.breathing,
      stress: d.stress,
      heart: d.heart,
      insights: d.insights,
      drivers: d.drivers,
      todayFields: day == d.logDate ? put(d.todayFields) : d.todayFields,
      fields: d.fields,
      habitHistory: {...d.habitHistory, day: put(d.habitHistory[day])},
    ));
  }

  // ── RECOVERY ─────────────────────────────────────────────────────────────

  Widget _recovery(BuildContext c, _WellnessData data) {
    final l = AppLocalizations.of(c);
    final coach = data.insights['sleep_coach'];
    final coachMap = coach is Map ? coach.cast<String, dynamic>() : null;
    final needSec = _nested(coachMap, 'need', 'need_sec');
    final bedMin = _nested(coachMap, 'bedtime', 'bedtime_min_of_day');
    final wakeMin = _nested(coachMap, 'wake', 'wake_min_of_day');
    final napMin = _reading(coachMap?['nap_credit_min']);
    final strainMin = _reading(coachMap?['strain_bonus_min']);
    final debtH = _nested(data.insights, 'sleep_debt', 'debt_hours');
    // A WITHHELD rollup (algo-version change, unstamped, or over a week old)
    // arrives as `{'stale': reason}` with every key above missing. The
    // cold-start copy below would then tell a user with months of nights that
    // there are not enough of them yet, one tab over from Home saying the
    // insights are being rebuilt.
    final stale = staleReasonOf(data.insights);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The one recommendation on this screen, and only when all three of
        // its inputs are real: a measured debt worth acting on, a learned need,
        // and a target bedtime to name. No debt, no card — the widget does not
        // get an invented reason so that it can appear.
        if (debtH != null && debtH >= .75 && needSec != null && bedMin != null)
          Padding(
            padding: const EdgeInsets.only(bottom: S.x5),
            child: Recommendation(
              l?.wellnessTurnInBy(formatMinuteOfDay(bedMin.round())) ??
                  'Turn in by ${formatMinuteOfDay(bedMin.round())}',
              l?.wellnessDebtBody(_hm(debtH * 60), _hm(needSec / 60)) ??
                  'You are ${_hm(debtH * 60)} down against your own need, and '
                      'tonight\'s is ${_hm(needSec / 60)}.',
              l?.wellnessSeeWhatLastNightCost ?? 'See what last night cost you',
              color: C.indigo,
              // This plan only ever renders as the Sleep tab's footer, under
              // last night. Pushing SleepDetail opened a second copy of the
              // screen already underneath, so go back up to the night instead.
              onTap: () {
                final pos = Scrollable.maybeOf(c)?.position;
                if (pos == null) return;
                // Reduced motion hands back a zero duration, and a scroll
                // animation asserts on one — jump instead.
                final d = motion(c, Motion.slow);
                if (d == Duration.zero) {
                  pos.jumpTo(pos.minScrollExtent);
                } else {
                  unawaited(pos.animateTo(pos.minScrollExtent,
                      duration: d, curve: Curves.easeOut));
                }
              },
            ),
          ),
        // No-scores mode: the drivers are the recovery score's breakdown, and
        // the need is a target. Neither shows.
        if (!VitalsOnlyMode.instance.on)
        Section(
          l?.wellnessWhatChargedAndDrained ?? 'What charged and drained you',
          // Two words and a full stop, before: "hrv", "rhr". No reading, no
          // usual, no direction, no size, and no way to tell a move that
          // mattered from one inside the noise — all of which were already
          // being written on every derive and read by nothing.
          data.drivers.isEmpty && stale != null
              ? driverAbsenceCard(c, stale: stale, onSync: syncOf(c))
              : data.drivers.isEmpty
              ? StatusCard(
                  l?.wellnessNoDriversTitle ?? 'No recovery breakdown yet',
                  whyFromNote(metricOf(data.stress['readiness']).note) ??
                      (l?.wellnessNoDriversBody ??
                          'Needs enough nights to know what normal looks like '
                              'for you.'),
                  icon: LucideIcons.sparkles,
                )
              : DriverBreakdown(data.drivers, section: _model.key),
        ),
        if (!VitalsOnlyMode.instance.on)
        Section(
          l?.wellnessSleepNeedTonight ?? 'Sleep need tonight',
          needSec == null && stale != null
              ? staleInsightsCard(stale, syncOf(c), l)!
              : needSec == null
              // The coach's own reason for the absent need — it names the
              // input that is actually missing. "Not enough of them yet" named
              // nothing, and was printed for every cause the estimator has.
              ? StatusCard(
                  l?.wellnessNoSleepNeedTitle ?? 'No sleep need yet',
                  whyFromNote(_noteOf(coachMap?['need'])) ??
                      (l?.wellnessNoSleepNeedBody ??
                          "Tonight's sleep need is not available."),
                  icon: LucideIcons.bedDouble,
                )
              : Surface(
                  child: Column(
                    children: [
                      MetricRow(
                        LucideIcons.bedDouble,
                        C.blue,
                        l?.wellnessTonightsNeed ?? 'Tonight\'s need',
                        _hm(needSec / 60),
                      ),
                      // Null here means "we do not know", which is why it is a
                      // missing row rather than "+0 min".
                      if (debtH != null)
                        MetricRow(
                          LucideIcons.trendingDown,
                          C.orange,
                          l?.wellnessSleepDebt ?? 'Sleep debt',
                          _hm(debtH * 60),
                        ),
                      if (strainMin != null)
                        MetricRow(
                          LucideIcons.flame,
                          C.purple,
                          l?.wellnessAddedForStrain ?? 'Added for strain',
                          _hm(strainMin),
                        ),
                      if (napMin != null)
                        MetricRow(
                          LucideIcons.sun,
                          C.yellow,
                          l?.wellnessCreditedFromNaps ?? 'Credited from naps',
                          _hm(napMin),
                        ),
                      if (bedMin != null)
                        MetricRow(
                          LucideIcons.moon,
                          C.indigo,
                          l?.wellnessTargetBedtime ?? 'Target bedtime',
                          formatMinuteOfDay(bedMin.round()),
                        ),
                      if (wakeMin != null)
                        MetricRow(
                          LucideIcons.sunrise,
                          C.orange,
                          l?.wellnessTargetWake ?? 'Target wake',
                          formatMinuteOfDay(wakeMin.round()),
                        ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  // ── HABITS ───────────────────────────────────────────────────────────────

  Widget _habitsTab(BuildContext c, _WellnessData data) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    // The day the ticks land on (the viewed day, usually today). Used to dim a
    // habit that is not scheduled on it. Local frame, like the strip.
    final today = DateTime.tryParse(data.logDate) ?? DateTime.now();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // A habit is a custom yes/no journal field.
        for (final h in data.fields.where((f) => f.custom && f.max == 1))
          Padding(
            padding: const EdgeInsets.only(bottom: S.x3),
            child: Surface(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              h.label,
                              style: F.body.copyWith(
                                color: p.ink,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (_habitReminders[h.key] case final m?)
                              Text(
                                formatMinuteOfDay(m),
                                style: F.cap.copyWith(color: p.ink3),
                              ),
                            if (h.weekdays != kHabitEveryDay)
                              Text(
                                _daysLabel(c, habitDaysFromMask(h.weekdays)),
                                style: F.cap.copyWith(
                                  // Dimmed to the habit's own colour when the
                                  // viewed day is not one it is due on, so "not
                                  // today" reads without a second line of text.
                                  color: h.scheduledOn(today)
                                      ? p.ink3
                                      : p.on(C.domMind),
                                ),
                              ),
                          ],
                        ),
                      ),
                      Pressable(
                        semanticLabel:
                            '${h.label}, ${l?.wellnessWhichDays ?? 'Which days'}',
                        onTap: () => _editHabitDays(c, h),
                        child: Padding(
                          padding: const EdgeInsets.only(right: S.x3),
                          child: Icon(
                            LucideIcons.calendarDays,
                            size: 18,
                            color: h.weekdays != kHabitEveryDay
                                ? p.on(C.domMind)
                                : p.ink3,
                          ),
                        ),
                      ),
                      Semantics(
                        toggled: _habitReminders.containsKey(h.key),
                        child: Pressable(
                          semanticLabel:
                              '${h.label}, ${l?.wellnessRemindMe ?? 'Remind me'}',
                          onTap: () => _editHabitReminder(c, h),
                          child: Padding(
                            padding: const EdgeInsets.only(right: S.x3),
                            child: Icon(
                              LucideIcons.bellRing,
                              size: 18,
                              color: _habitReminders.containsKey(h.key)
                                  ? p.on(C.domMind)
                                  : p.ink3,
                            ),
                          ),
                        ),
                      ),
                      // A habit you typed had no way out short of "Delete
                      // everything": the delete path existed end to end and
                      // nothing reached it.
                      Pressable(
                        semanticLabel:
                            l?.wellnessRemoveHabitSemantic(h.label) ??
                                'Remove ${h.label}',
                        onTap: () => _confirmRemoveHabit(h),
                        child: Padding(
                          padding: const EdgeInsets.only(right: S.x3),
                          child: Icon(
                            LucideIcons.trash2,
                            size: 18,
                            color: p.ink3,
                          ),
                        ),
                      ),
                      _Check(
                        name: h.label,
                        on: (data.todayFields[h.key]?.value ?? 0) >= 1,
                        // onTap stays non-null even mid-write. `_setField`
                        // already refuses a re-entrant tick (its leading
                        // `if (_writingField) return`), so the second tap can't
                        // erase the first. Letting onTap go null instead
                        // collapsed the check from its 44 pt Pressable hit box
                        // to the bare 28 pt box for the duration of each write —
                        // and since the check is right-aligned, it jumped
                        // sideways on every rapid tap.
                        onTap: () => _setField(
                          h.key,
                          (data.todayFields[h.key]?.value ?? 0) >= 1 ? null : 1,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: S.x3),
                  _HabitStrip(
                    days: [
                      for (final d in habitWindowDates(
                          data.logDate, _habitDays))
                        (
                          date: d,
                          done: (data.habitHistory[d]?[h.key]?.value ?? 0) >= 1,
                          scheduled: h.scheduledOn(
                              DateTime.tryParse(d) ?? DateTime.now()),
                        ),
                    ],
                    label: l?.wellnessDaysYouDidIt ?? 'Days you did it',
                    color: C.domMind,
                    // Stays non-null while a write is in flight so the cells keep
                    // their label, button role and focus; `_setField` refuses a
                    // re-entrant write (`if (_writingField) return`), so a tap
                    // meanwhile is a no-op rather than a racing second write.
                    onToggle: (date, done) =>
                        _setField(h.key, done ? null : 1, date: date),
                  ),
                ],
              ),
            ),
          ),
        const SizedBox(height: S.x4),
        BigButton(
          l?.wellnessAddAHabit ?? 'Add a habit',
          icon: LucideIcons.plus,
          color: C.domMind,
          soft: true,
          onTap: () => _addHabit(c),
        ),
        const SizedBox(height: S.x5),
        _quitCard(c, l),
        // MIND-01/04/12 — the whole dose-response and habit-difference half of
        // journal analysis, plus the weekday test, behind ONE door. It has
        // lived here computed-and-discarded for months; putting the rows on
        // this tab would bury the thing the tab is for, which is ticking.
        const SizedBox(height: S.x5),
        ActionCard(
          l?.wellnessWhatYouLogTitle ?? 'What you log, against your numbers',
          l?.wellnessWhatYouLogSubtitle ??
              'How the days you did something compare, and which weekdays stand out',
          l?.wellnessOpen ?? 'Open',
          LucideIcons.scatterChart,
          C.domMind,
          onTap: () => Navigator.of(c).push(
            MaterialPageRoute<void>(builder: (_) => const JournalFindings()),
          ),
        ),
      ],
    );
  }

  Future<void> _loadHabitReminders() async {
    final raw = (await SharedPreferences.getInstance())
        .getString(kHabitRemindersKey);
    if (!mounted) return;
    setState(() => _habitReminders = parseHabitReminders(raw));
  }

  Future<void> _editHabitReminder(BuildContext c, JournalFieldSpec h) async {
    final current = _habitReminders[h.key];
    final picked = await pickHabitReminder(c,
        minuteOfDay: current ?? 21 * 60, on: current != null);
    if (picked == null || !mounted) return;
    try {
      await context
          .read<AppState>()
          .setHabitReminder(h.key, picked.on ? picked.minuteOfDay : null);
    } catch (_) {
      _saveFailed();
      return;
    }
    await _load();
  }

  /// Remove the habit, keep its history.
  ///
  /// `journal_field_def` deliberately keeps a deleted field's recorded values
  /// (see db.dart's note on the table) — they were real answers. A "delete"
  /// that quietly keeps data is as much of a surprise as one that quietly loses
  /// it, so the confirm says which this is.
  Future<void> _confirmRemoveHabit(JournalFieldSpec h) async {
    final l = AppLocalizations.of(context);
    final ok = await confirmRemove(
      context,
      title: l?.wellnessRemoveHabitConfirmTitle(h.label) ??
          'Remove ${h.label}?',
      body: l?.wellnessRemoveHabitConfirmBody ??
          'It stops being asked. The days you already recorded stay.',
    );
    if (!ok || !mounted) return;
    final app = context.read<AppState>();
    final repo = app.repo;
    if (repo == null) return;
    try {
      await repo.deleteCustomJournalField(h.key);
      // Its queued notifications go with it, and a habit added again under
      // the same name starts without the old reminder.
      // The habit is gone either way, so the list reloads even if that fails.
      if (_habitReminders.containsKey(h.key)) {
        try {
          await app.setHabitReminder(h.key, null);
        } on Object catch (_) {
          _saveFailed();
        }
      }
      await _load();
    } on Object catch (_) {
      _saveFailed();
    }
  }

  Future<void> _addHabit(BuildContext c) async {
    final l = AppLocalizations.of(c);
    final name = await _askName(
      c,
      l?.wellnessAddAHabit ?? 'Add a habit',
      l?.wellnessHabitHint ?? 'Walk after lunch',
    );
    if (name == null || name.isEmpty || !mounted) return;
    final repo = context.read<AppState>().repo;
    if (repo == null) return;
    // Same guard as the custom-field sheet: a name with no letters or digits
    // ("???") slugs to the bare `custom_` every other such name shares.
    if (customJournalFieldKey(name) == customJournalFieldKey('')) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            AppLocalizations.of(context)?.journalFieldErrorInvalidName ??
                'Use at least one letter or number',
          ),
        ),
      );
      return;
    }
    if (!mounted) return;
    // Which weekdays it is expected on. Dismissing the picker keeps the
    // every-day default, so the schedule never blocks finishing the add.
    final days = await pickHabitDays(context);
    if (!mounted) return;
    try {
      await repo.postCustomJournalField(
        JournalFieldSpec(
          key: customJournalFieldKey(name),
          label: name,
          kind: JournalFieldKind.rating,
          unit: '',
          max: 1,
          step: 1,
          weekdays: habitMaskFromDays(days ?? const []),
          custom: true,
        ),
      );
    } on StateError catch (_) {
      // putJournalFieldDef is create-only now — a duplicate lands here
      // instead of silently rewriting the first one's definition.
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              AppLocalizations.of(context)?.wellnessAlreadyTrack(name) ??
                  'You already track "$name".',
            ),
          ),
        );
        return;
      }
    } on Object catch (_) {
      _saveFailed();
      return;
    }
    await _load();
  }

  /// Change which weekdays an existing habit is expected on. The key and the
  /// recorded history are untouched — only the schedule moves.
  Future<void> _editHabitDays(BuildContext c, JournalFieldSpec h) async {
    final days = await pickHabitDays(c, days: habitDaysFromMask(h.weekdays));
    if (days == null || !mounted) return;
    final repo = context.read<AppState>().repo;
    if (repo == null) return;
    try {
      await repo.updateCustomJournalField(
        JournalFieldSpec(
          key: h.key,
          label: h.label,
          kind: h.kind,
          unit: h.unit,
          max: h.max,
          step: h.step,
          hasTime: h.hasTime,
          weekdays: habitMaskFromDays(days),
          custom: true,
        ),
      );
      if (!mounted) return;
      // queued notifications + buzz slots were armed for the old days
      unawaited(context.read<AppState>().armHabitReminders());
      await _load();
    } on Object catch (_) {
      // A failed write must not leave the strip showing the new schedule as if
      // it saved — surface it and keep the stored days, like every other habit
      // write (`_setField`, `_markDose`).
      _saveFailed();
    }
  }

  // ── MEDICATION ───────────────────────────────────────────────────────────

  Widget _medication(BuildContext c, _WellnessData data) {
    final l = AppLocalizations.of(c);
    // Times with no dose row today: still listed, so they can be edited or
    // removed on any day.
    final others = [
      for (final d in data.meds)
        for (final sch in d.schedule)
          if (!data.slots.any(
              (s) => s.def.key == d.key && s.slotMin == sch.minuteOfDay))
            _scheduleRow(c, d, sch),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (data.meds.isEmpty)
          StatusCard(
            l?.wellnessNothingScheduledTitle ?? 'Nothing scheduled',
            l?.wellnessNothingScheduledBody ?? 'Add what you take and when.',
            fix: l?.wellnessAddAMedication ?? 'Add a medication',
            icon: LucideIcons.pill,
            onFix: () => _addMed(c),
          )
        else ...[
          // A medication with no slot TODAY is not an empty screen. It happens
          // for ordinary reasons — the days exclude today, the time had already
          // passed when it was added (`slotsForDay` will not invent a slot
          // behind you), or the day being viewed is not today — and every one
          // of them used to render an empty `Surface`: added a medication, no
          // tracker, nothing said. Absence states its reason, and the schedule
          // itself is the reason, so it is what gets printed.
          if (data.slots.isEmpty) ...[
            StatusCard(
              l?.wellnessNothingDueTodayTitle ?? 'Nothing due today',
              l?.wellnessNothingDueTodayBody ??
                  'What you take is scheduled for other days or times.',
              icon: LucideIcons.pill,
            ),
            const SizedBox(height: S.x3),
            Surface(
              pad: const EdgeInsets.symmetric(vertical: S.x2),
              child: Column(children: others),
            ),
          ] else ...[
            Surface(
              pad: const EdgeInsets.symmetric(horizontal: S.x4),
              child: Column(
                children: [
                  for (final s in data.slots)
                    MedRow(
                      slot: s,
                      onTap: () => _markDose(s),
                      // Everything that is not "I took it" lives behind here:
                      // skipping a dose on purpose, fixing the days it is due,
                      // and the exit for a course you finished — which used to
                      // keep coming due every day with nothing but "Delete
                      // everything" to stop it.
                      onMore: () => _medActions(c, s),
                    ),
                ],
              ),
            ),
            if (others.isNotEmpty)
              Section(
                l?.wellnessAlsoScheduled ?? 'Also scheduled',
                Surface(
                  pad: const EdgeInsets.symmetric(vertical: S.x2),
                  child: Column(children: others),
                ),
              ),
          ],
          Section(
            l?.wellnessAdherence ?? 'Adherence',
            // An empty denominator is not an adherence of nothing. Consistency
            // would print "0 of 0 days" with an empty bar under it, which reads
            // as a failure; the reason is the honest answer until a dose has
            // actually come due.
            data.adherence.of == 0
                ? StatusCard(
                    l?.wellnessNothingToScoreTitle ?? 'Nothing to score yet',
                    l?.wellnessNothingToScoreBody ??
                        'No scheduled doses have come due yet.',
                    icon: LucideIcons.pill,
                  )
                : Surface(
                    child: Consistency(
                      data.adherence.taken,
                      data.adherence.of,
                      l?.wellnessTakenOfScheduled ??
                          'Taken, of those scheduled in the last seven days.',
                      C.blue,
                      // Doses, not days — three a day over a week is 21 of
                      // them inside a seven-day window.
                      unit: l?.wellnessDosesUnit ?? 'doses',
                    ),
                  ),
          ),
          const SizedBox(height: S.x4),
          BigButton(
            l?.wellnessAddAMedication ?? 'Add a medication',
            icon: LucideIcons.plus,
            color: C.domMind,
            soft: true,
            onTap: () => _addMed(c),
          ),
        ],
      ],
    );
  }

  /// One scheduled time that is not due today: what it is, and when it is due.
  ///
  /// Its actions are days and remove only: a slot that is not due cannot be
  /// taken or skipped, and offering either would write a dose row for a day
  /// the medication was never scheduled on.
  Widget _scheduleRow(BuildContext c, MedDef d, MedSchedule sch) {
    final slot = MedSlot(
      def: d,
      date: _date,
      slotMin: sch.minuteOfDay,
      // Or the edit sheet opens with "Remind me" on and saving turns it back on.
      remind: sch.remind,
      state: DoseState.upcoming,
    );
    return _SheetAction(
      LucideIcons.pill,
      d.label,
      // `timeLabel`, so the two halves of this tab print a time the same way.
      sub: '${_daysLabel(c, sch.days)} · ${slot.timeLabel}',
      onTap: () => _medActions(c, slot, due: false),
    );
  }

  void _saveFailed() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(AppLocalizations.of(context)?.wellnessCouldNotSave ??
            'Could not save. Try again.')));
  }

  Future<void> _markDose(MedSlot s) async {
    try {
      final db = await LocalDb.instance;
      await MedDb.mark(
        db,
        medKey: s.def.key,
        date: s.date,
        slotMin: s.slotMin,
        taken: s.state != DoseState.taken,
      );
      await _wrote();
    } on Object catch (_) {
      _saveFailed();
    }
  }

  /// A dose deliberately NOT taken.
  ///
  /// `DoseState.skipped` has been in the enum, the schema and the row label
  /// since the store was written and nothing could ever enter it: `mark`'s only
  /// caller never passed `skipped`, so every untaken dose read back as
  /// `missed`. The count does not change — `adherence()` counts by decided, and
  /// both are decided-and-not-taken — but "I chose not to" and "I forgot" are
  /// not the same fact about a medication, and the user could not record the
  /// difference or correct it afterwards.
  Future<void> _skipDose(MedSlot s) async {
    try {
      final db = await LocalDb.instance;
      await MedDb.mark(
        db,
        medKey: s.def.key,
        date: s.date,
        slotMin: s.slotMin,
        taken: false,
        skipped: s.state != DoseState.skipped,
      );
      await _wrote();
    } on Object catch (_) {
      _saveFailed();
    }
  }

  Future<void> _medActions(BuildContext c, MedSlot s, {bool due = true}) async {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final skipped = s.state == DoseState.skipped;
    await showModalBottomSheet<void>(
      context: c,
      sheetAnimationStyle: sheetMotion(c),
      backgroundColor: p.card,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: SingleChildScrollView(child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(S.x5, 0, S.x5, S.x3),
              child: Text(
                '${s.def.label} · ${s.timeLabel}',
                style: F.head.copyWith(color: p.ink),
              ),
            ),
            if (due)
            _SheetAction(
              LucideIcons.circleSlash,
              skipped
                  ? (l?.wellnessUndoSkipped ?? 'Undo skipped')
                  : (l?.wellnessSkippedOnPurpose ?? 'Skipped on purpose'),
              sub: skipped
                  ? (l?.wellnessBackToNotTaken ?? 'Back to not taken.')
                  : (l?.wellnessRecordedAsDecision ??
                      'Recorded as a decision, not a miss.'),
              onTap: () {
                Navigator.of(sheet).pop();
                _skipDose(s);
              },
            ),
            _SheetAction(
              LucideIcons.calendarDays,
              l?.wellnessWhichDaysDue ?? 'Which days it is due',
              sub: _daysLabel(c, _daysFor(s)),
              onTap: () {
                Navigator.of(sheet).pop();
                _editSchedule(c, s);
              },
            ),
            _SheetAction(
              LucideIcons.trash2,
              l?.wellnessRemoveMedTitle(s.def.label) ??
                  'Remove ${s.def.label}',
              sub: l?.wellnessRemoveMedBody ??
                  'It stops being scheduled. Marked doses stay.',
              onTap: () {
                Navigator.of(sheet).pop();
                _confirmRemoveMed(s.def);
              },
            ),
            const SizedBox(height: S.x4),
          ],
        )),
      ),
    );
  }

  /// The weekdays THIS slot is due on. An empty list means every day — that is
  /// `MedSchedule.onDay`'s own rule, not a guess made here.
  List<int> _daysFor(MedSlot s) {
    for (final sch in s.def.schedule) {
      if (sch.minuteOfDay == s.slotMin) {
        return sch.days.isEmpty ? const [1, 2, 3, 4, 5, 6, 7] : sch.days;
      }
    }
    return const [1, 2, 3, 4, 5, 6, 7];
  }

  Future<void> _editSchedule(BuildContext c, MedSlot s) async {
    final picked = await pickMedSchedule(
      c,
      minuteOfDay: s.slotMin,
      days: _daysFor(s),
      remind: s.remind,
    );
    if (picked == null || !mounted) return;
    // Only THIS slot is rewritten. A medication with a morning and an evening
    // dose keeps the other one exactly as it was.
    final schedule = MedDb.retimedSchedule(s.def.schedule, s.slotMin, picked);
    try {
      final db = await LocalDb.instance;
      // One transaction: committed apart, a kill between the schedule write and
      // the dose move left past doses at the old minute, read as missed.
      await db.transaction((txn) async {
        await MedDb.putDef(
          txn,
          MedDef(
            key: s.def.key,
            label: s.def.label,
            doseValue: s.def.doseValue,
            doseUnit: s.def.doseUnit,
            kind: s.def.kind,
            note: s.def.note,
            active: s.def.active,
            createdAt: s.def.createdAt,
            schedule: schedule,
          ),
        );
        // A day the new time was already due on keeps its own dose.
        await MedDb.retimeSlot(
          txn,
          medKey: s.def.key,
          fromMin: s.slotMin,
          toMin: picked.minuteOfDay,
          schedule: s.def.schedule,
        );
      });
      await _wrote(remind: picked.remind);
    } on Object catch (_) {
      _saveFailed();
    }
  }

  /// Remove the medication, keep the doses.
  ///
  /// `MedDb.deleteDef` keeps `med_dose` on purpose (see its note): those doses
  /// were taken, and the CSV export still carries them. What stops is the
  /// schedule — and with it the empty denominator that was dragging adherence
  /// down every day after the course ended.
  Future<void> _confirmRemoveMed(MedDef d) async {
    final l = AppLocalizations.of(context);
    final ok = await confirmRemove(
      context,
      title: l?.wellnessRemoveMedConfirmTitle(d.label) ??
          'Remove ${d.label}?',
      body: l?.wellnessRemoveMedConfirmBody ??
          'It stops being scheduled and stops counting towards adherence. '
              'The doses you already marked stay.',
    );
    if (!ok || !mounted) return;
    try {
      await MedDb.deleteDef(await LocalDb.instance, d.key);
      await _wrote();
    } on Object catch (_) {
      _saveFailed();
    }
  }

  Future<void> _addMed(BuildContext c) async {
    final l = AppLocalizations.of(c);
    final name = await _askName(
      c,
      l?.wellnessAddAMedication ?? 'Add a medication',
      l?.wellnessMedHint ?? 'Vitamin D',
    );
    if (name == null || name.isEmpty) return;
    if (!c.mounted) return;
    // The weekdays used to be hardcoded to all seven with no way back in, so a
    // Monday-and-Thursday drug generated five phantom slots a week that
    // resolved as missed and went into adherence's denominator — a wrong number
    // on screen, produced by the app rather than by the person.
    final picked = await pickMedSchedule(c);
    if (picked == null || !mounted) return;
    // A new medication's dose is left null — "as directed" is a real answer,
    // and demanding a number to get a reminder is how a checklist stops being
    // used. An existing one keeps its dose and gains this time.
    try {
      await MedDb.addScheduledTime(
        await LocalDb.instance,
        name,
        picked,
      );
      await _wrote(remind: picked.remind);
    } on Object catch (_) {
      _saveFailed();
    }
  }

  Future<String?> _askName(BuildContext c, String title, String hint) {
    final ctrl = TextEditingController();
    return showDialog<String>(
      context: c,
      animationStyle: sheetMotion(c),
      builder: (d) {
        final l = AppLocalizations.of(d);
        return AlertDialog(
          backgroundColor: P.of(d).card,
          title: Text(title, style: F.head.copyWith(color: P.of(d).ink)),
          content: OsTextField(
            controller: ctrl,
            label: l?.wellnessNameLabel ?? 'Name',
            hint: hint,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(d).pop(),
              child: Text(
                l?.actionCancel ?? 'Cancel',
                style: F.body.copyWith(color: P.of(d).ink2),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.of(d).pop(ctrl.text.trim()),
              child: Text(
                l?.wellnessAdd ?? 'Add',
                style: F.body.copyWith(color: P.of(d).on(C.domMind)),
              ),
            ),
          ],
        );
      },
    ).whenComplete(ctrl.dispose);
  }
}

// ── helpers ────────────────────────────────────────────────────────────────

/// Pull a number out of a nested `Metric` envelope whose `value` is itself an
/// object — `{value: {need_sec: …}}`. Returns null rather than parsing the
/// envelope as a scalar, which would read a real value object as an absence.
double? _nested(Map<String, dynamic>? blk, String key, String field) {
  final m = blk?[key];
  if (m is! Map) return null;
  final v = m['value'];
  return _reading(v is Map ? v[field] : v);
}

/// A stored leaf as a number this screen can print, or null.
///
/// TESTED, NEVER CAST, and the finite check is not belt-and-braces. Every
/// caller of this is evaluated inside `_recovery`, which `build` CALLS — so a
/// throw here is not a broken card, it is `WellnessScreen.build` failing, the
/// whole domain replaced by an `ErrorWidget`, and `RenderErrorBox` painting
/// `0xF0C0C0C0` over the page. On a release build that is a flat grey screen
/// with a working nav bar beside it and nothing anywhere that says why.
///
/// Two ways in, and neither is hypothetical enough to leave open:
///   · `x as num?` tolerates null and NOTHING ELSE, so one leaf stored as a
///     String — an older artifact, a hand-edited backup, an import — throws.
///   · `.round()` throws `UnsupportedError` on NaN and infinity, and every
///     number here is rounded a few lines later (`_hm`, `formatMinuteOfDay`,
///     the strain and nap rows). `1e999` in JSON decodes to `Infinity`.
///
/// The write seam already learned this: `sanitizeForJson` nulls a non-finite
/// leaf rather than letting `jsonEncode` throw, because "the artifact is a bag
/// of independent metrics, so it must degrade one field at a time". Same rule,
/// read side. A leaf we cannot read is ABSENT — which every branch below
/// already renders honestly — instead of costing the screen.
double? _reading(Object? v) => v is num && v.isFinite ? v.toDouble() : null;

/// The `note` off a metric envelope, when there is one and it is prose.
///
/// `(x as Map?)?['note'] as String?` was two unguarded casts on the ABSENCE
/// branch — the one that renders for every account that has no learned sleep
/// need yet, which is the widest audience this screen has.
String? _noteOf(Object? envelope) {
  if (envelope is! Map) return null;
  final note = envelope['note'];
  return note is String ? note : null;
}

/// [hm] in the display language, keeping a sign for a negative figure.
String _hm(double minutes) => '${minutes.round() < 0 ? '−' : ''}${hm(minutes.abs())}';

/// A label and a sentence. Used by journal findings and habit effects, both of
/// which genuinely have only those two things.
///
/// It is NOT the readiness driver row any more — that claim ("the glass box
/// does not emit per-driver point contributions") was wrong, and it is what
/// kept "What charged and drained you" printing two bare words. The breakdown
/// carries a weight, a signed contribution and a spread gate per input, and
/// the baselines block carries the reading, the centre, the spread and the MDC.
/// See [DriverBreakdown].
class DriverRow extends StatelessWidget {
  const DriverRow({super.key, required this.label, required this.detail});

  final String label, detail;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(LucideIcons.dot, size: 18, color: p.on(C.domMind)),
          const SizedBox(width: S.x2),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: F.body.copyWith(color: p.ink)),
                if (detail.isNotEmpty)
                  Text(
                    detail,
                    style: F.over.copyWith(color: p.ink3, height: 1.4),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The pinned analytics package returns 'low'/'normal'/'elevated'/'high' —
/// English regardless of locale. Map to the localized word before display.
/// Shared with the Health tab's stress row, which printed the raw token.
String? stressLevelLabel(AppLocalizations? l, String raw) {
  switch (raw) {
    case 'low':
      return l?.wellnessStressLevelLow ?? raw;
    case 'normal':
      return l?.wellnessStressLevelNormal ?? raw;
    case 'elevated':
      return l?.wellnessStressLevelElevated ?? raw;
    case 'high':
      return l?.wellnessStressLevelHigh ?? raw;
    default:
      return raw;
  }
}

/// The days a dose is due, in the words a person would use. `DateTime.weekday`
/// values, 1 = Monday; empty means every day.
String _daysLabel(BuildContext c, List<int> days) {
  final l = AppLocalizations.of(c);
  final set = days.toSet();
  if (set.isEmpty || set.length == 7) return l?.wellnessEveryDay ?? 'Every day';
  if (set.length == 5 && !set.contains(6) && !set.contains(7)) {
    return l?.wellnessWeekdays ?? 'Weekdays';
  }
  if (set.length == 2 && set.contains(6) && set.contains(7)) {
    return l?.wellnessWeekends ?? 'Weekends';
  }
  final sorted = set.toList()..sort();
  return [for (final d in sorted) weekdayShortName(d, l)].join(', ');
}

/// Pick which weekdays a habit is expected on. Returns the selected
/// `DateTime.weekday` values (1 = Monday), an empty list for every day, or null
/// if dismissed. The same chip pattern as [pickMedSchedule]'s day row, so a
/// habit schedule and a medication schedule read identically.
Future<List<int>?> pickHabitDays(
  BuildContext c, {
  List<int> days = const [],
}) async {
  // An empty stored schedule (every day) opens with all seven lit, so turning
  // days OFF is the gesture — the same as it already looks on the strip.
  var picked = days.isEmpty ? {1, 2, 3, 4, 5, 6, 7} : days.toSet();
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  return showModalBottomSheet<List<int>>(
    context: c,
    sheetAnimationStyle: sheetMotion(c),
    backgroundColor: p.card,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      child: StatefulBuilder(
        builder: (sheet, setSheet) => SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(S.x5, 0, S.x5, S.x5),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        l?.wellnessWhichDays ?? 'Which days',
                        style: F.head.copyWith(color: p.ink),
                      ),
                    ),
                    // One tap to fill or clear the week, instead of seven. When
                    // every day is already on it clears; otherwise it selects
                    // all — the same toggle the label announces.
                    Pressable(
                      semanticLabel: picked.length == 7
                          ? (l?.wellnessClearDays ?? 'Clear')
                          : (l?.wellnessAllDays ?? 'All'),
                      onTap: () => setSheet(() {
                        if (picked.length == 7) {
                          picked.clear();
                        } else {
                          picked = {1, 2, 3, 4, 5, 6, 7};
                        }
                      }),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: S.x2, vertical: S.x1),
                        child: Text(
                          picked.length == 7
                              ? (l?.wellnessClearDays ?? 'Clear')
                              : (l?.wellnessAllDays ?? 'All'),
                          style: F.cap.copyWith(color: p.on(C.domMind)),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: S.x3),
                Wrap(
                  spacing: S.x2,
                  runSpacing: S.x2,
                  children: [
                    for (var d = 1; d <= 7; d++)
                      Semantics(
                        selected: picked.contains(d),
                        child: Pressable(
                          semanticLabel: weekdayShortName(d, l),
                          onTap: () => setSheet(() {
                            picked.contains(d)
                                ? picked.remove(d)
                                : picked.add(d);
                          }),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: S.x4,
                              vertical: S.x2,
                            ),
                            decoration: BoxDecoration(
                              color: picked.contains(d)
                                  ? p.wash(C.domMind)
                                  : p.card2,
                              borderRadius: R.rPill,
                              border: Border.all(
                                color: picked.contains(d)
                                    ? p.on(C.domMind)
                                    : p.line,
                              ),
                            ),
                            child: Text(
                              weekdayShortName(d, l),
                              style: F.cap.copyWith(
                                color: picked.contains(d)
                                    ? p.on(C.domMind)
                                    : p.ink2,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: S.x5),
                BigButton(
                  l?.actionSave ?? 'Save',
                  color: C.domMind,
                  // Nothing selected can't be saved: an empty result is stored
                  // as "every day", which is the opposite of what the cleared
                  // chips show. Clear stays available to pick a new subset.
                  onTap: picked.isEmpty
                      ? null
                      : () => Navigator.of(sheet).pop(
                            picked.length == 7
                                ? <int>[]
                                : (picked.toList()..sort()),
                          ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// Pick a time and the weekdays it repeats on. Returns null if dismissed.
///
/// One sheet for BOTH the add flow and the edit path, because a schedule the
/// user can enter but not correct is the shape of bug this replaced: the app
/// wrote seven days a week whatever the drug was, and then counted the days it
/// invented against the person taking it.
Future<MedSchedule?> pickMedSchedule(
  BuildContext c, {
  int minuteOfDay = 8 * 60,
  List<int> days = const [1, 2, 3, 4, 5, 6, 7],
  bool remind = true,
}) async {
  var minute = minuteOfDay;
  var picked = days.toSet();
  var remindMe = remind;
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  return showModalBottomSheet<MedSchedule>(
    context: c,
    sheetAnimationStyle: sheetMotion(c),
    backgroundColor: p.card,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      child: StatefulBuilder(
        builder: (sheet, setSheet) => SingleChildScrollView(child: Padding(
          padding: const EdgeInsets.fromLTRB(S.x5, 0, S.x5, S.x5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l?.wellnessWhenYouTakeIt ?? 'When you take it',
                style: F.head.copyWith(color: p.ink),
              ),
              const SizedBox(height: S.x4),
              Pressable(
                semanticLabel: l?.wellnessChangeTheTime ?? 'Change the time',
                onTap: () async {
                  final at = await showTimePicker(
                    context: sheet,
                    initialTime: TimeOfDay(
                      hour: (minute ~/ 60) % 24,
                      minute: minute % 60,
                    ),
                  );
                  if (at != null) {
                    setSheet(() => minute = at.hour * 60 + at.minute);
                  }
                },
                child: Container(
                  padding: const EdgeInsets.all(S.x4),
                  decoration: BoxDecoration(color: p.card2, borderRadius: R.rMd),
                  child: Row(
                    children: [
                      Icon(LucideIcons.clock, size: 17, color: p.ink3),
                      const SizedBox(width: S.x3),
                      Expanded(
                        child: Text(
                          formatMinuteOfDay(minute),
                          style: F.n17.copyWith(color: p.ink),
                        ),
                      ),
                      Icon(LucideIcons.chevronRight, size: 16, color: p.ink3),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: S.x4),
              Text(
                l?.wellnessWhichDays ?? 'Which days',
                style: F.over.copyWith(color: p.ink3),
              ),
              const SizedBox(height: S.x2),
              Wrap(
                spacing: S.x2,
                runSpacing: S.x2,
                children: [
                  for (var d = 1; d <= 7; d++)
                    Semantics(
                      selected: picked.contains(d),
                      child: Pressable(
                      semanticLabel: weekdayShortName(d, l),
                      onTap: () => setSheet(() {
                        picked.contains(d) ? picked.remove(d) : picked.add(d);
                      }),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: S.x4,
                          vertical: S.x2,
                        ),
                        decoration: BoxDecoration(
                          color: picked.contains(d)
                              ? p.wash(C.domMind)
                              : p.card2,
                          borderRadius: R.rPill,
                          border: Border.all(
                            color: picked.contains(d)
                                ? p.on(C.domMind)
                                : p.line,
                          ),
                        ),
                        child: Text(
                          weekdayShortName(d, l),
                          style: F.cap.copyWith(
                            color: picked.contains(d)
                                ? p.on(C.domMind)
                                : p.ink2,
                          ),
                        ),
                      ),
                    )),
                ],
              ),
              const SizedBox(height: S.x3),
              // A schedule with no days is not a schedule. Saying so beats
              // saving one that can never come due.
              Text(
                picked.isEmpty
                    ? (l?.wellnessPickAtLeastOneDay ?? 'Pick at least one day.')
                    : (l?.wellnessDueDays(_daysLabel(c, picked.toList())) ??
                        'Due ${_daysLabel(c, picked.toList()).toLowerCase()}.'),
                style: F.cap.copyWith(color: p.ink3),
              ),
              const SizedBox(height: S.x4),
              Pressable(
                semanticLabel: l?.wellnessRemindMe ?? 'Remind me',
                onTap: () => setSheet(() => remindMe = !remindMe),
                child: Container(
                  padding: const EdgeInsets.all(S.x4),
                  decoration: BoxDecoration(color: p.card2, borderRadius: R.rMd),
                  child: Row(
                    children: [
                      Icon(LucideIcons.bellRing, size: 17, color: p.ink3),
                      const SizedBox(width: S.x3),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              l?.wellnessRemindMe ?? 'Remind me',
                              style: F.body.copyWith(color: p.ink),
                            ),
                            Text(
                              l?.wellnessRemindMeSub ??
                                  'A notification, and a buzz on the band when it is connected.',
                              style: F.cap.copyWith(color: p.ink3),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: S.x3),
                      OnOffSwitch(on: remindMe),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: S.x4),
              BigButton(
                l?.actionSave ?? 'Save',
                color: C.domMind,
                onTap: picked.isEmpty
                    ? null
                    : () => Navigator.of(sheet).pop(
                        MedSchedule(minute, picked.toList()..sort(),
                            remind: remindMe),
                      ),
              ),
            ],
          ),
        )),
      ),
    ),
  );
}

class _SheetAction extends StatelessWidget {
  const _SheetAction(this.icon, this.title, {this.sub = '', this.onTap});
  final IconData icon;
  final String title;
  final String sub;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Pressable(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: S.x5, vertical: S.x3),
        child: Row(
          children: [
            Icon(icon, size: 17, color: p.ink3),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: F.body.copyWith(color: p.ink)),
                  if (sub.isNotEmpty)
                    Text(sub, style: F.cap.copyWith(color: p.ink3)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One scheduled dose. A slot still ahead of you reads as upcoming, never as a
/// miss — that distinction is the whole reason `taken_ts` is nullable.
class MedRow extends StatelessWidget {
  const MedRow({super.key, required this.slot, this.onTap, this.onMore});

  final MedSlot slot;
  final VoidCallback? onTap;

  /// Everything that is not "I took it": skip, reschedule, remove. Null hides
  /// the control. There is no long-press or swipe here on purpose — `Pressable`
  /// is the app's only gesture, so a second action needs a second target.
  final VoidCallback? onMore;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final taken = slot.state == DoseState.taken;
    return Pressable(
      onTap: onTap,
      semanticLabel: l?.wellnessMedAtTime(slot.def.label, slot.timeLabel) ??
          '${slot.def.label} at ${slot.timeLabel}',
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x3),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: p.wash(C.blue),
                borderRadius: R.rMd,
              ),
              child: Icon(LucideIcons.pill, size: 17, color: p.on(C.blue)),
            ),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    slot.def.label,
                    style: F.body.copyWith(color: taken ? p.ink3 : p.ink),
                  ),
                  Text(
                    '${slot.def.doseValue == null && slot.def.doseUnit.isEmpty ? (l?.wellnessDoseAsDirected ?? 'As directed') : slot.def.doseLabel}'
                    ' · ${slot.timeLabel} · '
                    '${_stateLabel(l, slot.state)}',
                    style: F.over.copyWith(color: p.ink3),
                  ),
                ],
              ),
            ),
            if (onMore != null)
              Pressable(
                semanticLabel:
                    l?.wellnessMoreForMed(slot.def.label) ??
                        'More for ${slot.def.label}',
                onTap: onMore,
                child: Padding(
                  padding: const EdgeInsets.only(right: S.x3),
                  child: Icon(LucideIcons.ellipsis, size: 18, color: p.ink3),
                ),
              ),
            _Check(on: taken, onTap: null),
          ],
        ),
      ),
    );
  }

  static String _stateLabel(AppLocalizations? l, DoseState s) => switch (s) {
    DoseState.taken => l?.wellnessStateTaken ?? 'taken',
    DoseState.skipped => l?.wellnessStateSkipped ?? 'skipped',
    DoseState.missed => l?.wellnessStateNotTaken ?? 'not taken',
    DoseState.upcoming => l?.wellnessStateDueLater ?? 'due later',
  };
}

class _Check extends StatelessWidget {
  const _Check({this.name, required this.on, required this.onTap});
  final String? name;
  final bool on;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final box = AnimatedContainer(
      duration: motion(c, Motion.base),
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: on ? p.fill(C.green) : p.card2,
        border: on ? null : Border.all(color: p.line, width: 1.6),
      ),
      child: on
          ? Icon(LucideIcons.check, size: 15, color: p.inkOnFill)
          : const SizedBox.shrink(),
    );
    if (onTap == null) return box;
    final l = AppLocalizations.of(c);
    return Pressable(
      semanticLabel: [
        ?name,
        on ? (l?.actionDone ?? 'Done') : (l?.wellnessMarkDone ?? 'Mark done'),
      ].join(', '),
      onTap: onTap,
      child: box,
    );
  }
}

/// The trailing [days]-day window the Habits strip shows, oldest first and
/// ending on the LOG day [endDay] (`_load` reads history over the same window,
/// `dayLabelBefore(logDate, days - 1)`; the log day, not the wall-clock date,
/// because ticks land on it and it lags midnight until the rollover hour).
/// Day arithmetic, so a DST day still lands on the right calendar date.
List<String> habitWindowDates(String endDay, int days) => [
      for (var i = days - 1; i >= 0; i--) dayLabelBefore(endDay, i) ?? endDay,
    ];

/// The fortnight of a habit as a row of tappable day cells — oldest first,
/// today last. Tapping any day backfills (or clears) that day, so forgetting to
/// tick the day of is recoverable. The big number is how many of the window's
/// days are done; the strip length is the window.
class _HabitStrip extends StatelessWidget {
  const _HabitStrip({
    required this.days,
    required this.label,
    required this.color,
    required this.onToggle,
  });

  /// Oldest first, today last — [habitWindowDates] order. `scheduled` is
  /// whether the habit is due that weekday; unscheduled days are shown muted
  /// and counted toward neither the numerator nor the denominator.
  final List<({String date, bool done, bool scheduled})> days;
  final String label;
  final Color color;

  /// `done` is that day's current state, so the handler toggles it.
  final void Function(String date, bool done) onToggle;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    // Count only the days the habit is actually due on, so a Mon/Wed/Fri habit
    // reads "3 / 3", not "3 / 14". An every-day habit has every day scheduled,
    // so this is unchanged for it.
    final have = days.where((d) => d.scheduled && d.done).length;
    final n = days.where((d) => d.scheduled).length;
    // The strip still spans the whole window; only the count is schedule-aware.
    final len = days.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text.rich(TextSpan(
          text: '$have',
          style: F.n24.copyWith(color: p.ink),
          children: [
            TextSpan(text: ' / $n', style: F.cap.copyWith(color: p.ink3)),
          ],
        )),
        const SizedBox(height: S.x2),
        Row(
          children: [
            for (var i = 0; i < len; i++)
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(right: i == len - 1 ? 0 : 2),
                  child: _HabitCell(
                    done: days[i].done,
                    today: i == len - 1,
                    scheduled: days[i].scheduled,
                    color: color,
                    // Reuses the header tick's own strings rather than adding
                    // new ones; the day label names which date a tap writes.
                    semanticLabel: DateFormat.MMMEd(l?.localeName)
                        .format(DateTime.parse(days[i].date)),
                    onTap: () => onToggle(days[i].date, days[i].done),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: S.x2),
        Text(label, style: F.cap.copyWith(color: p.ink3)),
      ],
    );
  }
}

class _HabitCell extends StatelessWidget {
  const _HabitCell({
    required this.done,
    required this.today,
    required this.scheduled,
    required this.color,
    required this.semanticLabel,
    required this.onTap,
  });
  final bool done;
  final bool today;

  /// Whether the habit is due this weekday. An unscheduled day is drawn as a
  /// thinner, faded bar so the strip's rhythm (which days it is due on) is
  /// visible, while staying tappable for a backfill on a day off.
  final bool scheduled;
  final Color color;
  final String semanticLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final bar = AnimatedContainer(
      duration: motion(c, Motion.base),
      height: scheduled ? 10 : 4,
      decoration: BoxDecoration(
        color: done
            ? p.on(color)
            : (scheduled ? p.track : p.track.withValues(alpha: 0.4)),
        borderRadius: const BorderRadius.all(Radius.circular(3)),
        // Today reads as an outlined cell until it is ticked, so the current
        // day is findable in the strip without a separate marker.
        border:
            today && !done ? Border.all(color: p.on(color), width: 1.4) : null,
      ),
    );
    // Fourteen cells share the row, so each is only ~20 px wide — under the
    // 44 pt target minimum on width, which the grid cannot help. Make up for it
    // on HEIGHT: a 44 px-tall hit box with the 10 px bar centred, so the target
    // is a comfortable size even where it is narrow.
    final cell = SizedBox(
      height: 44,
      child: Center(child: bar),
    );
    return Semantics(
      checked: done,
      child: Pressable(semanticLabel: semanticLabel, onTap: onTap, child: cell),
    );
  }
}

// ══════════════════ WHAT YOU LOG, AGAINST YOUR NUMBERS ══════════════════
//
// MIND-01 (dose response), MIND-04 (habits), MT-06 (caffeine timing),
// MT-07 (alcohol phrasing) and MIND-12 (weekday) all answer the same question
// from the same place, so they are one screen behind one tap rather than five
// cards competing on the Habits tab.
//
// EVERYTHING HERE IS ASSOCIATION ON YOUR OWN DAYS. Never cause, never a
// recommendation, never a nudge. The confound is total and stated: the days you
// do a thing are days you were already that kind of day.
//
// The empty state is the DEFAULT outcome, not an error. 9 built-in numeric
// fields × 4 outcomes is 36 simultaneous tests, so a per-test gate manufactures
// about two findings per user out of pure noise; analytics corrects the whole
// grid with Benjamini-Hochberg and most people will see nothing. A screen that
// cannot say "nothing separated itself" is a screen that will invent something.

class JournalFindings extends StatefulWidget {
  /// Non-null skips the repository, the way every other detail screen here
  /// takes its fixture.
  final List<Map<String, dynamic>>? rows;
  final Map<String, dynamic>? weekday;

  const JournalFindings({super.key, this.rows, this.weekday});

  @override
  State<JournalFindings> createState() => _JournalFindingsState();
}

typedef _Findings = ({
  List<Map<String, dynamic>> rows,
  Map<String, dynamic> weekday,
});

/// Vitals only hides scores, so the weekday test runs on HRV, not recovery.
class _JournalFindingsState extends DetailState<JournalFindings, _Findings> {
  // The findings card with nothing found yet: no row or weekday figure is
  // carried over.
  @override
  _Findings shape(_Findings? last) => (rows: const [], weekday: const {});

  _JournalFindingsState() : super('journal-findings');

  @override
  _Findings? get handed => widget.rows == null
      ? null
      : (rows: widget.rows!, weekday: widget.weekday ?? const {});

  String get _series => VitalsOnlyMode.instance.on ? 'rmssd' : 'readiness';

  @override
  List<Object> get filters => [_series];

  @override
  void initState() {
    super.initState();
    VitalsOnlyMode.instance.addListener(_onVitalsOnly);
  }

  @override
  void dispose() {
    VitalsOnlyMode.instance.removeListener(_onVitalsOnly);
    super.dispose();
  }

  void _onVitalsOnly() {
    if (widget.rows != null) {
      setState(() {});
    } else {
      load(LoadCause.filter);
    }
  }

  @override
  Future<_Findings> read(LocalRepository repo) async {
    final key = _series;
    final insights = await repo.getJournalInsights(range: '90d');
    final weekday = await repo.getWeekdayEffect(key: key);
    return (
      rows: [
        for (final e in (insights['numeric_insights'] as List? ?? const []))
          if (e is Map) e.cast<String, dynamic>(),
      ],
      weekday: {...weekday, 'key': key},
    );
  }

  @override
  Widget detail(BuildContext c, _Findings? data) {
    final l = AppLocalizations.of(c);
    final title = l?.wellnessWhatYouLogScreenTitle ?? 'What you log';
    if (Shown.failed(c, model.key)) {
      return detailScaffold(c, title, [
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
    return detailScaffold(c, title, [
      detailRegion<_Findings>(c, model.key,
          value: data,
          shape: () => shape(model.last),
          body: (data) => _findings(c, data)),
    ]);
  }

  Widget _findings(BuildContext c, _Findings data) {
    final l = AppLocalizations.of(c);
    // Vitals only: a finding against a score (recovery) goes; the ones
    // against HRV, resting HR and sleep efficiency stay in its place.
    final rows = [
      for (final r in data.rows)
        if (!VitalsOnlyMode.instance.hides('${r['outcome']}')) r,
    ];
    final doses = [
      for (final r in rows)
        if (r['binary'] != true) r,
    ];
    final habits = [
      for (final r in rows)
        if (r['binary'] == true) r,
    ];
    // A fixture's weekday result carries no key: it is the recovery test.
    final weekdayKey = '${data.weekday['key'] ?? 'readiness'}';
    // Held, the cards stand in with no claim on them: the analysis has not
    // said that nothing separated or that no weekday stands out.
    final held = Shown.placeholder(c, model.key);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SizedBox(height: S.x2),
      if (rows.isEmpty)
        StatusCard(
          held
              ? ''
              : l?.wellnessNothingSeparatedTitle ??
                  'Nothing separated itself yet',
          held
              ? ''
              : VitalsOnlyMode.instance.on
              ? (l?.wellnessNothingSeparatedBodyVitals ??
                  'Everything you log is tested against your HRV, resting '
                      'heart rate and sleep efficiency. Nothing has cleared '
                      'the bar yet.')
              : (l?.wellnessNothingSeparatedBody ??
                  'Everything you log is tested against your recovery, HRV, '
                      'resting heart rate and sleep efficiency. Nothing has '
                      'cleared the bar yet.'),
          icon: LucideIcons.scatterChart,
        )
      else ...[
        if (habits.isNotEmpty)
          Section(
            l?.wellnessTheDaysYouDidIt ?? 'The days you did it',
            _list(c, habits),
          ),
        if (doses.isNotEmpty)
          Section(
            l?.wellnessHowMuchAndWhatFollowed ?? 'How much, and what followed',
            _list(c, doses),
          ),
        const SizedBox(height: S.x2),
        Text(
          l?.wellnessLinkNeverCause ??
              'A link, never a cause.',
          style: F.over.copyWith(color: P.of(c).ink3, height: 1.5),
        ),
      ],
      // A recovery result is never shown in Vitals only, even for the
      // moment before the HRV re-run lands.
      if (!VitalsOnlyMode.instance.hides(weekdayKey))
        Section(
          l?.wellnessWhichDayOfWeek ?? 'Which day of the week',
          held
              ? StatusCard('', '', icon: LucideIcons.calendarDays)
              : _weekdayCard(c, data.weekday, hrv: weekdayKey == 'rmssd'),
        ),
    ]);
  }

  Widget _list(BuildContext c, List<Map<String, dynamic>> rows) {
    final l = AppLocalizations.of(c);
    return Surface(
      pad: const EdgeInsets.symmetric(horizontal: S.x4),
      child: Column(
        children: [
          for (final r in rows)
            DriverRow(label: _headline(l, r), detail: _detail(l, r)),
        ],
      ),
    );
  }

  // ── copy ────────────────────────────────────────────────────────────────

  /// MT-07's whole change: the outcome's own units on the days she logged it,
  /// not a rank correlation read out loud. "On the 11 nights you logged
  /// alcohol, your resting HR ran 6 bpm higher" is the same finding the rho
  /// carried and a sentence a person can check against their own memory.
  String _headline(AppLocalizations? l, Map<String, dynamic> r) {
    // A custom field's name is the user's own, never translated.
    final label = (r['field_label'] ?? '').toString();
    final field = '${r['field']}'.startsWith('custom_')
        ? label
        : localizedText(l, label);
    final outcome = localizedText(l, (r['outcome_label'] ?? '').toString());
    final unit = localizedText(l, (r['unit'] ?? '').toString());
    if (r['binary'] == true) {
      final delta = (r['delta'] as num?)?.toDouble() ?? 0;
      final direction = delta > 0
          ? (l?.wellnessHigher ?? 'higher')
          : (l?.wellnessLower ?? 'lower');
      final n = '${r['n_with']}';
      final amount = _amount(delta.abs(), unit);
      return l?.wellnessHeadlineBinary(n, field, outcome, amount, direction) ??
          'On the $n days you logged $field, $outcome ran $amount $direction';
    }
    final n = '${r['n']}';
    final slope = (r['slope_per_unit'] as num?)?.toDouble();
    final rho = (r['rho'] as num?)?.toDouble() ?? 0;
    final (per, step) = _perUnit(l, r);
    // Under .05 [_amount] prints 0.0, which reads as no effect.
    if (slope == null || (slope * per).abs() < .05) {
      final sign = slope == null || slope == 0 ? rho : slope;
      final direction = sign > 0
          ? (l?.wellnessHigher ?? 'higher')
          : (l?.wellnessLower ?? 'lower');
      return l?.wellnessHeadlineNoSlope(n, field, direction, outcome) ??
          'On the $n days you logged $field, more of it went with '
              '$direction $outcome';
    }
    final direction = slope > 0
        ? (l?.wellnessHigher ?? 'higher')
        : (l?.wellnessLower ?? 'lower');
    final amount = _amount((slope * per).abs(), unit);
    return l?.wellnessHeadlineSlope(n, field, outcome, amount, direction, step) ??
        'On the $n days you logged $field, $outcome ran '
            '$amount $direction per $step';
  }

  /// MIND-02 — WHICH NIGHT this row is about.
  ///
  /// Outcomes labelled with a date come from the night that ENDED on that
  /// morning, while the journal row is written at bedtime and describes the
  /// daytime. So analytics pairs each field at its own lag: behaviour (coffee,
  /// alcohol, water, steps) lands on the night that FOLLOWS, and a
  /// retrospective self-report (mood, sleep quality, soreness) already
  /// describes the night that just finished. It is never a blanket shift — the
  /// two kinds point in opposite directions and one constant breaks half of
  /// them.
  ///
  /// Said out loud on every row, because the alignment changed underneath
  /// findings people had already read, and a finding that quietly means a
  /// different night is a different finding.
  String _alignment(AppLocalizations? l, Map<String, dynamic> r) {
    // Read from the same constant analytics paired on, so the sentence cannot
    // drift away from the arithmetic.
    final lag = journalFieldLag((r['field'] ?? '').toString());
    if (lag == null) {
      return l?.wellnessMatchedSameDay ?? 'Matched against the same day\'s numbers.';
    }
    return lag > 0
        ? (l?.wellnessMatchedNightFollowed ??
            'Matched against the night that followed.')
        : (l?.wellnessMatchedNightEnded ??
            'Matched against the night that ended that morning.');
  }

  String _detail(AppLocalizations? l, Map<String, dynamic> r) {
    final when = _alignment(l, r);
    if (r['binary'] == true) {
      final n = '${r['n_without']}';
      final against = l?.wellnessAgainstDaysYouDidNot(n) ??
          'Against the $n days you did not';
      return '$against. $when';
    }
    // MT-06's own ceiling, said where the finding is: `at_min` is the LAST
    // occurrence, so timing cannot tell two coffees from five, and a late
    // stressful day produces both the late coffee and the bad night.
    if (r['field'] == 'caffeine_last_min') {
      return '$when ${l?.wellnessCaffeineCaveat ?? 'This counts only your last caffeine of the day, so two cups and five look the same. A long, stressful day can bring both late coffee and a poor night.'}';
    }
    return when;
  }

  /// How to say one step of this field. Minutes-past-midnight is unreadable per
  /// minute, so caffeine timing is stated per HOUR later — a slope, never a
  /// cutoff time, which is a threshold read off a dozen self-reported points.
  /// Millilitres, milligrams and minutes are stated per ordinary amount: the
  /// effect of one of them rounds to nothing.
  (double, String) _perUnit(AppLocalizations? l, Map<String, dynamic> r) {
    if (r['field'] == 'caffeine_last_min') {
      return (60.0, l?.wellnessHourLater ?? 'hour later');
    }
    final u = (r['field_unit'] ?? '').toString();
    final amount = switch (r['field']) {
      'water_ml' => 500,
      'caffeine_mg' => 100,
      'screens_min' => 30,
      _ => null,
    };
    if (amount != null) {
      return (amount.toDouble(), '$amount ${localizedText(l, u)}');
    }
    // Singular: the phrase is "per unit", "per mg", "per point".
    final one = u.isEmpty
        ? (l?.wellnessPointUnit ?? 'point')
        : u == 'units'
            ? (l?.wellnessUnitSingular ?? 'unit')
            // "per cup", but "per ms".
            : u.length > 2 && u.endsWith('s')
                ? u.substring(0, u.length - 1)
                : localizedText(l, u);
    return (1.0, one);
  }

  String _amount(double v, String unit) {
    final n = v >= 10 ? v.round().toString() : displayFixed(v, 1);
    return unit.isEmpty ? n : '$n $unit';
  }

  // ── MIND-12 ─────────────────────────────────────────────────────────────

  /// Two gates, and both of them refusing is the normal answer. Kruskal-Wallis
  /// across the seven groups, then a permutation test on the biggest gap — the
  /// second one is what pays for having looked at seven days and reported the
  /// worst. Without it this is a machine for manufacturing weekday
  /// superstitions.
  Widget _weekdayCard(BuildContext c, Map<String, dynamic> weekday, {required bool hrv}) {
    final l = AppLocalizations.of(c);
    if (weekday['present'] != true) {
      return StatusCard(
        l?.wellnessNotEnoughWeeksTitle ?? 'Not enough weeks yet',
        l?.wellnessNotEnoughWeeksBody ??
            'Comparing seven weekdays needs at least eight weeks of days, '
                'with five of every weekday in them.',
        icon: LucideIcons.calendarDays,
      );
    }
    if (weekday['meaningful'] != true) {
      return StatusCard(
        l?.wellnessNoDayStandsOutTitle ?? 'No day of the week stands out',
        l?.wellnessNoDayStandsOutBody ??
            'No weekday differs clearly from the others.',
        icon: LucideIcons.calendarDays,
      );
    }
    final day = (weekday['peak_weekday'] as num?)?.toInt() ?? 1;
    final delta = (weekday['peak_delta'] as num?)?.toDouble() ?? 0;
    final n = (weekday['n_by_weekday'] as Map?)?['$day'];
    final direction = delta > 0
        ? (l?.wellnessHigher ?? 'higher')
        : (l?.wellnessLower ?? 'lower');
    final weekdayPlural = _weekdayPlural(l, day);
    return Surface(
      pad: const EdgeInsets.symmetric(horizontal: S.x4),
      child: DriverRow(
        label: hrv
            ? (l?.wellnessWeekdayHeadlineHrv(
                    weekdayPlural,
                    '${delta.abs().round()}',
                    direction,
                  ) ??
                '${_weekdayName(day)}s: HRV runs '
                    '${delta.abs().round()} ms $direction than your usual')
            : (l?.wellnessWeekdayHeadline(
                    weekdayPlural,
                    '${delta.abs().round()}',
                    direction,
                  ) ??
                '${_weekdayName(day)}s: recovery runs '
                    '${delta.abs().round()} $direction than your usual'),
        detail: l?.wellnessWeekdayDetail('$n') ??
            'From $n of them. A pattern, not a cause.',
      ),
    );
  }
}

/// The localized plural weekday name ("Mondays"), for [weekday] 1 = Monday.
String _weekdayPlural(AppLocalizations? l, int weekday) {
  final fallback = '${_weekdayName(weekday)}s';
  return switch (weekday) {
    1 => l?.wellnessPluralMonday ?? fallback,
    2 => l?.wellnessPluralTuesday ?? fallback,
    3 => l?.wellnessPluralWednesday ?? fallback,
    4 => l?.wellnessPluralThursday ?? fallback,
    5 => l?.wellnessPluralFriday ?? fallback,
    6 => l?.wellnessPluralSaturday ?? fallback,
    _ => l?.wellnessPluralSunday ?? fallback,
  };
}

const _kWeekdayNames = [
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

String _weekdayName(int weekday) => _kWeekdayNames[(weekday - 1).clamp(0, 6)];

/// A habit's reminder: the time, and whether it is on. Saving with it off
/// takes the reminder away.
Future<({bool on, int minuteOfDay})?> pickHabitReminder(
  BuildContext c, {
  int minuteOfDay = 21 * 60,
  bool on = true,
}) {
  var minute = minuteOfDay;
  var remindMe = true;
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  return showModalBottomSheet<({bool on, int minuteOfDay})>(
    context: c,
    backgroundColor: p.card,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      child: StatefulBuilder(
        builder: (sheet, setSheet) => SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(S.x5, 0, S.x5, S.x5),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // With a switch below, a heading would say "Remind me" twice.
                if (!on) ...[
                  Text(
                    l?.wellnessRemindMe ?? 'Remind me',
                    style: F.head.copyWith(color: p.ink),
                  ),
                  const SizedBox(height: S.x1),
                ],
                Text(
                  l?.wellnessRemindMeSub ??
                      'A notification, and a buzz on the band when it is connected.',
                  style: F.cap.copyWith(color: p.ink3),
                ),
                const SizedBox(height: S.x4),
                // Same grammar as the alarm ("Wecker") editor: SetRows in a
                // Surface — a coloured icon chip, the value on the right, an
                // inline switch — rather than flat grey boxes, so putting a
                // habit's time looks like setting an alarm.
                Surface(
                  pad: const EdgeInsets.symmetric(horizontal: S.x4),
                  child: Column(children: [
                    SetRow(
                      LucideIcons.clock,
                      C.blue,
                      l?.logFoodTimeLabel ?? 'Time',
                      value: formatMinuteOfDay(minute),
                      chevron: false,
                      onTap: () async {
                        final at = await showTimePicker(
                          context: sheet,
                          initialTime: TimeOfDay(
                            hour: (minute ~/ 60) % 24,
                            minute: minute % 60,
                          ),
                        );
                        if (at != null) {
                          setSheet(() => minute = at.hour * 60 + at.minute);
                        }
                      },
                    ),
                    if (on) ...[
                      Divider(color: p.line, height: 1),
                      SetRow(
                        LucideIcons.bellRing,
                        C.orange,
                        l?.wellnessRemindMe ?? 'Remind me',
                        toggle: remindMe,
                        onTap: () => setSheet(() => remindMe = !remindMe),
                      ),
                    ],
                  ]),
                ),
                const SizedBox(height: S.x4),
                BigButton(
                  l?.actionSave ?? 'Save',
                  color: C.domMind,
                  onTap: () => Navigator.of(sheet)
                      .pop((on: remindMe, minuteOfDay: minute)),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

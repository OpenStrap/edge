// Cycle: one month at a time, the day she tapped under it, and the question of
// the day when there is one. Her own dates always win over an estimate.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_analytics/onehz.dart';

import '../../data/cycle_store.dart';
import '../../data/cycle_symptoms.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../profile/profile.dart' show SetRow;
import '../skeleton/guide_plot.dart' show GuidePlot;
import '../ui2.dart';
import 'cycle_rows.dart';
import 'home_screen.dart' show go;
import 'metric_detail.dart' show detailScaffold;

int _monthOf(int day) {
  final d = cycleDate(day);
  return d.year * 12 + d.month - 1;
}

int _firstOf(int month) =>
    DateTime.utc(month ~/ 12, month % 12 + 1).millisecondsSinceEpoch ~/
    Duration.millisecondsPerDay;

String _upper(String s) =>
    s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

String cycleModeName(AppLocalizations l, CycleMode m) => switch (m) {
      CycleMode.natural => l.cycleNatural,
      CycleMode.hormonal => l.cycleReproContraceptionLabel,
      CycleMode.none => l.cycleNoPeriodsNow,
      CycleMode.unsaid => l.cyclePreferNotToSay,
    };

String cycleSymptomName(AppLocalizations l, String key) => _upper(switch (key) {
      'cramps' => l.cycleSymptomCramps,
      'headache' => l.cycleSymptomHeadache,
      'bloating' => l.cycleSymptomBloating,
      'fatigue' => l.cycleSymptomFatigue,
      'low mood' => l.cycleSymptomLowMood,
      'acne' => l.cycleSymptomAcne,
      'tender breasts' => l.cycleSymptomTenderBreasts,
      'nausea' => l.cycleSymptomNausea,
      _ => key,
    });

String? cycleBleedingName(AppLocalizations l, String? key) => switch (key) {
      'spotting' => l.cycleSpotting,
      'light' => l.cycleLight,
      'medium' => l.cycleMedium,
      'heavy' => l.cycleHeavy,
      _ => null,
    };

class CycleScreen extends StatefulWidget {
  const CycleScreen({super.key, this.record, this.today, this.selected});

  /// Handed in by a test; null reads the phone.
  final CycleRecord? record;
  final int? today;

  /// The day it opens on; today when null.
  final int? selected;

  @override
  State<CycleScreen> createState() => _CycleScreenState();
}

class _CycleScreenState extends State<CycleScreen>
    with RevisionReload, CycleHolder {
  @override
  CycleRecord? get given => widget.record;
  @override
  int? get givenToday => widget.today;

  late int _sel = widget.selected ?? today;
  late int _month = _monthOf(_sel);
  bool _picking = false, _symptomsOpen = false;
  CycleRecord? _undo;

  @override
  void changedElsewhere() => setState(() => _undo = null);

  final _panel = GlobalKey();
  PageController? _pages;
  int _pagesFrom = 0;

  @override
  void dispose() {
    _pages?.dispose();
    super.dispose();
  }

  // ── months ──

  int get _minMonth {
    final now = _monthOf(today), first = view.log.periods.firstOrNull;
    // Nothing logged yet: room to find her last period.
    return first == null ? now - 3 : math.min(now, _monthOf(first.start));
  }

  int get _maxMonth {
    final now = _monthOf(today), n = view.next;
    return n == null ? now : math.max(now, _monthOf(n.last));
  }

  PageController _controller() {
    final from = _minMonth;
    _month = _month.clamp(from, _maxMonth);
    if (_pages == null || _pagesFrom != from) {
      final old = _pages;
      if (old != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
      _pagesFrom = from;
      _pages = PageController(initialPage: _month - from);
    }
    return _pages!;
  }

  void _toMonth(int month) {
    final pages = _pages;
    if (pages == null || !pages.hasClients) return;
    final to = month.clamp(_minMonth, _maxMonth) - _pagesFrom;
    Motion.enabled(context)
        ? pages.animateToPage(to,
            duration: Motion.slow, curve: Curves.easeOutCubic)
        : pages.jumpToPage(to);
  }

  // ── changes ──

  /// [next] with Undo offered.
  void _do(CycleLog next) {
    final before = record!;
    change(before.withLog(next));
    setState(() => _undo = before);
    _reveal();
  }

  void _select(int day) {
    if (_picking) {
      if (!view.log.canStart(day, today)) return;
      _picking = false;
      _do(view.log.start(day, view));
      setState(() => _sel = today);
      return;
    }
    setState(() {
      if (day != _sel) _symptomsOpen = false;
      _sel = day;
      _undo = null;
    });
    if (_monthOf(day) != _month) _toMonth(_monthOf(day));
    _reveal();
  }

  void _today() {
    setState(() {
      _sel = today;
      _undo = null;
    });
    _toMonth(_monthOf(today));
  }

  void _reveal() => WidgetsBinding.instance.addPostFrameCallback((_) {
        final at = _panel.currentContext;
        if (at == null || !at.mounted) return;
        for (final p in [
          ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        ]) {
          Scrollable.ensureVisible(at,
              duration: motion(context, Motion.slow), alignmentPolicy: p);
        }
      });

  void _symptom(String key) {
    final r = record!, day = _sel;
    final now = [...?r.symptoms[day]];
    now.contains(key) ? now.remove(key) : now.add(key);
    store(
        CycleRecord(r.log,
            symptoms: {...r.symptoms, day: now},
            nights: r.nights,
            homeDoneOn: r.homeDoneOn),
        (repo, _) => repo.toggleCycleSymptom(cycleDayLabel(day), key));
  }

  void _setMode(CycleMode to) {
    setState(() {
      _sel = today;
      _undo = null;
      _symptomsOpen = false;
    });
    change(record!.withLog(view.log.withMode(to, today)));
  }

  void _back() {
    final r = record!, t = today;
    final on = r.withLog(view.log.withMode(view.log.modeBefore, t));
    final v = on.view(t);
    setState(() => _sel = t);
    _toMonth(_monthOf(t));
    _do(v.log.canStart(t, t) ? v.log.start(t, v) : v.log);
  }

  bool _paused(int day) =>
      view.log.mode == CycleMode.none && day >= (view.log.pausedOn ?? today);

  // ── screen ──

  @override
  Widget build(BuildContext c) {
    final l = cycleL10n(c);
    return detailScaffold(c, l.wellnessTabCycle, [
      if (record == null)
        if (readFailed)
          StatusCard(l.wellnessLoadFailedTitle, l.homeLoadFailedBody,
              fix: l.homeTryAgain,
              icon: LucideIcons.databaseZap,
              onFix: reload)
        else
          const SizedBox.shrink()
      else
        ..._body(c, l),
    ]);
  }

  List<Widget> _body(BuildContext c, AppLocalizations l) {
    final p = P.of(c), v = view, t = today;
    final resting = v.log.mode == CycleMode.none;
    final (said, sub) = _headline(l);
    // Never one word alone on the last line.
    final title = said.replaceFirst(RegExp(r' (?=\S+$)'), '\u00a0');
    final asking = _picking ||
        _sel == t && (v.ask != null || v.lost || v.log.periods.isEmpty);
    // On a short phone the question would sit below the fold.
    final askFirst =
        !resting && asking && MediaQuery.sizeOf(c).height < 700;
    final panel = [
      if (resting) ...[
        if (!_paused(_sel)) ...[
          Surface(child: _readOnly(c, l)),
          const SizedBox(height: S.x3),
        ],
        _Btn(l.cycleIsBack, _back, key: _panel, card: true),
      ] else
        Surface(key: _panel, child: _day(c, l)),
      const SizedBox(height: S.x3),
    ];
    return [
      if (resting)
        Padding(
          padding: const EdgeInsets.fromLTRB(S.x1, S.x2, S.x1, 18),
          child: Row(children: [
            _Disc(LucideIcons.pause, p.on(C.orange), p.wash(C.orange)),
            const SizedBox(width: 14),
            Expanded(
                child: Text(title, style: F.t1.copyWith(color: p.ink))),
          ]),
        )
      else
        Padding(
          padding: const EdgeInsets.fromLTRB(S.x1, S.x2, S.x1, S.x4),
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: F.t1.copyWith(color: p.ink)),
                if (sub.isNotEmpty) ...[
                  const SizedBox(height: S.x1),
                  Text(sub, style: F.body.copyWith(color: p.ink2)),
                ],
              ]),
        ),
      if (askFirst) ...panel,
      _calendar(c, l),
      const SizedBox(height: S.x3),
      if (!askFirst) ...panel,
      if (!_picking)
        Surface(
          pad: const EdgeInsets.symmetric(horizontal: S.x4),
          child: Column(children: [
            SetRow(LucideIcons.slidersHorizontal, C.red,
                l.cycleWhatAppliesToYou,
                sub: cycleModeName(l, v.log.mode),
                onTap: () => go(
                    c,
                    CycleApplies(
                        mode: () => view.log.mode, onPick: _setMode))),
            if (v.log.mode == CycleMode.natural) ...[
              Divider(color: p.line, height: 1),
              SetRow(LucideIcons.calendarHeart, C.teal, l.cycleFertileAlert,
                  sub: l.cycleFertileAlertSub,
                  toggle: v.log.tellFertile,
                  onTap: () {
                setState(() => _undo = null);
                change(record!.withLog(
                    v.log.copyWith(tellFertile: !v.log.tellFertile)));
              }),
            ],
          ]),
        ),
    ];
  }

  (String, String) _headline(AppLocalizations l) {
    final v = view, n = v.next, t = today;
    final last = v.log.periods.lastOrNull;
    if (last != null && last.end == null) {
      return (
        l.cycleDayOfPeriod(t - last.start + 1),
        // Hers, so only once she has ended one.
        v.log.periods.any((p) => p.end != null && !p.guessedEnd)
            ? l.cycleUsuallyDays(v.log.usualBleeding)
            : ''
      );
    }
    if (v.log.mode == CycleMode.none) return (l.cycleNoPeriodsNow, '');
    if (last == null || v.lost) return (l.cycleYourMonth, l.cycleAddLast);
    if (n == null) return (l.cycleYourMonth, l.cycleLogNext);
    final a = cycleMd(l, n.first), b = cycleMd(l, n.last);
    if (v.daysLate > 0) {
      return (
        l.cycleLaterThanUsual(v.daysLate),
        l.cycleUsuallyBetween(a, b)
      );
    }
    if (t >= n.first) return (l.cycleAnyDay, l.cycleDateRange(a, b));
    return (l.cycleNextIn(n.first - t, n.last - t), l.cycleDateRange(a, b));
  }

  // ── the month ──

  Widget _calendar(BuildContext c, AppLocalizations l) {
    final p = P.of(c), v = view, t = today;
    final ml = MaterialLocalizations.of(c);
    final cell = MediaQuery.sizeOf(c).height < 700 ? 38.0 : S.tap;
    final pages = _controller();
    final away = _month != _monthOf(t) || _sel != t;
    final link = F.cap.copyWith(color: p.on(C.blue), fontWeight: FontWeight.w600);

    Widget arrow(IconData icon, String label, int by) {
      final on = _month + by >= _minMonth && _month + by <= _maxMonth;
      return Pressable(
        onTap: on ? () => _toMonth(_month + by) : null,
        semanticLabel: label,
        child: Icon(icon, size: 20, color: on ? p.ink : p.line),
      );
    }

    final kinds = <(CycleDayKind, bool)>{
      for (var d = _firstOf(_month); d < _firstOf(_month + 1); d++)
        if (!_paused(d)) (v.kindOf(d), v.log.isGuess(d, t)),
    };
    return Surface(
      pad: const EdgeInsets.fromLTRB(S.x3, S.x2, S.x3, 14),
      child: Column(children: [
        Row(children: [
          const SizedBox(width: 6),
          Expanded(
            child: Text(
                _upper(localizedDate(cycleDate(_firstOf(_month)), l.localeName,
                    pattern: 'yMMMM')),
                style: F.head.copyWith(color: p.ink)),
          ),
          if (away)
            Pressable(
                onTap: _today, child: Text(l.monthGridToday, style: link)),
          arrow(LucideIcons.chevronLeft, ml.previousMonthTooltip, -1),
          arrow(LucideIcons.chevronRight, ml.nextMonthTooltip, 1),
        ]),
        const SizedBox(height: S.x1),
        ExcludeSemantics(
          child: Row(children: [
            for (var i = 1; i <= 7; i++)
              Expanded(
                child: Text(ml.narrowWeekdays[i % 7],
                    textAlign: TextAlign.center,
                    textScaler: TextScaler.noScaling,
                    style: F.over.copyWith(color: p.ink3)),
              ),
          ]),
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: cell * 6,
          child: PageView.builder(
            key: ValueKey(_pagesFrom),
            controller: pages,
            itemCount: _maxMonth - _pagesFrom + 1,
            onPageChanged: (i) => setState(() => _month = _pagesFrom + i),
            itemBuilder: (c, i) => _grid(c, l, _pagesFrom + i, cell),
          ),
        ),
        if (kinds.any((k) => k.$1 != CycleDayKind.none))
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 10, 6, 0),
            child: Align(
              alignment: Alignment.topLeft,
              child: _Key([
                if (kinds.contains((CycleDayKind.period, false)))
                  (CycleDayKind.period, false),
                if (kinds.contains((CycleDayKind.period, true)))
                  (CycleDayKind.period, true),
                for (final k in [CycleDayKind.expected, CycleDayKind.fertile])
                  if (kinds.contains((k, false))) (k, false),
              ]),
            ),
          ),
      ]),
    );
  }

  Widget _grid(BuildContext c, AppLocalizations l, int month, double cell) {
    final p = P.of(c), v = view, t = today;
    final first = _firstOf(month);
    final lead = cycleDate(first).weekday - 1;
    final from = first - (lead == 0 ? 7 : lead);
    return CustomPaint(
      painter: _Runs(
        p,
        cell,
        [
          for (var i = 0; i < 42; i++)
            (
              v.kindOf(from + i),
              v.log.isGuess(from + i, t),
              _monthOf(from + i) == month
                  ? (_picking && !v.log.canStart(from + i, t) ? .25 : 1.0)
                  : (_picking && v.log.canStart(from + i, t) ? 1.0 : .45)
            )
        ],
      ),
      child: Column(children: [
        for (var w = 0; w < 6; w++)
          SizedBox(
            height: cell,
            child: Row(children: [
              for (var i = 0; i < 7; i++)
                Expanded(
                    child: _cell(c, l, from + w * 7 + i,
                        _monthOf(from + w * 7 + i) == month, cell)),
            ]),
          ),
      ]),
    );
  }

  Widget _cell(
      BuildContext c, AppLocalizations l, int day, bool inMonth, double cell) {
    final p = P.of(c), v = view, t = today;
    final kind = v.kindOf(day), guess = v.log.isGuess(day, t);
    final now = day == t, sel = day == _sel && !_picking;
    final paused = _paused(day);
    final solid = kind == CycleDayKind.period && !guess;
    final can = !_picking || v.log.canStart(day, t);
    final ink = now
        ? (solid ? p.fill(C.red) : p.bg)
        : switch (kind) {
            CycleDayKind.period => guess ? p.ink : p.inkOnFill,
            CycleDayKind.fertile => p.on(C.teal),
            CycleDayKind.expected => p.on(C.red),
            CycleDayKind.none => p.ink,
          };
    final ring = solid && now ? 28.0 : cell - 8;
    final name = _kindName(l, kind, guess);
    return Semantics(
      selected: sel,
      child: Pressable(
        onTap: paused || !can ? null : () => _select(day),
        semanticLabel: [
          localizedDate(cycleDate(day), l.localeName, weekday: true),
          if (now) l.monthGridToday,
          ?name,
        ].join(', '),
        child: ExcludeSemantics(
          child: Opacity(
            opacity: paused
                ? .38
                : _picking
                    ? (can ? 1 : .25)
                    : (inMonth ? 1 : .45),
            child: Container(
              width: ring,
              height: ring,
              alignment: Alignment.center,
              foregroundDecoration: sel && !(solid && now)
                  ? BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                          width: 2,
                          color: now
                              ? p.card
                              : solid
                                  ? p.inkOnFill
                                  : p.ink))
                  : null,
              decoration: now
                  ? BoxDecoration(
                      shape: BoxShape.circle,
                      color: solid ? p.inkOnFill : p.ink,
                      border: sel && !solid
                          ? Border.all(
                              width: 2,
                              color: p.ink,
                              strokeAlign: BorderSide.strokeAlignOutside)
                          : null)
                  : null,
              child: Text('${cycleDate(day).day}',
                  textScaler: TextScaler.noScaling,
                  style: F.body.copyWith(
                      color: ink,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      fontWeight: now || solid
                          ? FontWeight.w700
                          : kind == CycleDayKind.none
                              ? FontWeight.w500
                              : FontWeight.w600)),
            ),
          ),
        ),
      ),
    );
  }

  // ── the day under it ──

  String _dayTitle(AppLocalizations l, int day) => day == today
      ? '${l.monthGridToday}, ${cycleMd(l, day)}'
      : localizedDate(cycleDate(day), l.localeName, weekday: true);

  Widget _readOnly(BuildContext c, AppLocalizations l) {
    final v = view, r = record!, per = v.log.periodOn(_sel, today);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      ..._head(
          c,
          _dayTitle(l, _sel),
          per != null
              ? (v.log.isGuess(_sel, today)
                  ? l.cycleMaybeDayOfPeriod(_sel - per.start + 1)
                  : l.cycleDayOfPeriod(_sel - per.start + 1))
              : v.kindOf(_sel) == CycleDayKind.fertile
                  ? l.cycleFertileDay
                  : l.cycleNoPeriodOnDay),
      if (cycleBleedingName(l, v.log.bleeding[_sel]) case final b?
          when per != null)
        _Line(l.cycleBleeding, b),
      if (r.symptoms[_sel] case final s? when s.isNotEmpty)
        _Line(l.cycleSymptoms,
            s.map((k) => cycleSymptomName(l, k)).join(', ')),
    ]);
  }

  List<Widget> _head(BuildContext c, String title, [String sub = '']) {
    final p = P.of(c), l = cycleL10n(c);
    final link = F.cap.copyWith(color: p.on(C.blue), fontWeight: FontWeight.w600);
    return [
      Row(children: [
        Expanded(
            child: Semantics(
                header: true,
                child: Text(title, style: F.head.copyWith(color: p.ink)))),
        if (_picking)
          Pressable(
              onTap: () => setState(() => _picking = false),
              child: Text(l.actionCancel, style: link))
        else if (_undo case final was?)
          Pressable(
              onTap: () {
                setState(() => _undo = null);
                change(record!.undoneTo(was));
              },
              child: Text(l.cycleUndo, style: link)),
      ]),
      if (sub.isNotEmpty) Text(sub, style: F.body.copyWith(color: p.ink2)),
    ];
  }

  Widget _day(BuildContext c, AppLocalizations l) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: _dayRows(c, l));

  List<Widget> _dayRows(BuildContext c, AppLocalizations l) {
    final v = view, log = v.log, t = today, d = _sel;
    if (_picking) return _head(c, l.cycleTapStart);
    void pick() => setState(() => _picking = true);

    final ask = d == t ? v.ask : null;
    if (ask == CycleAsk.started) {
      return [
        ..._head(c, l.cycleAskStarted),
        _Btn(l.cycleYesToday, () => _do(log.start(t, v)), fill: true),
        _Two(_Btn(l.cycleStartedEarlier, pick, small: true),
            _Btn(l.workoutNotYet, () => _do(log.notYet(t)), small: true)),
      ];
    }
    if (d == t && (v.lost || log.periods.isEmpty)) {
      return [
        ..._head(c, l.cycleWhenLast),
        _Btn(l.cyclePickDate, pick, fill: true),
      ];
    }
    final per = log.periodOn(d, t);
    if (ask == CycleAsk.over) {
      return [
        ..._head(c, l.cycleAskOver, l.cycleTodayIsDay(t - per!.start + 1)),
        _Two(_Btn(l.cycleYesOver, () => _do(log.endOn(t, t)), small: true),
            _Btn(l.cycleStillGoing, () => _do(log.stillGoing(t)), small: true)),
      ];
    }

    if (per != null) {
      final n = d - per.start + 1, end = per.end ?? t;
      final guess = log.isGuess(d, t);
      final newest = identical(per, log.periods.last);
      final acts = [
        if (d == t && per.end == null)
          (l.cycleIsOver, () => _do(log.endOn(t, t)))
        else if (d < end || guess)
          (l.cycleEndedHere, () => _do(log.endOn(d, t)))
        else if (newest && per.end != null && t - per.end! <= 3)
          (l.cycleStillOn, () => _do(log.reopen(t))),
        if (d == per.start || d == end || guess)
          (l.cycleNoPeriodDay, () => _do(log.remove(d, t))),
      ];
      final said = log.bleeding[d];
      Widget tiles(List<String> keys) => ChoiceTiles<String>(
          options: [for (final k in keys) (k, cycleBleedingName(l, k)!)],
          selected: said,
          color: C.red,
          onPick: (k) => _do(log.bled(d, k)));
      return [
        ..._head(c, _dayTitle(l, d),
            guess ? l.cycleMaybeDayOfPeriod(n) : l.cycleDayOfPeriod(n)),
        const SizedBox(height: S.x3),
        Semantics(
          container: true,
          label: l.cycleBleeding,
          // Two rows when a word would break in a quarter of the width.
          child: LayoutBuilder(builder: (c, box) {
            final room = (box.maxWidth - 3 * S.x2) / 4 - 2 * S.x2 - 2;
            return kCycleBleeding.every((k) => _fits(c, l, k, room))
                ? tiles(kCycleBleeding)
                : Column(children: [
                    tiles(kCycleBleeding.sublist(0, 2)),
                    const SizedBox(height: S.x2),
                    tiles(kCycleBleeding.sublist(2)),
                  ]);
          }),
        ),
        ..._symptoms(c, l),
        if (acts.length == 2)
          _Two(_Btn(acts[0].$1, acts[0].$2, small: true),
              _Btn(acts[1].$1, acts[1].$2, small: true))
        else if (acts.length == 1)
          _Btn(acts[0].$1, acts[0].$2),
      ];
    }

    final kind = v.kindOf(d), n = v.next;
    final late = v.daysLate > 0, quiet = late || v.lost || n == null;
    final open = log.periods.lastOrNull?.end == null;
    final say = d == t && log.notYetOn == t
        ? l.cycleAskTomorrow
        : switch (kind) {
            CycleDayKind.fertile =>
              d < t ? l.cycleFertileDay : l.cycleFertileDayAhead,
            CycleDayKind.expected => d <= t
                ? l.cycleUsuallyStarts
                : open && d < n!.first
                    ? l.cycleProbablyStill
                    : l.cycleCouldStart,
            _ => d <= t
                ? l.cycleNoPeriodOnDay
                : !quiet && d > n.last
                    ? l.cycleTooFar
                    : l.cycleNothingForDay,
          };
    return [
      ..._head(c, _dayTitle(l, d), say),
      ..._symptoms(c, l),
      if (log.canExtend(d, t))
        _Btn(d == t ? l.cycleExtendToday : l.cycleExtendDay,
            () => _do(log.extendTo(d)))
      else if (log.canStart(d, t))
        _Btn(d == t ? l.cycleStartToday : l.cycleStartDay,
            () => _do(log.start(d, v)),
            fill: late && d == t),
    ];
  }

  List<Widget> _symptoms(BuildContext c, AppLocalizations l) {
    final v = view, last = v.log.periods.lastOrNull;
    // None while late: they could read as a hint.
    if (_sel > today ||
        (v.daysLate > 0 || v.lost) && _sel > (last?.end ?? today)) {
      return const [];
    }
    final p = P.of(c), on = record!.symptoms[_sel] ?? const <String>[];
    final names = on.map((k) => cycleSymptomName(l, k)).join(', ');
    return [
      const SizedBox(height: S.x2),
      _Line(
        l.cycleSymptoms,
        _symptomsOpen ? l.actionDone : (names.isEmpty ? l.nutritionAddAction : names),
        link: _symptomsOpen || names.isEmpty,
        onTap: () => setState(() => _symptomsOpen = !_symptomsOpen),
      ),
      if (_symptomsOpen)
        Wrap(spacing: S.x2, runSpacing: S.x2, children: [
          for (final k in kCycleSymptoms)
            Semantics(
              selected: on.contains(k),
              child: Pressable(
                onTap: () => _symptom(k),
                child: Container(
                  constraints: const BoxConstraints(minHeight: S.tap),
                  padding: const EdgeInsets.symmetric(
                      horizontal: 14, vertical: S.x2),
                  decoration: BoxDecoration(
                      color: on.contains(k) ? p.ink : p.card2,
                      borderRadius: R.rMd),
                  child: Align(
                    widthFactor: 1,
                    heightFactor: 1,
                    child: Text(cycleSymptomName(l, k),
                        style: F.cap.copyWith(
                            color: on.contains(k) ? p.bg : p.ink2,
                            fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
            ),
        ]),
    ];
  }
}

String? _kindName(AppLocalizations l, CycleDayKind k, bool guess) =>
    switch (k) {
      CycleDayKind.none => null,
      CycleDayKind.period => guess ? l.cycleProbablyPeriod : l.cyclePeriod,
      CycleDayKind.expected => l.cycleExpectedPeriod,
      CycleDayKind.fertile => l.cycleFertileKey,
    };

/// A day she confirmed is solid, a guessed one lighter, one still to come an
/// outline. Every mark in the screen and in the key comes from here.
Color _fillOf(P p, CycleDayKind k, bool guess) => switch (k) {
      CycleDayKind.period => guess
          ? Color.lerp(p.card, p.fill(C.red), .36)!
          : p.fill(C.red),
      CycleDayKind.fertile => p.wash(C.teal),
      _ => Colors.transparent,
    };

/// The marks behind a month's numbers, joined along each week.
class _Runs extends CustomPainter implements GuidePlot {
  _Runs(this.p, this.cell, this.days);
  final P p;
  final double cell;
  final List<(CycleDayKind, bool guess, double alpha)> days;

  @override
  Color get guideLineColor => C.red;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width / 7;
    for (var i = 0; i < days.length;) {
      final kind = days[i].$1;
      var j = i + 1;
      while (j % 7 != 0 && days[j].$1 == kind) {
        j++;
      }
      if (kind != CycleDayKind.none) {
        final top = (i ~/ 7) * cell;
        final run = RRect.fromRectAndRadius(
            Rect.fromLTRB((i % 7) * w + 3, top + 4, ((j - 1) % 7 + 1) * w - 3,
                top + cell - 4),
            const Radius.circular(18));
        for (var k = i; k < j; k++) {
          final (_, guess, alpha) = days[k];
          canvas.save();
          // Hard edges, or a seam shows where two days of a run meet.
          canvas.clipRect(Rect.fromLTWH((k % 7) * w, top, w, cell),
              doAntiAlias: false);
          final outline = kind == CycleDayKind.expected;
          final color = outline ? p.on(C.red) : _fillOf(p, kind, guess);
          canvas.drawRRect(
              outline ? run.deflate(.75) : run,
              Paint()
                ..color = color.withValues(alpha: color.a * alpha)
                ..style = outline ? PaintingStyle.stroke : PaintingStyle.fill
                ..strokeWidth = 1.5);
          canvas.restore();
        }
      }
      i = j;
    }
  }

  @override
  bool shouldRepaint(_Runs old) => true;
}

/// What the marks mean, only the ones on screen.
class _Key extends StatelessWidget {
  const _Key(this.kinds);
  final List<(CycleDayKind, bool guess)> kinds;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c), l = cycleL10n(c);
    return Wrap(spacing: S.x4, runSpacing: S.x1, children: [
      for (final (k, guess) in kinds)
        Row(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 18,
            height: 10,
            margin: const EdgeInsets.only(right: 7),
            decoration: _mark(p, k, guess),
          ),
          Flexible(
            child: Text(_kindName(l, k, guess) ?? '',
                style: F.cap.copyWith(color: p.ink2)),
          ),
        ]),
    ]);
  }
}

BoxDecoration _mark(P p, CycleDayKind k, [bool guess = false]) => BoxDecoration(
      color: _fillOf(p, k, guess),
      borderRadius: R.rPill,
      border: switch (k) {
        CycleDayKind.expected => Border.all(color: p.on(C.red), width: 1.5),
        CycleDayKind.fertile => Border.all(color: p.on(C.teal)),
        _ => null,
      },
    );

class _Btn extends StatelessWidget {
  const _Btn(this.label, this.onTap,
      {super.key, this.fill = false, this.small = false, this.card = false});
  final String label;
  final VoidCallback onTap;
  final bool fill, small, card;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Padding(
      padding: EdgeInsets.only(top: card ? 0 : small ? S.x2 : S.x3),
      child: Pressable(
        onTap: onTap,
        child: Container(
          width: double.infinity,
          constraints: const BoxConstraints(minHeight: 52),
          padding: const EdgeInsets.all(S.x2),
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: fill ? p.fill(C.red) : card ? p.card : p.card2,
              borderRadius: R.rMd,
              boxShadow: card ? p.el(1) : null),
          child: Text(label,
              textAlign: TextAlign.center,
              style: (small
                      ? F.body.copyWith(fontWeight: FontWeight.w600)
                      : F.head)
                  .copyWith(color: fill ? p.inkOnFill : p.ink)),
        ),
      ),
    );
  }
}

/// Two answers side by side, one under the other at large text.
class _Two extends StatelessWidget {
  const _Two(this.a, this.b);
  final Widget a, b;

  @override
  Widget build(BuildContext c) => bigText(c)
      ? Column(children: [a, b])
      : IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(child: a),
          const SizedBox(width: S.x2),
          Expanded(child: b),
        ]));
}

/// A name and what is said about it, or a link to say it.
class _Line extends StatelessWidget {
  const _Line(this.name, this.value, {this.link = false, this.onTap});
  final String name, value;
  final bool link;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Pressable(
      onTap: onTap,
      child: Row(children: [
        Text(name,
            style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600)),
        const SizedBox(width: S.x4),
        Expanded(
          child: Text(value,
              textAlign: TextAlign.end,
              style: link
                  ? F.cap.copyWith(
                      color: p.on(C.blue), fontWeight: FontWeight.w600)
                  : F.body.copyWith(color: p.ink2)),
        ),
      ]),
    );
  }
}

class _Disc extends StatelessWidget {
  const _Disc(this.icon, this.ink, this.fill);
  final IconData icon;
  final Color ink, fill;

  @override
  Widget build(BuildContext c) => Container(
        width: 56,
        height: 56,
        decoration: BoxDecoration(color: fill, shape: BoxShape.circle),
        child: Icon(icon, size: 26, color: ink),
      );
}

/// What applies to her, as four pictures.
class CycleApplies extends StatefulWidget {
  const CycleApplies({super.key, required this.mode, required this.onPick});
  final CycleMode Function() mode;
  final ValueChanged<CycleMode> onPick;

  @override
  State<CycleApplies> createState() => _CycleAppliesState();
}

class _CycleAppliesState extends State<CycleApplies> {
  @override
  Widget build(BuildContext c) {
    final l = cycleL10n(c);
    Widget tile(CycleMode m, IconData icon, Color tint, String say,
        List<CycleDayKind> shows,
        {String sub = ''}) {
      return _Tile(
          name: cycleModeName(l, m),
          sub: sub,
          say: say,
          icon: icon,
          tint: tint,
          shows: shows,
          on: widget.mode() == m,
          onTap: () {
            widget.onPick(m);
            setState(() {});
          });
    }

    const period = CycleDayKind.period,
        expected = CycleDayKind.expected,
        fertile = CycleDayKind.fertile;
    final tiles = [
      tile(CycleMode.natural, LucideIcons.droplet, C.red, l.cycleShowsFertile,
          const [period, fertile, expected]),
      tile(CycleMode.hormonal, LucideIcons.pill, C.purple, l.cycleShowsBleed,
          const [period, expected]),
      tile(CycleMode.none, LucideIcons.pause, C.orange, l.cycleShowsNothing,
          const [],
          sub: l.cycleNoPeriodsWho),
      tile(CycleMode.unsaid, LucideIcons.eyeOff, C.n500, l.cycleShowsPeriod,
          const [period, expected]),
    ];
    return detailScaffold(c, l.cycleWhatAppliesToYou, [
      const SizedBox(height: S.x2),
      if (bigText(c))
        for (final t in tiles) ...[t, const SizedBox(height: S.x3)]
      else
        for (var i = 0; i < 4; i += 2) ...[
          IntrinsicHeight(
            child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: tiles[i]),
                  const SizedBox(width: S.x3),
                  Expanded(child: tiles[i + 1]),
                ]),
          ),
          const SizedBox(height: S.x3),
        ],
      const SizedBox(height: S.x1),
      const _Key([(period, false), (expected, false), (fertile, false)]),
    ]);
  }
}

class _Tile extends StatelessWidget {
  const _Tile({
    required this.name,
    required this.sub,
    required this.say,
    required this.icon,
    required this.tint,
    required this.shows,
    required this.on,
    required this.onTap,
  });
  final String name, sub, say;
  final IconData icon;
  final Color tint;
  final List<CycleDayKind> shows;
  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c), ink = p.on(tint);
    Widget part(CycleDayKind k, int flex) => Expanded(
        flex: flex,
        child: shows.contains(k)
            ? Container(height: 12, decoration: _mark(p, k))
            : const SizedBox.shrink());
    return Semantics(
      checked: on,
      inMutuallyExclusiveGroup: true,
      child: Pressable(
        onTap: onTap,
        semanticLabel: [name, if (sub.isNotEmpty) sub, say].join('. '),
        child: ExcludeSemantics(
          child: Container(
            constraints: const BoxConstraints(minHeight: 196),
            padding: const EdgeInsets.all(S.x4),
            foregroundDecoration: BoxDecoration(
                borderRadius: R.rLg,
                border: on ? Border.all(color: ink, width: 2) : null),
            decoration: BoxDecoration(
                color: p.card, borderRadius: R.rLg, boxShadow: p.el(1)),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              _Disc(icon, ink, p.wash(tint)),
                              if (on)
                                Container(
                                  width: 24,
                                  height: 24,
                                  decoration: BoxDecoration(
                                      color: ink, shape: BoxShape.circle),
                                  child: Icon(LucideIcons.check,
                                      size: 15, color: p.card),
                                ),
                            ]),
                        const SizedBox(height: 14),
                        Text(name,
                            style: F.body.copyWith(
                                color: p.ink, fontWeight: FontWeight.w600)),
                        if (sub.isNotEmpty)
                          Text(sub, style: F.cap.copyWith(color: p.ink2)),
                        const SizedBox(height: 14),
                      ]),
                  Container(
                    height: 12,
                    decoration: BoxDecoration(
                        color: p.card2, borderRadius: R.rPill),
                    child: Row(children: [
                      part(CycleDayKind.period, 20),
                      const Spacer(flex: 14),
                      part(CycleDayKind.fertile, 30),
                      const Spacer(flex: 16),
                      part(CycleDayKind.expected, 20),
                    ]),
                  ),
                ]),
          ),
        ),
      ),
    );
  }
}

bool _fits(BuildContext c, AppLocalizations l, String bleeding, double room) {
  final tp = TextPainter(
    text: TextSpan(
        text: cycleBleedingName(l, bleeding),
        style: DefaultTextStyle.of(c)
            .style
            .merge(F.cap.copyWith(fontWeight: FontWeight.w600))),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(c),
  )..layout();
  final fits = tp.width <= room;
  tp.dispose();
  return fits;
}

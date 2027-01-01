// Cycle outside its own screen: the question on Home and the row in Health.
// Also what both and the Cycle screen share: reading and saving her record.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_analytics/onehz.dart';
import 'package:provider/provider.dart';

import '../../data/cycle_store.dart';
import '../../data/day_label.dart' show todayLabel;
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../state/app_state.dart';
import '../ui2.dart';
import 'cycle_screen.dart';
import 'home_screen.dart' show go, repoOf;

/// Whether she has Cycle on. False where no AppState is provided.
bool cycleOn(BuildContext c) {
  try {
    return c.select<AppState, bool>((a) => a.cycleTrackingEnabled);
  } on ProviderNotFoundException {
    return false;
  }
}

AppLocalizations cycleL10n(BuildContext c) =>
    AppLocalizations.of(c) ?? lookupAppLocalizations(const Locale('en'));

/// Today's day number. Replaced in tests.
@visibleForTesting
int Function() cycleToday = () => cycleDayOf(todayLabel());

DateTime cycleDate(int day) =>
    DateTime.utc(1970, 1, 1 + day);

/// "6 Jan", in her language's order.
String cycleMd(AppLocalizations l, int day) =>
    localizedDate(cycleDate(day), l.localeName, pattern: 'MMMd');

/// Her record, kept current and saved one change at a time.
mixin CycleHolder<T extends StatefulWidget> on State<T>, RevisionReload<T> {
  CycleRecord? record;
  bool readFailed = false;

  /// Handed in by a test or a preview; null reads the phone.
  CycleRecord? get given;
  int? get givenToday;

  int get today => givenToday ?? cycleToday();

  CycleView? _view;
  CycleRecord? _viewOf;
  CycleView get view {
    final r = record!, t = today;
    if (_view == null || !identical(_viewOf, r) || _view!.today != t) {
      _viewOf = r;
      _view = r.view(t);
    }
    return _view!;
  }

  int _saving = 0;
  Timer? _midnight;
  AppLifecycleListener? _life;

  /// Her record was changed from somewhere else: an Undo held here is stale.
  void changedElsewhere() {}

  @override
  bool get revisionReloads => given == null;

  @override
  void initState() {
    super.initState();
    record = given;
    if (given == null) {
      cycleChanged.addListener(_changed);
      reload();
    }
    if (givenToday == null) {
      _life = AppLifecycleListener(onResume: _newDay);
      _untilMidnight();
    }
  }

  @override
  void dispose() {
    cycleChanged.removeListener(_changed);
    _midnight?.cancel();
    _life?.dispose();
    super.dispose();
  }

  // What is asked and shown depends on the day, also with the app left open.
  void _untilMidnight() {
    final now = DateTime.now();
    _midnight?.cancel();
    _midnight = Timer(
        DateTime(now.year, now.month, now.day + 1).difference(now), _newDay);
  }

  void _newDay() {
    if (!mounted) return;
    setState(() {});
    _untilMidnight();
  }

  // Its own save is already on screen.
  void _changed() {
    if (_saving > 0) return;
    changedElsewhere();
    reload();
  }

  @override
  Future<void> reload() async {
    final token = beginRead(#cycle);
    final repo = repoOf(context);
    if (repo == null) return;
    try {
      final r = await repo.getCycle();
      if (stillNewest(#cycle, token) && _saving == 0) {
        setState(() {
          record = r;
          readFailed = false;
        });
      }
    } catch (_) {
      if (stillNewest(#cycle, token)) setState(() => readFailed = true);
    }
  }

  /// Show [next] and store it. A save that fails goes back to what is stored.
  Future<void> change(CycleRecord next) => store(
      next, (repo, before) => repo.saveCycle(before, next));

  Future<void> store(CycleRecord next,
      Future<void> Function(LocalRepository, CycleRecord before) write) async {
    final before = record!;
    setState(() => record = next);
    final repo = given == null ? repoOf(context) : null;
    if (repo == null) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final failed = cycleL10n(context).journalComposeSaveFailed;
    var ok = true;
    _saving++;
    try {
      await write(repo, before);
    } catch (_) {
      ok = false;
      messenger?.showSnackBar(SnackBar(content: Text(failed)));
    } finally {
      _saving--;
      // A read from before this save must not replace it.
      if (mounted) beginRead(#cycle);
    }
    if (!ok && mounted) await reload();
  }
}

/// One slim row under the rings, only while there is something to answer.
class CycleHomeRow extends StatefulWidget {
  const CycleHomeRow({super.key, this.record, this.today});
  final CycleRecord? record;
  final int? today;

  @override
  State<CycleHomeRow> createState() => _CycleHomeRowState();
}

class _CycleHomeRowState extends State<CycleHomeRow>
    with RevisionReload, CycleHolder {
  @override
  CycleRecord? get given => widget.record;
  @override
  int? get givenToday => widget.today;

  /// What she just answered, and the record before it, while Undo is up.
  (String, CycleRecord)? _answered;
  Timer? _timer;

  @override
  void changedElsewhere() => setState(() => _answered = null);

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _answer(String said, CycleLog log) {
    final before = record!;
    setState(() => _answered = (said, before));
    change(before.withLog(log, homeDoneOn: today));
    // A screen reader needs longer to reach Undo.
    final hold = MediaQuery.accessibleNavigationOf(context)
        ? Motion.undoHoldA11y
        : Motion.undoHold;
    _timer?.cancel();
    _timer = Timer(hold, () {
      if (mounted) setState(() => _answered = null);
    });
  }

  void _undo() {
    _timer?.cancel();
    final before = _answered!.$2;
    setState(() => _answered = null);
    change(record!.undoneTo(before));
  }

  void _told() => change(record!.withLog(view.log.toldFertile()));

  void _open() {
    if (view.fertileNotice != null) _told();
    go(context, const CycleScreen());
  }

  @override
  Widget build(BuildContext c) {
    final row = record == null ? null : _row(c);
    return AnimatedSize(
      duration: motion(c, Motion.slow),
      alignment: Alignment.topCenter,
      child: row == null
          ? const SizedBox(width: double.infinity)
          : Padding(padding: const EdgeInsets.only(bottom: S.x3), child: row),
    );
  }

  Widget? _row(BuildContext c) {
    final p = P.of(c);
    final l = cycleL10n(c), v = view, log = v.log, t = today;

    Widget pill(String label, VoidCallback onTap, {bool yes = false}) =>
        Pressable(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 36),
            padding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: S.x1),
            decoration: BoxDecoration(
                color: yes ? p.wash(C.red) : p.card2, borderRadius: R.rPill),
            alignment: Alignment.center,
            child: Text(label,
                style: F.cap.copyWith(
                    color: yes ? p.on(C.red) : p.ink2,
                    fontWeight: FontWeight.w600)),
          ),
        );

    Widget card(String title, String sub, List<Widget> right,
        {IconData icon = LucideIcons.droplet, Color? tint, bool door = false}) {
      final head = Pressable(
        onTap: _answered == null ? _open : null,
        child: Row(children: [
          Icon(icon, size: 18, color: tint ?? p.on(C.red)),
          const SizedBox(width: S.x3),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title,
                      style: F.body.copyWith(
                          color: p.ink, fontWeight: FontWeight.w600)),
                  if (sub.isNotEmpty)
                    Text(sub, style: F.cap.copyWith(color: p.ink2)),
                ]),
          ),
          if (door) Icon(LucideIcons.chevronRight, size: 17, color: p.ink3),
        ]),
      );
      final gap = [
        for (final w in right) ...[const SizedBox(width: S.x2), w]
      ];
      return Semantics(
        container: true,
        liveRegion: _answered != null,
        child: Surface(
          pad: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x3, S.x2),
          // Large text needs the line for the question itself.
          child: bigText(c) && right.isNotEmpty
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                      head,
                      Wrap(
                          alignment: WrapAlignment.end,
                          spacing: S.x2,
                          children: right),
                    ])
              : Row(children: [Expanded(child: head), ...gap]),
        ),
      );
    }

    if (_answered case (final said, _)?) {
      return card(said, '', [pill(l.cycleUndo, _undo)],
          icon: LucideIcons.check, tint: p.ink3);
    }
    if (log.mode == CycleMode.none || record!.homeDoneOn == t) return null;
    switch (v.ask) {
      case CycleAsk.started:
        return card(
            l.cycleHomeStarted, v.daysLate > 0 ? l.cycleHomeLater : '', [
          pill(l.workoutNotYet,
              () => _answer(l.cycleAskTomorrowShort, log.notYet(t))),
          pill(l.roughNightDrinkYes,
              () => _answer(l.cyclePeriodAdded, log.start(t, v)),
              yes: true),
        ]);
      case CycleAsk.over:
        return card(l.cycleHomeOver,
            l.cycleDayNLabel(t - log.periods.last.start + 1), [
          pill(l.workoutNotYet,
              () => _answer(l.cycleAskTomorrowShort, log.stillGoing(t))),
          pill(l.roughNightDrinkYes,
              () => _answer(l.cyclePeriodEnded, log.endOn(t, t)),
              yes: true),
        ]);
      case null:
    }
    final last = log.periods.lastOrNull;
    if (last != null && last.end == null && (log.bleeding[t] ?? '').isEmpty) {
      return card(l.cycleDayOfPeriod(t - last.start + 1), l.cycleAddBleeding,
          const [],
          door: true);
    }
    if (v.fertileNotice case final f?) {
      return card(
          f.first == t ? l.cycleFertileToday : l.cycleFertileStarted,
          l.cycleFertileEstimate(cycleMd(l, f.first), cycleMd(l, f.last)),
          [pill(l.settingsOk, _told)],
          icon: LucideIcons.calendarHeart,
          tint: p.on(C.teal));
    }
    return null;
  }
}

/// One more row in the Health list. It sits beside body numbers, so a late
/// period is not mentioned here.
class CycleHealthRow extends StatefulWidget {
  const CycleHealthRow({super.key, this.record, this.today});
  final CycleRecord? record;
  final int? today;

  @override
  State<CycleHealthRow> createState() => _CycleHealthRowState();
}

class _CycleHealthRowState extends State<CycleHealthRow>
    with RevisionReload, CycleHolder {
  @override
  CycleRecord? get given => widget.record;
  @override
  int? get givenToday => widget.today;

  @override
  Widget build(BuildContext c) {
    final l = cycleL10n(c), t = today;
    var sub = '', value = '', unit = '';
    if (record != null) {
      final v = view, n = v.next, last = v.log.periods.lastOrNull;
      if (last != null && last.end == null) {
        sub = l.cyclePeriod;
        value = l.cycleDayNLabel(t - last.start + 1);
      } else if (v.log.mode == CycleMode.none) {
        sub = l.cycleNoPeriodsNow;
      } else if (n == null || v.lost || v.daysLate > 0) {
        sub = l.cycleYourMonth;
      } else {
        sub = l.cycleNextPeriod;
        final soon = t >= n.first;
        value = soon ? l.cycleAnyDayShort : '${n.first - t}–${n.last - t}';
        unit = soon ? '' : l.cycleUnitDays;
      }
    }
    return MetricRow(LucideIcons.calendarHeart, C.pink, l.wellnessTabCycle,
        value,
        sub: sub, unit: unit, onTap: () => go(c, const CycleScreen()));
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../../compute/manual_session.dart'
    show
        kMaxManualWorkoutSec,
        ManualWindowException,
        SessionSpan;
import '../../compute/nap_edits.dart';
import '../../models/activity_suggestion.dart';
import '../../state/prefs.dart';
import '../../theme/theme_switcher.dart' show themedRoute;
import '../activity/catalogue.dart';
import '../profile/profile.dart' show SetRow;
import '../../data/local_repository.dart';
import '../skeleton/shown.dart';
import '../ui2.dart';
import 'home_screen.dart';
import 'log_workout.dart';
import 'workout_screen.dart' show mostUsedActivities;

/// Whether [run] (oldest first, two or more) can be joined into one workout
/// from the review list: all workouts, each starting at or after the one before
/// ends and at most [kMergeMaxGapSec] after it, and the joined window still a
/// length a workout can be saved with. Not while a pending nap in [pending]
/// overlaps the joined window: the merge would not retire it, and the nap could
/// then never be confirmed over the saved workout. Not while a session in
/// [saved] sits in the joined window either: the save would refuse the overlap.
///
/// ponytail: a confirmed nap in the gap is not checked here (the screen holds
/// no saved naps); the store refuses that save with its own message.
bool canMergeWorkouts(
  List<ActivitySuggestion> run, {
  Iterable<ActivitySuggestion> pending = const [],
  Iterable<SessionSpan> saved = const [],
}) {
  if (run.length < 2 || run.any((s) => s.kind != ActivityKind.workout)) {
    return false;
  }
  for (var i = 1; i < run.length; i++) {
    final gap = run[i].startTs - run[i - 1].endTs;
    if (gap < 0 || gap > kMergeMaxGapSec) return false;
  }
  final (start, end) = (run.first.startTs, run.last.endTs);
  return end - start <= kMaxManualWorkoutSec &&
      !pending.any((p) =>
          // A nap the merge would not retire, or another pending workout it
          // would swallow (the store refuses that).
          (p.kind == ActivityKind.nap ||
              (p.kind == ActivityKind.workout &&
                  !run.any((r) => r.id == p.id))) &&
          p.startTs < end &&
          p.endTs > start) &&
      !saved.any((s) => s.startSec < end && s.endSec > start);
}

/// The joined run after tapping the link between list rows [k] and [k] + 1,
/// given the run now joined as rows [run].$1..[run].$2 (the list is newest
/// first). Null is nothing joined. A link off the run starts a new pair; one
/// next to it extends it; an end link drops that end; a link inside it keeps
/// the part above.
(int, int)? joinedAfterTap(int k, (int, int)? run) {
  final (int, int) next;
  if (run case (final top, final bottom)) {
    if (k >= top && k + 1 <= bottom) {
      next = k == top
          ? (top + 1, bottom)
          : k + 1 == bottom
              ? (top, bottom - 1)
              : (top, k);
    } else if (k + 1 == top) {
      next = (k, bottom);
    } else if (k == bottom) {
      next = (top, k + 1);
    } else {
      next = (k, k + 1);
    }
  } else {
    next = (k, k + 1);
  }
  return next.$1 < next.$2 ? next : null;
}

class DetectedActivitiesScreen extends StatefulWidget {
  const DetectedActivitiesScreen({super.key, this.focusId, this.preloaded})
      : only = null,
        onChanged = null;

  /// The same list with no page around it, for one [kind], inside the screen
  /// that logs that kind by hand. Draws nothing while nothing waits.
  const DetectedActivitiesScreen.inline(ActivityKind kind,
      {super.key, this.preloaded, this.onChanged})
      : only = kind,
        focusId = null;

  final String? focusId;
  final List<ActivitySuggestion>? preloaded;
  final ActivityKind? only;

  /// A row was answered, so what the screen around this list read is stale.
  final VoidCallback? onChanged;
  @override
  State<DetectedActivitiesScreen> createState() =>
      _DetectedActivitiesScreenState();
}

/// The count lets the review queue reserve space before its rows arrive.
class _DetectedLoad extends ChangeNotifier implements SectionSource {
  static const key = #detectedProposals;
  static final _about = About.undated('detected-proposals');
  SectionState<List<ActivitySuggestion>> _state =
      SectionUnread(_about, LoadCause.initial);
  int _token = 0;
  bool _disposed = false;

  @override
  SectionState<Object?>? section(Object k) => k == key ? _state : null;
  List<ActivitySuggestion>? get items => switch (_state) {
        SectionValue(:final data) => data,
        _ => null,
      };

  Future<void> refresh(LoadCause cause, LocalRepository? repo,
      List<ActivitySuggestion>? preloaded) async {
    final token = ++_token;
    bool newest() => !_disposed && token == _token;
    try {
      if (preloaded == null) {
        int? count;
        try {
          count = await repo!.pendingActivityCount();
        } catch (_) {
          count = null; // A failed count is unknown, never zero.
        }
        if (!newest()) return;
        _set(SectionUnread(_about, cause, rows: count));
      }
      final items = preloaded ?? await repo!.pendingActivities();
      if (!newest()) return;
      _set(SectionValue(_about, cause, items));
    } catch (_) {
      if (newest()) _set(SectionFailed(_about, cause));
    }
  }

  void _set(SectionState<List<ActivitySuggestion>> state) {
    _state = state;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class _DetectedActivitiesScreenState extends State<DetectedActivitiesScreen>
    with RevisionReload {
  final _model = _DetectedLoad();
  bool _busy = false;
  // Saved sessions, so the merge link is not offered over one. Best-effort:
  // empty until read, and the store re-checks on save anyway.
  List<SessionSpan> _saved = const [];
  // The workouts joined for a merge, by id in list order. Kept across reloads
  // and dropped by [_joined] once they no longer sit together or can merge.
  List<String> _run = const [];
  final _focusKey = GlobalKey();
  bool _focused = false;
  // What this user does most, offered on a workout with no known sport.
  List<Activity> _sports = const [];
  @override
  void initState() {
    super.initState();
    _load(LoadCause.initial);
  }

  Future<void> _loadSports() async {
    final used = await mostUsedActivities();
    if (mounted) setState(() => _sports = used.take(3).toList());
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  @override
  void reload() {
    if (!_busy) _load(LoadCause.background);
  }

  Future<void> _load(LoadCause cause) async {
    // With every reload: a workout just saved changes what is used most.
    if (widget.only != ActivityKind.nap) unawaited(_loadSports());
    final repo = repoOf(context);
    await _model.refresh(cause,
        widget.preloaded == null ? repo : null, widget.preloaded);
    try {
      final saved = await repo?.savedSessionSpans();
      if (saved != null && mounted) _saved = saved;
    } catch (_) {/* keep the last read; the save re-checks */}
    final items = _model.items;
    if (!mounted || items == null) return;
    setState(() {}); // _saved may have changed
    if (!_focused && items.any((s) => s.id == widget.focusId)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final target = _focusKey.currentContext;
        if (target != null) {
          _focused = true;
          Scrollable.ensureVisible(target);
        }
      });
    }
  }

  Future<void> _act(
    ActivitySuggestion s, {
    bool discard = false,
    int? start,
    int? end,
    Activity? sport,
  }) async {
    if (_busy) return;
    final repo = repoOf(context);
    if (repo == null) return;
    final l = AppLocalizations.of(context);
    if (discard) {
      // A discard wins over every re-detection and nothing restores it.
      final ok = await confirmRemove(context,
          title: s.isSecondSleep
              ? (l?.activityDiscardSleepTitle ?? 'Not a sleep?')
              : s.kind == ActivityKind.nap
              ? (l?.activityDiscardNapTitle ?? 'Not a nap?')
              : (l?.activityDiscardWorkoutTitle ?? 'Not a workout?'),
          body: l?.activityDiscardBody ?? 'It will not be suggested again.',
          remove: l?.activityDiscardConfirm ?? 'Discard');
      if (!ok || !mounted || _busy) return;
    }
    setState(() => _busy = true);
    String? error;
    try {
      if (discard) {
        await repo.discardActivity(s);
      } else {
        await repo.confirmActivity(
          s,
          startTs: start,
          endTs: end,
          workoutType: (sport ?? activityByName(s.sport))?.typeKey ?? 'other',
        );
      }
    } on ActivityReviewException catch (e) {
      error = reviewMessage(e, l);
    } on ManualWindowException catch (e) {
      // toString() carries the class name; the card shows only the reason.
      error = windowMessage(e.error, l);
    } catch (_) {
      // Anything else (database, health export) has no copy fit for a person.
      error = l?.logWorkoutCouldNotSave ?? 'Could not save that — try again.';
    }
    if (!mounted) return;
    setState(() => _busy = false);
    bumpInsights(context);
    widget.onChanged?.call();
    await _load(LoadCause.background);
    // A snackbar, not the card at the top of the list: the tapped row can be
    // scrolled far below it.
    if (mounted && error != null) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(error)));
    }
  }

  Future<void> _edit(ActivitySuggestion s) async {
    final l = AppLocalizations.of(context);
    if (s.kind == ActivityKind.workout) {
      await Navigator.of(context).push<bool>(
        themedActivityRoute(
          LogWorkout(
            suggestion: s,
            start: DateTime.fromMillisecondsSinceEpoch(s.startTs * 1000),
            end: DateTime.fromMillisecondsSinceEpoch(s.endTs * 1000),
            activity: activityByName(s.sport),
            title: l?.activityEditWorkout ?? 'Edit workout',
          ),
        ),
      );
      if (mounted) widget.onChanged?.call();
      if (mounted) await _load(LoadCause.background);
    } else {
      final result = await Navigator.of(
        context,
      ).push<(int, int)>(themedActivityRoute(NapProposalEditor(suggestion: s)));
      if (result != null && mounted) {
        await _act(s, start: result.$1, end: result.$2);
      }
    }
  }

  /// Rows [r].$1..[r].$2 oldest first, the order a merge runs in.
  static List<ActivitySuggestion> _slice(
    List<ActivitySuggestion> items,
    (int, int) r,
  ) => items.sublist(r.$1, r.$2 + 1).reversed.toList();

  /// The joined run as list rows, or null when nothing joined is still listed
  /// together and mergeable (a reload can move or change any of it).
  (int, int)? _joined(List<ActivitySuggestion> items) {
    if (_run.length < 2) return null;
    final top = items.indexWhere((s) => s.id == _run.first);
    if (top < 0 || top + _run.length > items.length) return null;
    for (var i = 0; i < _run.length; i++) {
      if (items[top + i].id != _run[i]) return null;
    }
    final r = (top, top + _run.length - 1);
    return canMergeWorkouts(_slice(items, r),
            pending: _model.items ?? items, saved: _saved)
        ? r
        : null;
  }

  /// Sets the joined run to list rows [r] (null: nothing joined).
  void _join(List<ActivitySuggestion> items, (int, int)? r) => setState(() =>
      _run = [
        if (r != null)
          for (final x in items.sublist(r.$1, r.$2 + 1)) x.id,
      ]);

  /// Joins detected workouts into one. It opens the same editor as "Change
  /// sport", on the window from the start of the first to the end of the last,
  /// so the sport and times can be checked before anything is saved. Saving
  /// confirms the first over the whole window, which scores it from the band's
  /// heart rate across all of it, and the confirm retires the others because
  /// they now lie inside a logged workout. They go along so the confirm refuses
  /// if any changed while the editor was open.
  Future<void> _merge(List<ActivitySuggestion> run) async {
    final l = AppLocalizations.of(context);
    final first = run.first;
    await Navigator.of(context).push<bool>(
      themedActivityRoute(
        LogWorkout(
          suggestion: first,
          mergeWith: run.sublist(1),
          start: DateTime.fromMillisecondsSinceEpoch(first.startTs * 1000),
          end: DateTime.fromMillisecondsSinceEpoch(run.last.endTs * 1000),
          // A cooldown walk must not name the whole workout.
          activity: run.map((s) => activityByName(s.sport)).toSet().singleOrNull,
          title: l?.activityMergeTitle ?? 'Merge workouts',
        ),
      ),
    );
    if (mounted) widget.onChanged?.call();
    if (mounted) await _load(LoadCause.background);
  }

  @override
  Widget build(BuildContext c) {
    return ShownScope(source: _model, builder: _build);
  }

  Widget _build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final all = Shown.data<List<ActivitySuggestion>>(c, _DetectedLoad.key);
    final only = widget.only;
    final items = only == null
        ? all
        : all?.where((s) => s.kind == only).toList();
    final joined = items == null ? null : _joined(items);
    final error = Shown.failed(c, _DetectedLoad.key)
        ? (l?.activityLoadFailed ?? 'Could not load activities. Try again.')
        : null;
    Widget merge(List<ActivitySuggestion> items, (int, int) joined) =>
        BigButton(
          l?.activityMergeCount(joined.$2 - joined.$1 + 1) ??
              'Merge ${joined.$2 - joined.$1 + 1} workouts',
          icon: LucideIcons.merge,
          color: C.domMove,
          onTap: _busy ? null : () => _merge(_slice(items, joined)),
        );
    final rows = <Widget>[
      if (items != null)
        for (final (i, s) in items.indexed) ...[
          // The joined run shows as one card where it starts;
          // its other rows are inside it.
          if (joined != null && i == joined.$1)
            Padding(
              key: _slice(items, joined)
                      .any((x) => x.id == widget.focusId)
                  ? _focusKey
                  : const ValueKey('merge-group'),
              padding: const EdgeInsets.only(bottom: S.x3),
              child: MergeGroupCard(
                workouts: items.sublist(joined.$1, joined.$2 + 1),
                onSplit: _busy
                    ? null
                    : (k) => _join(items, joinedAfterTap(
                          joined.$1 + k, joined)),
              ),
            )
          else if (joined == null || i < joined.$1 || i > joined.$2)
            Padding(
              key: widget.focusId == s.id
                  ? _focusKey
                  : ValueKey(s.id),
              padding: const EdgeInsets.only(bottom: S.x3),
              child: ActivityProposalCard(
                suggestion: s,
                highlighted: widget.focusId == s.id,
                sports: _sports,
                onSport: _busy ? null : (a) => _act(s, sport: a),
                onConfirm: _busy ? null : () => _act(s),
                onEdit: _busy ? null : () => _edit(s),
                onDiscard: _busy
                    ? null
                    : () => _act(s, discard: true),
              ),
            ),
          // Newest first, so the next item is the one before
          // this. Offered only between neighbours, and not
          // inside the joined run (its stops are in the card).
          if (i + 1 < items.length &&
              !(joined != null &&
                  joined.$1 <= i &&
                  i + 1 <= joined.$2) &&
              canMergeWorkouts([items[i + 1], s],
                  pending: all ?? items, saved: _saved))
            Padding(
              padding: const EdgeInsets.only(bottom: S.x3),
              child: Builder(builder: (_) {
                final after = joinedAfterTap(i, joined);
                // An extension that would no longer save (past
                // the longest workout) is shown but not offered.
                final ok = after == null ||
                    canMergeWorkouts(_slice(items, after),
                        pending: all ?? items, saved: _saved);
                return MergeWorkoutsLink(
                  gapMin: ((s.startTs - items[i + 1].endTs) / 60)
                      .round(),
                  onTap: _busy || !ok
                      ? null
                      : () => _join(items, after),
                );
              }),
            ),
        ],
    ];
    if (only != null) {
      if (rows.isEmpty && error == null) return const SizedBox.shrink();
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (error != null)
          StatusCard(
            l?.activityReviewProblem ?? 'Could not finish',
            error,
            fix: l?.homeTryAgain ?? 'Try again',
            onFix: () => _load(LoadCause.retry),
          ),
        if (rows.isNotEmpty)
          Section(
              l?.spottedTitle ?? 'Spotted by your band', Column(children: rows)),
        if (joined != null && items != null) merge(items, joined),
      ]);
    }
    return Scaffold(
      backgroundColor: P.of(c).bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: NavBar(l?.activityReviewTitle ?? 'Detected activities'),
            ),
            Expanded(
              child: ListView(
                padding: pad,
                children: [
                  if (error != null)
                    StatusCard(
                      l?.activityReviewProblem ?? 'Could not finish',
                      error,
                      fix: l?.homeTryAgain ?? 'Try again',
                      onFix: () => _load(LoadCause.retry),
                    ),
                  if (items == null && error == null)
                    const ReservedRows(section: _DetectedLoad.key, extent: 96,
                        memory: 'detected-proposals',
                        unknown: Center(child: CircularProgressIndicator())),
                  if (error == null && items != null && items.isEmpty)
                    StatusCard(
                      l?.activityNothing ?? 'Nothing to review',
                      l?.activityEmptyBody ??
                          'Possible naps and workouts will appear here.',
                    ),
                  ...rows,
                  const NapAutoLogRow(),
                ],
              ),
            ),
            // Pinned under the list, so it never moves what is above it. It
            // appears once two workouts are joined.
            AnimatedSize(
              duration: Motion.enabled(c) ? Motion.base : Duration.zero,
              alignment: Alignment.topCenter,
              child: joined == null || items == null
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(
                          S.x4, S.x2, S.x4, S.x3),
                      child: merge(items, joined),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The opt-in switch for logging clear naps without asking (#625). Off by
/// default. Turning it on stores the moment it was turned on, so only naps
/// that end after that are logged for the user.
class NapAutoLogRow extends StatefulWidget {
  const NapAutoLogRow({super.key});

  @override
  State<NapAutoLogRow> createState() => _NapAutoLogRowState();
}

class _NapAutoLogRowState extends State<NapAutoLogRow> {
  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final on = Prefs.getInt(Prefs.napAutoLogSinceSec, 0) > 0;
    return Surface(
      child: SetRow(
        LucideIcons.moon,
        C.domHealth,
        l?.napAutoLogTitle ?? 'Log clear naps automatically',
        sub: l?.napAutoLogSub ??
            'A detected nap with strong evidence is added without asking. '
                'You can still edit or remove it',
        value: on ? (l?.stateOn ?? 'On') : (l?.stateOff ?? 'Off'),
        chevron: false,
        onTap: () => _toggle(c, on),
      ),
    );
  }

  /// SharedPreferences updates its cache before the platform confirms and
  /// never rolls it back, so a refused write would read as On for the rest of
  /// the session and be Off again at the next launch. Say so, and put the
  /// cache back.
  Future<void> _toggle(BuildContext c, bool on) async {
    final before = Prefs.getInt(Prefs.napAutoLogSinceSec, 0);
    final messenger = ScaffoldMessenger.maybeOf(c);
    final text = AppLocalizations.of(c)?.napAutoLogSaveFailed ??
        'That setting could not be saved. Try again.';
    final ok = await Prefs.setIntAcked(
      Prefs.napAutoLogSinceSec,
      on ? 0 : DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    if (!ok) {
      Prefs.setInt(Prefs.napAutoLogSinceSec, before);
      messenger?.showSnackBar(SnackBar(content: Text(text)));
    }
    if (mounted) setState(() {});
  }
}

/// Routes inherit the app's theme and reduced-motion policy.
Route<T> themedActivityRoute<T>(Widget child) =>
    themedRoute<T>((_) => child, name: child.runtimeType.toString());

/// Sits between two detected workouts that can be joined, saying how far apart
/// they are. A tap joins the pair (or adds the workout to the joined group).
class MergeWorkoutsLink extends StatelessWidget {
  const MergeWorkoutsLink({super.key, required this.gapMin, this.onTap});
  final int gapMin;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final ink = onTap == null ? p.ink3 : p.on(C.domMove);
    return Pressable(
      onTap: onTap,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(LucideIcons.merge, color: ink, size: 18),
          const SizedBox(width: S.x2),
          Flexible(
            child: Text(
              l?.activityMerge ?? 'Merge into one workout',
              style: F.body.copyWith(
                color: ink,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: S.x2),
          Text(
            l?.activityMergeGap(gapMin) ?? '$gapMin min apart',
            style: F.cap.copyWith(color: p.ink3),
          ),
        ],
      ),
    );
  }
}

/// Workouts joined for a merge, shown as the one workout they will become:
/// each bout as a row, the stops between them, and the whole stretch. A stop's
/// ✕ splits the group there ([onSplit] gets the stop's index, 0 = the first
/// stop from the top). [workouts] is newest first, as the list is.
class MergeGroupCard extends StatelessWidget {
  const MergeGroupCard({super.key, required this.workouts, this.onSplit});
  final List<ActivitySuggestion> workouts;
  final void Function(int stop)? onSplit;

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final material = MaterialLocalizations.of(c);
    final h24 = MediaQuery.alwaysUse24HourFormatOf(c);
    final accent = p.on(C.domMove);
    String time(int ts) => material.formatTimeOfDay(
        TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(ts * 1000)),
        alwaysUse24HourFormat: h24);
    final (first, last) = (workouts.last, workouts.first);
    final total = ((last.endTs - first.startTs) / 60).round();
    // The group's date sits above the rows once; a row on another day (a
    // merge across midnight) carries its own, so no bout loses its day.
    final firstDay =
        DateTime.fromMillisecondsSinceEpoch(first.startTs * 1000);
    String stamp(int ts) {
      final at = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
      return DateUtils.isSameDay(at, firstDay)
          ? time(ts)
          : '${material.formatShortMonthDay(at)} ${time(ts)}';
    }
    // A fixed-width gutter: dots for the bouts, a dashed line for the stops,
    // so the column reads as one strand.
    Widget gutter(Widget child) => SizedBox(width: 24, child: Center(child: child));
    return Surface(
      color: p.wash(C.domMove),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(LucideIcons.merge, color: accent, size: 20),
              const SizedBox(width: S.x2),
              Expanded(
                child: Text(
                  l?.activityMergeGroupTitle(workouts.length) ??
                      '${workouts.length} workouts → 1 workout',
                  style: F.head.copyWith(color: p.ink),
                ),
              ),
            ],
          ),
          Text(
            material.formatMediumDate(
                DateTime.fromMillisecondsSinceEpoch(first.startTs * 1000)),
            style: F.cap.copyWith(color: p.ink3),
          ),
          const SizedBox(height: S.x3),
          for (final (i, w) in workouts.indexed) ...[
            Row(
              children: [
                gutter(Container(
                  width: 12,
                  height: 12,
                  decoration:
                      BoxDecoration(color: accent, shape: BoxShape.circle),
                )),
                const SizedBox(width: S.x2),
                Expanded(
                  child: Text(
                    '${stamp(w.startTs)} – ${stamp(w.endTs)}',
                    style: F.body.copyWith(color: p.ink),
                  ),
                ),
                Text(
                  l?.activityLengthMinutes(w.durationMin) ??
                      '${w.durationMin} min',
                  style: F.cap.copyWith(color: p.ink2),
                ),
              ],
            ),
            if (i + 1 < workouts.length)
              Row(
                children: [
                  gutter(Column(
                    children: [
                      for (var d = 0; d < 3; d++)
                        Container(
                          width: 2,
                          height: 6,
                          margin: const EdgeInsets.symmetric(vertical: 2),
                          color: accent.withValues(alpha: .6),
                        ),
                    ],
                  )),
                  const SizedBox(width: S.x2),
                  Expanded(
                    child: Text(
                      l?.activityMergeStop(
                              ((w.startTs - workouts[i + 1].endTs) / 60)
                                  .round()) ??
                          '${((w.startTs - workouts[i + 1].endTs) / 60).round()} min stop',
                      style: F.cap.copyWith(color: p.ink3),
                    ),
                  ),
                  Pressable(
                    onTap: onSplit == null ? null : () => onSplit!(i),
                    semanticLabel: l?.activityMergeSplit ?? 'Split here',
                    child: Padding(
                      padding: const EdgeInsets.all(S.x2),
                      child: Icon(LucideIcons.x, color: p.ink2, size: 18),
                    ),
                  ),
                ],
              ),
          ],
          const SizedBox(height: S.x3),
          Text(
            '${stamp(first.startTs)} – ${stamp(last.endTs)} · '
            '${l?.activityLengthMinutes(total) ?? '$total min'}',
            style: F.body.copyWith(color: accent, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class ActivityProposalCard extends StatelessWidget {
  const ActivityProposalCard({
    super.key,
    required this.suggestion,
    this.highlighted = false,
    this.sports = const [],
    this.onSport,
    this.onConfirm,
    this.onEdit,
    this.onDiscard,
  });
  final ActivitySuggestion suggestion;
  final bool highlighted;

  /// Sports to log a workout as in one tap, when the detector named none.
  final List<Activity> sports;
  final void Function(Activity)? onSport;
  final VoidCallback? onConfirm, onEdit, onDiscard;

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final nap = suggestion.kind == ActivityKind.nap;
    final accent = nap ? C.domHealth : C.domMove;
    final start = DateTime.fromMillisecondsSinceEpoch(
      suggestion.startTs * 1000,
    );
    final end = DateTime.fromMillisecondsSinceEpoch(suggestion.endTs * 1000);
    final material = MaterialLocalizations.of(c);
    String when(DateTime value) =>
        '${material.formatMediumDate(value)} ${material.formatTimeOfDay(TimeOfDay.fromDateTime(value), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(c))}';
    return Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                nap ? LucideIcons.moon : LucideIcons.activity,
                color: p.on(accent),
                size: 20,
              ),
              const SizedBox(width: S.x2),
              Expanded(
                child: Text(
                  suggestion.isSecondSleep
                      ? (l?.activityPossibleSecondSleep ??
                          'Possible second sleep')
                      : nap
                      ? (l?.activityPossibleNap ?? 'Possible nap')
                      : (l?.activityPossibleWorkout ?? 'Possible workout'),
                  style: F.head.copyWith(color: p.ink),
                ),
              ),
              if (highlighted)
                Icon(LucideIcons.bell, color: p.on(accent), size: 20),
            ],
          ),
          const SizedBox(height: S.x2),
          Text(
            '${when(start)} – ${when(end)}',
            style: F.body.copyWith(color: p.ink2),
          ),
          Text(
            [
              l?.activityLengthMinutes(suggestion.durationMin) ??
                  '${suggestion.durationMin} min',
              // Confirm saves it under this name, so it has to show.
              ?activityByName(suggestion.sport)?.displayName(c),
            ].join(' · '),
            // One line, so a long name does not push the log form off screen.
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: F.cap.copyWith(color: p.ink3),
          ),
          if (!nap &&
              sports.isNotEmpty &&
              activityByName(suggestion.sport) == null) ...[
            const SizedBox(height: S.x3),
            Text(
              l?.activityLogAs ?? 'Log as',
              style: F.cap.copyWith(color: p.ink3),
            ),
            Wrap(
              spacing: S.x4,
              children: [
                for (final a in sports)
                  _action(
                    c,
                    a.displayName(c),
                    onSport == null ? null : () => onSport!(a),
                    accent,
                  ),
              ],
            ),
          ],
          const SizedBox(height: S.x3),
          Wrap(
            spacing: S.x4,
            runSpacing: S.x2,
            children: [
              _action(c, l?.activityConfirm ?? 'Confirm', onConfirm, accent),
              // The workout editor is where the sport is picked, so it says
              // that; a nap only has times to edit.
              _action(
                c,
                nap
                    ? (l?.activityEdit ?? 'Edit')
                    : (l?.activityChangeSport ?? 'Change sport'),
                onEdit,
                accent,
              ),
              // Same words as the correction on a logged nap and a night, so
              // "this was wrong" reads the same wherever the detection shows.
              // A discard is kept by window and wins over every re-detection.
              _action(
                c,
                suggestion.isSecondSleep
                    ? (l?.sleepDetailNotSleep ?? 'Not sleep')
                    : nap
                    ? (l?.napsNotANapLabel ?? 'Not a nap')
                    : (l?.activityNotAWorkout ?? 'Not a workout'),
                onDiscard,
                C.red,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _action(
    BuildContext c,
    String label,
    VoidCallback? tap,
    Color accent,
  ) => Pressable(
    onTap: tap,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: S.x2),
      child: Text(
        label,
        style: F.body.copyWith(
          color: P.of(c).on(accent),
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
  );
}

/// How many detected [kind]s wait for an answer, kept current. The screens that
/// lead to them show it; the answers themselves are on the screen that logs
/// that kind. A failed read counts as none: the list itself says it failed.
class PendingReview extends StatefulWidget {
  const PendingReview(this.kind, this.builder, {super.key});
  final ActivityKind kind;
  final Widget Function(BuildContext c, int n) builder;
  @override
  State<PendingReview> createState() => _PendingReviewState();
}

class _PendingReviewState extends State<PendingReview> with RevisionReload {
  int _n = 0;

  @override
  void initState() {
    super.initState();
    reload();
  }

  @override
  Future<void> reload() async {
    final t = beginRead(#pending);
    var n = 0;
    try {
      final items = await repoOf(context)?.pendingActivities();
      n = items?.where((s) => s.kind == widget.kind).length ?? 0;
    } catch (_) {/* none to show */}
    if (stillNewest(#pending, t) && n != _n) setState(() => _n = n);
  }

  @override
  Widget build(BuildContext c) => widget.builder(c, _n);
}

/// "1 to review", or nothing.
String reviewText(BuildContext c, int n) => n <= 0
    ? ''
    : (AppLocalizations.of(c)?.activityPending(n) ?? '$n to review');

class NapProposalEditor extends StatefulWidget {
  const NapProposalEditor({super.key, required this.suggestion});
  final ActivitySuggestion suggestion;
  @override
  State<NapProposalEditor> createState() => _NapProposalEditorState();
}

class _NapProposalEditorState extends State<NapProposalEditor> {
  late DateTime _start, _end;
  @override
  void initState() {
    super.initState();
    _start = DateTime.fromMillisecondsSinceEpoch(
      widget.suggestion.startTs * 1000,
    );
    _end = DateTime.fromMillisecondsSinceEpoch(widget.suggestion.endTs * 1000);
  }

  Future<void> _pick(bool start) async {
    final value = start ? _start : _end;
    final day = await showDatePicker(
      context: context,
      initialDate: value,
      firstDate: DateTime(2000),
      lastDate: DateTime.now(),
    );
    if (day == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(value),
    );
    if (time == null || !mounted) return;
    final picked = DateTime(
      day.year,
      day.month,
      day.day,
      time.hour,
      time.minute,
    );
    setState(() {
      if (start) {
        _start = picked;
      } else {
        _end = picked;
      }
    });
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final second = widget.suggestion.isSecondSleep;
    final valid =
        manualNapWindowIsValid(
          _start.millisecondsSinceEpoch ~/ 1000,
          _end.millisecondsSinceEpoch ~/ 1000,
          secondSleep: second,
        ) &&
        !_end.isAfter(DateTime.now());
    final material = MaterialLocalizations.of(c);
    String label(DateTime d) =>
        '${material.formatMediumDate(d)} ${material.formatTimeOfDay(TimeOfDay.fromDateTime(d), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(c))}';
    return Scaffold(
      backgroundColor: P.of(c).bg,
      body: SafeArea(
        child: ListView(
          padding: pad,
          children: [
            NavBar(second
                ? (l?.activityEditSecondSleep ?? 'Edit second sleep')
                : (l?.activityEditNap ?? 'Edit nap')),
            ActionCard(
              l?.activityStart ?? 'Start',
              label(_start),
              l?.activityEdit ?? 'Edit',
              LucideIcons.clock,
              C.domHealth,
              onTap: () => _pick(true),
            ),
            const SizedBox(height: S.x3),
            ActionCard(
              l?.activityEnd ?? 'End',
              label(_end),
              l?.activityEdit ?? 'Edit',
              LucideIcons.clock,
              C.domHealth,
              onTap: () => _pick(false),
            ),
            const SizedBox(height: S.x4),
            if (!valid)
              StatusCard(
                l?.activityCheckTimes ?? 'Check the times',
                second
                    ? (l?.activitySecondSleepWindow ??
                        'Choose a past window between 5 minutes and 6 hours.')
                    : (l?.activityNapWindow ??
                        'Choose a past window between 5 minutes and 3 hours.'),
              ),
            BigButton(
              l?.activitySaveConfirm ?? 'Save and confirm',
              icon: LucideIcons.check,
              onTap: valid
                  ? () => Navigator.of(c).pop((
                      _start.millisecondsSinceEpoch ~/ 1000,
                      _end.millisecondsSinceEpoch ~/ 1000,
                    ))
                  : null,
            ),
          ],
        ),
      ),
    );
  }
}

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../../compute/manual_session.dart'
    show
        kMaxManualWorkoutSec,
        ManualWindowErrorMessage,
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

/// Whether [earlier] and [later] can be joined into one workout from the review
/// list: both workouts, [later] starting at or after [earlier] ends, at most
/// [kMergeMaxGapSec] apart, and the joined window still a length a workout can
/// be saved with. Not while a pending nap in [pending] overlaps the joined
/// window: the merge would not retire it, and the nap could then never be
/// confirmed over the saved workout. Not while a session in [saved] sits in the
/// joined window either: the save would refuse the overlap.
///
/// ponytail: a confirmed nap in the gap is not checked here (the screen holds
/// no saved naps); the store refuses that save with its own message.
bool canMergeWorkouts(
  ActivitySuggestion earlier,
  ActivitySuggestion later, {
  Iterable<ActivitySuggestion> pending = const [],
  Iterable<SessionSpan> saved = const [],
}) {
  if (earlier.kind != ActivityKind.workout ||
      later.kind != ActivityKind.workout) {
    return false;
  }
  final gap = later.startTs - earlier.endTs;
  return gap >= 0 &&
      gap <= kMergeMaxGapSec &&
      later.endTs - earlier.startTs <= kMaxManualWorkoutSec &&
      !pending.any((p) =>
          (p.kind == ActivityKind.nap ||
              (p.kind == ActivityKind.workout &&
                  p.id != earlier.id &&
                  p.id != later.id)) &&
          p.startTs < later.endTs &&
          p.endTs > earlier.startTs) &&
      !saved.any((s) => s.startSec < later.endTs && s.endSec > earlier.startTs);
}

class DetectedActivitiesScreen extends StatefulWidget {
  const DetectedActivitiesScreen({super.key, this.focusId, this.preloaded});
  final String? focusId;
  final List<ActivitySuggestion>? preloaded;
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
  // An action's refusal; a failed read is the model's own.
  String? _error;
  bool _busy = false;
  // Saved sessions, so the merge link is not offered over one. Best-effort:
  // empty until read, and the store re-checks on save anyway.
  List<SessionSpan> _saved = const [];
  final _focusKey = GlobalKey();
  bool _focused = false;
  @override
  void initState() {
    super.initState();
    _load(LoadCause.initial);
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
    final repo = repoOf(context);
    await _model.refresh(cause,
        widget.preloaded == null ? repo : null, widget.preloaded);
    try {
      final saved = await repo?.savedSessionSpans();
      if (saved != null && mounted) _saved = saved;
    } catch (_) {/* keep the last read; the save re-checks */}
    final items = _model.items;
    if (!mounted || items == null) return;
    setState(() => _error = null);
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
  }) async {
    if (_busy) return;
    final repo = repoOf(context);
    if (repo == null) return;
    final l = AppLocalizations.of(context);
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
          workoutType: activityByName(s.sport)?.typeKey ?? 'other',
        );
      }
    } on ActivityReviewException catch (e) {
      error = e.message;
    } on ManualWindowException catch (e) {
      // toString() carries the class name; the card shows only the reason.
      error = e.error.message;
    } catch (_) {
      // Anything else (database, health export) has no copy fit for a person.
      error = l?.logWorkoutCouldNotSave ?? 'Could not save that — try again.';
    }
    if (!mounted) return;
    setState(() => _busy = false);
    bumpInsights(context);
    await _load(LoadCause.background);
    if (mounted && error != null) setState(() => _error = error);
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

  /// Joins two detected workouts into one. It opens the same editor as
  /// "Change sport", on the window from the start of [earlier] to the end of
  /// [later], so the sport and times can be checked before anything is saved.
  /// Saving confirms [earlier] over the whole window, which scores it from the
  /// band's heart rate across all of it, and the confirm retires [later]
  /// because it now lies inside a logged workout. [later] goes along so the
  /// confirm refuses if it changed while the editor was open.
  Future<void> _merge(
    ActivitySuggestion earlier,
    ActivitySuggestion later,
  ) async {
    final l = AppLocalizations.of(context);
    await Navigator.of(context).push<bool>(
      themedActivityRoute(
        LogWorkout(
          suggestion: earlier,
          mergeWith: later,
          start: DateTime.fromMillisecondsSinceEpoch(earlier.startTs * 1000),
          end: DateTime.fromMillisecondsSinceEpoch(later.endTs * 1000),
          activity: activityByName(earlier.sport) ?? activityByName(later.sport),
          title: l?.activityMergeTitle ?? 'Merge workouts',
        ),
      ),
    );
    if (mounted) await _load(LoadCause.background);
  }

  @override
  Widget build(BuildContext c) {
    return ShownScope(source: _model, builder: _build);
  }

  Widget _build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final items = Shown.data<List<ActivitySuggestion>>(c, _DetectedLoad.key);
    final error = _error ?? (Shown.failed(c, _DetectedLoad.key)
        ? (l?.activityLoadFailed ?? 'Could not load activities. Try again.')
        : null);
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
                  if (items != null)
                    for (final (i, s) in items.indexed) ...[
                      Padding(
                        key: widget.focusId == s.id
                            ? _focusKey
                            : ValueKey(s.id),
                        padding: const EdgeInsets.only(bottom: S.x3),
                        child: ActivityProposalCard(
                          suggestion: s,
                          highlighted: widget.focusId == s.id,
                          onConfirm: _busy ? null : () => _act(s),
                          onEdit: _busy ? null : () => _edit(s),
                          onDiscard: _busy
                              ? null
                              : () => _act(s, discard: true),
                        ),
                      ),
                      // Newest first, so the next item is the one before
                      // this. Offered only between neighbours.
                      if (i + 1 < items.length &&
                          canMergeWorkouts(items[i + 1], s,
                              pending: items, saved: _saved))
                        Padding(
                          padding: const EdgeInsets.only(bottom: S.x3),
                          child: MergeWorkoutsLink(
                            gapMin: ((s.startTs - items[i + 1].endTs) / 60)
                                .round(),
                            onTap: _busy
                                ? null
                                : () => _merge(items[i + 1], s),
                          ),
                        ),
                    ],
                  const NapAutoLogRow(),
                ],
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
/// they are.
class MergeWorkoutsLink extends StatelessWidget {
  const MergeWorkoutsLink({super.key, required this.gapMin, this.onTap});
  final int gapMin;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    return Pressable(
      onTap: onTap,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(LucideIcons.merge, color: p.on(C.domMove), size: 18),
          const SizedBox(width: S.x2),
          Flexible(
            child: Text(
              l?.activityMerge ?? 'Merge into one workout',
              style: F.body.copyWith(
                color: p.on(C.domMove),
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

class ActivityProposalCard extends StatelessWidget {
  const ActivityProposalCard({
    super.key,
    required this.suggestion,
    this.highlighted = false,
    this.onConfirm,
    this.onEdit,
    this.onDiscard,
  });
  final ActivitySuggestion suggestion;
  final bool highlighted;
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
                  nap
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
            l?.activityLengthMinutes(suggestion.durationMin) ??
                '${suggestion.durationMin} min',
            style: F.cap.copyWith(color: p.ink3),
          ),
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
                nap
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

class DetectedActivitiesCard extends StatefulWidget {
  const DetectedActivitiesCard({super.key, this.pendingCount});
  final int? pendingCount;
  @override
  State<DetectedActivitiesCard> createState() => _DetectedActivitiesCardState();
}

class _DetectedActivitiesCardState extends State<DetectedActivitiesCard>
    with RevisionReload {
  int? _count;
  bool _failed = false;
  @override
  void initState() {
    super.initState();
    _count = widget.pendingCount;
    reload();
  }

  @override
  void reload() {
    _load();
  }

  Future<void> _load() async {
    try {
      if (widget.pendingCount != null) return;
      final repo = repoOf(context);
      if (repo == null) return;
      final count = await repo.pendingActivityCount();
      if (mounted) {
        setState(() {
          _count = count;
          _failed = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext c) {
    // nothing pending (or not loaded yet) = no card on home. a failed load
    // isn't "nothing", so that still shows with the retry text.
    final n = _count;
    if (!_failed && (n == null || n <= 0)) return const SizedBox.shrink();
    final l = AppLocalizations.of(c);
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x3),
      child: ActionCard(
        l?.activityReviewTitle ?? 'Detected activities',
        _failed
            ? (l?.activityLoadFailed ?? 'Could not load activities. Try again.')
            : (l?.activityPending(n!) ?? '$n to review'),
        l?.activityReview ?? 'Review',
        LucideIcons.radar,
        C.domHome,
        onTap: () => go(c, const DetectedActivitiesScreen()),
      ),
    );
  }
}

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
    final valid =
        manualNapWindowIsValid(
          _start.millisecondsSinceEpoch ~/ 1000,
          _end.millisecondsSinceEpoch ~/ 1000,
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
            NavBar(l?.activityEditNap ?? 'Edit nap'),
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
                l?.activityNapWindow ??
                    'Choose a past window between 5 minutes and 3 hours.',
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

// What the logged sets add up to over time, per exercise: every session, its
// volume, and the records. All of it is derived on read from `strength_set`,
// the sets the user typed; nothing here is measured by the band and nothing is
// stored. Exercises are never added together or ranked against each other: a
// kilo on a squat and a kilo on a curl are not the same kilo.

import 'dart:math' show max;

import 'package:clock/clock.dart' as time;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show NumberFormat;
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../data/db.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../l10n/display_text.dart';
import '../../state/units_controller.dart';
import '../screens/home_screen.dart' show unitsOf;
import '../screens/metric_detail.dart' show detailScaffold;
import '../screens/slot_scrub.dart';
import '../ui2.dart';
import 'catalogue.dart' show ExerciseDef, exerciseByKey, wholeBodyLifts;
import 'exercise_figure.dart';
import 'exercise_icon.dart';
import 'summary.dart';

/// Rep-based 1RM equations hold up to about ten reps and drift apart above it
/// (LeSuer et al. 1997, J Strength Cond Res 11(4):211-213), so a set of thirty
/// never sets a 1RM record.
const kOneRepMaxReps = 10;

/// How many sessions a chart draws. The records and the list under it cover
/// all of them.
const kProgressChartSessions = 30;

/// One exercise's sets within one session.
class ExerciseSession {
  final DateTime at;
  final StrengthLog log;

  /// Body weight on file when the session began; null when it was not kept.
  final double? bodyKg;
  const ExerciseSession(this.at, this.log, {this.bodyKg});

  /// Heaviest set that carried a load; null for a bodyweight session.
  LoggedSet? get heaviest => log.topSet;

  /// Best 1RM estimate over the sets short enough to estimate one from.
  LoggedSet? get bestOneRepMax => _best(
      log.sets.where((s) => s.loadKg != null && s.reps <= kOneRepMaxReps),
      (s) => oneRepMax(s, bodyKg: bodyKg));

  double? get oneRepMaxKg => oneRepMax(bestOneRepMax, bodyKg: bodyKg);

  /// Most reps in a set with no load on it.
  LoggedSet? get mostReps => _best(
      log.sets.where((s) => s.loadKg == null && !s.isHold),
      (s) => s.reps.toDouble());

  LoggedSet? get longestHold =>
      _best(log.sets.where((s) => s.isHold), (s) => s.holdSec!.toDouble());

  double? get volumeKg => log.volumeKg;
}

/// The first of the highest: a record belongs to the day it was set, not to
/// the last day it was equalled.
T? _best<T>(Iterable<T> items, double? Function(T) score) {
  T? best;
  double? top;
  for (final i in items) {
    final v = score(i);
    if (v != null && (top == null || v > top)) {
      best = i;
      top = v;
    }
  }
  return best;
}

/// One exercise across every finished session that logged it, oldest first.
class ExerciseProgress {
  final String key;
  final List<ExerciseSession> sessions;
  const ExerciseProgress(this.key, this.sessions);

  /// Whether any set carried a load. Decides what the charts plot: kilos, or
  /// reps for an exercise only ever done at bodyweight.
  bool get loaded => heaviest != null;

  /// Heaviest load; more reps at the same load beats fewer.
  ExerciseSession? get heaviest {
    ExerciseSession? best;
    for (final s in sessions) {
      final a = s.heaviest, b = best?.heaviest;
      if (a == null) continue;
      if (b == null ||
          a.loadKg! > b.loadKg! ||
          (a.loadKg == b.loadKg && a.reps > b.reps)) {
        best = s;
      }
    }
    return best;
  }

  ExerciseSession? get bestOneRepMax =>
      _best(sessions, (s) => s.oneRepMaxKg);
  ExerciseSession? get mostVolume => _best(sessions, (s) => s.volumeKg);
  ExerciseSession? get mostReps =>
      _best(sessions, (s) => s.mostReps?.reps.toDouble());
  ExerciseSession? get longestHold =>
      _best(sessions, (s) => s.longestHold?.holdSec?.toDouble());
}

/// [LocalDb.strengthProgressRows] grouped by exercise, the most recently
/// trained first. Rows arrive oldest session first and stay in that order.
List<ExerciseProgress> strengthProgressFrom(List<Map<String, Object?>> rows) {
  final byKey = <String, Map<Object?, List<LoggedSet>>>{};
  final starts = <Object?, DateTime>{};
  final bodies = <Object?, double?>{};
  for (final r in rows) {
    final key = r['exercise_key'] as String?;
    final ts = (r['session_ts'] as num?)?.toInt();
    final reps = (r['reps'] as num?)?.toInt() ?? 0;
    final hold = (r['hold_sec'] as num?)?.toInt() ?? 0;
    if (key == null || key.isEmpty || ts == null || (reps < 1 && hold < 1)) {
      continue;
    }
    final id = r['session_id'];
    final at = starts.putIfAbsent(
        id, () => DateTime.fromMillisecondsSinceEpoch(ts * 1000));
    bodies[id] = (r['body_kg'] as num?)?.toDouble();
    // The set editor accepts 0 kg. Nothing on the bar is a bodyweight set, and
    // one null here keeps the records, the wording and the volume note agreeing.
    final kg = (r['load_kg'] as num?)?.toDouble();
    ((byKey[key] ??= {})[id] ??= []).add(LoggedSet(key, reps,
        loadKg: kg == null || kg <= 0 ? null : kg,
        rpe: (r['rpe'] as num?)?.toInt(),
        holdSec: hold < 1 ? null : hold,
        at: at));
  }
  return [
    for (final e in byKey.entries)
      ExerciseProgress(e.key, [
        for (final s in e.value.entries)
          ExerciseSession(starts[s.key]!, StrengthLog(s.value),
              bodyKg: bodies[s.key]),
      ]),
  ]..sort((a, b) => b.sessions.last.at.compareTo(a.sessions.last.at));
}

/// The groups [weeklySets] counts, in the order they are listed.
const muscleGroups = [
  'chest', 'back', 'shoulders', 'biceps', 'triceps', 'core', 'glutes', 'legs',
];

/// Catalogue muscle or category name to group. wger is finer than the
/// hand-written lifts, so its names fold into theirs. Forearm work ("Arms"
/// with no main muscle) belongs to none of them.
const _groupOf = {
  'lats': 'back',
  'trapezius': 'back',
  'brachialis': 'biceps',
  'abs': 'core',
  'obliquus externus abdominis': 'core',
  'quads': 'legs',
  'hamstrings': 'legs',
  'calves': 'legs',
  'soleus': 'legs',
};

/// What one set of [e] counts for each group: 1 where it works directly, 0.5
/// where it helps, the "fractional" count of Pelland et al. 2024 (SportRxiv,
/// doi 10.51224/SRXIV.460). The hand-written lifts name the main muscle first
/// and the helpers after it; wger keeps the two apart, and a few of its rows
/// have only a category.
Map<String, double> setShares(ExerciseDef e) {
  final named = e.primaryMuscles;
  // Wrist curls: some list the biceps as a helper, which still trains no group.
  if (named.isEmpty && e.category == 'Arms') return const {};
  final main = !e.fromWger
      ? named.take(1)
      : named.isEmpty
          ? [e.category]
          : named;
  final out = <String, double>{};
  void add(String name, double share) {
    final n = name.toLowerCase();
    final group = _groupOf[n] ?? n;
    if (muscleGroups.contains(group)) out.putIfAbsent(group, () => share);
  }

  for (final m in main) {
    add(m, 1);
  }
  for (final m in [...named, ...e.secondaryMuscles]) {
    add(m, .5);
  }
  return out;
}

/// Sets per group over the sessions that began in [from, to).
Map<String, double> weeklySets(
    List<ExerciseProgress> all, DateTime from, DateTime to) {
  final out = <String, double>{};
  for (final e in all) {
    final def = exerciseByKey(e.key);
    if (def == null) continue;
    var sets = 0;
    for (final s in e.sessions) {
      if (!s.at.isBefore(from) && s.at.isBefore(to)) sets += s.log.sets.length;
    }
    if (sets == 0) continue;
    setShares(def)
        .forEach((group, share) => out[group] = (out[group] ?? 0) + sets * share);
  }
  return out;
}

typedef StrengthRowsLoader = Future<List<Map<String, Object?>>> Function(
    {String? exerciseKey});

String _name(BuildContext c, String key) =>
    exerciseByKey(key)?.labelFor(Localizations.localeOf(c).languageCode) ??
    key;

String _reps(AppLocalizations? l, int n) =>
    l?.activityLiveRepsOnly(n) ?? '$n reps';

String _setText(BuildContext c, LoggedSet s, UnitsController? u) {
  final load = s.loadKg == null
      ? null
      : '${loadSign(s.exerciseKey)}${loadText(c, s.loadKg!, u)}';
  if (s.isHold) return [?load, holdText(c, s.holdSec!)].join(' × ');
  return load == null
      ? _reps(AppLocalizations.of(c), s.reps)
      : '$load × ${s.reps}';
}

/// A volume or an estimate: whole units, grouped.
String _whole(BuildContext c, double kg, UnitsController? u) =>
    '${grouped(u?.weightValue(kg) ?? kg)} ${uiText(c, u?.weightUnit ?? 'kg')}';

/// Reads the rows, and re-reads them when the data moves.
abstract class _ProgressState<W extends StatefulWidget> extends State<W>
    with RevisionReload {
  List<ExerciseProgress>? data;

  /// The last read threw: said as such, never shown as "nothing logged".
  bool failed = false;

  Future<List<Map<String, Object?>>> read();

  @override
  void initState() {
    super.initState();
    reload();
  }

  @override
  Future<void> reload() async {
    final t = beginRead(#sets);
    try {
      final d = strengthProgressFrom(await read());
      if (stillNewest(#sets, t)) {
        setState(() {
          data = d;
          failed = false;
        });
      }
    } catch (_) {
      if (stillNewest(#sets, t)) setState(() => failed = true);
    }
  }

  /// Everything but the data itself; null once there is something to show.
  List<Widget>? placeholder(BuildContext c) {
    final l = AppLocalizations.of(c);
    if (failed) {
      return [
        StatusCard(
          l?.strengthProgressFailed ?? 'Could not read your sets.',
          l?.strengthProgressFailedWhy ??
              'They are still stored. Try reading them again.',
          icon: LucideIcons.triangleAlert,
          fix: l?.healthTryAgain ?? 'Try again',
          onFix: reload,
        ),
      ];
    }
    final d = data;
    if (d == null) {
      return const [
        SizedBox(height: S.x8),
        Center(child: CircularProgressIndicator()),
      ];
    }
    if (d.isNotEmpty) return null;
    return [
      StatusCard(
        l?.activitySummaryNoSetsTitle ?? 'No sets logged',
        l?.strengthProgressEmptyWhy ??
            'Log sets in a strength session and each exercise shows up here '
                'once the session is finished.',
        icon: LucideIcons.dumbbell,
      ),
    ];
  }
}

// ═══════════════════ every exercise ═══════════════════

class StrengthProgressScreen extends StatefulWidget {
  const StrengthProgressScreen(
      {super.key, this.loader = LocalDb.strengthProgressRows});

  /// Swappable for tests.
  final StrengthRowsLoader loader;

  @override
  State<StrengthProgressScreen> createState() => _StrengthProgressScreenState();
}

class _StrengthProgressScreenState
    extends _ProgressState<StrengthProgressScreen> {
  // Left open in the background, the screen can come back in another week.
  late final _lifecycle =
      AppLifecycleListener(onResume: () => setState(() {}));

  @override
  void initState() {
    super.initState();
    _lifecycle;
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Future<List<Map<String, Object?>>> read() => widget.loader();

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final u = unitsOf(c);
    return detailScaffold(
      c,
      l?.strengthProgressTitle ?? 'Strength progress',
      placeholder(c) ??
          [
            ..._weekCard(c, data!),
            for (final e in data!) ...[
              _exerciseRow(c, e.key, () {
                final n = e.sessions.length;
                // Every set is a hold, carries a load or does not, so one of
                // the three exists.
                final best = _setText(
                    c,
                    (e.longestHold?.longestHold ??
                        e.heaviest?.heaviest ??
                        e.mostReps?.mostReps)!,
                    u);
                return l?.strengthProgressRow(n, best) ??
                    '$n ${n == 1 ? 'session' : 'sessions'} · best $best';
              }(),
                  () => Navigator.of(c).push(MaterialPageRoute<void>(
                      builder: (_) =>
                          ExerciseProgressScreen(e.key, loader: widget.loader)))),
              const SizedBox(height: S.x3),
            ],
          ],
    );
  }
}

/// This week's sets per muscle group, beside last week's. Empty when neither
/// week has any. A group left out all week shows its 0: that is the point.
List<Widget> _weekCard(BuildContext c, List<ExerciseProgress> all) {
  final now = time.clock.now();
  // Calendar arithmetic, not 7 x 24 h: a DST week is an hour off.
  DateTime monday(int weeksAgo) =>
      DateTime(now.year, now.month, now.day - (now.weekday - 1) - 7 * weeksAgo);
  final week = weeklySets(all, monday(0), monday(-1));
  final last = weeklySets(all, monday(1), monday(0));
  if (week.isEmpty && last.isEmpty) return const [];
  final top = [...week.values, ...last.values].reduce(max);
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  final fmt = NumberFormat('0.#', Localizations.localeOf(c).toString());
  return [
    Section(
      l?.strengthWeekSets ?? 'Sets per muscle this week',
      Surface(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final (i, g) in muscleGroups.indexed) ...[
            if (i > 0) const SizedBox(height: S.x3),
            MergeSemantics(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: S.x3,
                    children: [
                      Text(l?.strengthMuscleGroup(g) ?? g,
                          style: F.body.copyWith(color: p.ink)),
                      Text.rich(TextSpan(children: [
                        TextSpan(
                            text: fmt.format(week[g] ?? 0),
                            style: F.body.copyWith(
                                color: p.ink, fontWeight: FontWeight.w600)),
                        TextSpan(
                            text: ' · ${l?.strengthLastWeek(fmt.format(last[g] ?? 0)) ?? 'last week ${fmt.format(last[g] ?? 0)}'}',
                            style: F.cap.copyWith(color: p.ink3)),
                      ])),
                    ],
                  ),
                  const SizedBox(height: S.x1),
                  ExcludeSemantics(
                      child: progressBar(
                          frac: (week[g] ?? 0) / top, color: C.purple)),
                ],
              ),
            ),
          ],
          const SizedBox(height: S.x3),
          Text(
            l?.strengthWeekSetsNote ??
                'A set counts 1 for the main muscle and ½ for the ones that '
                    'help. Weeks start on Monday.',
            style: F.cap.copyWith(color: p.ink3),
          ),
        ]),
      ),
    ),
    const SizedBox(height: S.x5),
  ];
}

Widget _exerciseRow(
    BuildContext c, String key, String sub, VoidCallback onTap) {
  final p = P.of(c);
  final name = _name(c, key);
  return Pressable(
    onTap: onTap,
    semanticLabel: '$name: $sub',
    child: Container(
      padding: const EdgeInsets.all(S.x3),
      decoration: BoxDecoration(color: p.card2, borderRadius: R.rMd),
      child: Row(children: [
        Container(
          width: 44,
          height: 44,
          alignment: Alignment.center,
          decoration:
              BoxDecoration(color: p.wash(C.purple), borderRadius: R.rSm),
          child: ExerciseIcon(key, color: p.on(C.purple), size: 30),
        ),
        const SizedBox(width: S.x3),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name,
                style:
                    F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600)),
            Text(sub, style: F.cap.copyWith(color: p.ink3)),
          ]),
        ),
        Icon(LucideIcons.chevronRight, size: 18, color: p.ink3),
      ]),
    ),
  );
}

// ═══════════════════ one exercise ═══════════════════

class ExerciseProgressScreen extends StatefulWidget {
  const ExerciseProgressScreen(this.exerciseKey,
      {super.key, this.loader = LocalDb.strengthProgressRows});

  final String exerciseKey;

  /// Swappable for tests.
  final StrengthRowsLoader loader;

  @override
  State<ExerciseProgressScreen> createState() => _ExerciseProgressScreenState();
}

class _ExerciseProgressScreenState
    extends _ProgressState<ExerciseProgressScreen> {
  @override
  Future<List<Map<String, Object?>>> read() =>
      widget.loader(exerciseKey: widget.exerciseKey);

  @override
  Widget build(BuildContext c) => detailScaffold(
      c,
      _name(c, widget.exerciseKey),
      placeholder(c) ?? exerciseProgressBody(c, data!.first));
}

/// The body of [ExerciseProgressScreen], apart from its read.
List<Widget> exerciseProgressBody(BuildContext c, ExerciseProgress e) {
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  final u = unitsOf(c);
  final all = e.sessions;
  final shown = all.length <= kProgressChartSessions
      ? all
      : all.sublist(all.length - kProgressChartSessions);
  final unit = uiText(c, u?.weightUnit ?? 'kg');
  double display(double kg) => u?.weightValue(kg) ?? kg;

  final spacing = l?.strengthProgressSpacing ??
      'One per session, not per day.';
  final volumeNote = l?.workoutTonnageFootnoteIntro ??
      'Reps × load over the sets you logged with a weight. ';
  // Said under the records, not on the chart: one session draws no chart, and
  // the record or the history below may hold a floor the chart does not reach.
  final added = wholeBodyLifts.contains(e.key);
  final partial = e.loaded && all.any((s) => s.log.hasUnloadedSets);

  return [
    ExerciseFigure(e.key, color: p.on(C.purple)),
    Section(
      l?.strengthProgressRecords ?? 'Records',
      Surface(
        pad: const EdgeInsets.symmetric(vertical: S.x1),
        child: Column(children: [
          for (final (i, r) in [
            if (e.longestHold case final s?)
              (
                l?.strengthProgressLongestHold ?? 'Longest hold',
                _setText(c, s.longestHold!, u),
                displayDate(c, s.at),
              ),
            if (e.heaviest case final s?)
              (
                l?.strengthProgressHeaviest ?? 'Heaviest set',
                _setText(c, s.heaviest!, u),
                displayDate(c, s.at),
              ),
            if (e.bestOneRepMax case final s?)
              (
                l?.strengthProgressOneRepMax ?? '1RM estimate',
                '${added ? '+' : ''}${_whole(c, s.oneRepMaxKg!, u)}',
                '${_setText(c, s.bestOneRepMax!, u)} · ${displayDate(c, s.at)}',
              ),
            if (e.mostVolume case final s?)
              (
                l?.strengthProgressMostVolume ?? 'Most volume in a session',
                _whole(c, s.volumeKg!, u),
                displayDate(c, s.at),
              ),
            if (e.mostReps case final s?)
              (
                l?.strengthProgressMostReps ?? 'Most reps at bodyweight',
                _reps(l, s.mostReps!.reps),
                displayDate(c, s.at),
              ),
          ].indexed) ...[
            if (i > 0) Divider(color: p.line, height: 1),
            _row(p, r.$1, r.$2, r.$3),
          ],
        ]),
      ),
    ),
    if (e.bestOneRepMax != null) ...[
      const SizedBox(height: S.x2),
      Text(
        l?.strengthProgressOneRepMaxNote(kOneRepMaxReps) ??
            '1RM is an estimate (Epley) from sets of $kOneRepMaxReps reps or '
                'fewer, not a lift you did.',
        style: F.cap.copyWith(color: p.ink3),
      ),
      if (added) ...[
        const SizedBox(height: S.x2),
        Text(
          l?.strengthProgressOneRepMaxAddedNote ??
              'It counts your body weight at the time and shows the weight '
                  'you could add.',
          style: F.cap.copyWith(color: p.ink3),
        ),
      ],
    ],
    if (partial) ...[
      const SizedBox(height: S.x2),
      Text(
        '$volumeNote${l?.workoutTonnageFootnotePartial ?? 'Sets logged without a weight are not counted, so the real total may be higher. '}'
            .trimRight(),
        style: F.cap.copyWith(color: p.ink3),
      ),
    ],
    const SizedBox(height: S.x5),
    // One session is a point, not a trend.
    if (shown.length < 2)
      const SizedBox.shrink()
    // Seconds only, even when older sets of it were logged in reps: those stay
    // in the records and the history.
    else if (e.longestHold != null)
      _chart(c, shown,
          title: l?.strengthProgressLongestHold ?? 'Longest hold',
          unit: holdUnit(c),
          color: C.purple,
          bars: true,
          footnote: spacing,
          value: (s) => s.longestHold?.holdSec?.toDouble(),
          say: (s) => holdText(c, s.longestHold!.holdSec!))
    else if (e.loaded) ...[
      _chart(c, shown,
          title: l?.strengthProgressHeaviest ?? 'Heaviest set',
          unit: unit,
          color: C.purple,
          bars: false,
          footnote: spacing,
          value: (s) => s.heaviest == null ? null : display(s.heaviest!.loadKg!),
          say: (s) =>
              '${loadSign(e.key)}${loadText(c, s.heaviest!.loadKg!, u)}'),
      const SizedBox(height: S.x3),
      _chart(c, shown,
          title: l?.strengthProgressVolume ?? 'Volume',
          unit: unit,
          color: C.orange,
          bars: true,
          footnote: volumeNote.trimRight(),
          value: (s) => s.volumeKg == null ? null : display(s.volumeKg!),
          say: (s) => _whole(c, s.volumeKg!, u)),
    ] else
      _chart(c, shown,
          title: l?.strengthProgressMostReps ?? 'Most reps at bodyweight',
          unit: l?.activityLiveRepsLabel ?? 'Reps',
          color: C.purple,
          bars: true,
          footnote: spacing,
          value: (s) => s.mostReps?.reps.toDouble(),
          say: (s) => _reps(l, s.mostReps!.reps)),
    Section(l?.workoutTabHistory ?? 'History', const SizedBox.shrink()),
    // One card per session behind a Builder, not one card around all of them:
    // the list view then only builds the sessions on screen.
    for (final s in all.reversed)
      Builder(
        builder: (c) => Padding(
          padding: const EdgeInsets.only(bottom: S.x3),
          child: Surface(
            pad: const EdgeInsets.symmetric(vertical: S.x1),
            child: _row(
              P.of(c),
              displayDate(c, s.at),
              s.volumeKg == null ? '' : _whole(c, s.volumeKg!, u),
              [for (final x in s.log.sets) _setText(c, x, u)].join(' · '),
            ),
          ),
        ),
      ),
  ];
}

Widget _row(P p, String label, String value, String detail) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Wrap, not Row: a long label beside its value does not fit a phone
          // at the largest text sizes.
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: S.x3,
            children: [
              Text(label, style: F.body.copyWith(color: p.ink)),
              if (value.isNotEmpty)
                Text(value,
                    style: F.body.copyWith(
                        color: p.ink, fontWeight: FontWeight.w600)),
            ],
          ),
          const SizedBox(height: S.x1),
          Text(detail, style: F.cap.copyWith(color: p.ink3)),
        ],
      ),
    );

/// One slot per session. [say] puts a session's [value] in words, and only
/// that value: two sessions with equal values must read the same.
Widget _chart(
  BuildContext c,
  List<ExerciseSession> sessions, {
  required String title,
  required String unit,
  required Color color,
  required bool bars,
  required String footnote,
  required double? Function(ExerciseSession) value,
  required String Function(ExerciseSession) say,
}) {
  final p = P.of(c);
  final ink = p.on(color);
  final series = [for (final s in sessions) value(s)];
  final axis = AxisSpec.of([for (final v in series) ?v],
      floor: bars ? 0 : null, format: axisFixedOrInt);
  String day(int i) => displayDate(c, sessions[i].at);
  return Surface(
    child: SlotScrub(
      series: series,
      anchor: sessions.last.at,
      dayWord: day,
      bars: bars,
      label: title,
      color: ink,
      format: (v) => say(sessions[series.indexOf(v)]),
      builder: (c, pick, scrub, panel) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ChartFrame(
            title: title,
            unit: unit,
            yAxis: axis,
            xLabels: [day(0), if (sessions.length > 1) day(sessions.length - 1)],
            footnote: footnote,
            series: series,
            child: scrub(CustomPaint(
              size: Size.infinite,
              painter: bars
                  ? Bars(series, ink,
                      highlight: pick ?? -1, axis: axis, t: animate(c, 1))
                  : LineChart(series, ink,
                      axis: axis,
                      selectedX:
                          pick == null ? null : pick / (series.length - 1),
                      t: animate(c, 1)),
            )),
          ),
          const SizedBox(height: S.x3),
          panel,
        ],
      ),
    ),
  );
}

// Daytime stress: the card on Home, the row on Health, and the screen behind
// both. Three levels, one colour each, no number out of 100. What was not read
// is a dot or an empty track, never a level.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_analytics/onehz.dart' show DaytimeStressLevel;

import '../../compute/stress_day.dart';
import '../../data/day_label.dart';
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../state/vitals_only.dart';
import '../skeleton/guide_plot.dart';
import '../ui2.dart';
import 'calm_breathing.dart';
import 'detail_load.dart';
import 'home_screen.dart' show clock, go, hm, repoOf;
import 'metric_detail.dart' show MetricDetail, dayNavLabel, detailScaffold;
import 'wellness_screen.dart' show stressLevelLabel;

/// A reading older than this is no longer "now", so its time is shown.
const int _nowSec = 60 * 60;

StressHue _hue(DaytimeStressLevel l) => switch (l) {
      DaytimeStressLevel.calm => StressHue.calm,
      DaytimeStressLevel.steady => StressHue.steady,
      DaytimeStressLevel.stressed => StressHue.stressed,
    };

String _name(DaytimeStressLevel l, AppLocalizations? t) => switch (l) {
      DaytimeStressLevel.calm => t?.stressCalm ?? 'Calm',
      DaytimeStressLevel.steady => t?.stressSteady ?? 'Steady',
      DaytimeStressLevel.stressed => t?.stressStressed ?? 'Stressed',
    };

/// Calm at 0, stressed at 1.
double _fraction(double position) => (1 - position) / 2;

String _slotClock(int slot) => clock((slot % 48) * kStressSlotMin);

/// The half hour [t] falls in.
int _slotOf(DateTime t) => (t.hour * 60 + t.minute) ~/ kStressSlotMin;

bool _isNow(StressSlot s) =>
    DateTime.now().millisecondsSinceEpoch ~/ 1000 - s.lastSec < _nowSec;

// ── the arc ────────────────────────────────────────────────────────────────

/// Where a reading sits between calm (left) and stressed (right). [half] is the
/// small half circle; otherwise it runs edge to edge across a wide card.
class StressArc extends StatelessWidget {
  const StressArc(this.slot, {super.key, this.half = true, this.width});
  final StressSlot? slot;
  final bool half;
  final double? width;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final s = slot;
    return ExcludeSemantics(
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: s == null ? 0 : _fraction(s.position)),
        duration: motion(c, Motion.slow),
        curve: Curves.easeOutCubic,
        builder: (_, v, _) => CustomPaint(
          size: half
              ? Size(width ?? 84, (width ?? 84) * 68 / 120)
              : const Size(double.infinity, 64),
          painter: _ArcPainter(
            s == null ? null : v,
            s == null ? p.track : _hue(s.level).mark(p),
            half ? p.track : null,
            half,
          ),
        ),
      ),
    );
  }
}

/// Left as it is in a placeholder: with no reading it already draws only its
/// empty track, where a ring would land on the level's name.
class _ArcPainter extends CustomPainter implements GuideDecoration {
  const _ArcPainter(this.v, this.color, this.track, this.half);
  final double? v;
  final Color color;

  /// Null: the level's own colour, faint.
  final Color? track;
  final bool half;

  @override
  void paint(Canvas c, Size z) {
    final Offset mid;
    final double r, from, sweep, stroke;
    if (half) {
      final k = z.width / 120;
      stroke = 10 * k;
      r = 52 * k;
      mid = Offset(z.width / 2, 60 * k);
      from = math.pi;
      sweep = math.pi;
    } else {
      // Ends just outside the card, 28 lower than the top of the curve.
      const top = 12.0, drop = 28.4;
      final reach = z.width / 2 + 8;
      stroke = 4.5;
      r = (reach * reach + drop * drop) / (2 * drop);
      mid = Offset(z.width / 2, top + r);
      final a = math.asin(reach / r);
      from = -math.pi / 2 - a;
      sweep = 2 * a;
    }
    final box = Rect.fromCircle(center: mid, radius: r);
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = stroke
      ..color = track ?? color.withValues(alpha: v == null ? 1 : .28);
    c.drawArc(box, from, sweep, false, pen);
    final at = v;
    if (at == null) return;
    final to = sweep * (.06 + .88 * at);
    c.drawArc(box, from, to, false, pen..color = color);
    if (half) return;
    c.drawCircle(
        mid + Offset.fromDirection(from + to, r), 7, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_ArcPainter o) =>
      o.v != v || o.color != color || o.track != track;
}

// ── Home and Health ────────────────────────────────────────────────────────

/// Today's latest level. Draws nothing until the strap has stored daytime
/// beats, nothing once its day is over, and nothing with Vitals only on. Not
/// built const: a rebuild of Home is what brings those checks up to date.
class ActiveStressCard extends StatefulWidget {
  const ActiveStressCard({super.key, this.day});

  /// Handed by a test or a preview.
  final StressDay? day;
  @override
  State<ActiveStressCard> createState() => _ActiveStressCardState();
}

class _ActiveStressCardState extends State<ActiveStressCard>
    with RevisionReload {
  late StressDay? _day = widget.day;
  bool _asked = false;

  @override
  bool get revisionReloads => widget.day == null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_asked || widget.day != null) return;
    _asked = true;
    reload();
  }

  @override
  void reload() => unawaited(_load());

  Future<void> _load() async {
    final repo = repoOf(context);
    if (repo == null) return;
    final t = beginRead(#stress);
    final day = await stressToday(repo);
    if (stillNewest(#stress, t)) setState(() => _day = day);
  }

  @override
  Widget build(BuildContext c) {
    final day = _day;
    if (day == null ||
        VitalsOnlyMode.instance.on ||
        (widget.day == null && day.day != todayLabel())) {
      return const SizedBox.shrink();
    }
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final last = day.slots.lastOrNull;
    final label = l?.stressActive ?? 'Active stress';
    final word = last == null
        ? (day.learning
            ? (l?.stressLearning ?? 'Getting to know you')
            : (l?.stressNoReading ?? 'No reading'))
        : _name(last.level, l);
    final when = last == null || _isNow(last)
        ? label
        : '$label · ${_slotClock(last.index)}';
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x3),
      child: Surface(
        onTap: () => go(c, const StressScreen()),
        semanticLabel: '$when, $word',
        child: Row(children: [
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    Icon(LucideIcons.brain, size: 16, color: p.on(C.purple)),
                    const SizedBox(width: S.x2),
                    Flexible(
                        child:
                            Text(when, style: F.cap.copyWith(color: p.ink2))),
                  ]),
                  const SizedBox(height: S.x1),
                  Text(word,
                      style: (last == null ? F.head : F.t2)
                          .copyWith(color: p.ink)),
                ]),
          ),
          const SizedBox(width: S.x3),
          StressArc(last),
        ]),
      ),
    );
  }
}

/// Today's reading, or null when there is none to show. A failed read is none:
/// neither door is the place to report it.
Future<StressDay?> stressToday(LocalRepository repo) async {
  try {
    final today = todayLabel();
    final days = await repo.getDaytimeStress();
    return days.where((d) => d.day == today).firstOrNull;
  } catch (e) {
    debugPrint('daytime stress read failed: $e');
    return null;
  }
}

/// The Health overview row, for a [day] with a reading or still learning.
Widget stressRow(BuildContext c, StressDay day) {
  final l = AppLocalizations.of(c);
  final last = day.slots.lastOrNull;
  final word = last == null
      ? (l?.stressLearningSub ?? 'Ready after a few days of wear')
      : _name(last.level, l);
  return MetricRow(
    LucideIcons.brain, C.purple, l?.healthRowStress ?? 'Stress', '',
    sub: last == null || _isNow(last)
        ? word
        : '$word · ${_slotClock(last.index)}',
    figure: StressArc(last, width: 42),
    onTap: () => go(c, const StressScreen()),
  );
}

// ── the screen ─────────────────────────────────────────────────────────────

class StressData {
  const StressData({this.days = const [], this.notes = const [], this.night});

  /// Oldest first.
  final List<StressDay> days;
  final List<StressNote> notes;

  /// The overnight stress level of last night, analytics' token.
  final String? night;

  StressDay on(String day) =>
      days.where((d) => d.day == day).firstOrNull ?? StressDay(day, const []);

  static Future<StressData> load(LocalRepository repo) async {
    final night = (await repo.getDayStress(todayLabel()));
    final block = night['stress'];
    return StressData(
      days: await repo.getDaytimeStress(days: kStressScreenDays),
      notes: await repo.getStressNotes(days: kStressScreenDays),
      night: night['served_day'] == todayLabel() && block is Map
          ? block['level'] as String?
          : null,
    );
  }
}

class StressScreen extends StatefulWidget {
  const StressScreen({super.key, this.data, this.tab = 0});
  final StressData? data;
  final int tab;
  @override
  State<StressScreen> createState() => _StressScreenState();
}

class _StressScreenState extends DetailState<StressScreen, StressData>
    with RevisionReload {
  _StressScreenState() : super('stress_day');

  late int _tab = widget.tab;
  String _day = todayLabel();

  /// The half hour under the finger.
  int? _at;

  @override
  StressData? get handed => widget.data;
  @override
  bool get revisionReloads => widget.data == null;
  @override
  void reload() => load(LoadCause.background);
  @override
  Future<StressData> read(LocalRepository repo) => StressData.load(repo);
  @override
  StressData shape(StressData? last) => const StressData();

  void _openDay(String day) => setState(() {
        _tab = 0;
        _day = day;
        _at = null;
      });

  @override
  Widget detail(BuildContext c, StressData? value) {
    final l = AppLocalizations.of(c);
    return detailScaffold(c, l?.healthRowStress ?? 'Stress', [
      SubTabs([
        l?.stressTabDay ?? 'Day',
        l?.stressTabWeek ?? 'Week',
        l?.stressTabMonth ?? 'Month',
      ], _tab, (i) => setState(() {
        _tab = i;
        _at = null;
      }), color: C.purple),
      const SizedBox(height: S.x3),
      if (Shown.failed(c, model.key))
        StatusCard(
          l?.wellnessLoadFailedTitle ?? 'This could not be read',
          l?.homeLoadFailedBody ?? 'Nothing was deleted.',
          fix: l?.homeTryAgain ?? 'Try again',
          icon: LucideIcons.databaseZap,
          onFix: () => load(LoadCause.retry),
        )
      else
        detailBody(
          c,
          (d) => switch (_tab) {
                0 => _dayView(c, d),
                1 => _weekView(c, d),
                _ => _monthView(c, d),
              }),
    ]);
  }

  // ── day ──

  List<Widget> _dayView(BuildContext c, StressData d) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final day = d.on(_day);
    final today = _day == todayLabel();
    final last = day.slots.lastOrNull;
    final now = today && last != null && _isNow(last) ? last : null;
    final at = day.slots.where((s) => s.index == _at).firstOrNull;
    final shown = at ?? (today ? last : _typical(day));
    // Nothing read yet today is not the same as nothing to compare with yet.
    final learning = today &&
        (day.learning || d.days.every((x) => x.slots.isEmpty));
    final when = [
      dayNavLabel(_day, l),
      if (at != null || (today && now == null && last != null))
        _slotClock(shown!.index),
    ].join(', ');
    final first = dayLabelOf(DateTime.now()
        .copyWith(day: DateTime.now().day - kStressScreenDays + 1));
    final runs = day.stressedRuns.reversed.toList();

    return [
      Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
            color: p.card, borderRadius: R.rXl, boxShadow: p.el(1)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Stack(alignment: Alignment.topCenter, children: [
            StressArc(shown, half: false),
            Padding(
              padding: const EdgeInsets.only(top: 28),
              child: Text(
                shown != null
                    ? _name(shown.level, l)
                    : learning
                    ? (l?.stressLearning ?? 'Getting to know you')
                    : (l?.stressNoReading ?? 'No reading'),
                textAlign: TextAlign.center,
                style: F.t2.copyWith(color: p.ink),
              ),
            ),
          ]),
          Padding(
            padding: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, S.x5),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(children: [
                    Expanded(
                        child: Text(when,
                            style: F.head.copyWith(color: p.ink))),
                    _arrow(c, LucideIcons.chevronLeft,
                        l?.stressPrevDay ?? 'Previous day',
                        _day.compareTo(first) > 0 ? -1 : 0),
                    _arrow(c, LucideIcons.chevronRight,
                        l?.stressNextDay ?? 'Next day', today ? 0 : 1),
                  ]),
                  if (learning)
                    Text(
                        l?.stressLearningSub ??
                            'Ready after a few days of wear',
                        style: F.cap.copyWith(color: p.ink3)),
                  const SizedBox(height: S.x3),
                  _DayBars(
                    key: ValueKey(_day),
                    day: day,
                    at: at?.index,
                    onAt: (i) => setState(() => _at = i),
                  ),
                  if (!learning) ...[
                    const SizedBox(height: S.x5),
                    _totals(c, (x) => day.minutes(x)),
                  ],
                ]),
          ),
        ]),
      ),
      const SizedBox(height: S.x3),
      if (today) _breathe(c, now?.level == DaytimeStressLevel.stressed),
      if (runs.isNotEmpty)
        Section(
          l?.stressTimes ?? 'Stressed times',
          _rows(c, [
            for (final r in runs)
              _runRow(c, d, day, r,
                  open: today && r.end > _slotOf(DateTime.now())),
          ]),
        ),
      if (today && d.night != null) ...[
        const SizedBox(height: S.x3),
        _rows(c, [
          _row(c,
              lead: Icon(LucideIcons.moon, size: 20, color: p.on(C.blue)),
              title: l?.healthSubLastNight ?? 'Last night',
              trail: Text(_capital(stressLevelLabel(l, d.night!) ?? d.night!),
                  style: F.body.copyWith(color: p.ink2)),
              onTap: () => go(c, const MetricDetail('stress'))),
        ]),
      ],
    ];
  }

  /// A finished day, drawn at the middle of its own level's half hours.
  static StressSlot? _typical(StressDay day) {
    final level = day.level;
    final of = day.slots.where((s) => s.level == level).toList();
    // Steady can also be stressed and calm in balance, with no steady half hour.
    if (of.isEmpty) {
      return day.slots.isEmpty ? null : StressSlot(0, 0, day.slots.last.lastSec);
    }
    return StressSlot(0,
        of.fold(0.0, (a, s) => a + s.position) / of.length, of.last.lastSec);
  }

  Widget _arrow(BuildContext c, IconData icon, String label, int step) {
    final p = P.of(c);
    return Pressable(
      semanticLabel: label,
      onTap: step == 0
          ? null
          : () {
              final t = DateTime.parse(_day);
              _openDay(dayLabelOf(DateTime(t.year, t.month, t.day + step)));
            },
      child: Icon(icon, size: 20, color: step == 0 ? p.line : p.ink2),
    );
  }

  Widget _breathe(BuildContext c, bool hot) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final ink = hot ? StressHue.calm.ink : p.ink;
    final name = l?.stressBreathing ?? '4-7-8 breathing';
    final time = l?.calmBreathingMinutesAbbrev(3) ?? '3 min';
    return Pressable(
      semanticLabel: '$name, $time',
      onTap: () => go(
          c, const CalmBreathing(pattern: 'four_seven_eight', minutes: 3)),
      child: Container(
        constraints: const BoxConstraints(minHeight: S.x16),
        padding: const EdgeInsets.fromLTRB(10, S.x2, S.x6, S.x2),
        decoration: BoxDecoration(
            color: hot ? StressHue.calm.fill : p.card,
            borderRadius: R.rPill,
            boxShadow: hot ? null : p.el(1)),
        child: Row(children: [
          Container(
            width: S.tap,
            height: S.tap,
            decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: hot ? StressHue.calm.ink : StressHue.calm.fill),
            child: Icon(LucideIcons.play,
                size: 20,
                color: hot ? StressHue.calm.fill : StressHue.calm.ink),
          ),
          const SizedBox(width: S.x3),
          Expanded(child: Text(name, style: F.head.copyWith(color: ink))),
          const SizedBox(width: S.x2),
          Text(time, style: F.body.copyWith(color: hot ? ink : p.ink3)),
        ]),
      ),
    );
  }

  Widget _runRow(BuildContext c, StressData d, StressDay day, StressRun r,
      {required bool open}) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final length = hm((r.end - r.start) * kStressSlotMin);
    final note = stressNoteOn(
        d.notes, day.day, day.secAt(r.start), day.secAt(r.end));
    final said = [
      if (note.mood != null) _moods(l)[note.mood!.clamp(0, 4)],
      for (final t in note.tags) ?_tags(l)[t]?.$2,
    ];
    return _row(
      c,
      title: open
          ? (l?.stressRangeNow(_slotClock(r.start)) ??
              '${_slotClock(r.start)} to now')
          : _range(r, l),
      sub: open ? (l?.stressSoFar(length) ?? '$length so far') : length,
      trail: Container(
        constraints: const BoxConstraints(minHeight: 32),
        padding: const EdgeInsets.symmetric(horizontal: S.x3, vertical: S.x1),
        decoration: BoxDecoration(color: p.card2, borderRadius: R.rPill),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (said.isEmpty) ...[
            Icon(LucideIcons.plus, size: 15, color: p.ink2),
            const SizedBox(width: S.x1),
          ],
          Flexible(
            child: Text(
                said.isEmpty ? (l?.stressAddNote ?? 'Add a note') : said.join(', '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: F.cap.copyWith(
                    color: p.ink2, fontWeight: FontWeight.w600)),
          ),
        ]),
      ),
      chevron: false,
      onTap: () async {
        final repo = repoOf(c);
        await showModalBottomSheet<void>(
          context: c,
          isScrollControlled: true,
          useSafeArea: true,
          showDragHandle: true,
          sheetAnimationStyle: sheetMotion(c),
          backgroundColor: p.card,
          shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(top: Radius.circular(R.xl))),
          builder: (_) => _NoteSheet(
            title: open
                ? (l?.stressRangeNow(_slotClock(r.start)) ??
                    '${_slotClock(r.start)} to now')
                : _range(r, l),
            length: length,
            note: note,
            save: (n) async {
              await repo!.putStressNote(n);
              // Before the sheet closes, so it never reopens on the old note.
              if (mounted) await load(LoadCause.background);
            },
          ),
        );
      },
    );
  }

  // ── week ──

  List<Widget> _weekView(BuildContext c, StressData d) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final t = DateTime.now();
    String ago(int n) => dayLabelOf(DateTime(t.year, t.month, t.day - n));
    final week = [for (var i = 6; i >= 0; i--) d.on(ago(i))];
    // Same weekday as today, both up to the last full half hour.
    final slotNow = _slotOf(t);
    final before = [
      for (var i = 13; i >= 8; i--) d.on(ago(i)),
      d.on(ago(7)).before(slotNow),
    ];
    final sofar = [...week.take(6), week.last.before(slotNow)];
    int sum(List<StressDay> w, DaytimeStressLevel x) =>
        w.fold(0, (a, e) => a + e.minutes(x));
    final read = week.where((e) => e.slots.isNotEmpty).toList();
    final stress = sum(week, DaytimeStressLevel.stressed);
    final change = sum(sofar, DaytimeStressLevel.stressed) -
        sum(before, DaytimeStressLevel.stressed);
    // Two weeks worn for different lengths of time do not compare.
    final readNow = sofar.fold(0, (a, e) => a + e.readMin);
    final readThen = before.fold(0, (a, e) => a + e.readMin);
    final fair = math.min(readNow, readThen) >= 20 * 60 &&
        math.min(readNow, readThen) >= .7 * math.max(readNow, readThen);
    final tallest = week.fold(0, (a, e) => math.max(a, e.readMin));
    final by = [...read]..sort((a, b) => a
        .minutes(DaytimeStressLevel.stressed)
        .compareTo(b.minutes(DaytimeStressLevel.stressed)));
    final worst = by.lastOrNull, best = by.firstOrNull;

    return [
      if (read.isEmpty) _unread(c, d, l?.stressLast7 ?? 'in the last 7 days')
      else _headline(
        c,
        !fair
            ? (l?.stressWeekTotal(hm(stress)) ?? '${hm(stress)} stressed')
            : change == 0
            ? (l?.stressWeekSame ?? 'As much stress')
            : change < 0
            ? (l?.stressWeekLess(hm(-change)) ?? '${hm(-change)} less stress')
            : (l?.stressWeekMore(hm(change)) ?? '${hm(change)} more stress'),
        !fair
            ? (l?.stressLast7 ?? 'in the last 7 days')
            : change == 0
            ? (l?.stressAsLastWeek ?? 'as this time last week')
            : (l?.stressThanLastWeek ?? 'than this time last week'),
      ),
      Surface(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            for (final (i, e) in week.indexed) ...[
              if (i > 0) const SizedBox(width: S.x2),
              Expanded(
                child: Pressable(
                  onTap: e.slots.isEmpty ? null : () => _openDay(e.day),
                  semanticLabel:
                      '${_weekday(e.day, l)}, ${e.slots.isEmpty ? (l?.stressNoReading ?? 'No reading') : (l?.stressWeekTotal(hm(e.minutes(DaytimeStressLevel.stressed))) ?? '${hm(e.minutes(DaytimeStressLevel.stressed))} stressed')}',
                  child: Column(children: [
                    SizedBox(
                      height: 200,
                      child: Column(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            if (e.slots.isEmpty)
                              Container(
                                  height: 6,
                                  decoration: BoxDecoration(
                                      color: p.card2, borderRadius: R.rPill)),
                            for (final x in _order)
                              if (e.minutes(x) > 0)
                                Container(
                                  height: math.max(
                                      6, 190 * e.minutes(x) / tallest),
                                  margin: const EdgeInsets.only(top: 2),
                                  decoration: BoxDecoration(
                                      color: _hue(x).mark(p),
                                      borderRadius: R.rSm),
                                ),
                          ]),
                    ),
                    const SizedBox(height: S.x2),
                    Text(_initial(e.day, l),
                        style: F.cap.copyWith(
                            fontWeight: FontWeight.w600,
                            color: i == 6 ? p.ink : p.ink2)),
                  ]),
                ),
              ),
            ],
          ]),
          if (read.isNotEmpty) ...[
            const SizedBox(height: S.x5),
            _totals(c, (x) => sum(week, x)),
          ],
        ]),
      ),
      if (worst != null &&
          read.length > 1 &&
          worst.minutes(DaytimeStressLevel.stressed) > 0) ...[
        Section(l?.stressMostOn ?? 'Most stressed on',
            _rows(c, [_weekRow(c, worst, longest: true)])),
        Section(l?.stressCalmestOn ?? 'Calmest on',
            _rows(c, [_weekRow(c, best!)])),
      ],
    ];
  }

  Widget _weekRow(BuildContext c, StressDay e, {bool longest = false}) {
    final l = AppLocalizations.of(c);
    final runs = [...e.stressedRuns]
      ..sort((a, b) => (b.end - b.start).compareTo(a.end - a.start));
    return _row(c,
        title: _weekday(e.day, l),
        sub: longest && runs.isNotEmpty
            ? (l?.stressLongest(_range(runs.first, l)) ??
                'Longest, ${_range(runs.first, l)}')
            : '',
        trail: Text(hm(e.minutes(DaytimeStressLevel.stressed)),
            style: F.n17.copyWith(color: P.of(c).ink)),
        onTap: () => _openDay(e.day));
  }

  // ── month ──

  List<Widget> _monthView(BuildContext c, StressData d) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final t = DateTime.now();
    final today = todayLabel();
    final grid = [
      for (var i = 0; i < 35; i++)
        dayLabelOf(DateTime(t.year, t.month, t.day - t.weekday + 1 - 28 + i)),
    ];
    final days = [for (final g in grid) d.on(g)];
    final read = days.where((e) => e.slots.isNotEmpty).toList();
    final n =
        read.where((e) => e.level == DaytimeStressLevel.stressed).length;

    final tags = <String, int>{};
    for (final note in d.notes.where((n) => n.day.compareTo(grid.first) >= 0)) {
      for (final k in note.tags) {
        tags[k] = (tags[k] ?? 0) + 1;
      }
    }
    final said = (tags.entries.where((e) => _tags(l).containsKey(e.key)).toList()
          ..sort((a, b) => b.value.compareTo(a.value)))
        .take(5)
        .toList();

    return [
      if (read.isEmpty)
        _unread(c, d, l?.stressLast5Weeks ?? 'in the last 5 weeks')
      else _headline(c, l?.stressMonthDays(n) ?? (n == 1 ? '1 stressed day' : '$n stressed days'),
          l?.stressLast5Weeks ?? 'in the last 5 weeks'),
      Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x3, vertical: S.x4),
        child: Column(children: [
          Row(children: [
            for (var i = 0; i < 7; i++)
              Expanded(
                  child: Text(_initial(grid[i], l),
                      textAlign: TextAlign.center,
                      style: F.over.copyWith(color: p.ink3))),
          ]),
          for (var w = 0; w < 5; w++)
            Row(children: [
              for (final e in days.sublist(w * 7, w * 7 + 7))
                Expanded(child: _disc(c, e, today)),
            ]),
        ]),
      ),
      ..._pattern(c, read),
      if (said.isNotEmpty)
        Section(
          l?.stressInNotes ?? 'In your notes',
          Surface(
            child: Column(children: [
              for (final (i, e) in said.indexed) ...[
                if (i > 0) const SizedBox(height: S.x4),
                Row(children: [
                  Expanded(
                      flex: 3,
                      child: Text(_tags(l)[e.key]!.$2,
                          style: F.body.copyWith(color: p.ink))),
                  Expanded(
                    flex: 5,
                    child: progressBar(
                        frac: e.value / said.first.value,
                        color: StressHue.stressed.mark(p)),
                  ),
                  SizedBox(
                      width: S.x10,
                      child: Text('${e.value}×',
                          textAlign: TextAlign.end,
                          style: F.body.copyWith(
                              color: p.ink, fontWeight: FontWeight.w600))),
                ]),
              ],
            ]),
          ),
        ),
    ];
  }

  Widget _disc(BuildContext c, StressDay e, String today) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final level = e.level;
    final hue = level == null ? null : _hue(level);
    final future = e.day.compareTo(today) > 0;
    return Pressable(
      onTap: level == null ? null : () => _openDay(e.day),
      semanticLabel:
          '${dayNavLabel(e.day, l)}, ${level == null ? (l?.stressNoReading ?? 'No reading') : _name(level, l)}',
      child: Container(
        width: 38,
        height: 38,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: hue?.fill ?? (future ? p.card2 : p.line),
          border: e.day == today ? Border.all(color: p.ink, width: 2) : null,
        ),
        child: FittedBox(
          child: Text('${DateTime.parse(e.day).day}',
              style: F.cap.copyWith(color: hue?.ink ?? p.ink2)),
        ),
      ),
    );
  }

  /// Stressed minutes by weekday and part of the day, averaged over the days
  /// that were read. Named only once there are two weeks to read it from and
  /// it was not one single bad day.
  List<Widget> _pattern(BuildContext c, List<StressDay> read) {
    if (read.length < 7) return const [];
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final names = [
      l?.stressMorning ?? 'Morning',
      l?.stressMidday ?? 'Midday',
      l?.stressAfternoon ?? 'Afternoon',
      l?.stressEvening ?? 'Evening',
    ];
    int part(int slot) => slot < 22 ? 0 : slot < 28 ? 1 : slot < 36 ? 2 : 3;
    final total = List.generate(4, (_) => List.filled(7, 0));
    final hit = List.generate(4, (_) => List.generate(7, (_) => <String>{}));
    final seen = List.filled(7, 0);
    for (final e in read) {
      final w = DateTime.parse(e.day).weekday - 1;
      seen[w]++;
      for (final s in e.slots) {
        if (s.level != DaytimeStressLevel.stressed) continue;
        total[part(s.index)][w] += kStressSlotMin;
        hit[part(s.index)][w].add(e.day);
      }
    }
    double mean(int r, int w) => seen[w] == 0 ? 0 : total[r][w] / seen[w];
    var top = (0, 0);
    for (var r = 0; r < 4; r++) {
      for (var w = 0; w < 7; w++) {
        if (mean(r, w) > mean(top.$1, top.$2)) top = (r, w);
      }
    }
    final most = mean(top.$1, top.$2);
    if (most == 0) return const [];
    final sure = read.length >= 14 && hit[top.$1][top.$2].length >= 2;
    // 5 January 2026 is a Monday.
    String monday(int w) => dayLabelOf(DateTime(2026, 1, 5 + w));
    final day = _weekday(monday(top.$2), l);
    return [
      Section(
        !sure
            ? (l?.stressWhen ?? 'When it happens')
            : switch (top.$1) {
                0 => l?.stressMostlyMorning(day) ?? 'Mostly $day mornings',
                1 => l?.stressMostlyMidday(day) ?? 'Mostly $day middays',
                2 => l?.stressMostlyAfternoon(day) ?? 'Mostly $day afternoons',
                _ => l?.stressMostlyEvening(day) ?? 'Mostly $day evenings',
              },
        Surface(
          child: Column(children: [
            Row(children: [
              const Expanded(flex: 2, child: SizedBox()),
              for (var w = 0; w < 7; w++)
                Expanded(
                    child: Text(_initial(monday(w), l),
                        textAlign: TextAlign.center,
                        style: F.over.copyWith(color: p.ink3))),
            ]),
            for (var r = 0; r < 4; r++)
              Row(children: [
                Expanded(
                    flex: 2,
                    child: Text(names[r],
                        style: F.cap.copyWith(color: p.ink2))),
                for (var w = 0; w < 7; w++)
                  Expanded(
                    child: SizedBox(
                      height: S.x8,
                      child: Center(
                        child: Container(
                          width: mean(r, w) == 0 ? 5 : 7 + 21 * mean(r, w) / most,
                          height: mean(r, w) == 0 ? 5 : 7 + 21 * mean(r, w) / most,
                          decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: mean(r, w) == 0
                                  ? p.line
                                  : StressHue.stressed.mark(p)),
                        ),
                      ),
                    ),
                  ),
              ]),
          ]),
        ),
      ),
    ];
  }

  // ── shared parts ──

  static const _order = [
    DaytimeStressLevel.calm,
    DaytimeStressLevel.steady,
    DaytimeStressLevel.stressed,
  ];

  /// The headline with nothing to count: none is not zero.
  Widget _unread(BuildContext c, StressData d, String when) {
    final l = AppLocalizations.of(c);
    return d.days.every((x) => x.slots.isEmpty)
        ? _headline(c, l?.stressLearning ?? 'Getting to know you',
            l?.stressLearningSub ?? 'Ready after a few days of wear')
        : _headline(c, l?.stressNoReading ?? 'No reading', when);
  }

  Widget _headline(BuildContext c, String big, String rest) {
    final p = P.of(c);
    return Padding(
      padding: const EdgeInsets.fromLTRB(S.x1, S.x2, S.x1, S.x5),
      child: Text.rich(TextSpan(
        style: F.t1.copyWith(color: p.ink),
        text: '$big\n',
        children: [TextSpan(text: rest, style: TextStyle(color: p.ink3))],
      )),
    );
  }

  Widget _totals(BuildContext c, int Function(DaytimeStressLevel) minutes) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      spacing: S.x3,
      runSpacing: S.x3,
      children: [
        for (final x in _order)
          MergeSemantics(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(mainAxisSize: MainAxisSize.min, children: [
                    Container(
                        width: S.x4,
                        height: 7,
                        decoration: BoxDecoration(
                            color: _hue(x).mark(p), borderRadius: R.rPill)),
                    const SizedBox(width: 6),
                    Flexible(
                        child: Text(_name(x, l),
                            style: F.cap.copyWith(color: p.ink2))),
                  ]),
                  const SizedBox(height: S.x1),
                  Text(hm(minutes(x)), style: F.n17.copyWith(color: p.ink)),
                ]),
          ),
      ],
    );
  }

  Widget _rows(BuildContext c, List<Widget> rows) => Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x4),
        child: Column(children: [
          for (final (i, r) in rows.indexed) ...[
            if (i > 0) Divider(color: P.of(c).line, height: 1),
            r,
          ],
        ]),
      );

  Widget _row(BuildContext c,
      {required String title,
      String sub = '',
      Widget? lead,
      required Widget trail,
      bool chevron = true,
      VoidCallback? onTap}) {
    final p = P.of(c);
    return Pressable(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: S.x16),
        child: Row(children: [
          if (lead != null) ...[lead, const SizedBox(width: S.x3)],
          Expanded(
            child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: F.body.copyWith(color: p.ink)),
                  if (sub.isNotEmpty)
                    Text(sub, style: F.cap.copyWith(color: p.ink3)),
                ]),
          ),
          const SizedBox(width: S.x3),
          ConstrainedBox(
            constraints:
                BoxConstraints(maxWidth: MediaQuery.sizeOf(c).width * .42),
            child: trail,
          ),
          if (chevron) ...[
            const SizedBox(width: S.x2),
            Icon(LucideIcons.chevronRight, size: 18, color: p.ink3),
          ],
        ]),
      ),
    );
  }

  static String _capital(String s) =>
      s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

  static String _range(StressRun r, AppLocalizations? l) {
    final a = _slotClock(r.start), b = _slotClock(r.end);
    return l?.stressRange(a, b) ?? '$a to $b';
  }

  static String _weekday(String day, AppLocalizations? l) =>
      localizedDate(DateTime.parse(day), l?.localeName ?? 'en',
          pattern: 'EEEE');

  static String _initial(String day, AppLocalizations? l) =>
      localizedDate(DateTime.parse(day), l?.localeName ?? 'en',
          pattern: 'ccccc');
}

// ── the day's bars ─────────────────────────────────────────────────────────

class _DayBars extends StatelessWidget {
  const _DayBars(
      {super.key, required this.day, required this.at, required this.onAt});
  final StressDay day;
  final int? at;
  final ValueChanged<int?> onAt;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final slots = day.slots;
    // 07:00 to 23:00, wider only when the day was.
    var lo = 14, hi = 46;
    if (slots.isNotEmpty) {
      lo = math.min(lo, slots.first.index ~/ 2 * 2);
      hi = math.max(hi, (slots.last.index + 2) ~/ 2 * 2);
    }
    StressSlot? near(double v) {
      final x = lo + v * (hi - lo) - .5;
      StressSlot? best;
      for (final s in slots) {
        if (best == null || (s.index - x).abs() < (best.index - x).abs()) {
          best = s;
        }
      }
      return best;
    }

    final now = slots.indexWhere((s) => s.index == at);
    // The next half hour that was read, a screen reader's one step.
    double? beside(int by) {
      if (now < 0) return null;
      final i = slots[(now + by).clamp(0, slots.length - 1)].index;
      return (i - lo + .5) / (hi - lo);
    }

    final ticks = [for (var i = 0; i < 4; i++) lo + (hi - lo) * i ~/ 4];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Scrubber(
        label: l?.stressYourDay ?? 'Your day',
        value: at == null ? null : (at! - lo + .5) / (hi - lo),
        step: 1 / (hi - lo),
        up: beside(1),
        down: beside(-1),
        describe: (v) {
          final s = near(v);
          return s == null
              ? (l?.stressNoReading ?? 'No reading')
              : '${_slotClock(s.index)}, ${_name(s.level, l)}';
        },
        onChanged: (v) => onAt(near(v)?.index),
        onEnd: () => onAt(null),
        child: TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: 1),
          duration: motion(c, Motion.reveal),
          curve: Curves.easeOutCubic,
          builder: (_, t, _) => CustomPaint(
            size: const Size(double.infinity, 124),
            painter: _BarsPainter(slots, lo, hi, at, t, p),
          ),
        ),
      ),
      const SizedBox(height: S.x2),
      ExcludeSemantics(
        child: Row(children: [
          for (final t in ticks)
            Expanded(
                child: Padding(
              padding: const EdgeInsetsDirectional.only(end: S.x2),
              child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: AlignmentDirectional.centerStart,
              child: Text(_slotClock(t),
                  style: F.over.copyWith(color: p.ink3)),
            ))),
        ]),
      ),
    ]);
  }
}

class _BarsPainter extends CustomPainter implements GuidePlot {
  const _BarsPainter(this.slots, this.lo, this.hi, this.at, this.t, this.p);
  @override
  Color get guideLineColor => StressHue.steady.mark(p);
  final List<StressSlot> slots;
  final int lo, hi;
  final int? at;
  final double t;
  final P p;

  @override
  void paint(Canvas c, Size z) {
    final n = hi - lo;
    final w = z.width / n, bar = math.max(1.0, w - 3);
    final by = {for (final s in slots) s.index: s};
    RRect box(int i, double h) => RRect.fromRectAndRadius(
        Rect.fromLTWH((i - lo) * w + (w - bar) / 2, z.height - h, bar, h),
        Radius.circular(bar / 2));
    for (var i = lo; i < hi; i++) {
      final s = by[i];
      // Worn but moving, or nothing clean to read.
      if (s == null &&
          slots.isNotEmpty &&
          i > slots.first.index &&
          i < slots.last.index) {
        c.drawCircle(Offset((i - lo + .5) * w, z.height - 4), 2,
            Paint()..color = p.ink3);
        continue;
      }
      c.drawRRect(box(i, z.height), Paint()..color = p.card2);
      if (s == null) continue;
      final h = z.height * math.max(.07, _fraction(s.position)) * t;
      c.drawRRect(
          box(i, math.max(h, bar)),
          Paint()
            ..color = _hue(s.level)
                .mark(p)
                .withValues(alpha: at == null || at == i ? 1 : .35));
    }
  }

  @override
  bool shouldRepaint(_BarsPainter o) =>
      o.slots != slots ||
      o.at != at ||
      o.t != t ||
      o.lo != lo ||
      o.hi != hi ||
      o.p.dark != p.dark;
}

// ── the note ───────────────────────────────────────────────────────────────

List<String> _moods(AppLocalizations? l) => [
      l?.stressMoodAwful ?? 'Awful',
      l?.stressMoodBad ?? 'Bad',
      l?.stressMoodOkay ?? 'Okay',
      l?.stressMoodGood ?? 'Good',
      l?.stressMoodGreat ?? 'Great',
    ];

/// The stored key, its icon and its name.
Map<String, (IconData, String)> _tags(AppLocalizations? l) => {
      'work': (LucideIcons.briefcase, l?.stressTagWork ?? 'Work'),
      'meeting': (LucideIcons.users, l?.stressTagMeeting ?? 'Meeting'),
      'travel': (LucideIcons.car, l?.stressTagTravel ?? 'Travel'),
      'caffeine': (LucideIcons.coffee, l?.stressTagCaffeine ?? 'Caffeine'),
      'argument': (
        LucideIcons.messageCircle,
        l?.stressTagArgument ?? 'Argument'
      ),
      'excited': (LucideIcons.partyPopper, l?.stressTagExcited ?? 'Excited'),
      'unwell': (LucideIcons.thermometer, l?.stressTagUnwell ?? 'Unwell'),
      'other': (LucideIcons.plus, l?.stressTagOther ?? 'Other'),
    };

class _NoteSheet extends StatefulWidget {
  const _NoteSheet(
      {required this.title,
      required this.length,
      required this.note,
      required this.save});
  final String title, length;
  final StressNote note;
  final Future<void> Function(StressNote) save;
  @override
  State<_NoteSheet> createState() => _NoteSheetState();
}

class _NoteSheetState extends State<_NoteSheet> {
  late int? _mood = widget.note.mood;
  late final Set<String> _picked = {...widget.note.tags};
  bool _saving = false, _failed = false;

  /// Closes only once it is stored, so a failed write keeps what was picked.
  Future<void> _save() async {
    setState(() {
      _saving = true;
      _failed = false;
    });
    try {
      final n = widget.note;
      await widget.save(StressNote(n.startSec, n.endSec, n.day,
          mood: _mood, tags: _picked.toList()));
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      debugPrint('stress note not saved: $e');
      if (!mounted) return;
      setState(() {
        _saving = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final moods = _moods(l);
    Widget chip(String label, bool on, VoidCallback tap,
            {IconData? icon, StressHue? hue}) =>
        Semantics(
          selected: on,
          child: Pressable(
            onTap: _saving ? null : tap,
            semanticLabel: label,
            child: Container(
              constraints: const BoxConstraints(minHeight: S.tap),
              padding:
                  const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x2),
              decoration: BoxDecoration(
                  color: !on ? p.card2 : hue?.fill ?? p.ink,
                  borderRadius: R.rPill),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (icon != null) ...[
                  Icon(icon, size: 17, color: on ? p.card : p.ink),
                  const SizedBox(width: S.x2),
                ],
                Flexible(
                  child: Text(label,
                      style: F.body.copyWith(
                          fontWeight: FontWeight.w600,
                          color: !on ? p.ink : hue?.ink ?? p.card)),
                ),
              ]),
            ),
          ),
        );
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(S.x5, 0, S.x5, S.x5),
        child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(widget.title, style: F.t2.copyWith(color: p.ink)),
              Text(
                  l?.stressForTime(widget.length) ??
                      'Stressed for ${widget.length}',
                  style: F.body.copyWith(color: p.ink3)),
              const SizedBox(height: S.x5),
              Text(l?.stressHowFeel ?? 'How did you feel?',
                  style: F.head.copyWith(color: p.ink)),
              const SizedBox(height: S.x3),
              Wrap(spacing: S.x2, runSpacing: S.x2, children: [
                for (final (i, m) in moods.indexed)
                  chip(m, _mood == i,
                      () => setState(() => _mood = _mood == i ? null : i),
                      hue: i < 2
                          ? StressHue.stressed
                          : i == 2
                          ? StressHue.steady
                          : StressHue.calm),
              ]),
              const SizedBox(height: S.x6),
              Text(l?.stressWhatGoing ?? 'What was going on?',
                  style: F.head.copyWith(color: p.ink)),
              const SizedBox(height: S.x3),
              Wrap(spacing: S.x2, runSpacing: S.x2, children: [
                for (final e in _tags(l).entries)
                  chip(
                      e.value.$2,
                      _picked.contains(e.key),
                      () => setState(() => _picked.contains(e.key)
                          ? _picked.remove(e.key)
                          : _picked.add(e.key)),
                      icon: e.value.$1),
              ]),
              const SizedBox(height: S.x6),
              if (_failed)
                Padding(
                  padding: const EdgeInsets.only(bottom: S.x3),
                  child: Text(
                      l?.journalComposeSaveFailed ??
                          'Could not save it — check storage and retry.',
                      style: F.cap.copyWith(color: p.ink2)),
                ),
              BigButton(l?.stressSave ?? 'Save',
                  color: C.purple, busy: _saving, onTap: _saving ? null : _save),
            ]),
      ),
    );
  }
}

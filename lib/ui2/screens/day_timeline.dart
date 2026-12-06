import '../../l10n/presentation_text.dart';
import '../../l10n/display_text.dart';
// DAY TIMELINE — what happened, in the order it happened.
//
// Every screen in this app answers "how much" for one number over many days.
// None of them answered "what was going on around then", which is the question
// somebody asks the moment a line moves: the workout, the nap, the coffee at
// nine, the night the band spent on the charger. The pieces were all on disk
// and all on the same axis already — `getDayTimeline` joins HR, HRV, sleep,
// naps, sessions and events; `getDayWear` holds the off-wrist segments; meals,
// doses and timed journal fields each carry their own clock — and nothing put
// them in one column.
//
// WHAT IT IS NOT. It is not an explanation. Two things next to each other on a
// clock is adjacency, and adjacency is not cause — a timeline is the most
// tempting place in the app to imply otherwise, so the page states the limit
// in the same words the journal findings use and never orders items by
// anything but time.
//
// A THING WITH NO CLOCK DOES NOT GET A PLACE ON ONE. A journal note is stored
// per DAY with no time, and so is a meal logged without one. Placing those
// anywhere on the axis — midnight, noon, the middle — would be inventing the
// one fact the entry is missing. They go in their own block underneath, which
// says what it is.

import 'dart:convert' show jsonDecode;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../../ble/adapters/signals.dart' show InputSignal;
import '../../compute/inputs/canonical.dart' show timelineObservations;
import '../../compute/inputs/measurement_inputs.dart'
    show bmiScalesOf, nearWeight;
import '../../compute/profile.dart' show bmiOf;
import '../../compute/substrate.dart' show kMinPlausibleHr, kMaxPlausibleHr;
import '../../data/coverage_resolver.dart' show OwnedSpan, coverageFromJson, spanAt;
import '../../data/day_label.dart' show localDayEndSec;
import '../../data/triathlon_store.dart' show kTriathlonDoubleTapEventId;
import '../../data/db.dart';
import '../../data/journal_fields.dart';
import '../../data/local_repository.dart';
import '../../data/med_store.dart';
import '../../data/nutrition_store.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/locale_controller.dart';
import '../activity/catalogue.dart' show activityByName;
import '../profile/devices.dart'
    show DeviceFilter, DeviceOption, signalCandidates;
import '../profile/wearable_numbers.dart' show deviceScoreLabel, observationTitle;
import '../ui2.dart';
import 'home_screen.dart' show clockOfTs, prettyDay, repoOf;
import 'metric_detail.dart' show dayNavRow, detailScaffold, pickDay;

/// One thing that happened, at a time it is known to have happened at.
@immutable
class Moment {
  const Moment({
    required this.at,
    required this.title,
    required this.icon,
    this.color,
    this.until,
    this.detail = '',
    this.members = const <int>[],
  });

  /// Epoch seconds. The ONLY sort key — nothing on this page is ranked.
  final int at;

  /// Epoch seconds when this was a span rather than an instant.
  final int? until;

  final String title;
  final String detail;
  final IconData icon;

  /// The accent this line is drawn in, or NULL for a fact about the band
  /// rather than about the person — the charger, the restart, the wrist it was
  /// not on. Those render in muted ink, because a colour is a claim that the
  /// row belongs to a domain and none of them do.
  final Color? color;

  /// Epoch seconds of each event folded into this line, in order, when it is a
  /// run of the same band event (see [kEventRunGapSec]); empty for anything
  /// that stands alone. [MomentRow] opens a run to these.
  final List<int> members;
}

/// Something that was logged for this day and carries no time of day. Kept
/// apart from [Moment] by the type, so it cannot accidentally be placed.
@immutable
class DayNote {
  const DayNote(this.title, this.detail, this.icon);
  final String title, detail;
  final IconData icon;
}

/// Band events worth a line. Everything else the strap emits is about the
/// strap — bonds, flash writes, sync bookkeeping — and belongs on Devices, not
/// in somebody's day.
Map<int, (String, IconData)> _events(AppLocalizations? l) => {
  7: (l?.dayTimelineChargerOn ?? 'On the charger', LucideIcons.batteryCharging),
  8: (l?.dayTimelineChargerOff ?? 'Off the charger', LucideIcons.batteryFull),
  kTriathlonDoubleTapEventId: (l?.dayTimelineDoubleTap ?? 'You double-tapped the band', LucideIcons.hand),
  15: (l?.dayTimelineRestarted ?? 'The band restarted', LucideIcons.rotateCw),
  21: (l?.dayTimelineBatteryPackAttached ?? 'Battery pack attached',
      LucideIcons.batteryCharging),
  22: (l?.dayTimelineBatteryPackRemoved ?? 'Battery pack removed', LucideIcons.battery),
  57: (l?.dayTimelineAlarmWentOff ?? 'Alarm went off', LucideIcons.alarmClock),
};

/// The same band event closer to the last one than this is one run on the
/// timeline (double-taps, restarts, an alarm's snoozes).
const int kEventRunGapSec = 10 * 60;

/// An off-wrist gap shorter than this is a dropout, not an event in a day.
/// Listing every one of them would bury the four that mean something under
/// forty that mean the strap moved.
const int kMinOffWristMin = 15;

String _dur(num? minutes, AppLocalizations? l) {
  if (minutes == null) return '';
  final m = minutes.round();
  return presentationText(l, m < 60 ? '${m}m' : '${m ~/ 60}h ${m % 60}m');
}

String _span(int from, int? to) =>
    to == null ? clockOfTs(from) : '${clockOfTs(from)} – ${clockOfTs(to)}';

/// THE JOIN. Pure, so the ordering and the placement rules are testable
/// without a database or a frame.
///
/// [timeline] is `getDayTimeline`, [wear] is `getDayWear`. Everything else is
/// one store each. A source that returned nothing simply contributes nothing —
/// there is no placeholder for a domain the user does not use.
List<Moment> dayMoments({
  required Map<String, dynamic> timeline,
  Map<String, dynamic> wear = const {},
  List<FoodEntry> meals = const [],
  List<({String label, int at})> doses = const [],
  Map<String, JournalMetricValue> journal = const {},
  List<JournalFieldSpec> fields = const [],
  AppLocalizations? l,
}) {
  final out = <Moment>[];
  int? asInt(Object? v) => (v as num?)?.toInt();

  // Sleep. The onset normally sits in the PREVIOUS calendar day — a day's
  // sleep is the night that ended that morning — so it sorts to the top and
  // reads as what it is: you were already asleep when this day started.
  for (final s in (timeline['sleep'] as List?) ?? const []) {
    if (s is! Map) continue;
    final on = asInt(s['onset_ts']), off = asInt(s['wake_ts']);
    if (on == null || off == null) continue;
    out.add(
      Moment(
        at: on,
        until: off,
        title: l?.dayTimelineAsleep ?? 'Asleep',
        detail: '${_span(on, off)} · ${_dur((off - on) / 60, l)}',
        icon: LucideIcons.moon,
        color: C.blue,
      ),
    );
  }

  for (final n in (timeline['naps'] as List?) ?? const []) {
    if (n is! Map) continue;
    final on = asInt(n['start']), off = asInt(n['end']);
    if (on == null) continue;
    out.add(
      Moment(
        at: on,
        until: off,
        title: l?.dayTimelineNap ?? 'Nap',
        detail: '${_span(on, off)} · ${_dur(n['duration_min'] as num?, l)}',
        icon: LucideIcons.bedDouble,
        color: C.indigo,
      ),
    );
  }

  for (final s in (timeline['sessions'] as List?) ?? const []) {
    if (s is! Map) continue;
    final on = asInt(s['start_ts']);
    if (on == null) continue;
    final type = s['type']?.toString();
    final act = activityByName(type);
    final bits = <String>[
      _span(on, asInt(s['end_ts'])),
      if (s['duration_min'] != null) _dur(s['duration_min'] as num?, l),
      if (s['avg_hr'] != null) presentationText(l, '${s['avg_hr']} bpm avg'),
    ];
    out.add(
      Moment(
        at: on,
        until: asInt(s['end_ts']),
        title:
            act?.localizedName(l) ??
          (type == null
              ? (l?.dayTimelineWorkout ?? 'Workout')
              : type.replaceAll('_', ' ')),
      detail: bits.join(' · '),
      icon: act?.icon ?? LucideIcons.dumbbell,
      color: act?.color ?? C.orange,
    ));
  }

  // The band off the wrist. This is the single most useful line on the page on
  // most people's days, because it is the reason the rest of the day is empty
  // — and the segments already carry the exact clock times.
  for (final w in (wear['segments'] as List?) ?? const []) {
    if (w is! Map || w['on'] == true) continue;
    final on = asInt(w['start']), off = asInt(w['end']);
    final len = (w['len_min'] as num?) ?? (on != null && off != null ? (off - on) / 60 : null);
    if (on == null || len == null || len < kMinOffWristMin) continue;
    out.add(
      Moment(
        at: on,
        until: off,
        title: l?.dayTimelineBandOffWrist ?? 'Band off your wrist',
        detail: '${_span(on, off)} · ${_dur(len, l)}',
        icon: LucideIcons.watch,
      ),
    );
  }

  // The day's extremes. NOT anomalies — the highest and lowest reading a day
  // has is arithmetic, and calling it unusual would be a claim the number does
  // not support. What it is good for is a time to look at.
  final highs = timeline['highs'];
  if (highs is Map) {
    for (final e in [
      ('peak_hr', l?.dayTimelineHighestHr ?? 'Highest heart rate', LucideIcons.trendingUp),
      ('low_hr', l?.dayTimelineLowestHr ?? 'Lowest heart rate', LucideIcons.trendingDown),
    ]) {
      final h = highs[e.$1];
      final t = h is Map ? asInt(h['t']) : null;
      final v = h is Map ? h['v'] as num? : null;
      if (t == null || v == null) continue;
      out.add(Moment(
        at: t,
        title: e.$2,
        detail: l?.dayTimelineBpmAt(v.round(), clockOfTs(t)) ??
            '${v.round()} bpm at ${clockOfTs(t)}',
        icon: e.$3,
        color: C.red,
      ));
    }
  }

  // Events, de-duplicated: the strap delivers the same (id, ts) up to four
  // times, and a day with the charger on it should not read as four chargers.
  final seen = <String>{};
  final events = _events(l);
  final stream = <(int, int)>[]; // (ts, event id)
  for (final e in (timeline['events'] as List?) ?? const []) {
    if (e is! Map) continue;
    final id = asInt(e['event_id']), t = asInt(e['ts']);
    final def = id == null ? null : events[id];
    if (def == null || t == null || !seen.add('$id/$t')) continue;
    stream.add((t, id!));
  }
  // The same band event again and again (a ball sport sets the firmware's tap
  // detector off on every contact; a boot loop restarts it) is one span
  // carrying the band's own count, not one line per event burying the day.
  // A run is consecutive events of one kind, each under [kEventRunGapSec]
  // after the last; a different visible band event ends it, even at the same
  // second, so a charger that goes on and off is still told in order.
  stream.sort((a, b) {
    final c = a.$1.compareTo(b.$1);
    return c != 0 ? c : a.$2.compareTo(b.$2);
  });
  final simultaneous = <int, Set<int>>{};
  for (final e in stream) {
    (simultaneous[e.$1] ??= <int>{}).add(e.$2);
  }
  for (var i = 0; i < stream.length;) {
    final id = stream[i].$2;
    var j = i;
    while (j + 1 < stream.length &&
        stream[j + 1].$2 == id &&
        simultaneous[stream[j].$1]!.length == 1 &&
        simultaneous[stream[j + 1].$1]!.length == 1 &&
        stream[j + 1].$1 - stream[j].$1 < kEventRunGapSec) {
      j++;
    }
    final n = j - i + 1, from = stream[i].$1, to = stream[j].$1;
    final def = events[id]!;
    out.add(Moment(
      at: from,
      until: n > 1 ? to : null,
      title: def.$1,
      detail: n > 1
          ? '${clockOfTs(from)}–${clockOfTs(to)} · $n×'
          : clockOfTs(from),
      icon: def.$2,
      members: n > 1 ? [for (var k = i; k <= j; k++) stream[k].$1] : const [],
    ));
    i = j + 1;
  }

  for (final m in meals) {
    final t = m.atTs;
    if (t == null) continue;
    final kcal = m.kcal;
    out.add(
      Moment(
        at: t,
        title: m.label.isEmpty ? localizedText(l, m.meal) : m.label,
        detail: [
          clockOfTs(t),
          if (m.meal.isNotEmpty) localizedText(l, m.meal),
          // A bare occasion is complete as a log. It just has no energy on it,
          // and printing "0 kcal" for one is the fabrication this app refuses.
          if (kcal != null) '${kcal.round()} kcal',
        ].join(' · '),
        icon: LucideIcons.utensils,
        color: C.domFood,
      ),
    );
  }

  for (final d in doses) {
    out.add(Moment(
      at: d.at,
      title: d.label,
      detail: l?.dayTimelineTakenAt(clockOfTs(d.at)) ?? 'Taken at ${clockOfTs(d.at)}',
      icon: LucideIcons.pill,
      color: C.purple,
    ));
  }

  // Timed journal fields — caffeine and alcohol carry the minute they last
  // landed, which is the sleep-relevant fact about both.
  final dayStart = asInt(timeline['day_start']);
  final specs = {for (final f in fields) f.key: f};
  journal.forEach((key, v) {
    final min = v.atMinuteOfDay;
    if (min == null || dayStart == null) return;
    final spec = specs[key];
    final n = v.value == v.value.roundToDouble()
        ? v.value.round().toString()
        : v.value.toStringAsFixed(1);
    // A wall-clock minute, so built on the calendar, not added as elapsed
    // seconds: on a 23- or 25-hour day that lands an hour off.
    final d = DateTime.fromMillisecondsSinceEpoch(dayStart * 1000);
    final at =
        DateTime(d.year, d.month, d.day, 0, min).millisecondsSinceEpoch ~/ 1000;
    out.add(
      Moment(
        at: at,
        title: spec == null
            ? key.replaceAll('_', ' ')
            : spec.custom
            ? spec.label
            : localizedText(l, spec.label),
        // "last one at" is the stored meaning, and saying just "at" would turn a
        // total plus one timestamp into a single event that never happened.
        detail:
            '$n${spec == null || spec.unit.isEmpty ? '' : ' ${spec.custom ? spec.unit : localizedText(l, spec.unit)}'} · '
            '${l?.dayTimelineLastAt(clockOfTs(at)) ?? 'last at ${clockOfTs(at)}'}',
        icon: LucideIcons.notebookPen,
        color: C.domMind,
      ),
    );
  });

  out.sort((a, b) => a.at.compareTo(b.at));
  return out;
}

/// Logged for the day, with no time on it. Same sources, opposite branch.
List<DayNote> dayNotes({
  List<FoodEntry> meals = const [],
  Map<String, JournalMetricValue> journal = const {},
  List<JournalFieldSpec> fields = const [],
  List<Map<String, dynamic>> journalRows = const [],
  AppLocalizations? l,
}) {
  final out = <DayNote>[];
  for (final r in journalRows) {
    final note = (r['note'] as String?)?.trim() ?? '';
    // `tags_json`, not `tags` — the column holds a JSON list and a reader that
    // asked for the wrong name got null and silently dropped every tagged day
    // whose note was empty.
    final tags = <String>[];
    try {
      final j = jsonDecode((r['tags_json'] as String?) ?? '[]');
      if (j is List) tags.addAll([for (final t in j) t.toString()]);
    } catch (_) {/* a malformed row loses its tags, not the note */}
    if (note.isEmpty && tags.isEmpty) continue;
    out.add(
      DayNote(
        note.isEmpty ? (l?.dayTimelineTaggedTitle ?? 'Tagged') : note,
        tags.map((t) => localizedJournalTag(l, t)).join(' · '),
        LucideIcons.notebookPen,
      ),
    );
  }
  final specs = {for (final f in fields) f.key: f};
  journal.forEach((key, v) {
    if (v.atMinuteOfDay != null) return;
    final spec = specs[key];
    final n = v.value == v.value.roundToDouble()
        ? v.value.round().toString()
        : v.value.toStringAsFixed(1);
    out.add(
      DayNote(
        spec == null
            ? key.replaceAll('_', ' ')
            : spec.custom
            ? spec.label
            : localizedText(l, spec.label),
        '$n${spec == null || spec.unit.isEmpty ? '' : ' ${spec.custom ? spec.unit : localizedText(l, spec.unit)}'}',
        LucideIcons.clipboardList,
      ),
    );
  });
  for (final m in meals) {
    if (m.atTs != null) continue;
    out.add(
      DayNote(
        m.label.isEmpty ? localizedText(l, m.meal) : m.label,
        [
          if (m.meal.isNotEmpty) localizedText(l, m.meal),
          if (m.kcal != null) '${m.kcal!.round()} kcal',
        ].join(' · '),
        LucideIcons.utensils,
      ),
    );
  }
  return out;
}

// ═══════════════════ the day on one clock ═══════════════════
//
// The picture of the same day the list below is the writing of. One
// destination, two halves: the graph answers WHEN, the list answers WHAT, and
// neither is a second copy of the other.
//
// FOUR LANES, and the count is the design. Heart rate is the spine — it is the
// only thing this band measures all day at a rate worth drawing. Sleep is a
// band across the hours it covers. Workouts are blocks on the top edge.
// Movement is a strip along the floor. Everything else the day holds — meals,
// doses, notes, breathing, temperature, HRV — stays in the list rather than
// getting a lane, because ten labelled lanes is a chart nobody reads twice and
// the things that were left out are all better as a line of text with a time
// on it than as a shape.
//
// GAPS STAY GAPS. The band spends real hours off the wrist, and a line drawn
// across those hours is a measurement of somebody who was not wearing it. A
// minute with nothing in it breaks the curve AND changes the ground behind it,
// so an empty stretch reads as absent rather than as flat.

/// One slot per minute. A sample's index IS its clock time, which is what
/// makes every lane share one axis without any of them being resampled.
const int kDayMinutes = 1440;

/// The day, drawn. All four lanes on one time base, built once.
@immutable
class DayGraph {
  const DayGraph({
    this.hr = const [],
    this.movement = const [],
    this.rest = const [],
    this.work = const [],
    this.dayStart,
  });

  /// Epoch second of slot 0 — local midnight for a whole day, the window's
  /// first minute for a [window]. Null for a graph built without a day.
  final int? dayStart;

  /// Beats per minute, one slot per minute of the day, `null` where nothing
  /// was recorded.
  final List<double?> hr;

  /// Share of each minute spent moving, 0…1, `null` where nothing was
  /// recorded. Note the difference from a zero: 0 is a minute we watched you
  /// sit still, `null` is a minute we were not there for.
  final List<double?> movement;

  /// Asleep and naps, as (from, to) minute of the day.
  final List<(int, int, Color)> rest;

  /// Workouts, same units.
  final List<(int, int, Color)> work;

  int get slots => hr.length > movement.length ? hr.length : movement.length;

  bool get hasCurve => hr.any((v) => v != null);

  /// Minutes [lo, hi) of this graph, re-based so slot 0 is minute [lo]. Spans
  /// are clipped to the window, not dropped — a night that runs past the
  /// window's edge was still a night inside it.
  DayGraph window(int lo, int hi) {
    List<double?> cut(List<double?> l) =>
        l.sublist(lo.clamp(0, l.length), hi.clamp(0, l.length));
    List<(int, int, Color)> clip(List<(int, int, Color)> spans) => [
      for (final (a, b, col) in spans)
        if (b > lo && a < hi) (a.clamp(lo, hi) - lo, b.clamp(lo, hi) - lo, col),
    ];
    return DayGraph(
      hr: cut(hr),
      movement: cut(movement),
      rest: clip(rest),
      work: clip(work),
      dayStart: dayStart == null ? null : dayStart! + lo * 60,
    );
  }

  bool get isEmpty =>
      !hasCurve &&
      rest.isEmpty &&
      work.isEmpty &&
      !movement.any((v) => v != null);

  /// The stretches with nothing measured in them, as (from, to) minutes.
  ///
  /// EVERY lane has to be empty. A minute with movement but no heart rate was
  /// still a minute we were there for, and so was a minute inside a night or a
  /// workout — the span itself is the measurement, even where no curve was
  /// drawn over it. Marking those as unrecorded would put the two claims on
  /// top of each other and let the ground contradict the band.
  List<(int, int)> get unmeasured {
    final n = slots;
    final known = List<bool>.filled(n, false);
    for (final (a, b, _) in [...rest, ...work]) {
      for (var i = a; i < b && i < n; i++) {
        known[i] = true;
      }
    }
    final out = <(int, int)>[];
    int? from;
    for (var i = 0; i < n; i++) {
      final has = known[i] ||
          (i < hr.length && hr[i] != null) ||
          (i < movement.length && movement[i] != null);
      if (has) {
        if (from != null) out.add((from, i));
        from = null;
      } else {
        from ??= i;
      }
    }
    if (from != null) out.add((from, n));
    return out;
  }
}

/// THE JOIN, for the picture. Pure, like [dayMoments] — the placement rules
/// are the thing worth testing and they need neither a database nor a frame.
///
/// [timeline] is `getDayTimeline`. Anything it did not carry contributes
/// nothing; there is no placeholder lane for a day with no workouts in it.
DayGraph dayGraph(Map<String, dynamic> timeline, {List<Object?>? hrOverride}) {
  final dayStart = (timeline['day_start'] as num?)?.toInt();
  if (dayStart == null || dayStart <= 0) return const DayGraph();
  // The day's REAL length. A spring-forward day is 23 h and a fall-back day is
  // 25 h, and a flat 1440 would drop the last hour of one of them — the same
  // bug day_label.dart exists to stop everywhere else.
  final end = localDayEndSec((timeline['date'] as String?) ?? '');
  final n = end == null || end <= dayStart
      ? kDayMinutes
      : ((end - dayStart) / 60).round();

  int? slot(Object? ts) {
    final t = (ts as num?)?.toInt();
    if (t == null) return null;
    final m = (t - dayStart) ~/ 60;
    return m < 0 || m >= n ? null : m;
  }

  final hr = List<double?>.filled(n, null);
  for (final e in hrOverride ?? (timeline['hr'] as List?) ?? const []) {
    if (e is! Map) continue;
    final i = slot(e['t']);
    final v = (e['v'] as num?)?.toDouble();
    // hr 0 is the pipeline's "no lock", not a heart that stopped.
    if (i == null || v == null || v <= 0) continue;
    hr[i] = v;
  }

  // The activity curve is 5-minute buckets. Each one fills its own five
  // minutes and no more — smearing it wider would put movement in minutes it
  // was never measured over.
  final movement = List<double?>.filled(n, null);
  for (final e in (timeline['activity'] as List?) ?? const []) {
    if (e is! Map) continue;
    final i = slot(e['t']);
    final v = (e['v'] as num?)?.toDouble();
    if (i == null || v == null || !v.isFinite) continue;
    for (var k = i; k < i + 5 && k < n; k++) {
      movement[k] = v;
    }
  }

  /// A span clipped to the day. A night's onset sits in the PREVIOUS calendar
  /// day, so it clips to midnight rather than being dropped — you were already
  /// asleep when this day started, and that is a fact about this day.
  (int, int, Color)? span(Object? from, Object? to, Color col) {
    final a = (from as num?)?.toInt(), b = (to as num?)?.toInt();
    if (a == null || b == null || b <= a) return null;
    final lo = ((a - dayStart) ~/ 60).clamp(0, n);
    final hi = ((b - dayStart) ~/ 60).clamp(0, n);
    return hi <= lo ? null : (lo, hi, col);
  }

  // A nap is asleep. It gets its own name in the list below, where the
  // distinction is worth a word; up here a second blue would be a second key
  // for the same fact.
  final rest = <(int, int, Color)>[
    for (final s in (timeline['sleep'] as List?) ?? const [])
      if (s is Map) ?span(s['onset_ts'], s['wake_ts'], C.blue),
    for (final s in (timeline['naps'] as List?) ?? const [])
      if (s is Map) ?span(s['start'], s['end'], C.blue),
  ];
  // ONE COLOUR FOR EVERY WORKOUT. The list below draws each activity in its
  // own, which is where that distinction is readable; up here it would be four
  // more hues on a chart whose whole job is to be glanced at, and a legend
  // swatch that lied about three quarters of the blocks.
  final work = <(int, int, Color)>[
    for (final s in (timeline['sessions'] as List?) ?? const [])
      if (s is Map) ?span(s['start_ts'], s['end_ts'], C.orange),
  ];

  return DayGraph(
      hr: hr, movement: movement, rest: rest, work: work, dayStart: dayStart);
}

// ═══════════════════ the screen ═══════════════════

class TimelineData {
  const TimelineData({
    this.day,
    this.days = const [],
    this.graph = const DayGraph(),
    this.moments = const [],
    this.notes = const [],
    this.raw,
  });

  final String? day;

  /// Every derived day, newest first — what [DayNav] steers over.
  final List<String> days;

  /// The same day as [moments], drawn.
  final DayGraph graph;
  final List<Moment> moments;
  final List<DayNote> notes;

  /// The raw `getDayTimeline` payload [graph] was built from — retained so a
  /// per-device selection can rebuild [graph] with `dayGraph(raw!,
  /// hrOverride: …)` without a second `getDayTimeline` call (M6 §7.3).
  final Map<String, dynamic>? raw;

  // One decode of each day bundle per load, not one per getter (see
  // LocalRepository.sharingDayReads).
  static Future<TimelineData> load(
    LocalRepository repo, {
    String? want,
    AppLocalizations? l,
  }) =>
      repo.sharingDayReads(() => _read(repo, want, l));

  static Future<TimelineData> _read(
      LocalRepository repo, String? want, AppLocalizations? l) async {
    final days = await repo.availableDays();
    final today = await repo.getToday();
    final day = pickDay(
        days, want, (today['status'] as Map?)?['today_day']?.toString());
    if (day == null) return TimelineData(days: days);

    final timeline = await repo.getDayTimeline(day);
    final wear = await repo.getDayWear(day);
    final fields = await repo.getJournalFields();
    final journal = await repo.getJournalMetrics(day);
    final db = await LocalDb.instance;
    final meals = await NutritionDb.entriesForDay(db, day);
    final notes = await LocalDb.journalRows(sinceDaysEpoch: day);

    // Doses: one row per (medication, slot), and only the ones actually taken
    // carry a clock. A skipped dose is a real fact with no time attached, so it
    // is not on the axis — see the note at the top of this file.
    final defs = {for (final d in await MedDb.defs(db, activeOnly: false)) d.key: d};
    final taken = <({String label, int at})>[];
    (await MedDb.dosesForDay(db, day)).forEach((key, slots) {
      for (final row in slots.values) {
        final ts = (row['taken_ts'] as num?)?.toInt();
        if (ts == null) continue;
        taken.add((label: defs[key]?.label ?? key, at: ts));
      }
    });

    // WHAT OTHER SOURCES SAY about this day (M6). Gated on isNotEmpty being
    // the ONLY behaviour change: zero rows today, on every install, so the
    // list below is empty and this section renders nothing.
    final observations =
        await timelineObservations(await repo.getDayObservations(day),
            date: day);
    // A weighing's BMI is ours, off its weight and the profile's height:
    // only a scale whose flag is on crosses over (rule R6).
    final bmiScales = await bmiScalesOf(observations);
    final profile = bmiScales.isNotEmpty ? await repo.getProfile() : null;
    final heightCm = profile?['height_cm'] as num?;
    final weightKg = profile?['weight_kg'] as num?;

    return TimelineData(
      day: day,
      days: days,
      graph: dayGraph(timeline),
      raw: timeline,
      moments: dayMoments(
        timeline: timeline,
        wear: wear,
        meals: [for (final m in meals) m.sanitised],
        doses: taken,
        journal: journal,
        fields: fields,
        l: l,
      ),
      notes: [
        ...dayNotes(
          meals: [for (final m in meals) m.sanitised],
          journal: journal,
          fields: fields,
          journalRows: [for (final r in notes) if (r['date'] == day) r],
          l: l,
        ),
        // ONE ROW PER OBSERVATION. Attribution always shown and never
        // abbreviated — a vendor number rendered without its source is a
        // number the user will read as ours. No tier, no confidence, no
        // dot — Observation deliberately carries none. A vendorKey renders
        // verbatim ('BioCharge' stays 'BioCharge'; mapping it onto one of
        // our keys is the worst available mistake here).
        // `observation.value` is nullable and an import preserves that, so the
        // value clause is dropped rather than interpolated — a null renders as
        // the literal "null", which reads as a measurement.
        // A device's daily mean is stored unrounded: one decimal at most
        // here. A snake_case name reads as words ('spo2_avg' is 'Spo2 avg'),
        // still the device's own name, never one of ours.
        for (final r in observations) ...[
          DayNote(
            measurementTitle(
                l, (r['vendor_key'] as String?) ?? (r['key'] as String?) ?? ''),
            r['value'] == null
                ? '${r['attribution']}'
                : '${observationValue(r['value'] as num)}${(r['unit'] as String?)?.isNotEmpty == true ? ' ${r['unit']}' : ''} · ${r['attribution']}',
            LucideIcons.tag,
          ),
          if (bmiOf(
                  r['key'] == 'weight' &&
                          bmiScales.contains(r['device_id']) &&
                          r['value'] is num &&
                          nearWeight(r['value'] as num, weightKg)
                      ? r['value'] as num?
                      : null,
                  heightCm)
              case final bmi?)
            DayNote(measurementTitle(l, 'bmi'),
                '${bmi.toStringAsFixed(1)} kg/m² · ${r['attribution']}',
                LucideIcons.tag),
        ],
      ],
    );
  }
}

/// An observation's title: a health measurement's own key (ours, or the
/// scale's impedance) worded; any other name as [observationTitle] reads it.
String measurementTitle(AppLocalizations? l, String name) => switch ((l, name)) {
  (final l?, 'weight') => l.journalComposeWeightLabel,
  (final l?, 'body_temp') => l.phoneImportBodyTemp,
  (final l?, 'impedance') => deviceScoreLabel(l, name),
  (_, 'bmi') => 'BMI',
  _ => observationTitle(name),
};

/// A stored observation's value: whole, or to one decimal.
String observationValue(num v) =>
    v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);

class DayTimelineScreen extends StatefulWidget {
  const DayTimelineScreen({super.key, this.day, this.data});

  /// The day to open. Null means the newest derived one.
  final String? day;
  final TimelineData? data;

  @override
  State<DayTimelineScreen> createState() => _DayTimelineScreenState();
}

class _DayTimelineScreenState extends State<DayTimelineScreen> {
  TimelineData? _d;
  bool _loading = true;
  String? _day;

  /// The last read threw. Without it a failed day step drew the previous
  /// day's timeline under the new date, and a failed first read drew an empty
  /// day.
  bool _failed = false;

  /// The devices that could serve `hr` on this screen — registry-only, no
  /// query. Empty on every single-device install, which keeps the filter row
  /// absent (M6 §7.3).
  List<DeviceOption> _candidates = const [];

  /// The device whose own curve [_d]'s graph is drawn from, or null for the
  /// merged one. Cleared on every day change — a device selection is about
  /// the day on screen.
  String? _device;
  bool _deviceBounded = false;
  String? _deviceOldest;

  // `TimelineData` bakes `AppLocalizations` strings into `moments`/`notes` at
  // load time (see `TimelineData.load`), so a language switch while this
  // screen is alive would otherwise leave it showing the old locale until
  // something else (a day change, a revision bump) happens to reload it.
  // Sentinel so the system-default locale (`code == null`) is not mistaken
  // for "never seen yet" on the first pass.
  static const Object _localeUnset = Object();
  Object? _seenLocale = _localeUnset;

  /// Bumped on every `_load()` call so an OLDER one that resolves after a
  /// NEWER one (a locale change firing while a day-nav load is still in
  /// flight) can tell it lost the race and must not overwrite fresher data.
  int _loadToken = 0;

  /// The same guard for the per-device chart read, which awaits on its own.
  /// Bumped by `_load()` too, so a day change also invalidates a device
  /// request still in flight — otherwise the older response landed last and
  /// rebuilt `_d` from the PREVIOUS day's raw.
  int _deviceToken = 0;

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

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // `code` alone misses a SYSTEM locale change while it is null (no
    // in-app override) — see the same fix in RevisionReload.
    final Object localeKey;
    try {
      final code = context.watch<LocaleController>().code;
      localeKey = code ?? Localizations.localeOf(context);
    } catch (_) {
      return;
    }
    if (identical(_seenLocale, _localeUnset)) {
      _seenLocale = localeKey;
    } else if (_seenLocale != localeKey && widget.data == null) {
      _seenLocale = localeKey;
      _load();
    }
  }

  Future<void> _load() async {
    final token = ++_loadToken;
    _deviceToken++;
    final repo = repoOf(context);
    if (repo == null) {
      if (mounted && token == _loadToken) setState(() => _loading = false);
      return;
    }
    final l = AppLocalizations.of(context);
    try {
      final d = await TimelineData.load(repo, want: _day, l: l);
      // A device's own HR curve needs HR of either cadence: a ring's 5-minute
      // history draws as well as a band's 1 Hz stream.
      final candidates = mounted
          ? _anyHrCandidates(context, context.read<AppState>())
          : const <DeviceOption>[];
      if (mounted && token == _loadToken) {
        setState(() => (
          _d = d,
          _candidates = candidates,
          _device = null,
          // Cleared WITH `_device`. Left behind, the bounded-history message
          // and its oldest-day marker outlived the selection that produced
          // them and rendered against no selected device at all.
          _deviceBounded = false,
          _deviceOldest = null,
          _loading = false,
          _failed = false,
        ));
      }
    } catch (_) {
      if (mounted && token == _loadToken) {
        setState(() => (_loading = false, _failed = true));
      }
    }
  }

  Future<void> _selectDevice(String? id) async {
    final token = ++_deviceToken;
    final d = _d;
    final day = _day ?? d?.day;
    if (d?.raw == null || day == null) return;
    if (id == null) {
      setState(() {
        _device = null;
        _deviceBounded = false;
        _deviceOldest = null;
        _d = TimelineData(
          day: d!.day,
          days: d.days,
          graph: dayGraph(d.raw!),
          moments: d.moments,
          notes: d.notes,
          raw: d.raw,
        );
      });
      return;
    }
    final repo = repoOf(context);
    if (repo == null) return;
    final Map<String, Object?> c;
    try {
      c = await repo.getDeviceChart('hr', deviceId: id, date: day);
    } catch (_) {
      // A failed read leaves the graph and the selection exactly as they were:
      // the alternative is an empty chart under a device pill, which claims
      // that device recorded nothing.
      return;
    }
    // A newer selection (another device, or a day change through `_load`)
    // started while this read was in flight, so this answer is about a
    // timeline that is no longer on screen.
    if (!mounted || token != _deviceToken) return;
    final bounded = c['bounded'] == true;
    setState(() {
      _device = id;
      _deviceBounded = bounded;
      _deviceOldest = c['oldest'] as String?;
      _d = TimelineData(
        day: d!.day,
        days: d.days,
        graph: bounded
            ? const DayGraph()
            : dayGraph(d.raw!, hrOverride: c['points'] as List?),
        moments: d.moments,
        notes: d.notes,
        raw: d.raw,
      );
    });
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
    final d = _d ?? const TimelineData();
    final l = AppLocalizations.of(c);
    return detailScaffold(c, l?.dayTimelineTitle ?? 'Breakdown of your day',
        sub: l?.dayTimelineSub ?? 'MIDNIGHT TO MIDNIGHT', [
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
      ] else ...[
        if (_candidates.length >= 2) ...[
          const SizedBox(height: S.x2),
          DeviceFilter(
            options: _candidates,
            selected: _device,
            onSelect: _selectDevice,
          ),
          if (_deviceBounded)
            Padding(
              padding: const EdgeInsets.only(top: S.x2),
              child: Text(
                l?.dayTimelineDeviceBounded(_deviceOldest ?? '') ??
                    'Per-device detail is kept for recent days only. Before '
                        '${_deviceOldest ?? ''} we know which device recorded, '
                        'not what it said.',
                style: F.over.copyWith(color: P.of(c).ink3),
              ),
            ),
          const SizedBox(height: S.x2),
        ],
        ...timelineBody(c, d, fineDetail: _device == null),
      ],
    ]);
  }
}

/// The graph, or nothing.
///
/// NOTHING when there is no heart-rate curve: the curve is what the y axis is
/// for, and a frame with an axis and no line under it reads as a measurement
/// of zero. A day like that is entirely carried by the list underneath, which
/// is the right shape for it — a handful of things that happened, in order.
///
/// [zoomed] draws a window of the day: clock-time x labels, and a frame that
/// says "no heart rate here" instead of vanishing, so the zoom control under
/// it stays reachable. [fine] is a per-second curve over the same window,
/// drawn instead of the per-minute one when the raw rows still exist.
Widget? dayGraphCard(BuildContext c, DayGraph g,
    {bool zoomed = false, List<double?>? fine, String? footnote}) {
  if (!g.hasCurve && !zoomed) return null;
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  final n = g.slots;
  double at(int m) => n <= 0 ? 0 : m / n;
  final curve = fine ?? g.hr;
  final axis = AxisSpec.of([for (final v in curve) ?v], ticks: 3);
  if (axis == null && !zoomed) return null;
  final start = g.dayStart;

  final asleep = p.on(C.blue), workout = p.on(C.orange);
  final gaps = g.unmeasured;
  return Surface(
    child: ChartFrame(
      title: l?.dayTimelineHeartRateTitle ?? 'Heart rate',
      unit: 'bpm',
      height: 200,
      yAxis: axis,
      // Three, and only three, because ChartFrame lays the first flush left,
      // the last flush right and the rest centred — which puts a middle label
      // exactly on the middle of the plot and a five-label row 5 % out.
      xLabels: zoomed && start != null
          ? [
              clockOfTs(start),
              clockOfTs(start + n * 30),
              clockOfTs(start + n * 60),
            ]
          : [
              l?.dayTimelineMidnight ?? 'Midnight',
              l?.dayTimelineNoon ?? 'Noon',
              l?.dayTimelineMidnight ?? 'Midnight',
            ],
      footnote: footnote,
      empty: axis == null
          ? NoData(
              message: l?.dayTimelineZoomNoHr ?? 'No heart rate in this stretch')
          : null,
      legend: [
        if (g.rest.isNotEmpty) (l?.dayTimelineAsleep ?? 'Asleep', asleep),
        if (g.work.isNotEmpty) (l?.dayTimelineWorkout ?? 'Workout', workout),
        if (g.movement.any((v) => v != null))
          (l?.dayTimelineMoving ?? 'Moving', p.on(C.domMove)),
        if (gaps.isNotEmpty) (l?.dayTimelineNotRecorded ?? 'Not recorded', p.card2),
      ],
      series: curve,
      child: Stack(children: [
        Positioned.fill(
          child: CustomPaint(
            size: Size.infinite,
            painter: DayLanes(
              p: p,
              gaps: [for (final (a, b) in gaps) (at(a), at(b))],
              rest: [
                for (final (a, b, _) in g.rest) (at(a), at(b), asleep),
              ],
              work: [
                for (final (a, b, _) in g.work) (at(a), at(b), workout),
              ],
              movement: g.movement,
            ),
          ),
        ),
          Positioned.fill(
            child: CustomPaint(
              size: Size.infinite,
              // No fill under the line: the area would swallow the bands behind
              // it, and the bands are the half of this picture the curve cannot
              // say on its own.
              painter: LineChart(curve, p.on(C.red), fill: false, axis: axis),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Per-second rows longer than this are not fetched: the chart is a few
/// hundred pixels wide, and past two hours a second-by-second line is drawn
/// at the same density as the stored per-minute one.
const int kFineWindowMinutes = 120;

/// [rows] (`rec_ts`, `hr`, `device_id`) as one slot per second of
/// [fromSec, toSec), `null` where nothing was recorded. hr 0 is "no lock",
/// never a reading. [owners] is the day's stored HR ownership: a second some
/// device owns takes only that device's row, the same pick the stored curve
/// made, so two devices on one second never race for the slot.
List<double?> perSecondHr(
    List<Map<String, Object?>> rows, int fromSec, int toSec,
    {List<OwnedSpan> owners = const []}) {
  final out = List<double?>.filled(toSec > fromSec ? toSec - fromSec : 0, null);
  for (final r in rows) {
    final t = (r['rec_ts'] as num?)?.toInt();
    final v = (r['hr'] as num?)?.toDouble();
    if (t == null || v == null || v <= 0) continue;
    final owner = owners.isEmpty ? null : spanAt(owners, t)?.deviceId;
    if (owner != null &&
        owner != ((r['device_id'] as String?) ?? LocalDb.kPrimaryDeviceId)) {
      continue;
    }
    final i = t - fromSec;
    if (i >= 0 && i < out.length) out[i] = v;
  }
  return out;
}

/// The day chart plus a range control under it. The whole day is the stored
/// per-minute curve, which is kept for every derived day. Zoomed to two hours
/// or less it re-reads the band's per-second rows — those are pruned a few
/// days behind the newest sync, so on an older day it says it is still
/// showing minutes rather than pretending to more detail.
/// True when an admitted (derivable-source) row with hr > 0 sits in
/// [from, to): rows exist but were rejected, which is not "no longer kept".
/// Rows of unadmitted sources never count.
@visibleForTesting
Future<bool> hasKeptUnusableHr(DatabaseExecutor db, int from, int to) async =>
    (await db.rawQuery(
      'SELECT 1 FROM decoded_onehz WHERE rec_ts >= ? AND rec_ts < ? AND hr > 0 '
      'AND ${derivableSourceSql()} LIMIT 1',
      [from, to],
    ))
        .isNotEmpty;

class _DayGraphZoom extends StatefulWidget {
  const _DayGraphZoom(this.graph,
      {super.key, this.fineDetail = true, this.owners = const []});

  final DayGraph graph;
  final bool fineDetail;

  /// The day's HR ownership spans, empty on a one-device day.
  final List<OwnedSpan> owners;

  @override
  State<_DayGraphZoom> createState() => _ZoomState();
}

class _ZoomState extends State<_DayGraphZoom> {
  RangeValues? _range;
  List<double?>? _fine;

  /// Set once a fine read for the current range came back empty.
  bool _fineMissing = false;
  int _token = 0;

  @override
  void didUpdateWidget(_DayGraphZoom old) {
    super.didUpdateWidget(old);
    if (!identical(old.graph, widget.graph) ||
        old.fineDetail != widget.fineDetail) {
      _range = null;
      _fine = null;
      _fineMissing = false;
      _token++;
    }
  }

  (int, int) _bounds() {
    final n = widget.graph.slots;
    final r = _range;
    if (r == null) return (0, n);
    return (r.start.round().clamp(0, n), r.end.round().clamp(0, n));
  }

  Future<void> _readFine() async {
    final token = ++_token;
    final (lo, hi) = _bounds();
    final start = widget.graph.dayStart;
    if (!widget.fineDetail ||
        start == null ||
        hi - lo > kFineWindowMinutes ||
        hi <= lo) {
      return;
    }
    final from = start + lo * 60, to = start + hi * 60;
    List<double?>? fine;
    var keptButUnusable = false;
    try {
      final db = await LocalDb.instance;
      final rows = await db.rawQuery(
        'SELECT rec_ts, hr, device_id FROM decoded_onehz '
        'WHERE rec_ts >= ? AND rec_ts < ? AND hr BETWEEN $kMinPlausibleHr AND $kMaxPlausibleHr '
        'AND ${derivableSourceSql()} '
        'ORDER BY rec_ts ASC',
        [from, to],
      );
      final s = perSecondHr(rows, from, to, owners: widget.owners);
      if (s.any((v) => v != null)) {
        fine = s;
      } else if (rows.isEmpty) {
        // rows kept but all rejected is not "no longer kept"
        keptButUnusable = await hasKeptUnusableHr(db, from, to);
      }
    } catch (_) {
      // No per-second rows is the same answer as pruned ones: minutes it is.
    }
    if (!mounted || token != _token) return;
    setState(() {
      _fine = fine;
      _fineMissing = fine == null && !keptButUnusable;
    });
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final n = widget.graph.slots;
    final (lo, hi) = _bounds();
    final zoomed = lo > 0 || hi < n;
    final g = zoomed ? widget.graph.window(lo, hi) : widget.graph;
    final String note;
    if (_fine != null) {
      note = l?.dayTimelineZoomPerSecond ??
          'Every second the band recorded. Second-by-second readings are kept '
              'for recent days only.';
    } else if (_fineMissing) {
      note = l?.dayTimelineZoomPerMinuteOnly ??
          '1-minute averages. Second-by-second readings are no longer kept '
              'for this stretch.';
    } else {
      note = l?.dayTimelineZoomPerMinute ??
          '1-minute averages. Drag the handles to zoom; two hours or less '
              'shows every second while it is still kept.';
    }
    final card =
        dayGraphCard(c, g, zoomed: zoomed, fine: _fine, footnote: note);
    if (card == null || n < 2) return card ?? const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        card,
        RangeSlider(
          values: RangeValues(lo.toDouble(), hi.toDouble()),
          min: 0,
          max: n.toDouble(),
          // Quarter-hour steps: fine enough to land on a workout, coarse
          // enough that a thumb can hit a two-hour window.
          divisions: n ~/ 15 > 0 ? n ~/ 15 : null,
          activeColor: p.on(C.red),
          labels: widget.graph.dayStart == null
              ? null
              : RangeLabels(
                  clockOfTs(widget.graph.dayStart! + lo * 60),
                  clockOfTs(widget.graph.dayStart! + hi * 60),
                ),
          semanticFormatterCallback: (v) => widget.graph.dayStart == null
              ? '${v.round()}'
              : clockOfTs(widget.graph.dayStart! + v.round() * 60),
          onChanged: (r) {
            if (r.end - r.start < 15) return;
            _token++;
            setState(() {
              _range = r;
              _fine = null;
              _fineMissing = false;
            });
          },
          onChangeEnd: (_) => _readFine(),
        ),
      ],
    );
  }
}

/// The page's body, given loaded data. Split out so the gallery can build every
/// state of it without a repository.
///
/// [fineDetail] allows the zoomed chart to read per-second rows; off while a
/// single device is selected, because those rows are not split by device.
List<Widget> timelineBody(BuildContext c, TimelineData d,
    {bool fineDetail = true}) {
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  final graph = d.graph.hasCurve
      ? _DayGraphZoom(d.graph,
          fineDetail: fineDetail,
          owners: coverageFromJson(d.raw?['hr_owner']),
          key: ValueKey(d.day))
      : null;
  return [
    ?graph,
    if (d.moments.isEmpty && d.notes.isEmpty && graph == null)
      StatusCard(
        l?.dayTimelineNothingRecordedTitle ?? 'Nothing was recorded on this day',
        l?.dayTimelineNothingRecordedBody ??
            'No sleep, no session, no log and no band event carrying a time. A day '
                'with nothing on it is usually a day the band was off.',
        icon: LucideIcons.circleSlash,
      )
    else ...[
      if (d.moments.isEmpty)
        StatusCard(
          l?.dayTimelineNoTimeTitle ?? 'Nothing on this day carries a time',
          l?.dayTimelineNoTimeBody ?? 'What was logged for it is below.',
          icon: LucideIcons.clock,
        )
      else
        // The written half of the same day. It carries its own heading now
        // that the picture is above it: the graph says when, this says what,
        // and without a name between them the rows read as a caption.
        Section(
          l?.dayTimelineWhatHappenedSection ?? 'What happened',
          Surface(
            pad: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, S.x2),
            child: Column(
              children: [
                // A run row holds its open state, so it is keyed: a reload
                // that adds an earlier moment must not hand that state to the
                // row now at its old position. Lone rows hold none.
                for (final m in d.moments)
                  MomentRow(m,
                      key: m.members.isEmpty ? null : ValueKey((m.title, m.at))),
              ],
            ),
          ),
        ),
      if (d.notes.isNotEmpty)
        Section(
          l?.dayTimelineAlsoLoggedSection ?? 'Also logged on this day',
          Surface(
            pad: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, S.x2),
            child: Column(
              children: [
                for (final n in d.notes)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: S.x3),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(n.icon, size: 17, color: p.ink3),
                        const SizedBox(width: S.x3),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(n.title,
                                  style: F.body.copyWith(color: p.ink)),
                              if (n.detail.isNotEmpty)
                                Text(n.detail,
                                    style: F.cap.copyWith(color: p.ink2)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      if (d.notes.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: S.x2, left: S.x1),
          child: Text(
            l?.dayTimelineNoTimeNote ??
                'These were recorded against the day and carry no time of day, so '
                    'they are not placed on it.',
            style: F.over.copyWith(color: p.ink3, height: 1.5),
          ),
        ),
    ],
    const SizedBox(height: S.x4),
    Text(
      l?.dayTimelinePatternsNote ??
          'Patterns in your own logs, not causes. Two things next to each other '
              'here happened near each other, which is all this page claims.',
      style: F.over.copyWith(color: p.ink3, height: 1.5),
    ),
  ];
}

/// One line of the day. The time is the left column and everything aligns to
/// it, because the ONE thing this page is ordered by should be the one thing
/// you can scan.
class MomentRow extends StatefulWidget {
  const MomentRow(this.m, {super.key});
  final Moment m;

  @override
  State<MomentRow> createState() => _MomentRowState();
}

class _MomentRowState extends State<MomentRow> {
  bool _open = false;

  void _toggle() => setState(() => _open = !_open);

  @override
  Widget build(BuildContext c) {
    final m = widget.m, p = P.of(c);
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Scaled with the text, not fixed: the column exists so the times
          // line up, and a hard 62 px is a clipped clock at 3.1x on exactly
          // the phones whose owners chose 3.1x.
          SizedBox(
            width: MediaQuery.textScalerOf(c).scale(58),
            child: Text(clockOfTs(m.at), style: F.n17.copyWith(color: p.ink3)),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(m.icon,
                size: 17, color: m.color == null ? p.ink3 : p.on(m.color!)),
          ),
          const SizedBox(width: S.x3),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  m.title,
                  style: F.body
                      .copyWith(color: p.ink, fontWeight: FontWeight.w600),
                ),
                if (m.detail.isNotEmpty)
                  Text(m.detail,
                      style: F.cap.copyWith(color: p.ink2, height: 1.4)),
              ],
            ),
          ),
          if (m.members.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                  _open ? LucideIcons.chevronUp : LucideIcons.chevronDown,
                  size: 17,
                  color: p.ink3),
            ),
        ],
      ),
    );
    final label = '${clockOfTs(m.at)}, ${m.title}. ${m.detail}';
    // A lone event is exactly the line it always was; only a run opens.
    if (m.members.isEmpty) {
      return Semantics(label: label, excludeSemantics: true, child: row);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          label: label,
          button: true,
          expanded: _open,
          onTap: _toggle,
          excludeSemantics: true,
          child: Pressable(
            onTap: _toggle,
            child: row,
          ),
        ),
        if (_open)
          Padding(
            padding: EdgeInsets.only(
                left: MediaQuery.textScalerOf(c).scale(58),
                bottom: S.x3),
            child: Wrap(
              spacing: S.x4,
              runSpacing: S.x1,
              children: [
                for (final t in m.members)
                  Text(clockOfTs(t), style: F.n17.copyWith(color: p.ink2)),
              ],
            ),
          ),
      ],
    );
  }
}

/// Devices that can draw their own HR curve: those declaring 1 Hz HR, or
/// sparse HR (selectable either way; the reason a device is disabled is kept
/// only when it has neither).
List<DeviceOption> _anyHrCandidates(BuildContext c, AppState app) {
  final dense = signalCandidates(c, app, requires: {InputSignal.hr1Hz});
  final sparse = signalCandidates(c, app, requires: {InputSignal.hrSparse});
  return [
    for (final o in dense)
      o.selectable
          ? o
          : sparse.firstWhere((x) => x.deviceId == o.deviceId && x.selectable,
              orElse: () => o),
  ];
}

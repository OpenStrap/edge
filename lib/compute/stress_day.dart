// Daytime stress per calendar day, in the shape the Stress screen draws: one
// bar per half hour, each stressed, steady or calm against the person's own
// recent days. The reading itself is analytics' `daytimeStress`; this only
// picks the days it is compared with and groups its 5-min readings.
//
// A half hour with no still, awake beats is absent. It is never filled in.

import 'dart:convert';

import 'package:openstrap_analytics/onehz.dart'
    show DaytimeBeatBlock, DaytimeStressLevel, daytimeBlockSec, daytimeStress;

import '../data/day_label.dart' show calendarDaysBetween;

/// Earlier days a day may be compared with. Older than this is another season
/// of someone's life, not their usual.
const int kStressBaselineDays = 30;

/// Five weeks, what the month view shows, and as far back as the day arrows go.
const int kStressScreenDays = 35;

/// Minutes read as stress, or as calm, that make it the day's own level on the
/// month view. On recorded days it marks about one in five stressed.
const int kStressDayMin = 120;

/// Steady is within this of the middle (`DaytimeStressReading.position`).
const double _steadyWithin = 0.4;

const int kStressSlotMin = 30;

/// Vagal tone stays down after exercise, which would read as stress.
const int kAfterWorkoutSec = 30 * 60;

/// `[start, end)` of each sleep in a stored day's `sleep_periods.periods`.
List<(int, int)> sleepSpans(String? periodsJson) => [
      if (periodsJson != null)
        if (jsonDecode(periodsJson) case final List periods)
          for (final n in periods)
            if (n is Map && n['onset_ts'] is num && n['wake_ts'] is num)
              ((n['onset_ts'] as num).toInt(), (n['wake_ts'] as num).toInt()),
    ];

/// `[start, end)` of each `sessions` row with the half hour after it. One with
/// no end is either still live, and has none here, or an import that
/// did not say, and gets a day.
List<(int, int)> workoutSpans(List<Map<String, dynamic>> sessions) => [
      for (final w in sessions)
        if (w['start_ts'] case final num start)
          (
            start.toInt(),
            w['end_ts'] is num
                ? (w['end_ts'] as num).toInt() + kAfterWorkoutSec
                : w['status'] == 'live'
                ? 1 << 40
                : start.toInt() + 86400,
          ),
    ];

/// One half hour that had at least one reading.
class StressSlot {
  const StressSlot(this.index, this.position, this.lastSec,
      {this.readings = 6});

  /// Half hours since local midnight, 0..47.
  final int index;

  /// -1 fully stressed .. +1 fully calm.
  final double position;

  /// When the last reading in it starts, unix seconds.
  final int lastSec;

  /// How many 5-min readings it holds; 6 is all of it.
  final int readings;

  /// The part of it that was read. Every total counts this, never the half hour.
  int get minutes => readings * daytimeBlockSec ~/ 60;

  DaytimeStressLevel get level => position < -_steadyWithin
      ? DaytimeStressLevel.stressed
      : position > _steadyWithin
      ? DaytimeStressLevel.calm
      : DaytimeStressLevel.steady;
}

/// Stressed half hours in a row, `[start, end)` in slots.
typedef StressRun = ({int start, int end});

class StressDay {
  const StressDay(this.day, this.slots, {this.learning = false});

  final String day;

  /// Oldest first, only the half hours that were read.
  final List<StressSlot> slots;

  /// Too few earlier days to compare with yet. False with no [slots] means
  /// only that nothing was read.
  final bool learning;

  int minutes(DaytimeStressLevel l) =>
      slots.fold(0, (a, s) => s.level == l ? a + s.minutes : a);

  int get readMin => slots.fold(0, (a, s) => a + s.minutes);

  /// Minutes read inside [r].
  int runMin(StressRun r) => slots.fold(0,
      (a, s) => s.index >= r.start && s.index < r.end ? a + s.minutes : a);

  /// What the day was overall; null with no readings.
  DaytimeStressLevel? get level {
    if (slots.isEmpty) return null;
    final stressed = minutes(DaytimeStressLevel.stressed);
    final calm = minutes(DaytimeStressLevel.calm);
    if (stressed >= kStressDayMin && stressed >= calm) {
      return DaytimeStressLevel.stressed;
    }
    return calm >= kStressDayMin
        ? DaytimeStressLevel.calm
        : DaytimeStressLevel.steady;
  }

  List<StressRun> get stressedRuns {
    final out = <StressRun>[];
    for (final s in slots) {
      if (s.level != DaytimeStressLevel.stressed) continue;
      if (out.isNotEmpty && out.last.end == s.index) {
        out.last = (start: out.last.start, end: s.index + 1);
      } else {
        out.add((start: s.index, end: s.index + 1));
      }
    }
    return out;
  }

  /// Unix seconds at [slot] on this day's own clock.
  int secAt(int slot) {
    final d = DateTime.parse(day);
    return DateTime(d.year, d.month, d.day, 0, slot * kStressSlotMin)
            .millisecondsSinceEpoch ~/
        1000;
  }

  /// This day as it stood at [slot], for a like-for-like comparison.
  StressDay before(int slot) => StressDay(
      day, [for (final s in slots) if (s.index < slot) s],
      learning: learning);
}

/// [stored] is `LocalDb.recentDaytimeBeats`, oldest first. Blocks that touch a
/// span in [away] ([workoutSpans], [sleepSpans]) are not read. Returns the days from [from]
/// on. Runs off the UI isolate.
List<StressDay> stressDays(List<(String, String?)> stored,
    {required String from, List<(int, int)> away = const []}) {
  final days = <({String day, String? family, List<DaytimeBeatBlock> blocks})>[];
  for (final (day, json) in stored) {
    final v = json == null ? null : jsonDecode(json);
    if (v is! Map || v['blocks'] is! List) continue;
    days.add((
      day: day,
      family: v['family'] as String?,
      blocks: [
        for (final b in v['blocks'] as List)
          if (DaytimeBeatBlock.fromJson((b as Map).cast<String, dynamic>())
              case final x
              when !away.any((w) =>
                  x.startSec < w.$2 && x.startSec + daytimeBlockSec > w.$1))
            x,
      ],
    ));
  }
  StressDay read(int i) {
    final m = daytimeStress(
      baselineDays: [
        for (final d in days.take(i))
          if (d.family == days[i].family &&
              calendarDaysBetween(
                      DateTime.parse(d.day), DateTime.parse(days[i].day)) <=
                  kStressBaselineDays)
            d.blocks,
      ],
      today: days[i].blocks,
    );
    return StressDay(
      days[i].day,
      _slots(m.value?.map((r) => (r.startSec, r.position)) ?? const []),
      learning: m.note?.startsWith('need_baseline') ?? false,
    );
  }

  return [
    for (var i = 0; i < days.length; i++)
      if (days[i].day.compareTo(from) >= 0) read(i),
  ];
}

List<StressSlot> _slots(Iterable<(int, double)> readings) {
  final by = <int, List<(int, double)>>{};
  for (final r in readings) {
    final t = DateTime.fromMillisecondsSinceEpoch(r.$1 * 1000);
    (by[(t.hour * 60 + t.minute) ~/ kStressSlotMin] ??= []).add(r);
  }
  return [
    for (final i in by.keys.toList()..sort())
      StressSlot(
        i,
        by[i]!.fold(0.0, (a, r) => a + r.$2) / by[i]!.length,
        by[i]!.last.$1,
        readings: by[i]!.length,
      ),
  ];
}

/// What the user said about a stressed stretch. [tags] are keys.
class StressNote {
  const StressNote(this.startSec, this.endSec, this.day,
      {this.mood, this.tags = const []});
  final int startSec, endSec;
  final String day;

  /// 0 awful .. 4 great.
  final int? mood;
  final List<String> tags;
}

/// The note on `[from, to)`: whatever was said about any part of it, since new
/// readings can move where a stretch starts and ends. It keeps the range it was
/// written for, so it stays on every stretch that range became.
StressNote stressNoteOn(List<StressNote> notes, String day, int from, int to) {
  int? mood;
  final tags = <String>{};
  var (start, end) = (from, to);
  for (final n in notes) {
    if (n.startSec >= to || n.endSec <= from) continue;
    mood = n.mood ?? mood;
    tags.addAll(n.tags);
    if (n.startSec < start) start = n.startSec;
    if (n.endSec > end) end = n.endSec;
  }
  return StressNote(start, end, day, mood: mood, tags: [...tags]);
}

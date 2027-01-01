// Daytime stress per calendar day, in the shape the Stress screen draws: one
// bar per half hour, each stressed, steady or calm against the person's own
// recent days. The reading itself is analytics' `daytimeStress`; this only
// picks the days it is compared with and groups its 5-min readings.
//
// A half hour with no still, awake beats is absent. It is never filled in.

import 'dart:convert';

import 'package:openstrap_analytics/onehz.dart'
    show DaytimeBeatBlock, DaytimeStressLevel, daytimeStress;

import '../data/day_label.dart' show calendarDaysBetween;

/// Earlier days a day may be compared with. Older than this is another season
/// of someone's life, not their usual.
const int kStressBaselineDays = 30;

/// Five weeks, what the month view shows, and as far back as the day arrows go.
const int kStressScreenDays = 35;

/// Minutes of stress, or of calm, that make it the day's own level on the month
/// view. On recorded days 2 h marked half of them stressed, 3 h a third.
const int kStressDayMin = 180;

/// Steady is within this of the middle (`DaytimeStressReading.position`).
const double _steadyWithin = 0.4;

const int kStressSlotMin = 30;

/// One half hour that had at least one reading.
class StressSlot {
  const StressSlot(this.index, this.position, this.lastSec);

  /// Half hours since local midnight, 0..47.
  final int index;

  /// -1 fully stressed .. +1 fully calm.
  final double position;

  /// When the last reading in it starts, unix seconds.
  final int lastSec;

  DaytimeStressLevel get level => position < -_steadyWithin
      ? DaytimeStressLevel.stressed
      : position > _steadyWithin
      ? DaytimeStressLevel.calm
      : DaytimeStressLevel.steady;
}

/// Stressed half hours in a row, `[start, end)` in slots.
typedef StressRun = ({int start, int end});

class StressDay {
  const StressDay(this.day, this.slots, {this.measured = false});

  final String day;

  /// Oldest first, only the half hours that were read.
  final List<StressSlot> slots;

  /// The strap is one we can read stress from and stored beats for this day,
  /// whether or not there are enough earlier days to compare with yet.
  final bool measured;

  int minutes(DaytimeStressLevel l) =>
      slots.where((s) => s.level == l).length * kStressSlotMin;

  int get readMin => slots.length * kStressSlotMin;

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
      measured: measured);
}

/// [stored] is `LocalDb.recentDaytimeBeats`, oldest first. Returns the days
/// from [from] on. Runs off the UI isolate.
List<StressDay> stressDays(List<(String, String?)> stored,
    {required String from}) {
  final days = <({String day, String? family, List<DaytimeBeatBlock> blocks})>[];
  for (final (day, json) in stored) {
    final v = json == null ? null : jsonDecode(json);
    if (v is! Map || v['blocks'] is! List) continue;
    days.add((
      day: day,
      family: v['family'] as String?,
      blocks: [
        for (final b in v['blocks'] as List)
          DaytimeBeatBlock.fromJson((b as Map).cast<String, dynamic>()),
      ],
    ));
  }
  return [
    for (var i = 0; i < days.length; i++)
      if (days[i].day.compareTo(from) >= 0)
        StressDay(
          days[i].day,
          _slots(daytimeStress(
            baselineDays: [
              for (final d in days.take(i))
                if (d.family == days[i].family &&
                    calendarDaysBetween(DateTime.parse(d.day),
                            DateTime.parse(days[i].day)) <=
                        kStressBaselineDays)
                  d.blocks,
            ],
            today: days[i].blocks,
          ).value?.map((r) => (r.startSec, r.position)) ??
              const []),
          measured: true,
        ),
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
      ),
  ];
}

/// What the user said about a stressed stretch. [tags] are keys.
class StressNote {
  const StressNote(this.startSec, this.day, {this.mood, this.tags = const []});
  final int startSec;
  final String day;

  /// 0 awful .. 4 great.
  final int? mood;
  final List<String> tags;
}

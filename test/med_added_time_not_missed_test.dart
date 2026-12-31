// A dose time added to an existing medication did not exist on past days, so
// those days must not count it as missed.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/med_store.dart';

void main() {
  test('a time added today is not missed on earlier days', () {
    final created = DateTime(2026, 5, 1, 9).millisecondsSinceEpoch;
    final added = DateTime(2026, 5, 31, 12).millisecondsSinceEpoch;
    final def = MedDef(
      key: 'm',
      label: 'M',
      createdAt: created,
      schedule: [
        const MedSchedule(480, []),
        MedSchedule(1200, const [], since: added),
      ],
    );
    final now = DateTime(2026, 5, 31, 13);
    final past = slotsForDay([def], '2026-05-30', {
      'm': {
        480: {'taken_ts': 1},
      },
    }, now: now);
    expect(past.map((s) => s.slotMin), [480]);
    expect(adherence(past), (taken: 1, of: 1));
    // Today's 20:00 slot exists and is still upcoming.
    final today = slotsForDay([def], '2026-05-31', const {}, now: now);
    expect(today.map((s) => s.slotMin), [480, 1200]);
  });

  test('since survives a json round trip and a recorded dose is kept', () {
    final s = MedSchedule.fromJson(const MedSchedule(1200, [], since: 5).toJson());
    expect(s.since, 5);
    final def = MedDef(
      key: 'm',
      label: 'M',
      createdAt: 0,
      schedule: [MedSchedule(1200, const [], since: DateTime(2026, 5, 31).millisecondsSinceEpoch)],
    );
    final out = slotsForDay([def], '2026-05-30', {
      'm': {
        1200: {'taken_ts': 1},
      },
    }, now: DateTime(2026, 5, 31, 13));
    expect(out.single.state, DoseState.taken);
  });

  test('re-adding a minute keeps the earliest since of matching entries', () {
    final def = MedDef(
      key: 'm',
      label: 'M',
      createdAt: 0,
      schedule: [
        MedSchedule(1080, const [], since: 900),
        MedSchedule(1080, const []),
      ],
    );
    final out = MedDb.scheduleWith(def, const MedSchedule(1080, []));
    expect(out.single.since, isNull);
    final d2 = MedDef(
      key: 'm',
      label: 'M',
      createdAt: 0,
      schedule: [
        MedSchedule(1080, const [], since: 900),
        MedSchedule(1080, const [], since: 500),
      ],
    );
    expect(MedDb.scheduleWith(d2, const MedSchedule(1080, [])).single.since, 500);
  });

  // Mon 25 to Sun 31 May 2026, due and taken Monday and Thursday only.
  ({int taken, int of}) week(List<MedSchedule> schedule, Set<int> takenOn) {
    final def = MedDef(
      key: 'm',
      label: 'M',
      createdAt: DateTime(2026, 5, 1, 9).millisecondsSinceEpoch,
      schedule: schedule,
    );
    var taken = 0, of = 0;
    for (var d = 25; d <= 31; d++) {
      final a = adherence(slotsForDay([def], '2026-05-$d', {
        if (takenOn.contains(d))
          'm': {
            480: {'taken_ts': 1},
          },
      }, now: DateTime(2026, 5, 31, 13)));
      taken += a.taken;
      of += a.of;
    }
    return (taken: taken, of: of);
  }

  test('adding weekdays does not turn past off-days into misses', () {
    const old = [MedSchedule(480, [1, 4])];
    const every = MedSchedule(480, [1, 2, 3, 4, 5, 6, 7]);
    const taken = {25, 28};
    expect(week(old, taken), (taken: 2, of: 2));
    expect(week(MedDb.retimedSchedule(old, 480, every), taken),
        (taken: 2, of: 2));
    const def = MedDef(key: 'm', label: 'M', createdAt: 0, schedule: old);
    expect(week(MedDb.scheduleWith(def, every), taken), (taken: 2, of: 2));
  });

  test('dropping weekdays keeps the doses already recorded', () {
    final out = MedDb.retimedSchedule(
        const [MedSchedule(480, [])], 480, const MedSchedule(480, [1]));
    expect(out.single.since, isNull);
    expect(week(out, {25, 26, 27, 28, 29, 30, 31}), (taken: 7, of: 7));
    // An undone dose on a day that is no longer due is not a miss.
    final def = MedDef(key: 'm', label: 'M', createdAt: 0, schedule: out);
    expect(
        slotsForDay([def], '2026-05-26', const {
          'm': {
            480: {'taken_ts': null, 'skipped': 0},
          },
        }, now: DateTime(2026, 5, 31, 13)),
        isEmpty);
  });

  test('every day spelled out as 1..7 keeps the original start', () {
    const every = MedSchedule(480, [1, 2, 3, 4, 5, 6, 7]);
    const old = [MedSchedule(480, [])];
    expect(MedDb.retimedSchedule(old, 480, every).single.since, isNull);
    const def = MedDef(key: 'm', label: 'M', createdAt: 0, schedule: old);
    expect(MedDb.scheduleWith(def, every).single.since, isNull);
  });

  test('a time added today earlier than now stays listed, not missed', () {
    final def = MedDef(
      key: 'm',
      label: 'M',
      createdAt: 0,
      schedule: [
        const MedSchedule(1200, []),
        MedSchedule(480, const [], since: DateTime(2026, 5, 31, 12).millisecondsSinceEpoch),
      ],
    );
    final today = slotsForDay([def], '2026-05-31', const {}, now: DateTime(2026, 5, 31, 12, 30));
    expect(today.map((s) => s.slotMin), [480, 1200]);
    expect(today.first.state, DoseState.upcoming);
    expect(adherence(today), (taken: 0, of: 0));
    // Marked taken, then undone: the empty row left behind is not a miss.
    final undone = slotsForDay([def], '2026-05-31', const {
      'm': {
        480: {'taken_ts': null, 'skipped': 0},
      },
    }, now: DateTime(2026, 5, 31, 12, 30));
    expect(undone.first.state, DoseState.upcoming);
    expect(adherence(undone), (taken: 0, of: 0));
  });

  test('the next slot to go missed is the earliest one still ahead', () {
    final now = DateTime(2026, 10, 19, 7, 55);
    final defs = [
      MedDef(
        key: 'custom_a',
        label: 'A',
        schedule: const [MedSchedule(20 * 60, []), MedSchedule(8 * 60, [])],
        createdAt: DateTime(2026, 10, 1).millisecondsSinceEpoch,
      ),
    ];
    List<MedSlot> at(DateTime t) =>
        slotsForDay(defs, '2026-10-19', const {}, now: t);
    final next = nextMissedAt(at(now), now)!;
    expect(next, DateTime(2026, 10, 19, 8, 1));
    // Re-read at that instant, the slot has changed and the next is 20:00.
    expect(at(next).first.state, DoseState.missed);
    expect(nextMissedAt(at(next), next), DateTime(2026, 10, 19, 20, 1));
    final late = DateTime(2026, 10, 19, 21);
    expect(nextMissedAt(at(late), late), isNull);
  });
}

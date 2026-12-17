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
  });
}

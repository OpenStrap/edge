// Changing a dose's time must carry its history with it. slotsForDay resolves
// past days against the CURRENT schedule and looks doses up by minute, so rows
// left at the old minute made every earlier dose read as missed.

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/med_store.dart';

void main() {
  setUpAll(sqfliteFfiInit);

  test('moving 08:00 to 08:30 keeps a week of taken doses taken', () async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    await createMedTables(db);

    final now = DateTime(2026, 10, 17, 12);
    final created = DateTime(2026, 10, 1, 7).millisecondsSinceEpoch;
    MedDef def(int min) => MedDef(
      key: 'custom_vitamin_d',
      label: 'Vitamin D',
      schedule: [MedSchedule(min, const [])],
      createdAt: created,
    );
    await MedDb.putDef(db, def(480));
    for (var i = 6; i >= 0; i--) {
      await MedDb.mark(
        db,
        medKey: 'custom_vitamin_d',
        date: dayLabelOf(DateTime(now.year, now.month, now.day - i)),
        slotMin: 480,
        taken: true,
      );
    }
    // A row already recorded against the new time on one day wins over the
    // moved one rather than tripping the primary key.
    final clash = dayLabelOf(DateTime(now.year, now.month, now.day - 3));
    await MedDb.mark(
      db,
      medKey: 'custom_vitamin_d',
      date: clash,
      slotMin: 510,
      taken: false,
      skipped: true,
    );
    expect(await MedDb.adherenceWindow(db, now: now), (taken: 7, of: 7));

    await MedDb.putDef(db, def(510));
    await MedDb.retimeSlot(
      db,
      medKey: 'custom_vitamin_d',
      fromMin: 480,
      toMin: 510,
    );

    expect(await MedDb.adherenceWindow(db, now: now), (taken: 6, of: 7));
    final past = slotsForDay(
      [def(510)],
      dayLabelOf(DateTime(2026, 10, 15)),
      await MedDb.dosesForDay(db, dayLabelOf(DateTime(2026, 10, 15))),
      now: now,
    );
    expect(past.single.slotMin, 510);
    expect(past.single.state, DoseState.taken);
    final clashDay = slotsForDay(
      [def(510)],
      clash,
      await MedDb.dosesForDay(db, clash),
      now: now,
    );
    expect(clashDay.single.state, DoseState.skipped);
  });

  test('retiming onto another time of the med leaves one slot', () {
    final out = MedDb.retimedSchedule(
      const [
        MedSchedule(480, [1, 2, 3, 4, 5]),
        MedSchedule(600, [6, 7], since: 500),
      ],
      600,
      const MedSchedule(480, [6, 7]),
    );
    expect(out.single.minuteOfDay, 480);
    expect(out.single.days, [1, 2, 3, 4, 5, 6, 7]);
    // 08:00 was never due on a weekend, so weekends before 500 are not misses.
    expect(out.single.since, 500);
  });

  test('a dose still ahead moved to an earlier time is not a miss today', () {
    final now = DateTime(2026, 10, 17, 15);
    List<DoseState> states(List<MedSchedule> s, int day, int hour) => [
      for (final e in slotsForDay(
        [
          MedDef(
            key: 'm',
            label: 'M',
            createdAt: 0,
            // Through the stored form, as the app reads it back.
            schedule: [for (final e in s) MedSchedule.fromJson(e.toJson())],
          ),
        ],
        dayLabelOf(DateTime(2026, 10, day)),
        const {},
        now: DateTime(2026, 10, 18, hour),
      ))
        e.state,
    ];
    final moved = MedDb.retimedSchedule(
      const [MedSchedule(1200, [])],
      1200,
      const MedSchedule(480, []),
      now: now,
    );
    expect(states(moved, 17, 12), [DoseState.upcoming]);
    expect(states(moved, 16, 12), [DoseState.missed]);
    expect(states(moved, 18, 12), [DoseState.missed]);

    // 08:00 had already been missed when it moved to 09:00.
    final late = MedDb.retimedSchedule(
      const [MedSchedule(480, [])],
      480,
      const MedSchedule(540, []),
      now: now,
    );
    expect(states(late, 17, 12), [DoseState.missed]);
    // And when the evening dose lands on it.
    final merged = MedDb.retimedSchedule(
      const [MedSchedule(480, []), MedSchedule(1200, [])],
      1200,
      const MedSchedule(480, []),
      now: now,
    );
    expect(states(merged, 17, 12), [DoseState.missed]);
  });

  test('a reminding time keeps reminding when another lands on it', () {
    final out = MedDb.retimedSchedule(
      const [
        MedSchedule(480, [1], remind: false),
        MedSchedule(1200, [2]),
      ],
      480,
      const MedSchedule(1200, [1], remind: false),
    );
    expect(out.single.days, [1, 2]);
    expect(out.single.remind, isTrue);
  });

  test('the older time keeps its start when it was already due every day', () {
    final out = MedDb.retimedSchedule(
      const [
        MedSchedule(480, []),
        MedSchedule(600, [6, 7], since: 500),
      ],
      600,
      const MedSchedule(480, [6, 7]),
    );
    expect(out.single.days, isEmpty);
    expect(out.single.since, isNull);
  });

  test('schedule write and dose move commit together or not at all', () async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    await createMedTables(db);

    final now = DateTime(2026, 10, 17, 12);
    final created = DateTime(2026, 10, 1, 7).millisecondsSinceEpoch;
    MedDef def(int min) => MedDef(
      key: 'custom_vitamin_d',
      label: 'Vitamin D',
      schedule: [MedSchedule(min, const [])],
      createdAt: created,
    );
    await MedDb.putDef(db, def(480));
    await MedDb.mark(
      db,
      medKey: 'custom_vitamin_d',
      date: dayLabelOf(now),
      slotMin: 480,
      taken: true,
    );

    // Torn down after the schedule write: neither half may survive.
    await expectLater(
      db.transaction((txn) async {
        await MedDb.putDef(txn, def(510));
        throw StateError('killed');
      }),
      throwsStateError,
    );
    expect((await MedDb.defs(db)).single.schedule.single.minuteOfDay, 480);
    expect(await MedDb.adherenceWindow(db, now: now), (taken: 1, of: 7));

    await db.transaction((txn) async {
      await MedDb.putDef(txn, def(510));
      await MedDb.retimeSlot(
        txn,
        medKey: 'custom_vitamin_d',
        fromMin: 480,
        toMin: 510,
      );
    });
    expect((await MedDb.defs(db)).single.schedule.single.minuteOfDay, 510);
    expect(await MedDb.adherenceWindow(db, now: now), (taken: 1, of: 7));
  });

  test('a dose stays put on days the new time was already due', () async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    await createMedTables(db);
    // Monday 5 and Tuesday 6 October 2026.
    for (final date in ['2026-10-05', '2026-10-06']) {
      await MedDb.mark(db,
          medKey: 'm', date: date, slotMin: 480, taken: true);
    }
    Future<List<int>> slots() async => [
          for (final r in await db.query('med_dose', orderBy: 'date'))
            r['slot_min'] as int,
        ];
    Future<void> move(List<int> days) => MedDb.retimeSlot(db,
        medKey: 'm',
        fromMin: 480,
        toMin: 1200,
        schedule: [const MedSchedule(480, []), MedSchedule(1200, days)]);

    await move(const []);
    expect(await slots(), [480, 480], reason: '20:00 was due every day');
    await move(const [2]);
    expect(await slots(), [1200, 480], reason: '20:00 was due on Tuesday');
  });
}

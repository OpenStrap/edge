// mark_medication must land on a slot the schedule actually has. Doses are
// read back by the scheduled minute, so a row at 08:15 for an 08:00 slot was
// saved, confirmed, and never counted.

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/coach/coach_actions.dart';
import 'package:openstrap_edge/data/med_store.dart';

void main() {
  setUpAll(sqfliteFfiInit);

  Future<Database> open() async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    await createMedTables(db);
    // 08:00 on weekdays only.
    await MedDb.putDef(
      db,
      MedDef(
        key: 'custom_vitamin_d',
        label: 'Vitamin D',
        schedule: [MedSchedule(480, const [1, 2, 3, 4, 5])],
        createdAt: DateTime(2026, 10, 1).millisecondsSinceEpoch,
      ),
    );
    return db;
  }

  test('a time off the schedule is refused, nothing written', () async {
    final db = await open();
    await expectLater(
      CoachActions.markMedication(db, {
        'name': 'Vitamin D',
        'date': '2026-10-19',
        'time': '08:15',
        'state': 'taken',
      }),
      throwsA(isA<CoachActionError>()),
    );
    expect(await MedDb.dosesForDay(db, '2026-10-19'), isEmpty);
  });

  test('a day the schedule does not cover is refused', () async {
    final db = await open();
    await expectLater(
      CoachActions.markMedication(db, {
        'name': 'Vitamin D',
        'date': '2026-10-17', // Saturday
        'state': 'taken',
      }),
      throwsA(isA<CoachActionError>()),
    );
    expect(await MedDb.dosesForDay(db, '2026-10-17'), isEmpty);
  });

  test('a dose recorded before its time was re-added is still a candidate',
      () async {
    final db = await open();
    MedDef def(int? since) => MedDef(
          key: 'custom_iron',
          label: 'Iron',
          schedule: [
            MedSchedule(480, const [1, 2, 3, 4, 5], since: since),
            MedSchedule(1320, const [1, 2, 3, 4, 5]),
          ],
          createdAt: DateTime(2026, 10, 1).millisecondsSinceEpoch,
        );
    await MedDb.putDef(db, def(null));
    await CoachActions.markMedication(db, {
      'name': 'Iron',
      'date': '2026-10-19',
      'time': '08:00',
      'state': 'taken',
    });
    await MedDb.putDef(db, def(DateTime(2026, 10, 20).millisecondsSinceEpoch));
    await expectLater(
      CoachActions.markMedication(
          db, {'name': 'Iron', 'date': '2026-10-19', 'state': 'taken'}),
      throwsA(isA<CoachActionError>()),
    );
  });

  test('the scheduled slot is marked and reads back taken', () async {
    final db = await open();
    await CoachActions.markMedication(db, {
      'name': 'Vitamin D',
      'date': '2026-10-19',
      'state': 'taken',
    });
    final defs = await MedDb.defs(db);
    final slots = slotsForDay(
      defs,
      '2026-10-19',
      await MedDb.dosesForDay(db, '2026-10-19'),
      now: DateTime(2026, 10, 19, 12),
    );
    expect(slots.single.state, DoseState.taken);
  });

  test('several doses and no time: refused, nothing written', () async {
    final db = await open();
    final def = (await MedDb.defs(db)).single;
    await MedDb.putDef(
      db,
      MedDef(
        key: def.key,
        label: def.label,
        schedule: [
          ...def.schedule,
          MedSchedule(1200, const [1, 2, 3, 4, 5]),
        ],
        createdAt: def.createdAt,
      ),
    );
    await expectLater(
      CoachActions.markMedication(db, {
        'name': 'Vitamin D',
        'date': '2026-10-19',
        'state': 'taken',
      }),
      throwsA(isA<CoachActionError>()),
    );
    expect(await MedDb.dosesForDay(db, '2026-10-19'), isEmpty);
  });

  test('a time added after the logged day does not make it ambiguous', () async {
    final db = await open();
    await CoachActions.addMedication(db, {'name': 'Vitamin D', 'time': '20:00'});
    final def = (await MedDb.defs(db)).single;
    expect(def.schedule.where((s) => s.since != null), isNotEmpty);
    await CoachActions.markMedication(db, {
      'name': 'Vitamin D',
      'date': '2026-10-19',
      'state': 'taken',
    });
    expect(await MedDb.dosesForDay(db, '2026-10-19'), isNotEmpty);
  });

  test('adding a dose to a paused med makes it active again', () async {
    final db = await open();
    final def = (await MedDb.defs(db)).single;
    await MedDb.putDef(
      db,
      MedDef(
        key: def.key,
        label: def.label,
        schedule: def.schedule,
        active: false,
        createdAt: def.createdAt,
      ),
    );
    expect(await MedDb.defs(db), isEmpty);
    await CoachActions.addMedication(db, {'name': 'vitamin D', 'time': '21:00'});
    final back = (await MedDb.defs(db)).single;
    expect(back.schedule.map((s) => s.minuteOfDay), [480, 1260]);
    // And the follow-up "mark it taken" finds it.
    await CoachActions.markMedication(db, {
      'name': 'Vitamin D',
      'date': '2026-10-17',
      'time': '21:00',
      'state': 'taken',
    });
    expect(await MedDb.dosesForDay(db, '2026-10-17'), hasLength(1));
  });
}

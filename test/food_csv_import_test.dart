// The CSV food-log importer is header-driven and tolerant. Pin the mapping,
// the date/meal/number normalisation, the skip rules, and that a re-import is
// idempotent (stable ids).

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/nutrition_store.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:openstrap_edge/data/food_csv_import.dart';

void main() {
  test('CR-only line endings split rows like LF and CRLF', () {
    const body = 'Date,Meal,Name,Calories\r2026-03-05,Breakfast,Oatmeal,310\r'
        '2026-03-05,Lunch,Salad,420\r';
    final r = parseFoodCsv(body);
    expect(r.entries.length, 2);
    expect(parseFoodCsv(body.replaceAll('\r', '\r\n')).entries.length, 2);
  });

  test('maps a MyNetDiary-style export', () {
    const csv = 'Date,Meal,Name,Calories,Protein (g),Carbohydrates (g),Fat (g),Fiber (g)\n'
        '2026-03-05,Breakfast,Oatmeal,310,11,54,6,8\n'
        '2026-03-05,Lunch,Chicken salad,420,38,12,22,4\n';
    final r = parseFoodCsv(csv);
    expect(r.ok, isTrue);
    expect(r.skipped, 0);
    expect(r.entries.length, 2);
    final a = r.entries.first;
    expect(a.date, '2026-03-05');
    expect(a.meal, 'breakfast');
    expect(a.label, 'Oatmeal');
    expect(a.kcal, 310);
    expect(a.proteinG, 11);
    expect(a.carbsG, 54);
    expect(a.fatG, 6);
    expect(a.fibreG, 8);
    expect(r.entries[1].meal, 'lunch');
  });

  test('maps a MyFitnessPal-style export (Food, Carbs, US date)', () {
    const csv = 'Date,Meal,Food,Calories,Protein,Carbs,Fat\n'
        '3/5/2026,Dinner,Rice and beans,500,18,80,9\n';
    final r = parseFoodCsv(csv);
    expect(r.entries.single.date, '2026-03-05');
    expect(r.entries.single.meal, 'dinner');
    expect(r.entries.single.label, 'Rice and beans');
    expect(r.entries.single.carbsG, 80);
  });

  test('handles quoted fields, units in numbers, and unknown meal → snack', () {
    const csv = 'Date,Meal,Name,Energy,Protein\n'
        '2026-03-05,Pre-workout,"Chicken, grilled",250 kcal,30 g\n';
    final e = parseFoodCsv(csv).entries.single;
    expect(e.label, 'Chicken, grilled');
    expect(e.kcal, 250);
    expect(e.proteinG, 30);
    expect(e.meal, 'snack'); // unrecognised meal name
  });

  test('skips rows with no date or no name; counts them', () {
    const csv = 'Date,Meal,Name,Calories\n'
        ',Lunch,No date here,100\n'
        '2026-03-05,Lunch,,100\n'
        '2026-03-05,Lunch,Apple,95\n';
    final r = parseFoodCsv(csv);
    expect(r.entries.length, 1);
    expect(r.entries.single.label, 'Apple');
    expect(r.skipped, 2);
  });

  test('says which row was skipped and why, in spreadsheet row numbers', () {
    const csv = 'Date,Meal,Name,Calories\n'
        ',Lunch,No date here,100\n'
        '2026-03-05,Lunch,,100\n'
        'someday,Lunch,Pear,50\n'
        '2026-03-05,Lunch,Apple,95\n';
    final r = parseFoodCsv(csv);
    expect(r.skippedRows, [
      'row 2: no date',
      'row 3: no food name',
      'row 4: "someday" is not a date',
    ]);
    expect(r.skipped, r.skippedRows.length);
  });

  test('a blank line or a cell spanning lines does not shift the row numbers '
      'after it', () {
    final r = parseFoodCsv(
        'Date,Food,Note\n\n2026-03-05,Apple,"two\nlines"\nnot-a-date,Pear,\n');
    expect(r.skippedRows, ['row 5: "not-a-date" is not a date']);
  });

  test('re-importing the same row is idempotent (stable id)', () {
    const row = 'Date,Meal,Name,Calories\n2026-03-05,Lunch,Apple,95\n';
    expect(parseFoodCsv(row).entries.single.id,
        parseFoodCsv(row).entries.single.id);
  });

  test('a file with no Date column is a whole-file error', () {
    final r = parseFoodCsv('Meal,Name,Calories\nLunch,Apple,95\n');
    expect(r.ok, isFalse);
    expect(r.entries, isEmpty);
  });

  test('a bare occasion (no calories) still imports', () {
    final r = parseFoodCsv('Date,Meal,Name,Calories\n2026-03-05,Lunch,Water,\n');
    expect(r.entries.single.kcal, isNull);
    expect(r.entries.single.isBareOccasion, isTrue);
  });

  // ── correctness fixes from review ─────────────────────────────────────────

  test('a kilojoule energy column is NOT treated as kcal', () {
    final r = parseFoodCsv(
        'Date,Meal,Name,Energy (kJ),Protein\n2026-03-05,Lunch,Rice,1300,5\n');
    expect(r.entries.single.kcal, isNull); // refuse rather than store 1300 kcal
    expect(r.entries.single.proteinG, 5);
  });

  test('an "Energy (kcal)" column maps', () {
    final r = parseFoodCsv(
        'Date,Meal,Name,Energy (kcal)\n2026-03-05,Lunch,Rice,310\n');
    expect(r.entries.single.kcal, 310);
  });

  test('component columns are not mistaken for totals', () {
    final r = parseFoodCsv(
        'Date,Meal,Name,Calories from Fat,Net Carbs,Trans Fat\n'
        '2026-03-05,Lunch,Chips,120,15,0.5\n');
    final e = r.entries.single;
    expect(e.kcal, isNull); // "calories from fat" is not the total
    expect(e.carbsG, isNull); // "net carbs" is not total carbs
    expect(e.fatG, isNull); // "trans fat" is not total fat
  });

  test('an impossible date (Feb 31) is skipped, not rolled into March', () {
    final r =
        parseFoodCsv('Date,Meal,Name,Calories\n2026-02-31,Lunch,Apple,95\n');
    expect(r.entries, isEmpty);
    expect(r.skipped, 1);
  });

  test('a non-finite number is dropped, not stored as infinity', () {
    final r = parseFoodCsv(
        'Date,Meal,Name,Calories\n2026-03-05,Lunch,Apple,1e400\n');
    expect(r.entries.single.kcal, isNull);
  });

  test('a decimal comma is read as a decimal point', () {
    final r = parseFoodCsv(
        'Date,Meal,Name,Protein\n2026-03-05,Lunch,Yogurt,"12,5"\n');
    expect(r.entries.single.proteinG, 12.5);
  });

  test('a UTF-8 BOM on the first header does not break the mapping', () {
    final r = parseFoodCsv(
        '﻿Food,Date,Calories\nApple,2026-03-05,95\n');
    expect(r.entries.single.label, 'Apple');
    expect(r.entries.single.date, '2026-03-05');
  });

  test('two identical rows stay two entries, with distinct ids', () {
    const csv = 'Date,Meal,Name,Calories\n'
        '2026-03-05,Lunch,Apple,95\n'
        '2026-03-05,Lunch,Apple,95\n';
    final r = parseFoodCsv(csv);
    expect(r.entries.length, 2);
    expect(r.entries[0].id, isNot(r.entries[1].id));
    // …and a re-import of the same file lands on the same two ids (idempotent).
    final again = parseFoodCsv(csv);
    expect([for (final e in r.entries) e.id],
        [for (final e in again.entries) e.id]);
  });

  test('a Time column is not read as a meal', () {
    final r = parseFoodCsv(
        'Date,Time,Name,Calories\n2026-03-05,08:30,Oatmeal,310\n');
    expect(r.entries.single.meal, 'snack'); // falls to default, not "08:30"
  });

  test('numbers: unit suffixes, decimal commas, thousands', () {
    final r = parseFoodCsv('Date,Meal,Name,Calories,Protein,Carbs,Fat\n'
        '2026-03-05,Lunch,A,100 calories,"12,5 g","1,234",".5"\n');
    final e = r.entries.single;
    expect(e.kcal, 100);
    expect(e.proteinG, 12.5);
    expect(e.carbsG, 1234);
    expect(e.fatG, 0.5);
  });

  test('dotted dates are D.M.Y, slashed are US M/D', () {
    final r = parseFoodCsv('Date,Meal,Name\n05.06.2026,Lunch,A\n5/6/2026,Lunch,B\n');
    expect(r.entries[0].date, '2026-06-05');
    expect(r.entries[1].date, '2026-05-06');
  });

  test('one day-first date settles the order for the whole file', () {
    final r = parseFoodCsv(
        'Date,Meal,Name\n05/03/2026,Lunch,A\n25/03/2026,Lunch,B\n');
    expect(r.entries[0].date, '2026-03-05');
    expect(r.entries[1].date, '2026-03-25');
  });

  test('a row that is no date does not settle the order', () {
    final r = parseFoodCsv(
        'Date,Meal,Name\n03/04/2026,Lunch,A\n31/02/2026,Lunch,B\n');
    expect(r.entries.single.date, '2026-03-04');
    expect(r.skipped, 1);
  });

  test('a semicolon-separated file is refused, not mis-parsed', () {
    final r = parseFoodCsv('Date;Name;Calories\n2026-03-05;Oats;300\n');
    expect(r.ok, isFalse);
    expect(r.entries, isEmpty);
  });

  test('rows differing only in fibre keep distinct ids', () {
    final r = parseFoodCsv('Date,Meal,Name,Calories,Fiber\n'
        '2026-03-05,Lunch,A,100,1\n2026-03-05,Lunch,A,100,2\n');
    expect(r.entries[0].id, isNot(r.entries[1].id));
  });

  test('space thousands separators, incl. NBSP, are kept; unit suffix is not', () {
    final r = parseFoodCsv('Date,Meal,Name,Calories,Protein\n'
        '2026-03-05,Lunch,A,1 234.5 kcal,"12 g"\n'
        '2026-03-05,Lunch,B,1\u00a0234,5\n');
    expect(r.entries[0].kcal, 1234.5);
    expect(r.entries[0].proteinG, 12);
    expect(r.entries[1].kcal, 1234);
  });

  test('an ISO day needs a boundary: 2026-01-123 is skipped', () {
    final r = parseFoodCsv('Date,Meal,Name\n2026-01-123,Lunch,A\n2026-01-12T08:00:00Z,Lunch,B\n');
    expect(r.entries.single.label, 'B');
    expect(r.skipped, 1);
  });

  test('an unterminated quoted field refuses the file', () {
    final r = parseFoodCsv('Date,Meal,Name\n2026-03-05,Lunch,"Oats\n2026-03-06,Lunch,B\n');
    expect(r.ok, isFalse);
    expect(r.entries, isEmpty);
  });

  test('imported ids sort by day alongside native f<micros> ids', () {
    final r = parseFoodCsv('Date,Meal,Name\n2026-03-05,Lunch,A\n2026-03-06,Lunch,A\n');
    expect(r.entries[0].id.compareTo(r.entries[1].id), lessThan(0));
    // a native id created long after (2027) outranks both; one from 2025 does not
    expect('f1800000000000000'.compareTo(r.entries[1].id), greaterThan(0));
    expect('f1700000000000000'.compareTo(r.entries[0].id), lessThan(0));
  });

  test('the plain Date column wins over "Update Date"', () {
    final r = parseFoodCsv(
        'Update Date,Date,Name\n2030-01-01,2026-03-05,Apple\n');
    expect(r.entries.single.date, '2026-03-05');
  });

  test('exponent and thousands: 1,234e2 is 123400; unit letters ignored', () {
    final r = parseFoodCsv('Date,Meal,Name,Calories,Protein\n'
        '2026-03-05,Lunch,A,"1,234e2",100 calories\n');
    expect(r.entries.single.kcal, 123400);
    expect(r.entries.single.proteinG, 100);
  });

  group('importFoodCsv persistence', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });
    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'food_csv_import_test.db';
      await databaseFactory.deleteDatabase(
          p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    });
    tearDown(() => LocalDb.close());

    test('an import refuses to run while a reset is in flight', () async {
      await LocalDb.instance;
      ResetGate.enter();
      try {
        await expectLater(
            importFoodCsv('Date,Meal,Name\n2026-03-05,Lunch,A\n'),
            throwsStateError);
      } finally {
        ResetGate.leave();
      }
    });

    test('importing twice persists one row per entry and leaves others alone',
        () async {
      final db = await LocalDb.instance;
      await NutritionDb.put(
          db,
          const FoodEntry(
              id: 'mine', date: '2026-03-05', meal: 'lunch', label: 'Mine'));
      const csv = 'Date,Meal,Name,Calories\n'
          '2026-03-05,Lunch,Apple,95\n2026-03-05,Lunch,Apple,95\n';
      final a = await importFoodCsv(csv);
      final b = await importFoodCsv(csv);
      expect(a.added, 2);
      expect(b.added, 2);
      final rows = await NutritionDb.entriesForDay(db, '2026-03-05');
      expect(rows.length, 3);
      expect(rows.any((e) => e.id == 'mine'), isTrue);
    });

    test('a day-first file replaces the rows it was once misdated under',
        () async {
      final db = await LocalDb.instance;
      const row = '05/03/2026,Lunch,Apple', proof = '25/03/2026,Lunch,Pear';
      // Each row in a file of its own reads as it did before.
      await importFoodCsv('Date,Meal,Name\n$row\n');
      await importFoodCsv('Date,Meal,Name\n$proof\n');
      expect(await NutritionDb.entriesForDay(db, '2026-05-03'), hasLength(1));
      await importFoodCsv('Date,Meal,Name\n$row\n$proof\n');
      expect(await NutritionDb.entriesForDay(db, '2026-05-03'), isEmpty);
      expect(await NutritionDb.entriesForDay(db, '2026-03-05'), hasLength(1));
      expect(await NutritionDb.entriesForDay(db, '2026-03-25'), hasLength(1));
    });

    test('a day-first file leaves the same row of a month-first file alone',
        () async {
      final db = await LocalDb.instance;
      await importFoodCsv('Date,Meal,Name\n03/04/2026,Lunch,Bread\n');
      await importFoodCsv('Date,Meal,Name\n'
          '25/03/2026,Lunch,Apple\n03/04/2026,Lunch,Bread\n');
      expect(await NutritionDb.entriesForDay(db, '2026-03-04'), hasLength(1));
      expect(await NutritionDb.entriesForDay(db, '2026-04-03'), hasLength(1));
    });
  });
}

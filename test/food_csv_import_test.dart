// The CSV food-log importer is header-driven and tolerant. Pin the mapping,
// the date/meal/number normalisation, the skip rules, and that a re-import is
// idempotent (stable ids).

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/food_csv_import.dart';

void main() {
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
}

// Import a food log exported from another tracker (MyNetDiary, MyFitnessPal, …)
// as a CSV the user exports themselves.
//
// LOCAL-FIRST ON PURPOSE. These apps have no open API we could read live, and
// pulling a whole diet history through a third-party server is exactly what
// this app is built to avoid. A CSV the user exports and picks stays on the
// device, needs no account, and sends nothing.
//
// Header-driven and tolerant: columns are matched by NAME in any order, so the
// usual exports — Date, Meal, Name/Food, Calories/Energy, Protein,
// Carbs/Carbohydrates, Fat, Fiber — all map without the user editing the file.
// A row with no usable date or name is skipped, never guessed.

import 'package:flutter/foundation.dart' show compute, visibleForTesting;

import '../import/journal_csv_import.dart' show parseCsv;
import '../sync/reset_gate.dart';
import 'day_label.dart';
import 'db.dart';
import 'nutrition_store.dart';

/// The outcome of parsing a CSV: the entries it yielded, how many rows were
/// skipped for want of a date or a name, and a whole-file [error] (no header,
/// no Date column) when nothing could be read at all.
class FoodCsvParse {
  const FoodCsvParse(
      {required this.entries,
      required this.skipped,
      this.skippedRows = const [],
      this.monthDayIds = const [],
      this.error});
  final List<FoodEntry> entries;

  /// The id each entry had when every slashed date was read as M/D, or a day
  /// over 12 as D/M. Differs from [entries] where the date was read wrong.
  final List<String> monthDayIds;
  final int skipped;

  /// Why each skipped row was skipped ("row 12: no date"), counting rows the
  /// way a spreadsheet does (the header is row 1).
  final List<String> skippedRows;
  final String? error;
  bool get ok => error == null;
}

/// The outcome of an import: how many entries were written, how many rows were
/// skipped, and a file-level [error] if the CSV could not be read.
class FoodCsvImport {
  const FoodCsvImport(
      {required this.added,
      required this.skipped,
      this.skippedRows = const [],
      this.error});
  final int added;
  final int skipped;

  /// See [FoodCsvParse.skippedRows].
  final List<String> skippedRows;
  final String? error;
  bool get ok => error == null;
}

/// Parse [csv] into food entries. Pure — no I/O. Rows without a usable date and
/// name are skipped (counted), not invented.
FoodCsvParse parseFoodCsv(String csv) {
  final List<(int, List<String>)> rows;
  try {
    rows = _parseCsvRows(csv);
  } on FormatException {
    return const FoodCsvParse(
        entries: [], skipped: 0, error: 'unterminated quoted field');
  }
  if (rows.isEmpty) {
    return const FoodCsvParse(entries: [], skipped: 0, error: 'empty file');
  }
  // Strip a UTF-8 BOM off the first header cell, or a leading "Food"/"Name"
  // column would miss the exact-name match and the whole file be rejected.
  final header = [
    for (final h in rows.first.$2)
      h.replaceFirst('﻿', '').trim().toLowerCase()
  ];
  int col(bool Function(String) match) {
    for (var i = 0; i < header.length; i++) {
      if (match(header[i])) return i;
    }
    return -1;
  }

  // The plain "Date" column wins over date-like metadata ("Update Date").
  var iDate = col((h) => h == 'date');
  if (iDate < 0) {
    iDate = col((h) =>
        h.contains('date') &&
        !h.contains('updat') &&
        !h.contains('modif') &&
        !h.contains('creat') &&
        !h.contains('import') &&
        !h.contains('export'));
  }
  final iName = col((h) =>
      h == 'name' ||
      h == 'food' ||
      h.contains('food name') ||
      h.contains('description') ||
      h.contains('item'));
  // 'time' is NOT a meal column — a clock time is not breakfast/lunch/dinner.
  final iMeal = col((h) => h.contains('meal') || h == 'group');
  // Energy must be KILOCALORIES. A kJ column is ~4.184x larger, and "calories
  // from fat" is a component, not the total — refuse both rather than store a
  // number wrong by a factor.
  final iKcal = col((h) =>
      !h.contains('from') &&
      !h.contains('kj') &&
      !h.contains('kilojoule') &&
      (h.contains('calorie') || h.contains('energy') || h == 'kcal'));
  final iProtein = col((h) => h.contains('protein') && !h.contains('from'));
  // Exclude component columns: net carbs, trans/mono/poly/sat fat, "from fat".
  final iCarbs = col(
      (h) => h.contains('carb') && !h.contains('net') && !h.contains('from'));
  final iFat = col((h) =>
      h.contains('fat') &&
      !h.contains('sat') &&
      !h.contains('trans') &&
      !h.contains('mono') &&
      !h.contains('poly') &&
      !h.contains('from'));
  final iFibre = col((h) => h.contains('fib'));

  // A ';' or tab separated export reads as ONE header cell. Refuse it rather
  // than take a whole row as the date and the name.
  if (header.length < 2 || iDate == iName && iDate >= 0) {
    return const FoodCsvParse(
        entries: [], skipped: 0, error: 'not a comma-separated file');
  }
  if (iDate < 0) {
    return const FoodCsvParse(entries: [], skipped: 0, error: 'no Date column');
  }
  if (iName < 0) {
    return const FoodCsvParse(
        entries: [], skipped: 0, error: 'no food-name column');
  }

  // Day/month order belongs to the FILE, not the row: one "25/03" proves every
  // slashed date in it is D/M. No proof either way (or both) stays US M/D.
  var dayFirst = false, monthFirst = false;
  for (final (_, row) in rows.skip(1)) {
    if (iDate >= row.length) continue;
    final m = _dayMonthYear.firstMatch(row[iDate].trim());
    if (m == null || m.group(0)!.contains('.')) continue;
    final a = int.parse(m.group(1)!), b = int.parse(m.group(2)!);
    // A row that is no date either way ("31/02") is skipped, so it proves nothing.
    if (_normDate(row[iDate], dayFirst: false) == null) continue;
    if (a > 12) dayFirst = true;
    if (b > 12) monthFirst = true;
  }

  final out = <FoodEntry>[];
  final skippedRows = <String>[];
  final monthDayIds = <String>[];
  // How many identical rows we've already emitted, so a food logged twice the
  // same day stays TWO entries rather than collapsing onto one id — while a
  // re-import of the same file still lands on the same ids (same order → same
  // occurrence counts), so it replaces rather than duplicates.
  final seen = <String, int>{};
  for (var r = 1; r < rows.length; r++) {
    final (rowNo, row) = rows[r];
    String cell(int i) => (i >= 0 && i < row.length) ? row[i].trim() : '';
    final rawDate = cell(iDate);
    final date = _normDate(rawDate, dayFirst: dayFirst && !monthFirst);
    final label = cell(iName);
    if (date == null || label.isEmpty) {
      skippedRows.add('row $rowNo: ${rawDate.isEmpty ? 'no date' : date == null ? '"$rawDate" is not a date' : 'no food name'}');
      continue;
    }
    final meal = _normMeal(cell(iMeal));
    final kcal = _num(cell(iKcal));
    // The id carries the whole row, not a hash of part of it: a 31-bit hash
    // collides, and a collision replaces another row. Date leads so
    // NutritionDb.recent's MAX(id) per label picks the newest date.
    final rest = '$meal|$label|${row.map((c) => c.trim()).join('\u001f')}';
    final content = '$date|$rest';
    final occ = seen[content] = (seen[content] ?? -1) + 1;
    final monthDay = _normDate(rawDate, dayFirst: false);
    if (monthDay != null) {
      monthDayIds.add(
          '${importedFoodIdPrefix(monthDay)}_csv_$monthDay|$rest#$occ');
    }
    out.add(FoodEntry(
      id: '${importedFoodIdPrefix(date)}_csv_$content#$occ',
      date: date,
      meal: meal,
      label: label,
      kcal: kcal,
      proteinG: _num(cell(iProtein)),
      carbsG: _num(cell(iCarbs)),
      fatG: _num(cell(iFat)),
      fibreG: _num(cell(iFibre)),
      // Entered elsewhere by the user and brought in as-is — manual, confirmed.
      source: FoodSource.manual,
      confirmed: true,
    ));
  }
  return FoodCsvParse(
      entries: out,
      skipped: skippedRows.length,
      skippedRows: skippedRows,
      monthDayIds: monthDayIds);
}

/// Parse [csv] and write every entry. Idempotent — a re-import of the same file
/// replaces rather than duplicates. Returns counts; never throws a parse error
/// at the caller (it comes back in [FoodCsvImport.error]).
Future<FoodCsvImport> importFoodCsv(String csv) async {
  if (ResetGate.active) throw StateError('a reset is running');
  final gen = ResetGate.generation;
  // Parse off the UI isolate: the file can be several MB.
  final parsed = await compute(parseFoodCsv, csv);
  if (!parsed.ok) {
    return FoodCsvImport(added: 0, skipped: parsed.skipped, error: parsed.error);
  }
  final db = await LocalDb.instance;
  // One transaction: a failure part-way leaves the log as it was, not half
  // imported.
  await db.transaction((txn) async {
    // Rows an older version stored under the wrong day would be there twice.
    // One of them alone may be another file's correct entry, so they go only
    // when every row of this file is stored: that was this file's import.
    final now = {for (final e in parsed.entries) e.id};
    final misdated = parsed.monthDayIds.where((id) => !now.contains(id));
    if (misdated.isNotEmpty) {
      var sameFile = true;
      for (final id in parsed.monthDayIds) {
        final row = await txn.query('food_entry',
            columns: ['id'], where: 'id = ?', whereArgs: [id], limit: 1);
        if (row.isEmpty) {
          sameFile = false;
          break;
        }
      }
      if (ResetGate.changedSince(gen)) throw StateError('a reset is running');
      if (sameFile) {
        for (final id in misdated) {
          await NutritionDb.delete(txn, id);
        }
      }
    }
    for (final e in parsed.entries) {
      // A reset that started while this ran: throw, so the transaction rolls
      // back and nothing is written after the wipe.
      if (ResetGate.changedSince(gen)) throw StateError('a reset is running');
      await NutritionDb.put(txn, e);
    }
  });
  return FoodCsvImport(
      added: parsed.entries.length,
      skipped: parsed.skipped,
      skippedRows: parsed.skippedRows);
}

/// Imported ids start like a native `f<micros>` id (here: noon UTC of the
/// entry's day) so NutritionDb.recent's MAX(id)-per-label picks by recency
/// across native and imported entries instead of always preferring native.
String importedFoodIdPrefix(String date) {
  final d = DateTime.parse('${date}T12:00:00Z');
  final us = d.microsecondsSinceEpoch < 0 ? 0 : d.microsecondsSinceEpoch;
  return 'f${us.toString().padLeft(16, '0')}';
}

double? _num(String s) {
  // First numeric token only, so a unit suffix ("12,5 g", "100 calories")
  // neither shifts a decimal comma nor leaves a stray exponent letter.
  // A space (or NBSP / narrow NBSP) between 3-digit groups is a thousands
  // separator: "1 234.5".
  final m = RegExp(
          r'-?(?:\d{1,3}(?:[ \u00a0\u202f]\d{3})+(?:[.,]\d+)?|\d[\d.,]*|\.\d+)(?:[eE][+-]?\d+)?')
      .firstMatch(s.trim());
  if (m == null) return null;
  var t = m.group(0)!.replaceAll(RegExp(r'[ \u00a0\u202f]'), '');
  // Normalise the mantissa on its own; the exponent is re-attached after.
  var exp = '';
  final em = RegExp(r'[eE][+-]?\d+$').firstMatch(t);
  if (em != null) {
    exp = em.group(0)!;
    t = t.substring(0, em.start);
  }
  final comma = t.contains(','), dot = t.contains('.');
  if (comma && dot) {
    // "1,234.5" (comma thousands) or "1.234,5" (dot thousands).
    t = t.lastIndexOf(',') < t.lastIndexOf('.')
        ? t.replaceAll(',', '')
        : t.replaceAll('.', '').replaceAll(',', '.');
  } else if (comma) {
    // "1,234" is a thousand; "12,5" and "0,125" are decimals.
    t = RegExp(r'^-?[1-9]\d{0,2}(,\d{3})+$').hasMatch(t)
        ? t.replaceAll(',', '')
        : t.replaceFirst(',', '.');
  }
  final v = double.tryParse('$t$exp');
  // Reject NaN/inf (e.g. an overflowing "1e400") rather than let it into a
  // nutrition total.
  return (v != null && v.isFinite) ? v : null;
}

String _normMeal(String s) {
  final t = s.toLowerCase();
  if (t.contains('break')) return 'breakfast';
  if (t.contains('lunch')) return 'lunch';
  if (t.contains('dinner') || t.contains('supper')) return 'dinner';
  return 'snack';
}

final _dayMonthYear = RegExp(r'^(\d{1,2})[/.](\d{1,2})[/.](\d{2,4})$');

/// 'YYYY-MM-DD' from the LITERAL date fields of an ISO date/datetime or a US
/// `M/D/Y` (`D/M/Y` when [dayFirst]; also `D.M.Y`). Reads the day as WRITTEN —
/// an ISO timestamp's zone offset never shifts it onto another calendar day. Rejects an impossible date
/// (Feb 31) rather than letting DateTime roll it into the next month. Null if it
/// is not a date we recognise.
String? _normDate(String s, {required bool dayFirst}) {
  final t = s.trim();
  if (t.isEmpty) return null;
  (int, int, int)? ymd;
  final iso = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})(?!\d)').firstMatch(t);
  if (iso != null) {
    ymd = (
      int.parse(iso.group(1)!),
      int.parse(iso.group(2)!),
      int.parse(iso.group(3)!)
    );
  } else {
    final m = _dayMonthYear.firstMatch(t);
    if (m != null) {
      var y = int.parse(m.group(3)!);
      if (y < 100) y += 2000;
      final a = int.parse(m.group(1)!);
      final b = int.parse(m.group(2)!);
      // Dotted is D.M.Y. Slashed is ambiguous; assume US M/D unless the file
      // proved D/M or the first can't be a month.
      final dotted = t.contains('.');
      final (mo, da) = (dotted || dayFirst || a > 12) ? (b, a) : (a, b);
      ymd = (y, mo, da);
    }
  }
  if (ymd == null) return null;
  final (y, mo, da) = ymd;
  if (mo < 1 || mo > 12 || da < 1 || da > 31) return null;
  final dt = DateTime(y, mo, da);
  if (dt.year != y || dt.month != mo || dt.day != da) return null; // Feb 31 etc.
  return dayLabelOf(dt);
}

/// Rows of cells via the shared RFC 4180 reader. Fully blank lines are
/// dropped, and each record keeps the physical line it starts on, so a
/// skipped row is named the way a spreadsheet numbers it even after a blank
/// line or a quoted cell that spans lines.
@visibleForTesting
List<List<String>> parseCsvRowsForTest(String csv) =>
    [for (final (_, r) in _parseCsvRows(csv)) r];

List<(int, List<String>)> _parseCsvRows(String csv) {
  // An opening quote that never closes swallows the rest of the file into one
  // cell: refuse the file rather than import that as a row. End-of-input quote
  // state is the parity of the total quote count.
  if ('"'.allMatches(csv).length.isOdd) {
    throw const FormatException('unterminated quoted field');
  }
  final starts = <int>[];
  final parsed = parseCsv(csv, startLines: starts);
  return [
    for (var i = 0; i < parsed.length; i++)
      if (parsed[i].any((c) => c.trim().isNotEmpty)) (starts[i], parsed[i]),
  ];
}

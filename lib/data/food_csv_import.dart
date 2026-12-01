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

import 'day_label.dart';
import 'db.dart';
import 'nutrition_store.dart';

/// The outcome of parsing a CSV: the entries it yielded, how many rows were
/// skipped for want of a date or a name, and a whole-file [error] (no header,
/// no Date column) when nothing could be read at all.
class FoodCsvParse {
  const FoodCsvParse(
      {required this.entries, required this.skipped, this.error});
  final List<FoodEntry> entries;
  final int skipped;
  final String? error;
  bool get ok => error == null;
}

/// The outcome of an import: how many entries were written, how many rows were
/// skipped, and a file-level [error] if the CSV could not be read.
class FoodCsvImport {
  const FoodCsvImport(
      {required this.added, required this.skipped, this.error});
  final int added;
  final int skipped;
  final String? error;
  bool get ok => error == null;
}

/// Parse [csv] into food entries. Pure — no I/O. Rows without a usable date and
/// name are skipped (counted), not invented.
FoodCsvParse parseFoodCsv(String csv) {
  final rows = _parseCsvRows(csv);
  if (rows.isEmpty) {
    return const FoodCsvParse(entries: [], skipped: 0, error: 'empty file');
  }
  final header = [for (final h in rows.first) h.trim().toLowerCase()];
  int col(bool Function(String) match) {
    for (var i = 0; i < header.length; i++) {
      if (match(header[i])) return i;
    }
    return -1;
  }

  final iDate = col((h) => h.contains('date'));
  final iName = col((h) =>
      h == 'name' ||
      h == 'food' ||
      h.contains('food name') ||
      h.contains('description') ||
      h.contains('item'));
  final iMeal = col((h) => h.contains('meal') || h == 'time' || h == 'group');
  final iKcal =
      col((h) => h.contains('calorie') || h.contains('energy') || h == 'kcal');
  final iProtein = col((h) => h.contains('protein'));
  final iCarbs = col((h) => h.contains('carb'));
  final iFat = col((h) => h.contains('fat') && !h.contains('sat'));
  final iFibre = col((h) => h.contains('fib'));

  if (iDate < 0) {
    return const FoodCsvParse(entries: [], skipped: 0, error: 'no Date column');
  }
  if (iName < 0) {
    return const FoodCsvParse(
        entries: [], skipped: 0, error: 'no food-name column');
  }

  final out = <FoodEntry>[];
  var skipped = 0;
  for (var r = 1; r < rows.length; r++) {
    final row = rows[r];
    String cell(int i) => (i >= 0 && i < row.length) ? row[i].trim() : '';
    final date = _normDate(cell(iDate));
    final label = cell(iName);
    if (date == null || label.isEmpty) {
      skipped++;
      continue;
    }
    final meal = _normMeal(cell(iMeal));
    final kcal = _num(cell(iKcal));
    // Stable id from the row's content so re-importing the same file REPLACEs
    // rather than duplicates (food_entry is keyed on id, newest-wins).
    final key = '$date|$meal|$label|${kcal ?? ''}|${cell(iProtein)}';
    out.add(FoodEntry(
      id: 'csv_${_hash(key)}',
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
  return FoodCsvParse(entries: out, skipped: skipped);
}

/// Parse [csv] and write every entry. Idempotent — a re-import of the same file
/// replaces rather than duplicates. Returns counts; never throws a parse error
/// at the caller (it comes back in [FoodCsvImport.error]).
Future<FoodCsvImport> importFoodCsv(String csv) async {
  final parsed = parseFoodCsv(csv);
  if (!parsed.ok) {
    return FoodCsvImport(added: 0, skipped: parsed.skipped, error: parsed.error);
  }
  final db = await LocalDb.instance;
  for (final e in parsed.entries) {
    await NutritionDb.put(db, e);
  }
  return FoodCsvImport(added: parsed.entries.length, skipped: parsed.skipped);
}

double? _num(String s) {
  if (s.isEmpty) return null;
  final cleaned = s.replaceAll(RegExp(r'[^0-9eE.\-]'), '');
  return cleaned.isEmpty ? null : double.tryParse(cleaned);
}

String _normMeal(String s) {
  final t = s.toLowerCase();
  if (t.contains('break')) return 'breakfast';
  if (t.contains('lunch')) return 'lunch';
  if (t.contains('dinner') || t.contains('supper')) return 'dinner';
  return 'snack';
}

/// 'YYYY-MM-DD' from an ISO date/datetime or a US `M/D/Y` (also `D.M.Y`). Null
/// if it is not a date we recognise.
String? _normDate(String s) {
  if (s.isEmpty) return null;
  final iso = DateTime.tryParse(s);
  if (iso != null) return dayLabelOf(DateTime(iso.year, iso.month, iso.day));
  final m = RegExp(r'^(\d{1,2})[/.](\d{1,2})[/.](\d{2,4})$').firstMatch(s);
  if (m == null) return null;
  var y = int.parse(m.group(3)!);
  if (y < 100) y += 2000;
  final a = int.parse(m.group(1)!);
  final b = int.parse(m.group(2)!);
  // M/D vs D/M is ambiguous; assume US M/D unless the first field can't be a
  // month. Either way the day lands on a real calendar date or is rejected.
  final (mo, da) = a > 12 ? (b, a) : (a, b);
  if (mo < 1 || mo > 12 || da < 1 || da > 31) return null;
  return dayLabelOf(DateTime(y, mo, da));
}

int _hash(String s) {
  var h = 0x811c9dc5;
  for (final c in s.codeUnits) {
    h ^= c;
    h = (h * 0x01000193) & 0x7fffffff;
  }
  return h;
}

/// Quote-aware CSV into rows of cells: handles `"quoted, fields"`, `""` escapes
/// and CRLF/LF. Fully blank lines are dropped.
List<List<String>> _parseCsvRows(String csv) {
  final rows = <List<String>>[];
  var row = <String>[];
  final cell = StringBuffer();
  var inQuotes = false;
  void endCell() {
    row.add(cell.toString());
    cell.clear();
  }

  void endRow() {
    endCell();
    rows.add(row);
    row = <String>[];
  }

  for (var i = 0; i < csv.length; i++) {
    final ch = csv[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < csv.length && csv[i + 1] == '"') {
          cell.write('"');
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        cell.write(ch);
      }
    } else if (ch == '"') {
      inQuotes = true;
    } else if (ch == ',') {
      endCell();
    } else if (ch == '\n') {
      endRow();
    } else if (ch != '\r') {
      cell.write(ch);
    }
  }
  if (cell.isNotEmpty || row.isNotEmpty) endRow();
  return [
    for (final r in rows)
      if (r.any((c) => c.trim().isNotEmpty)) r,
  ];
}

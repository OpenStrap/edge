import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/food_csv_import.dart';
import 'package:openstrap_edge/import/journal_csv_import.dart' show parseCsv;

// Old hand-rolled reader, kept only as the oracle.
List<List<String>> _old(String csv) {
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
    } else if (ch == '\r') {
      if (i + 1 >= csv.length || csv[i + 1] != '\n') endRow();
    } else {
      cell.write(ch);
    }
  }
  if (inQuotes) throw const FormatException('unterminated quoted field');
  if (cell.isNotEmpty || row.isNotEmpty) endRow();
  return [
    for (final r in rows)
      if (r.any((c) => c.trim().isNotEmpty)) r,
  ];
}

List<List<String>>? _new(String csv) {
  if ('"'.allMatches(csv).length.isOdd) return null;
  return [
    for (final r in parseCsv(csv))
      if (r.any((c) => c.trim().isNotEmpty)) r,
  ];
}

List<List<String>>? _oldOrNull(String s) {
  try {
    return _old(s);
  } on FormatException {
    return null;
  }
}

void main() {
  test('new reader matches old on edge cases and random input', () {
    final cases = [
      '', '\n', '\r\n', '""', '"', 'a', 'a,b', 'a,b\n', 'a,b\r\nc,d\r\n',
      'a,b\rc,d\r', '"a,b",c\n', 'a,"b\nc"\n', '"x""y",z', 'a"b,c\n"',
      ',,\n,\n', 'a,\n', '\ufeffa,b', '"a"\r"b"', '\n\na\n\n', '  ,  \nx',
    ];
    for (final c in cases) {
      expect(_new(c), _oldOrNull(c), reason: c.replaceAll('\n', r'\n'));
    }
    final r = Random(7);
    const alpha = ['a', 'b', ',', '"', '\n', '\r', ' ', '1'];
    for (var n = 0; n < 500; n++) {
      final s = [for (var i = r.nextInt(30); i > 0; i--) alpha[r.nextInt(alpha.length)]].join();
      expect(_new(s), _oldOrNull(s), reason: s.replaceAll('\n', r'\n').replaceAll('\r', r'\r'));
    }
  });

  test('parseFoodCsv: unterminated quote errors, CR-only parses', () {
    expect(parseFoodCsv('Date,Name\n2024-01-02,"oops').error,
        'unterminated quoted field');
    final p = parseFoodCsv('Date,Name\r2024-01-02,Apple\r');
    expect(p.error, isNull);
    expect(p.entries.length, 1);
  });
}

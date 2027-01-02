import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The two lines that say what "Import a file" takes name the apps people are
/// moving from, in every language (#1347).
void main() {
  final arbs = Directory('lib/l10n')
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.arb'))
      .toList();

  test('every language is checked', () => expect(arbs.length, greaterThan(1)));

  for (final f in arbs) {
    final arb = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    for (final key in ['dataImportFileSub', 'welcomeImportFooterNote']) {
      test('${f.uri.pathSegments.last}: $key names the sources', () {
        for (final name in ['WHOOP', 'NOOP', 'OpenStrap', '.db']) {
          expect(arb[key], contains(name));
        }
      });
    }
  }
}

// A held read's placeholder is the screen's own cards, built from a shape
// value under the mask (`detailRegion` in lib/ui2/screens/detail_load.dart).
// A region that swaps its body for a lone "—" box while it waits, or asks the
// size memory to stretch that box with text bars, shows a placeholder that is
// not the screen's layout. The owner saw exactly that: text lines first, then
// the cards.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Only `detailRegion` draws the honest absent marker for a region with
/// nothing current and nothing masked.
const _absentOwner = 'lib/ui2/screens/detail_load.dart';

final _dashFigure = RegExp(r'''Figure\(\s*(?:'—'|"—"|Figure\.absent\b|absent\b)''');

// Outside the skeleton, which declares and forwards it, nobody sets it: the
// default (true) never stretches a placeholder with text bars.
final _knownShape = RegExp(r'\bknownShape\s*:');

String _code(String source) => source
    .replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '')
    .split('\n')
    .map((l) => l.replaceFirst(RegExp(r'//.*$'), ''))
    .join('\n');

List<String> standIns(String path, String source) {
  final code = _code(source).split('\n');
  return [
    for (var i = 0; i < code.length; i++)
      if (_dashFigure.hasMatch(code[i]) && path != _absentOwner ||
          _knownShape.hasMatch(code[i]) &&
              !path.startsWith('lib/ui2/skeleton/'))
        '$path:${i + 1}: ${code[i].trim()}',
  ];
}

void main() {
  test('no region swaps its cards for a generic stand-in while it waits', () {
    final found = <String>[];
    for (final f in Directory('lib/ui2').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final path = f.path.replaceAll(r'\', '/');
      found.addAll(standIns(path, f.readAsStringSync()));
    }
    expect(found, isEmpty,
        reason: 'Build the region through detailRegion with a shape value: '
            'the placeholder must be the screen\'s own cards.');
  });

  test('the guard catches the hand-copied stand-in', () {
    const copied = '''
      Slow(
        section: _wearableDay,
        knownShape: Shown.has(c, _wearableDay),
        child: Shown.waiting(c, _wearableDay)
            ? const SizedBox(height: 96, child: Center(child: Figure('—')))
            : _numbers(c),
      )''';
    expect(standIns('lib/ui2/profile/wearable_numbers.dart', copied),
        hasLength(2));
    expect(standIns(_absentOwner, '// Figure(\'—\') in a comment'), isEmpty);
  });
}

// Code after `await <model>.refresh(...)` used to run as if its read had
// won: a superseded date read reset the Compare pickers, and a settings
// change that replaced the post-edit read dropped the naps edit warning.
// `DetailLoad.refresh` now says how it ended (RefreshOutcome). This check
// finds awaited refreshes whose result is thrown away while more code
// follows in the same block.
//
// How it decides, per file under lib/ui2:
// - receivers are fields built as `DetailLoad<...>` (or typed so), plus
//   `model` and bare `load(` in a `DetailState` subclass;
// - a wrapper is a method that returns such a call, or ends on awaiting it;
// - a finding is a bare `await <receiver>.refresh(...)`, `await load(...)` or
//   `await <wrapper>(...)` statement (not assigned, not returned) followed by
//   another statement in the same block. `return;` does not count, and a
//   line marked `// any outcome` is a deliberate opt-out.
// It reads source text only, so it errs towards missing a call through an
// alias rather than flagging code that handles the outcome.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Blanks comments and string contents, keeping offsets and newlines.
String _code(String s) {
  final out = StringBuffer();
  String blank(String t) => t.replaceAll(RegExp(r'[^\n]'), ' ');
  var i = 0;
  while (i < s.length) {
    if (s.startsWith('//', i)) {
      var j = s.indexOf('\n', i);
      if (j < 0) j = s.length;
      out.write(blank(s.substring(i, j)));
      i = j;
    } else if (s.startsWith('/*', i)) {
      var j = s.indexOf('*/', i + 2);
      j = j < 0 ? s.length : j + 2;
      out.write(blank(s.substring(i, j)));
      i = j;
    } else if (s[i] == "'" || s[i] == '"') {
      final q = s[i];
      int j;
      if (s.startsWith(q * 3, i)) {
        j = s.indexOf(q * 3, i + 3);
        j = j < 0 ? s.length : j + 3;
      } else {
        j = i + 1;
        while (j < s.length && s[j] != q && s[j] != '\n') {
          if (s[j] == r'\') j++;
          j++;
        }
        j = j < s.length ? j + 1 : s.length;
      }
      out.write(blank(s.substring(i, j)));
      i = j;
    } else {
      out.write(s[i]);
      i++;
    }
  }
  return out.toString();
}

/// The index just past the bracket that closes the one at [open].
int _close(String s, int open) {
  var depth = 0;
  for (var j = open; j < s.length; j++) {
    final ch = s[j];
    if (ch == '(' || ch == '[' || ch == '{') depth++;
    if (ch == ')' || ch == ']' || ch == '}') {
      depth--;
      if (depth == 0) return j + 1;
    }
  }
  return s.length;
}

List<String> findings(String path, String raw) {
  final s = _code(raw);
  final receivers = {
    for (final m in RegExp(r'(\w+)\s*=\s*DetailLoad<').allMatches(s)) m[1]!,
    for (final m in RegExp(r'DetailLoad<[^;=()]*>\s+(\w+)\s*;').allMatches(s))
      m[1]!,
  };
  final detailState = s.contains('extends DetailState<');
  if (detailState) receivers.add('model');
  if (receivers.isEmpty) return const [];
  final call = '(?:(?:this\\.)?(?:${receivers.join('|')})\\.refresh'
      '${detailState ? r'|(?<![\w.])load' : ''})\\(';

  final wrappers = <String>{};
  for (final m
      in RegExp(r'(\w+)\s*\([^)]*\)\s*(?:async\s*)?(=>|\{)').allMatches(s)) {
    final name = m[1]!;
    if (const {'if', 'for', 'while', 'switch', 'catch', 'refresh', 'load'}
        .contains(name)) {
      continue;
    }
    if (m[2] == '=>') {
      if (RegExp('^\\s*(?:await\\s+)?$call').hasMatch(s.substring(m.end))) {
        wrappers.add(name);
      }
      continue;
    }
    final open = m.end - 1;
    final body = s.substring(open + 1, _close(s, open) - 1);
    if (RegExp('return\\s+(?:await\\s+)?$call').hasMatch(body)) {
      wrappers.add(name);
      continue;
    }
    final awaited = RegExp('await\\s+$call').allMatches(body).toList();
    if (awaited.isEmpty) continue;
    final last = awaited.last;
    final end = _close(body, body.indexOf('(', last.end - 1));
    if (RegExp(r'^\s*;\s*$').hasMatch(body.substring(end))) wrappers.add(name);
  }

  final target = wrappers.isEmpty
      ? call
      : '(?:$call|(?<![\\w.])(?:${wrappers.join('|')})\\()';
  final lines = raw.split('\n');
  final out = <String>[];
  for (final m in RegExp('\\bawait\\s+$target').allMatches(s)) {
    final before = s.substring(0, m.start).trimRight();
    if (before.endsWith('=') || before.endsWith('return') ||
        before.endsWith('=>') || before.endsWith('(') ||
        before.endsWith(',')) {
      continue;
    }
    final end = _close(s, s.indexOf('(', m.end - 1));
    final rest = s.substring(end).trimLeft();
    if (!rest.startsWith(';')) continue;
    final after = rest.substring(1).trimLeft();
    if (after.startsWith('}') || RegExp(r'^return\s*;\s*\}').hasMatch(after)) {
      continue;
    }
    final line = '\n'.allMatches(s.substring(0, m.start)).length + 1;
    if (lines[line - 1].contains('// any outcome')) continue;
    out.add('$path:$line: ${lines[line - 1].trim()}');
  }
  return out;
}

void main() {
  test('awaited detail reads act on their outcome', () {
    final found = <String>[];
    for (final f in Directory('lib/ui2').listSync(recursive: true)) {
      if (f is File && f.path.endsWith('.dart')) {
        found.addAll(findings(f.path, f.readAsStringSync()));
      }
    }
    expect(found, isEmpty,
        reason: 'Capture the RefreshOutcome and act only on the outcome the '
            'code needs, or mark a line that needs none with // any outcome');
  });

  group('the check itself', () {
    const header = '''
class S {
  final _m = DetailLoad<int>('k');
''';
    test('flags work after a bare awaited refresh', () {
      expect(findings('x', '''$header
  Future<void> a() async {
    await _m.refresh(about, cause, read, (_) => about);
    _reset();
  }
}'''), hasLength(1));
    });
    test('ignores a captured outcome, a last statement and a return', () {
      expect(findings('x', '''$header
  Future<void> a() async {
    final o = await _m.refresh(about, cause, read, (_) => about);
    if (o is! RefreshLoaded) return;
    _reset();
  }
  Future<void> b() async {
    if (!mounted) return;
    await _m.refresh(about, cause, read, (_) => about);
  }
  Future<RefreshOutcome> c() => _m.refresh(about, cause, read, (_) => about);
}'''), isEmpty);
    });
    test('follows a wrapper to its callers', () {
      expect(findings('x', '''$header
  Future<void> _load() async {
    await _m.refresh(about, cause, read, (_) => about);
  }
  Future<void> edit() async {
    await _load();
    setState(() {});
  }
}'''), hasLength(1));
    });
    test('reads a DetailState load', () {
      expect(findings('x', '''
class S extends DetailState<W, int> {
  Future<void> edit() async {
    await load(LoadCause.filter);
    _check();
  }
}'''), hasLength(1));
    });
  });
}

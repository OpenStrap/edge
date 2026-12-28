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
// - a wrapper is a method that returns or awaits such a call, or awaits
//   another wrapper, followed to a fixed point;
// - a finding is a bare `await <receiver>.refresh(...)`, `await load(...)` or
//   `await <wrapper>(...)` statement (not assigned, not returned) followed by
//   another statement. The look continues past the closing brace of an
//   `if`/`else`/`try`/`catch`/`finally`/`for`/`while`/`do` block, skipping
//   the rest of that statement's `else`, `catch`, `finally` or `while`, and
//   stops at the end of a method or closure. `return;` does not count, and a
//   line marked `// any outcome` is a deliberate opt-out.
// It reads source text only, so it errs towards missing a call through an
// alias rather than flagging code that handles the outcome. It does not see a
// captured outcome that is never checked, or one checked for the wrong case:
// `final o = await ...;` followed by `if (o is RefreshFailed) return;` passes
// even where the code below needed `RefreshLoaded`.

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

/// The index of the bracket that opens the one closing at [close].
int _open(String s, int close) {
  var depth = 0;
  for (var j = close; j >= 0; j--) {
    final ch = s[j];
    if (ch == ')' || ch == ']' || ch == '}') depth++;
    if (ch == '(' || ch == '[' || ch == '{') {
      depth--;
      if (depth == 0) return j;
    }
  }
  return 0;
}

/// The index past the whitespace from [i].
int _skipSpace(String s, int i) {
  while (i < s.length && s[i].trim().isEmpty) {
    i++;
  }
  return i;
}

/// What the block opening at [brace] belongs to: `if`, `else`, `try`,
/// `catch`, `finally`, `for`, `while` or `do`, or null for a method, a closure
/// or anything else whose end is the end of the flow.
String? _blockOf(String s, int brace) {
  final before = s.substring(0, brace).trimRight();
  final word = RegExp(r'\b(else|try|finally|do)$').firstMatch(before);
  if (word != null) return word[1];
  if (RegExp(r'\bon\s+[\w<>?, .]+$').hasMatch(before)) return 'catch';
  if (!before.endsWith(')')) return null;
  final head = s.substring(0, _open(s, before.length - 1)).trimRight();
  return RegExp(r'\b(if|for|while|catch)$').firstMatch(head)?[1];
}

/// The index just past the one statement that starts at [i].
int _statementEnd(String s, int i) {
  i = _skipSpace(s, i);
  if (i >= s.length) return i;
  if (s[i] == '{') return _close(s, i);
  if (s.startsWith(RegExp(r'if\b'), i)) {
    var j = _close(s, s.indexOf('(', i));
    j = _statementEnd(s, j);
    final k = _skipSpace(s, j);
    return s.startsWith(RegExp(r'else\b'), k) ? _statementEnd(s, k + 4) : j;
  }
  for (var j = i; j < s.length; j++) {
    final ch = s[j];
    if (ch == '(' || ch == '[' || ch == '{') j = _close(s, j) - 1;
    if (ch == ';') return j + 1;
    if (ch == '}') return j;
  }
  return s.length;
}

/// The index of the `,`, `;` or unmatched closing bracket that ends the
/// expression starting at [i].
int _expressionEnd(String s, int i) {
  for (var j = i; j < s.length; j++) {
    final ch = s[j];
    if (ch == '(' || ch == '[' || ch == '{') {
      j = _close(s, j) - 1;
    } else if (ch == ',' || ch == ';' || ch == ')' || ch == ']' || ch == '}') {
      return j;
    }
  }
  return s.length;
}

/// [body] with the bodies of the async closures inside it blanked: what a
/// closure awaits runs when the closure is called, not when the method is.
String _ownCode(String body) {
  final out = body.split('');
  for (final m in RegExp(r'\basync\s*(\{|=>)').allMatches(body)) {
    final end = m[1] == '{'
        ? _close(body, m.end - 1)
        : _expressionEnd(body, m.end);
    for (var j = m.end; j < end && j < out.length; j++) {
      if (out[j] != '\n') out[j] = ' ';
    }
  }
  return out.join();
}

/// The index past the clauses that complete a [block] statement after its
/// first body closes at [i]: an `if`'s `else`, a `try`'s `catch`, `on` and
/// `finally`, or a `do`'s `while (...);`.
int _clausesEnd(String s, String block, int i) {
  while (true) {
    final j = _skipSpace(s, i);
    if (block == 'if' && s.startsWith(RegExp(r'else\b'), j)) {
      return _statementEnd(s, j + 4);
    }
    if (block == 'do' && s.startsWith(RegExp(r'while\b'), j)) {
      return _statementEnd(s, j);
    }
    if ((block == 'try' || block == 'catch') &&
        s.startsWith(RegExp(r'(catch|on|finally)\b'), j)) {
      final brace = s.indexOf('{', j);
      if (brace < 0) return s.length;
      i = _close(s, brace);
      continue;
    }
    return i;
  }
}

/// Whether another statement runs after the one ending at [i], looking out
/// through the blocks of the control flow it sits in.
bool _followed(String s, int i) {
  while (true) {
    final j = _skipSpace(s, i);
    if (j >= s.length) return false;
    if (s.startsWith(RegExp(r'return\s*;'), j)) return false;
    if (s[j] != '}') return true;
    final block = _blockOf(s, _open(s, j));
    if (block == null) return false;
    i = _clausesEnd(s, block, j + 1);
  }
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

  String tracked(Set<String> wrappers) => wrappers.isEmpty
      ? call
      : '(?:$call|(?<![\\w.])(?:${wrappers.join('|')})\\()';

  // Each method once: its name, and its body or the expression after `=>`
  // (an arrow body returns what it starts with).
  final methods = <(String, String)>[];
  for (final m in RegExp(r'(?<![\w.])([a-z_]\w*)\s*\(').allMatches(s)) {
    final name = m[1]!;
    if (const {'if', 'for', 'while', 'switch', 'catch', 'refresh', 'load'}
        .contains(name)) {
      continue;
    }
    // The parameter list closes before the body starts, so a call that takes
    // a closure is not read as a declaration.
    final head = RegExp(r'\s*(?:async\s*)?(=>|\{)')
        .matchAsPrefix(s, _close(s, m.end - 1));
    if (head == null) continue;
    methods.add(head[1] == '=>'
        ? (name, 'return ${s.substring(head.end, _statementEnd(s, head.end))}')
        : (name, _ownCode(s.substring(head.end, _close(s, head.end - 1) - 1))));
  }
  // A method that awaits a wrapper is one too, so callers of callers count.
  final wrappers = <String>{};
  for (var grew = true; grew;) {
    grew = false;
    final target = tracked(wrappers);
    for (final (name, body) in methods) {
      if (wrappers.contains(name)) continue;
      if (RegExp('\\b(?:return|await)\\s+$target').hasMatch(body)) {
        grew = wrappers.add(name) || grew;
      }
    }
  }

  final target = tracked(wrappers);
  final lines = raw.split('\n');
  final out = <String>[];
  for (final m in RegExp('\\bawait\\s+$target').allMatches(s)) {
    final before = s.substring(0, m.start).trimRight();
    if (before.endsWith('=') || before.endsWith('return') ||
        before.endsWith('=>') || before.endsWith('(') ||
        before.endsWith(',')) {
      continue;
    }
    final end = _skipSpace(s, _close(s, s.indexOf('(', m.end - 1)));
    if (end >= s.length || s[end] != ';') continue;
    if (!_followed(s, end + 1)) continue;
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
    test('looks past the blocks a bare refresh sits in', () {
      expect(findings('x', '''$header
  Future<void> a() async {
    if (ready) {
      await _m.refresh(about, cause, read, (_) => about);
    } else {
      _other();
    }
    _reset();
  }
  Future<void> b() async {
    try {
      await _m.refresh(about, cause, read, (_) => about);
    } catch (e) {
      _log(e);
    } finally {
      _busy = false;
    }
    _reset();
  }
  Future<void> c() async {
    for (final x in xs) {
      if (x) await _m.refresh(about, cause, read, (_) => about);
    }
    _reset();
  }
  Future<void> d() async {
    do {
      await _m.refresh(about, cause, read, (_) => about);
    } while (again);
    _reset();
  }
}'''), hasLength(4));
    });
    test('stops at the end of the method or closure around the blocks', () {
      expect(findings('x', '''$header
  Future<void> a() async {
    if (ready) {
      await _m.refresh(about, cause, read, (_) => about);
    } else {
      _other();
    }
  }
  Future<void> b() async {
    try {
      await _m.refresh(about, cause, read, (_) => about);
    } finally {
      _busy = false;
    }
    return;
  }
  void c() {
    onTap(() async {
      while (more) {
        await _m.refresh(about, cause, read, (_) => about);
      }
    });
    _reset();
  }
}'''), isEmpty);
    });
    test('follows wrappers that do not end on the call, to a fixed point', () {
      expect(findings('x', '''$header
  Future<void> _load() async {
    _busy = true;
    await _m.refresh(about, cause, read, (_) => about);
    _busy = false;
  }
  Future<void> _reload() async {
    await _load();
  }
  Future<void> _sync() => _reload();
  Future<void> edit() async {
    await _sync();
    setState(() {});
  }
}'''), hasLength(2));
    });
    test('does not take an unawaited read or a closure for a wrapper', () {
      expect(findings('x', '''$header
  void _kick() {
    _m.refresh(about, cause, read, (_) => about);
  }
  Widget _button() {
    return TextButton(onPressed: () async {
      await _m.refresh(about, cause, read, (_) => about);
    }, child: const Text('Retry'));
  }
  Widget _page() => scaffold(c, onRetry: () => _m.refresh(about, cause, read, (_) => about));
  Future<void> edit() async {
    await _kick();
    await _button();
    await scaffold(c);
    setState(() {});
  }
}'''), isEmpty);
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

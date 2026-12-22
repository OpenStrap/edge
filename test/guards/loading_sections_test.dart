import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _regions = {
  'Slow', 'Figure', 'ReservedRows',
  // These build a Slow with the caller's section.
  'SignalCard', 'InlineMetrics', 'ChartFrame',
};

const _legacy = {
  'PendingContent',
  'AcceptedText',
  'AsyncSection',
  'FutureBuilder',
  'StreamBuilder',
  'CircularProgressIndicator',
  'LinearProgressIndicator',
  'CupertinoActivityIndicator',
  'RefreshProgressIndicator',
  'RefreshIndicator',
  'CupertinoSliverRefreshControl',
  'SkeletonBar',
  'SkeletonBlock',
  'Skeletonize',
};

// Unresolved Dart parses Foo() and const Foo() differently.
String? _widget(ArgumentList args) => switch (args.parent) {
  InstanceCreationExpression n => n.constructorName.type.name.lexeme,
  MethodInvocation n
      when const {'adaptive', 'new', 'noSpinner'}.contains(n.methodName.name) =>
    n.target?.toSource().split('.').last,
  MethodInvocation n => n.methodName.name,
  _ => null,
};

bool _keyed(ArgumentList args) =>
    args.arguments.whereType<NamedExpression>().any(
      (a) =>
          a.name.label.name == 'section' &&
          a.expression.unParenthesized is! NullLiteral,
    );

bool _covered(ArgumentList args) {
  for (var p = args.parent; p != null; p = p.parent) {
    if (p is! ArgumentList) continue;
    final name = _widget(p);
    if (name == 'ShownScope') return false;
    if (name == 'Fast' || name == 'Slow' && _keyed(p)) return true;
  }
  return false;
}

// Most files have no reading widgets. Only parse possible matches.
final _candidate = RegExp({..._regions, ..._legacy}.join('|'));

class _Readings extends RecursiveAstVisitor<void> {
  final sites = <String, List<String>>{};
  late String path;
  late int Function(int) line;

  void scan(String file, String source) {
    if (!_candidate.hasMatch(source)) return;
    path = file;
    final parsed = parseString(content: source, path: file);
    line = (offset) => parsed.lineInfo.getLocation(offset).lineNumber;
    parsed.unit.accept(this);
  }

  @override
  void visitArgumentList(ArgumentList node) {
    final name = _widget(node);
    if (_regions.contains(name) && !_keyed(node) && !_covered(node)) {
      _record('unkeyed', name!, node);
    } else if (_legacy.contains(name)) {
      _record('legacy', name!, node);
    }
    super.visitArgumentList(node);
  }

  // Line moves and comments are harmless. A replacement in the same method
  // must not inherit a removed call's allowance.
  void _record(String kind, String widget, ArgumentList args) {
    final owner = args.thisOrAncestorOfType<ClassDeclaration>();
    final method = args.thisOrAncestorOfType<MethodDeclaration>();
    final function = args.thisOrAncestorOfType<FunctionDeclaration>();
    final location = [
      ?owner?.namePart.typeName.lexeme,
      ?method?.name.lexeme,
      ?function?.name.lexeme,
    ].join('.');
    final digest = sha256
        .convert(utf8.encode(args.toSource()))
        .toString()
        .substring(0, 12);
    final id = '$kind $path $location $widget $digest';
    (sites[id] ??= []).add('$path:${line(args.offset)} $widget');
  }
}

void main() {
  // A keyed sibling must not silence a missing section. Comments, inherited
  // keys and values outside the load model must not add baseline entries.
  test('only the enclosing region can supply a missing section', () {
    final sample = _Readings()
      ..scan('sample.dart', '''
Widget build() => ShownScope(source: model, builder: (_) => Column(children: [
  Slow(section: #core, child: Slow(child: Figure('inherited'))),
  const Fast(child: Figure('clock')),
  const Figure('unmasked', section: null),
  // PendingContent()
  legacy.PendingContent(pending: true, child: Text('old')),
]));
''');
    expect(sample.sites.values.expand((sites) => sites), [
      'sample.dart:4 Figure',
      'sample.dart:6 PendingContent',
    ]);
  });

  final scan = _Readings();
  setUpAll(() {
    for (final file in Directory(
      'lib/ui2',
    ).listSync(recursive: true).whereType<File>()) {
      if (file.path.endsWith('.dart')) {
        scan.scan(file.path, file.readAsStringSync());
      }
    }
  });

  // A helper's caller can provide the enclosing Slow. Pin those indirect
  // sites too, so moving a new unkeyed region out of a builder cannot hide it.
  for (final (kind, rule) in [
    (
      'unkeyed',
      'reading regions need a section, an enclosing keyed Slow or Fast',
    ),
    ('legacy', 'use the section display instead of adding loading widgets'),
  ]) {
    test(rule, () {
      final remaining = File(
        'test/guards/loading_baseline.txt',
      ).readAsLinesSync().where((row) => row.startsWith('$kind ')).toList();
      final added = <String>[];
      for (final entry in scan.sites.entries) {
        if (!entry.key.startsWith('$kind ')) continue;
        for (final site in entry.value) {
          if (!remaining.remove(entry.key)) added.add(site);
        }
      }
      expect(added, isEmpty, reason: rule);
      expect(
        remaining,
        isEmpty,
        reason: 'Delete unused loading_baseline.txt rows',
      );
    });
  }
}

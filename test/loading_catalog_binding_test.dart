import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

String _digest(String text) => sha256.convert(utf8.encode(text)).toString();

// A field follows its renderer and input expression across line moves. Repeated
// rows and different screen states can all use the same production field.
class _Fields extends RecursiveAstVisitor<void> {
  final fields = <String>{};

  void _record(AstNode node, String widget, ArgumentList arguments) {
    if (!const {
      'Text',
      'Icon',
      'Figure',
      'TextField',
      'CustomPaint',
      'DropdownButton',
      'asset',
    }.contains(widget)) {
      return;
    }
    final owner = node
        .thisOrAncestorOfType<ClassDeclaration>()
        ?.namePart
        .typeName
        .lexeme;
    final function = node
        .thisOrAncestorOfType<FunctionDeclaration>()
        ?.name
        .lexeme;
    final input = arguments.arguments.firstOrNull?.toSource() ?? '';
    fields.add("${owner ?? '.$function'}|$widget|${_digest(input)}");
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    _record(node, node.methodName.name, node.argumentList);
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    _record(node, node.constructorName.type.name.lexeme, node.argumentList);
    super.visitInstanceCreationExpression(node);
  }
}

void main() {
  // why: every signed id must still resolve to a production renderer. Only
  // digests travel with the source tree so CI needs no personal captures.
  test('every signed fast element has a production field binding', () {
    final bindings =
        jsonDecode(
              File('lib/ui2/skeleton/lane_bindings.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final ids = <String>[];
    for (final entry in bindings.entries) {
      final source = File('lib/${entry.key}').readAsStringSync();
      final fields = _Fields();
      parseString(content: source).unit.accept(fields);
      final required = entry.value as Map<String, dynamic>;
      expect(
        required.keys.toSet().difference(fields.fields),
        isEmpty,
        reason: 'Missing renderer in ${entry.key}',
      );
      for (final group in required.values) {
        ids.addAll((group as List).cast<String>());
      }
    }
    ids.sort();
    expect(ids.toSet(), hasLength(2243));
    expect(
      _digest(ids.join('\n')),
      'e9d6eebc6bd9f1dedcb5a85d30130804dd8ce4e272e743d7e016077a4eb0ee8f',
    );

    final path = Platform.environment['SIGNED_LANE_INVENTORY'];
    if (path != null) {
      final signed =
          jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
      final expected = [
        for (final screen in signed['screens'] as List)
          for (final item in screen['items'] as List)
            if (item['lane'] == 'fast')
              _digest("${screen['id']}|${item['id']}"),
      ]..sort();
      expect(ids, expected);
    }
  });
}

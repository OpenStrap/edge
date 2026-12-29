import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/guides/guide_accordion.dart';
import 'package:openstrap_edge/ui2/guides/tree_geometry.dart';

Iterable<Element> _recursive(Element e) sync* {
  yield e;
  final children = <Element>[];
  e.debugVisitOnstageChildren(children.add);
  for (final child in children) {
    yield* _recursive(child);
  }
}

void main() {
  testWidgets('the guide walks stay pre-order and headers announce themselves', (t) async {
    const screen = MaterialApp(home: Scaffold(body: Column(children: [
      GuideNavigationHeader(child: Text('a')),
      Offstage(child: Text('hidden')),
      Row(children: [Text('b'), Text('c')]),
    ])));
    await t.pumpWidget(screen);
    final root = t.element(find.byType(MaterialApp));
    expect(onstageElements(root).toList(), _recursive(root).toList());
    expect(builtElements(root).toList(), _recursive(root).toList());
    expect(RenderGuideNavigationHeader.attachedBoxes.single.size, t.getSize(find.text('a')));
    await t.pumpWidget(const SizedBox());
    expect(RenderGuideNavigationHeader.attachedBoxes, isEmpty);
  });
}

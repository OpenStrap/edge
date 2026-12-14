import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';

Widget host(Widget child) => MaterialApp(home: Scaffold(body: child));
Widget lanes(bool pending, Widget structure) => Column(
  children: [
    structure,
    PendingContent(
      pending: pending,
      child: TextButton(onPressed: () {}, child: const Text('87 bpm')),
    ),
  ],
);

void main() {
  // Retained controls keep their caller's exclusion in either load state.
  for (final pending in [false, true]) {
    testWidgets('retained control respects caller exclusion pending=$pending', (
      t,
    ) async {
      final node = FocusNode();
      addTearDown(node.dispose);
      Widget page(bool exclude) => host(
        ExcludeFocus(
          excluding: exclude,
          child: lanes(
            pending,
            TextButton(
              focusNode: node,
              onPressed: () {},
              child: const Text('Date'),
            ),
          ),
        ),
      );
      await t.pumpWidget(page(false));
      node.requestFocus();
      await t.pump();
      expect(node.hasPrimaryFocus, isTrue);
      await t.pumpWidget(page(true));
      expect(node.canRequestFocus, isFalse);
      await t.pumpWidget(page(false));
      expect(node.canRequestFocus, isTrue);
    });
    testWidgets('retained control keeps caller scope pending=$pending', (
      t,
    ) async {
      final node = FocusNode();
      final scope = FocusScopeNode();
      addTearDown(node.dispose);
      addTearDown(scope.dispose);
      Widget page(bool pending) => host(
        FocusScope(
          node: scope,
          child: lanes(
            pending,
            TextButton(
              focusNode: node,
              onPressed: () {},
              child: const Text('Date'),
            ),
          ),
        ),
      );
      await t.pumpWidget(page(pending));
      node.requestFocus();
      await t.pump();
      expect(node.hasPrimaryFocus, isTrue);
      expect(node.enclosingScope, same(scope));
      await t.pumpWidget(page(!pending));
      expect(node.enclosingScope, same(scope));
    });
  }
  // Real keyboard traversal reaches structure and skips a complete masked action.
  testWidgets(
    'retained control remains keyboard reachable while value action is blocked',
    (t) async {
      var dates = 0, readings = 0;
      final date = FocusNode();
      final reading = FocusNode();
      addTearDown(date.dispose);
      addTearDown(reading.dispose);
      await t.pumpWidget(
        host(
          Column(
            children: [
              PendingContent(
                pending: true,
                child: TextButton(
                  focusNode: reading,
                  onPressed: () => readings++,
                  child: const Text('87 bpm'),
                ),
              ),
              TextButton(
                focusNode: date,
                onPressed: () => dates++,
                child: const Text('Date'),
              ),
            ],
          ),
        ),
      );
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.pump();
      expect(date.hasPrimaryFocus, isTrue);
      expect(reading.canRequestFocus, isFalse);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      expect(dates, 1);
      expect(readings, 0);
    },
  );
}

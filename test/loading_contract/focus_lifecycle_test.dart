import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';

Widget host(Widget child) => MaterialApp(home: Scaffold(body: child));
void main() {
  testWidgets('removed disposed pending node can settle safely', (t) async {
    final node = FocusNode();
    Widget page(bool pending, bool show) => host(
      PendingContent(
        pending: pending,
        child: show
            ? Focus(focusNode: node, child: const Text('value'))
            : const Text('empty'),
      ),
    );
    await t.pumpWidget(page(true, true));
    expect(node.canRequestFocus, false);
    await t.pumpWidget(page(true, false));
    node.dispose();
    await t.pumpWidget(page(false, false));
    expect(t.takeException(), isNull);
  });
  testWidgets('latest owner focus choice survives pending settlement', (
    t,
  ) async {
    final node = FocusNode();
    addTearDown(node.dispose);
    final enabled = Focus(
      focusNode: node,
      canRequestFocus: true,
      child: const Text('value'),
    );
    final disabled = Focus(
      focusNode: node,
      canRequestFocus: false,
      child: const Text('value'),
    );
    Widget page(bool pending, bool allowed) => host(
      PendingContent(pending: pending, child: allowed ? enabled : disabled),
    );
    await t.pumpWidget(page(false, true));
    expect(node.canRequestFocus, true);
    await t.pumpWidget(page(true, true));
    expect(node.canRequestFocus, false);
    await t.pumpWidget(page(true, false));
    expect(node.canRequestFocus, false);
    await t.pumpWidget(page(false, false));
    expect(node.canRequestFocus, false);
  });
  testWidgets(
    'control moved to retained structure regains focus while pending',
    (t) async {
      final node = FocusNode();
      addTearDown(node.dispose);
      final control = Focus(focusNode: node, child: const Text('date'));
      Widget page(bool pending, bool retained) => host(
        retained ? control : PendingContent(pending: pending, child: control),
      );
      await t.pumpWidget(page(false, false));
      expect(node.canRequestFocus, true);
      await t.pumpWidget(page(true, false));
      expect(node.canRequestFocus, false);
      await t.pumpWidget(page(true, true));
      expect(node.canRequestFocus, true);
    },
  );
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';

void main() {
  Future<ValueNotifier<int?>> open(WidgetTester t,
      {bool canTurnOff = true}) async {
    final res = ValueNotifier<int?>(null);
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () async => res.value = await showDialog<int>(
              context: c,
              builder: (_) =>
                  HrAlertDialog(current: null, canTurnOff: canTurnOff)),
          child: const Text('go'),
        ),
      ),
    ));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    return res;
  }

  testWidgets('range check, ok, turn off', (t) async {
    final res = await open(t);
    await t.enterText(find.byType(TextField), '30');
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    expect(find.text('Enter a value from 60 to 220 bpm'), findsOneWidget);
    expect(res.value, isNull);
    await t.enterText(find.byType(TextField), '150');
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    expect(res.value, 150);

    final off = await open(t);
    await t.tap(find.text('Turn off'));
    await t.pumpAndSettle();
    expect(off.value, -1);
  });
}

// The daytime HRV block's note is a machine token. It used to be printed as the
// body of the "still moments" card.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/circadian_detail.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

void main() {
  testWidgets('no raw note token on screen', (t) async {
    t.view.physicalSize = const Size(390 * 3, 3000 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: const Scaffold(
        body: CircadianDetail(
            advanced: true,
            data: CircadianData(hourlyNote: 'unknown_device_family:id=none')),
      ),
    ));
    await t.pumpAndSettle();
    expect(find.text('No still moments to read yet'), findsOneWidget);
    expect(find.textContaining('unknown_device'), findsNothing);
  });
}

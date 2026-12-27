import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';

void main() {
  testWidgets('the call row toggles and carries the battery warning',
      (t) async {
    bool? sent;
    await t.pumpWidget(MaterialApp(
        home: NotificationSettingsView(
            callBuzz: false, onCallBuzzChanged: (v) => sent = v)));
    expect(find.text('Batteries will drain faster'), findsOneWidget);
    await t.tap(find.text('Buzz on incoming calls'));
    expect(sent, isTrue);
  });

  testWidgets('no call row or warning where it cannot work', (t) async {
    await t.pumpWidget(const MaterialApp(home: NotificationSettingsView()));
    expect(find.text('Buzz on incoming calls'), findsNothing);
    expect(find.text('Batteries will drain faster'), findsNothing);
  });
}

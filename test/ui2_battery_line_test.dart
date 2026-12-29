// A low strap is a different glyph and says it is the battery, not only red.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart' show batteryLine;
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('low battery changes the icon and is named', (t) async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    app.device
      ..batteryPct = 10
      ..charging = false;
    await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: app,
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(body: Builder(builder: (c) => batteryLine(c)!)),
      ),
    ));
    expect(find.byIcon(LucideIcons.batteryLow), findsOneWidget);
    expect(find.bySemanticsLabel('Battery 10%'), findsOneWidget);
  });
}

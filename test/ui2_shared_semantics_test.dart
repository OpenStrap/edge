// Shared components: each thing is spoken once, and only what it shows.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _host(WidgetTester t, Widget child) => t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(body: Column(children: [child])),
    ));

void main() {
  testWidgets('an action card says its title once', (t) async {
    final handle = t.ensureSemantics();
    await _host(
        t,
        ActionCard('Heart Screener', 'band-reported', 'Open',
            LucideIcons.activity, C.green,
            onTap: () {}));
    final label = t.getSemantics(find.byType(ActionCard)).label;
    expect('Heart Screener'.allMatches(label).length, 1, reason: label);
    handle.dispose();
  });

  testWidgets('a row with no series says nothing about a trend', (t) async {
    final handle = t.ensureSemantics();
    await _host(t,
        const MetricRow(LucideIcons.moon, C.purple, 'Sleep debt', '1h 10m'));
    expect(find.bySemanticsLabel(RegExp('no trend', caseSensitive: false)),
        findsNothing);
    handle.dispose();
  });

  testWidgets('a long button label is not cut at two lines', (t) async {
    const label = 'Ich habe die Firmware-Version geprüft. Weitere Installation '
        'erlauben.';
    await _host(t, const SizedBox(width: 160, child: BigButton(label)));
    expect(t.widget<Text>(find.text(label)).maxLines, isNull);
  });
}

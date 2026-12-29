// Results that appear without a tap on them must be announced: live regions.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';
import 'package:openstrap_edge/ui2/screens/calm_breathing.dart';

void main() {
  Future<void> expectLive(WidgetTester t, Widget w, String text) async {
    final handle = t.ensureSemantics();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: w)));
    final node = t.getSemantics(find.text(text));
    expect(node.flagsCollection.isLiveRegion, isTrue);
    handle.dispose();
  }

  testWidgets('the breathing phase is announced', (t) async {
    await expectLive(
        t, const BreathCircle(t: 0.5, label: 'Breathe in'), 'Breathe in');
  });

  testWidgets('an import headline is announced', (t) async {
    await expectLive(
        t,
        const ImportReport(ImportOutcome(source: 'x', days: 10)),
        '10 days imported');
  });

  testWidgets('an import that landed nothing is announced', (t) async {
    await expectLive(t, const ImportReport(ImportOutcome(source: 'x')),
        'Nothing was imported');
  });
}

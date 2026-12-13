import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'support/pair_ui_support.dart';

void main() {
  // why: beyond the launch budget: a helper-only feature could ship unreachable;
  // this is the approved actual Battery row, inherited from current-main goldens.
  // catches: keeping the Battery SetRow display-only while adding an unused callback.
  testWidgets('actual band detail Battery row opens usage destination', (tester) async {
    const band = HealthSource(name: 'WHOOP 5.0', kind: 'Band',
      tier: SourceTier.beatToBeat, icon: Icons.watch, isBand: true,
      family: 'gen5', deviceId: '', connected: true, batteryPct: 62);
    final key = GlobalKey<NavigatorState>();
    await pumpPair(tester, Builder(builder: (context) => DeviceDetailView(band,
      onBattery: () => Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Battery usage destination')))),
    )), wrap: (app) => KeyedSubtree(key: key, child: app), size: const Size(412, 1100));
    expect(find.text('Battery'), findsOneWidget);
    await tester.ensureVisible(find.text('Battery'));
    await tester.tap(find.text('Battery'));
    await tester.pumpAndSettle();
    expect(find.text('Battery usage destination'), findsOneWidget);
  });
}

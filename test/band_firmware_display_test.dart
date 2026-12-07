import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/ui2/pairing/whoop_firmware_warning.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show SetRow;
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';

// Neither fixture is named in the warning's static advisory.
const _firstFirmware = '50.42.0.0';
const _secondFirmware = '50.44.0.0';

class _BandApp extends AppState {
  _BandApp() : super.forTesting();

  void connect(
    String address, {
    String name = 'WHOOP MG',
    String generation = 'gen5',
  }) {
    paired = PairedDevice(address, address, generation: generation);
    device
      ..address = address
      ..generation = generation
      ..connection = 'connected'
      ..batteryPct = 78
      ..strapName = name
      ..firmware = null;
    notifyListeners();
  }

  void reportFirmware(String firmware) {
    device.firmware = firmware;
    notifyListeners();
  }

  void disconnect() {
    device
      ..connection = 'disconnected'
      ..firmware = null;
    notifyListeners();
  }

  // The detail route normally uses these hooks to request platform HR streaming.
  @override
  void retainLiveHrView() {}

  @override
  void releaseLiveHrView() {}
}

Future<void> _openSources(WidgetTester tester, _BandApp app) async {
  tester.view.physicalSize = const Size(411, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(app.dispose);
  await tester.pumpWidget(
    ChangeNotifierProvider<AppState>.value(
      value: app,
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const MyDevices(),
      ),
    ),
  );
}

void main() {
  const firstAddress = 'AA:BB:CC:DD:EE:01';
  const secondAddress = 'AA:BB:CC:DD:EE:02';

  // why: the warning must show the connected band's report as it arrives.
  // # catches: static advisory copy used as the current firmware, or the list
  // keeps the last report while the replacement band has not reported yet.
  testWidgets('My sources warning follows the live firmware report', (
    tester,
  ) async {
    final app = _BandApp()..connect(firstAddress);
    await _openSources(tester, app);

    Finder inWarning(String value) => find.descendant(
      of: find.byType(WhoopFirmwareWarning),
      matching: find.textContaining(value),
    );

    app.reportFirmware(_firstFirmware);
    await tester.pump();
    expect(inWarning(_firstFirmware), findsOneWidget);

    app.disconnect();
    await tester.pump();
    expect(find.byType(WhoopFirmwareWarning), findsNothing);

    app.connect(secondAddress);
    await tester.pump();
    expect(inWarning('Unavailable'), findsOneWidget);
    expect(inWarning(_firstFirmware), findsNothing);

    app.reportFirmware(_secondFirmware);
    await tester.pump();
    expect(inWarning(_secondFirmware), findsOneWidget);
    expect(inWarning(_firstFirmware), findsNothing);

    app.connect(firstAddress, generation: 'gen4', name: 'WHOOP 4');
    app.device
      ..address = secondAddress
      ..generation = 'gen5'
      ..strapName = 'Candidate band';
    app.reportFirmware(_secondFirmware);
    await tester.pump();
    expect(find.byType(WhoopFirmwareWarning), findsNothing);
    expect(find.text('Candidate band'), findsNothing);
  });

  // why: opening details before the report must not freeze the firmware row.
  // # catches: firmware stored in the route's initial HealthSource snapshot,
  // or shown under the predecessor’s name after replacement.
  testWidgets('open band details update the read-only firmware row', (
    tester,
  ) async {
    final app = _BandApp()..connect(firstAddress, name: 'First band');
    await _openSources(tester, app);
    await tester.tap(find.byType(SourceRow));
    await tester.pumpAndSettle();

    final firmware = find.widgetWithText(SetRow, 'Band firmware');
    Finder firmwareValue(String value) =>
        find.descendant(of: firmware, matching: find.text(value));

    Finder heading(String name) =>
        find.descendant(of: find.byType(Center), matching: find.text(name));

    expect(find.byType(DeviceDetail), findsOneWidget);
    expect(heading('First band'), findsOneWidget);
    expect(find.widgetWithText(SetRow, 'Battery'), findsOneWidget);
    expect(firmwareValue('Unavailable'), findsOneWidget);

    app.reportFirmware(_firstFirmware);
    await tester.pump();
    expect(firmwareValue(_firstFirmware), findsOneWidget);
    final row = tester.widget<SetRow>(firmware);
    expect(row.onTap, isNull);
    expect(row.chevron, isFalse);

    app.disconnect();
    await tester.pump();
    expect(find.text(_firstFirmware), findsNothing);

    // While replacement is being verified, its live report can precede the
    // commit of the new paired identity. Don't display the candidate yet.
    app.device
      ..address = secondAddress
      ..connection = 'connected'
      ..generation = 'gen4'
      ..strapName = 'Candidate band';
    app.reportFirmware(_secondFirmware);
    await tester.pump();
    expect(firmwareValue('Unavailable'), findsOneWidget);
    expect(find.text('Candidate band'), findsNothing);
    expect(find.text(_secondFirmware), findsNothing);

    app.connect(secondAddress, name: 'Replacement band');
    await tester.pump();
    expect(heading('Replacement band'), findsOneWidget);
    expect(find.text('First band'), findsNothing);
    expect(firmwareValue('Unavailable'), findsOneWidget);
    expect(find.text(_firstFirmware), findsNothing);

    app.reportFirmware(_secondFirmware);
    await tester.pump();
    expect(firmwareValue(_secondFirmware), findsOneWidget);
    expect(find.text(_firstFirmware), findsNothing);
  });
}

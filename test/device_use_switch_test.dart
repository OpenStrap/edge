// The beta row on a paired device's page, off a real database: the title per
// category, a wearable's Beta row with no switch, a workout sensor's and a
// scale's switch, and that the developer toggles flip the flag it shows.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _garmin = 'garmin-1', _oura = 'oura-1', _strap = 'strap-1';
const _scale = 'scale-1', _thermo = 'thermo-1', _coros = 'coros-1';
const _whoop = 'whoop-2';

/// Lets the database work a build or a tap starts finish: real time for the
/// I/O, a fake-time pump for what it hands back (and the sheet's motion),
/// until a toggle's re-derive is done.
Future<void> _settle(WidgetTester t, [Widget? w]) async {
  if (w != null) await t.pumpWidget(w);
  for (var i = 0; i < 200 && (i < 10 || WearableDisplay.instance.busy); i++) {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _page(WidgetTester t, String id, String adapter) => _settle(
    t,
    MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(
          body: SingleChildScrollView(
              child: DeviceUseSwitch(deviceId: id, adapterId: adapter))),
    ));

bool _on(WidgetTester t) => t.widget<Switch>(find.byType(Switch)).value;

Future<void> _flip(WidgetTester t) async {
  await t.tap(find.byType(Switch));
  await _settle(t);
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    Prefs.setBool(Prefs.devMode, false);
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'device_use_switch_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    for (final (id, adapter, label) in [
      (_garmin, 'garmin', 'Garmin watch'),
      (_oura, 'oura', 'Oura ring'),
      (_strap, 'ble_hrs', 'Chest strap'),
      (_scale, 'miscale2', 'Mi Smart Scale 2'),
      (_thermo, 'thermometer', 'Thermometer'),
      (_coros, 'coros', 'Coros watch'),
      (_whoop, 'gen4', 'WHOOP 4.0'),
    ]) {
      await LocalDb.upsertDevice(id: id, adapterId: adapter, label: label);
    }
    // Real-zone first read, so a page's own read is a quick one.
    await WearableDisplay.instance.loadDevices();
  });

  tearDownAll(() async => LocalDb.close());

  testWidgets('a wearable: beta row with no switch, note and what it unlocks',
      (t) async {
    await _page(t, _garmin, 'garmin');
    expect(find.text('Your device for scores'), findsOneWidget);
    expect(find.byType(Switch), findsNothing,
        reason: 'one main device: pairing it is the choice');
    expect(find.text('Beta'), findsOneWidget);
    expect(
        find.text("Experimental. Scores from this device haven't been "
            'checked on real hardware yet.'),
        findsOneWidget);
    expect(find.text('What this wearable unlocks'), findsOneWidget,
        reason: 'shown outside developer mode under the Beta row');
  });

  testWidgets('a workout sensor and a scale flip their flag directly',
      (t) async {
    await _page(t, _strap, 'ble_hrs');
    expect(find.text('Use during workouts'), findsOneWidget);
    expect(find.text('What this wearable unlocks'), findsNothing);
    await _flip(t);
    expect(find.text('Use it'), findsNothing);
    expect(_on(t), isTrue);
    expect(await t.runAsync(() => wearableEnabled('ble_hrs')), isTrue);
    await _flip(t);
    expect(await t.runAsync(() => wearableEnabled('ble_hrs')), isFalse);

    await _page(t, _scale, 'miscale2');
    expect(find.text('Use readings (weight) in your numbers'), findsOneWidget);
    expect(
        find.text('Your newest weighing becomes your profile weight, if it is '
            'within 10% of it. With no profile weight yet, any weighing is '
            'used.'),
        findsOneWidget);
    await _flip(t);
    expect(await t.runAsync(() => wearableEnabled('miscale2')), isTrue);
    await _flip(t);
    expect(await t.runAsync(() => wearableEnabled('miscale2')), isFalse);
  });

  testWidgets('no switch for a thermometer, a Coros watch or a WHOOP band',
      (t) async {
    for (final (id, adapter) in [
      (_thermo, 'thermometer'),
      (_coros, 'coros'),
      (_whoop, 'gen4'),
    ]) {
      await _page(t, id, adapter);
      expect(find.byType(Switch), findsNothing, reason: adapter);
      expect(find.text('Beta'), findsNothing, reason: adapter);
    }
  });

  testWidgets('a developer toggle moves the switch, and busy shows progress',
      (t) async {
    await _page(t, _strap, 'ble_hrs');
    expect(_on(t), isFalse);
    await t.runAsync(() => WearableDisplay.instance
        .toggleDevice(_strap, 'ble_hrs', false, false));
    await _settle(t);
    expect(_on(t), isTrue);
    await t.runAsync(() => WearableDisplay.instance
        .toggleDevice(_strap, 'ble_hrs', true, false));
    await _settle(t);
    expect(_on(t), isFalse);

    await _page(t, _garmin, 'garmin');
    WearableDisplay.instance.busy = true;
    addTearDown(() => WearableDisplay.instance.busy = false);
    await t.runAsync(WearableDisplay.instance.loadDevices);
    await t.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Updating your days…'), findsOneWidget);
  });
}

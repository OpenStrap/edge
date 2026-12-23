// The band's live step count on the calibration screen is a direct readout of
// the band's own 100 Hz IMU stream. Since #287 a plain gen5 foreground owns no
// live stream, so unless the calibration routine explicitly requests the IMU
// stream the feedback count sits at 0 forever (#1047: "step count calibration
// not working" — live HR worked, steps stuck at 0, gen5 firmware 50.41).
//
// These tests pin the fix at the owner seam (what the screen asks the engine
// for), not the wire: starting a routine must make the app an owner of the IMU
// stream (`movementSampling`), and EVERY routine-ending path must release it —
// a sticky owner left armed is the §4.3 latch bug the repo keeps reintroducing.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/profile/step_calibration.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const name = 'step_calibration_imu_stream_test.db';

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = name;
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), name),
    );
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    BleEngine.resetBandClaimForTest();
  });
  tearDown(BleEngine.resetBandClaimForTest);

  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), name),
    );
  });

  // initState kicks off `_loadProfiles`, four real sqflite reads on a
  // background isolate. pumpAndSettle only drives the fake-async frame clock
  // and would let those reads land after the test (against a closed DB), so
  // flush the real async with runAsync — the pattern the MetricDetail test
  // uses — before each test finishes.
  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 16));
    }
  }

  Future<AppState> pump(WidgetTester t) async {
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: ChangeNotifierProvider<AppState>.value(
        value: app,
        child: const StepCalibrationScreen(),
      ),
    ));
    await settle(t);
    return app;
  }

  // Start a gait routine ("Slow walk"): its reference is the wearer, not the
  // phone, so it touches no platform channel and starts cleanly in a test.
  Future<void> startSlowWalk(WidgetTester t) async {
    await t.tap(find.text('Slow walk'));
    // _start awaits beginCalibrationRoutine (no real async for gait) then arms
    // the window and installs a 1 Hz ticker. Flush microtasks; do NOT
    // pumpAndSettle — the periodic ticker never settles.
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    await settle(t);
  }

  testWidgets('starting a routine makes the app own the live IMU stream',
      (t) async {
    final app = await pump(t);
    expect(app.debugLiveOwners.movementSampling, isFalse,
        reason: 'nothing owns the IMU stream before a routine starts');

    await startSlowWalk(t);
    expect(app.debugLiveOwners.movementSampling, isTrue,
        reason: 'the running routine must request the IMU stream, or its '
            'live band-step feedback never leaves 0 (#1047)');
  });

  testWidgets('cancelling a routine releases the IMU stream', (t) async {
    final app = await pump(t);
    await startSlowWalk(t);
    expect(app.debugLiveOwners.movementSampling, isTrue);

    // The routine's 1 Hz ticker never settles: pump the sheet by hand.
    await t.tap(find.text('Cancel'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.text('Stop'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(app.debugLiveOwners.movementSampling, isFalse,
        reason: 'the IMU owner must not stick past a cancelled routine (§4.3)');
  });

  testWidgets('disposing the screen mid-routine releases the IMU stream',
      (t) async {
    final app = await pump(t);
    await startSlowWalk(t);
    expect(app.debugLiveOwners.movementSampling, isTrue);

    // Replace the screen with an empty route → the state is disposed.
    await t.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await t.pump();
    expect(app.debugLiveOwners.movementSampling, isFalse,
        reason: 'dispose is the backstop that frees the stream when the screen '
            'is torn down mid-routine (§4.3)');
  });
}

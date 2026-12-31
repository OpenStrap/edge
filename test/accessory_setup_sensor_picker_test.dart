// The Dart half of the sensor picker (#371/#372): what goes over the
// `openstrap/accessory_setup` channel for a `kAskPickerSensors` entry.
//
// The native side tells a SENSOR picker from the band picker by the argument's
// shape alone — a `{"services": [...]}` map versus a Bool / null — and matches
// the services against Info.plist's uppercased `OSAskSensorServices`. So both
// the shape and the case are the contract, and the band call must keep
// sending exactly what it sent before.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/accessory_setup.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/ble/hrs_link.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('openstrap/accessory_setup');
  final calls = <MethodCall>[];
  Object? reply = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';

  setUp(() {
    calls.clear();
    reply = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (reply case final PlatformException e) throw e;
      return reply;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('the ring asks for a picker filtered to its own uppercased service',
      () async {
    final id = await AccessorySetup.showSensorPicker([kOura.service]);
    expect(id, 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE');
    expect(calls.single.method, 'showPicker');
    expect(calls.single.arguments, {
      'services': [kOura.service.toUpperCase()],
    });
  });

  test('the band picker still sends no argument', () async {
    await AccessorySetup.showPicker();
    expect(calls.single.arguments, isNull);
  });

  test('an empty reply is a cancellation, not an id', () async {
    reply = null;
    await expectLater(
      AccessorySetup.showSensorPicker([kOura.service]),
      throwsA(isA<Exception>()),
    );
  });

  test('a forgotten strap does not block a new one, and can come back',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'ask_forgotten_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    addTearDown(LocalDb.close);
    const old = 'AAAAAAAA-0000-0000-0000-000000000001';
    const other = 'AAAAAAAA-0000-0000-0000-000000000002';
    Future<void> pair(String remote) => LocalDb.upsertDevice(
        id: 'hrs-${remote.substring(35)}',
        adapterId: kBleHrs.id,
        remoteId: remote);
    Object? skipped() => (calls.last.arguments as Map)['skip'];

    await pair(old);
    reply = old;
    await AccessorySetup.pickSensor(kBleHrs);
    expect(skipped(), isNull, reason: 'nothing forgotten: as before');

    await HrsLink.forgetDevice('hrs-1');
    expect(calls.where((c) => c.method == 'removeSensor'), isEmpty);
    reply = other;
    expect(await AccessorySetup.pickSensor(kBleHrs), other);
    expect(skipped(), [old]);
    await pair(other);

    // A sheet that never opened changes nothing: the next try asks again.
    reply = PlatformException(code: 'ask_picker', message: 'not ready yet');
    await expectLater(AccessorySetup.pickSensor(kBleHrs), throwsException);
    reply = other;
    var asked = calls.length;
    await AccessorySetup.pickSensor(kBleHrs);
    expect(calls, hasLength(asked + 1));
    expect(skipped(), unorderedEquals([old, other]));

    // The sheet may not list an approved one, so each sheet closed with no
    // pick makes the next try return one of them, the paired one first.
    Future<String> afterClosedSheet() async {
      reply = PlatformException(code: 'ask_cancelled');
      asked = calls.length;
      await expectLater(AccessorySetup.pickSensor(kBleHrs), throwsException);
      expect(calls, hasLength(asked + 1), reason: 'a sheet');
      final id = await AccessorySetup.pickSensor(kBleHrs);
      expect(calls, hasLength(asked + 1), reason: 'no sheet this time');
      return id;
    }

    expect(await afterClosedSheet(), other);
    expect(await afterClosedSheet(), old);
    expect(await afterClosedSheet(), other);

    // With both paired again, both are still reachable.
    await pair(old);
    expect({await afterClosedSheet(), await afterClosedSheet()}, {old, other});
  });

  test('an approved strap with no record of it stops blocking a new one',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'ask_unrecorded_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    addTearDown(LocalDb.close);
    const old = 'AAAAAAAA-0000-0000-0000-000000000003';
    const other = 'AAAAAAAA-0000-0000-0000-000000000004';
    // As native does: an approved id comes back unless it is skipped.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      final skip = (call.arguments as Map)['skip'] as List? ?? const [];
      return skip.contains(old) ? other : old;
    });

    // No row is ever saved: every connect to the old strap fails.
    expect(await AccessorySetup.pickSensor(kBleHrs), old);
    expect(await AccessorySetup.pickSensor(kBleHrs), old,
        reason: 'a strap that failed its first connect gets a retry');
    expect(await AccessorySetup.pickSensor(kBleHrs), other);
  });

  test('forgetting a sensor drops its approval by uppercased id', () async {
    await AccessorySetup.removeSensor('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');
    expect(calls.single.method, 'removeSensor');
    expect(calls.single.arguments, 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE');
  });
}

// The Colmi HOST: scripted ring in, database rows out. `flutter_blue_plus` has
// no simulator path, so the ring below is a script driven through the REAL
// adapter, the real [BandHost] and real sqlite. This file pins where each
// decoded thing LANDS; `test/adapters/colmi_test.dart` pins what is decoded.

import 'package:flutter_blue_plus/flutter_blue_plus.dart' show Guid;
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/ble/adapters/gatt_link.dart';
import 'package:openstrap_edge/ble/ble_state.dart'
    show acquireSecondaryLinkSlot, releaseSecondaryLinkSlot;
import 'package:openstrap_edge/ble/colmi_link.dart';
import 'package:openstrap_edge/ble/coros_link.dart';
import 'package:openstrap_edge/ble/hrs_link.dart';
import 'package:openstrap_edge/ble/miband_link.dart';
import 'package:openstrap_edge/ble/ultrahuman_link.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart'
    show kActiveWearableCursor, wearableEnabledCursor;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart' show syncWearables;
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const String _deviceId = 'colmi-0a1b2c3d';
final DateTime _now = DateTime(2026, 10, 4, 12, 0);
int _nowSec() => _now.millisecondsSinceEpoch ~/ 1000;
DateTime _at(int daysAgo, int minute) =>
    DateTime(_now.year, _now.month, _now.day - daysAgo, 0, minute);

/// Battery, yesterday's HR, one night of sleep; everything else "no data".
List<List<int>> _ring(int _, List<int> w) {
  final cmd = w[0];
  switch (cmd) {
    case kColmiCmdBattery:
      return [colmiFrame(cmd, [64])];
    case kColmiCmdHrHistory:
      final ts = w[1] | (w[2] << 8) | (w[3] << 16) | (w[4] << 24);
      final y = _at(1, 0);
      if (ts != y.millisecondsSinceEpoch ~/ 1000 + y.timeZoneOffset.inSeconds) {
        return [colmiFrame(cmd, [0xff])];
      }
      return [
        colmiFrame(cmd, [0, 2]),
        colmiFrame(cmd, [1, 0, 0, 0, 0, 61, 63]),
      ];
    case kColmiCmdActivityHistory:
      return [colmiFrame(cmd, [0xff])];
    case kColmiCmdStressHistory:
      if (w[1] != 0) return [colmiFrame(cmd, [0xff])];
      // today: two real scores and one erased 0xff slot
      return [
        colmiFrame(cmd, [0, 2, 30]),
        colmiFrame(cmd, [1, 0, 30, 30, 0xff]),
      ];
    case kColmiCmdHrvHistory:
      if (w[1] != 0) return [colmiFrame(cmd, [0xff])];
      // today, inside the night: one real value and one erased 0xff slot
      return [
        colmiFrame(cmd, [0, 2, 30]),
        colmiFrame(cmd, [1, 0, 45, 0xff]),
      ];
    case kColmiCmdBigData:
      if (w[1] != kColmiBigSleep) return const [];
      return [
        colmiBigDataRequest(kColmiBigSleep, [
          1, 0, 8, 0x64, 0x05, 0x68, 0x01, //
          kColmiStageLight, 240, kColmiStageDeep, 180,
        ]),
      ];
  }
  return const [];
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'colmi_link_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDown(() async => LocalDb.close());

  Future<void> sync() =>
      ColmiLink.instance.ingestForTest(_deviceId, _ring, nowSeconds: _nowSec);

  test('HR lands in decoded_onehz under source colmi, outside derivation',
      () async {
    await sync();
    final db = await LocalDb.instance;
    final rows = await db.query('decoded_onehz', orderBy: 'rec_ts');
    expect(rows.map((r) => (r['rec_ts'], r['hr'])), [
      (_at(1, 0).millisecondsSinceEpoch ~/ 1000, 61),
      (_at(1, 5).millisecondsSinceEpoch ~/ 1000, 63),
    ]);
    for (final r in rows) {
      expect(r['device_id'], _deviceId);
      expect(r['source'], kColmi.id);
    }
    // Not admitted to derivation until the decode has met a real ring.
    expect(kDerivableSources, isNot(contains(kColmi.id)));
  });

  test('the ring\'s sleep stages land in vendor_sleep_epoch', () async {
    await sync();
    final db = await LocalDb.instance;
    final epochs = await db.query('vendor_sleep_epoch', orderBy: 'start_ts');
    expect(epochs.map((e) => e['stage']), ['light', 'deep']);
    expect(epochs.first['device_id'], _deviceId);
    expect(epochs.first['source'], 'colmi');
    expect(epochs.last['end_ts'], _at(0, 360).millisecondsSinceEpoch ~/ 1000);
  });

  test('stage minutes land in observation, attributed, display-only',
      () async {
    await sync();
    final db = await LocalDb.instance;
    final obs = await db.query('observation',
        where: "vendor_key NOT IN ('stress_avg', 'hrv_avg')", orderBy: 'vendor_key');
    expect(obs.map((o) => (o['vendor_key'], o['value'])),
        [
          ('sleep_deep_min', 180.0),
          ('sleep_light_min', 240.0),
          // A stage the night has none of is written as 0, so a re-report
          // overwrites an earlier report's minutes for it.
          ('sleep_rem_min', 0.0),
          ('sleep_wake_min', 0.0),
        ]);
    for (final o in obs) {
      expect(o['source_kind'], 'vendor');
      expect(o['attribution'], 'Colmi');
      expect(o['device_id'], _deviceId);
    }
  });

  test('every reply is banked verbatim, never re-drivable', () async {
    await sync();
    final db = await LocalDb.instance;
    final archive = await db.query(LocalDb.rawArchiveView);
    final reasons = archive.map((a) => a['reason']).toSet();
    expect(reasons,
        containsAll(['colmi_cmd_0x03', 'colmi_cmd_0x15', 'colmi_big_0x27']));
    for (final a in archive) {
      expect(a['counter'], isNull);
      expect(LocalDb.redrivableArchiveReasons, isNot(contains(a['reason'])));
    }
  });

  test('an out-of-range stress byte is not averaged into stress_avg',
      () async {
    await sync();
    final db = await LocalDb.instance;
    final rows =
        await db.query('observation', where: "vendor_key = 'stress_avg'");
    expect(rows.map((o) => o['value']), [30.0]);
  });

  test('an erased 0xff hrv slot is not averaged into hrv_avg', () async {
    await sync();
    final db = await LocalDb.instance;
    final rows =
        await db.query('observation', where: "vendor_key = 'hrv_avg'");
    expect(rows.map((o) => o['value']), [45.0]);
  });

  test('battery note is held on the link', () async {
    await sync();
    expect(ColmiLink.instance.batteryPct, 64);
  });

  test('a ring that answers nothing is a failed sync, not a quiet success',
      () async {
    await ColmiLink.instance.ingestForTest(_deviceId, (_, _) => const [],
        nowSeconds: _nowSec);
    expect(ColmiLink.instance.lastSyncUnanswered, isTrue);
  });

  test('a ring that answers only its battery request is listening', () async {
    await sync();
    expect(ColmiLink.instance.lastSyncUnanswered, isFalse);
  });

  test('nothing paired means nothing to sync', () async {
    expect(await ColmiLink.pairedRingRow(), isNull);
    expect(await ColmiLink.instance.sync(), isFalse);
  });

  test("Home's sync fails only when the active wearable was not reached",
      () async {
    await syncWearables(); // nothing paired, nothing to fail

    await LocalDb.upsertDevice(
      id: _deviceId,
      adapterId: kColmi.id,
      remoteId: 'AA:BB:CC:DD:EE:FF',
      label: 'Ring',
    );
    await syncWearables(); // paired, but nothing is read from it

    await LocalDb.setCursor(kActiveWearableCursor, _deviceId);
    await LocalDb.setCursor(wearableEnabledCursor(kColmi.id), '1');
    await expectLater(syncWearables(), throwsStateError);
  });

  test('a second sync shares the running one\'s answer', () async {
    for (final sync in [
      ColmiLink.instance.sync,
      UltrahumanLink.instance.sync,
      MiBand234Link.instance.sync,
      CorosLink.instance.sync,
    ]) {
      final first = sync();
      expect(sync(), same(first));
      await first;
      final later = sync();
      expect(later, isNot(same(first)));
      await later;
    }
  });

  group('forgetRing', () {
    test('drops the device row', () async {
      await LocalDb.upsertDevice(
        id: _deviceId,
        adapterId: kColmi.id,
        remoteId: 'AA:BB:CC:DD:EE:FF',
        label: 'Ring',
      );
      expect(await ColmiLink.pairedRingRow(), isNotNull);
      expect(await ColmiLink.forgetRing(_deviceId), isTrue);
      expect(await ColmiLink.pairedRingRow(), isNull);
    });

    test('refuses the primary device id outright', () async {
      expect(await ColmiLink.forgetRing(LocalDb.kPrimaryDeviceId), isFalse);
    });

    test('a device id nothing paired is a harmless no-op', () async {
      expect(await ColmiLink.forgetRing('colmi-never-paired'), isTrue);
      expect(await ColmiLink.pairedRingRow(), isNull);
    });

    /// Start a real sync with both secondary slots taken, and wait until it
    /// has read the row and is parked on the slot.
    Future<Future<bool>> parkedSync() async {
      await LocalDb.upsertDevice(
        id: _deviceId,
        adapterId: kColmi.id,
        remoteId: 'AA:BB:CC:DD:EE:FF',
        label: 'Ring',
      );
      expect(await acquireSecondaryLinkSlot(), isTrue);
      expect(await acquireSecondaryLinkSlot(), isTrue);
      final pending = ColmiLink.instance.sync();
      for (var i = 0;
          i < 500 && ColmiLink.instance.deviceIdForTest != _deviceId;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      expect(ColmiLink.instance.deviceIdForTest, _deviceId);
      return pending;
    }

    Future<void> expectNoSlotLeak() async {
      const wait = Duration(seconds: 2);
      expect(await acquireSecondaryLinkSlot(timeout: wait), isTrue);
      expect(await acquireSecondaryLinkSlot(timeout: wait), isTrue,
          reason: 'a slot was never released');
      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();
    }

    test('forgetting a ring whose sync waits for a slot cancels that sync',
        () async {
      final pending = await parkedSync();
      final before = ColmiLink.instance.connectAttemptsForTest;

      expect(await ColmiLink.forgetRing(_deviceId), isTrue);
      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();

      expect(await pending, isFalse);
      // The parked sync captured the ring's ids before the forget; it must
      // not take the freed slot to the radio for a device that is gone.
      expect(ColmiLink.instance.connectAttemptsForTest, before);
      await expectNoSlotLeak();
    });

    test('a sync waiting for a slot still runs when nothing was forgotten',
        () async {
      final pending = await parkedSync();
      final before = ColmiLink.instance.connectAttemptsForTest;

      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();

      expect(await pending, isFalse); // connect() has no plugin under a test
      expect(ColmiLink.instance.connectAttemptsForTest, before + 1);
      await expectNoSlotLeak();
    });
  });

  group('discovery', () {
    test('the scan filter takes the advertised 0xFEE7 beside the GATT service',
        () {
      expect(HrsLink.scanServiceFilter([kColmi]),
          [Guid(kColmiService), Guid('fee7')]);
      // A hint shared by nothing else in the sweep is added once.
      expect(HrsLink.scanServiceFilter([kBleHrs, kColmi]),
          [Guid(kBleHrs.service), Guid(kColmiService), Guid('fee7')]);
    });

    test('names: R01-R06/R09 prefix (no underscore needed), COLMI, Qore', () {
      final m = kColmi.nameMatcher!;
      for (final n in [
        'r01_ab12',
        'r05',
        'r02_x',
        'r04_1a2b',
        'r09_c3',
        'colmi r10_x',
        'qore 7f2a',
      ]) {
        expect(m(n), isTrue, reason: n);
      }
      for (final n in ['r1', 'rx02', 'r07_x', 'r08', 'core', 'colmi r11_x']) {
        expect(m(n), isFalse, reason: n);
      }
    });
  });

  test('reboot and factory reset never reach the ring', () async {
    final link = GattBandLink(entry: kColmi, services: const [], onLog: (_) {});
    final sent = <List<int>>[];
    link.debugWriteHook = (v) async {
      sent.add(v);
      return true;
    };
    expect(await link.write(kColmiWriteChar, colmiFrame(kColmiCmdReboot)),
        isFalse);
    expect(
        await link.write(kColmiWriteChar, colmiFrame(kColmiCmdFactoryReset)),
        isFalse);
    expect(await link.write(kColmiWriteChar, colmiBatteryRequest()), isTrue);
    expect(sent, [colmiBatteryRequest()]);
  });
}

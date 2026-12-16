// Integration tests for BLE battery observation acceptance, provenance gating,
// AppState persistence recovery, and overnight battery warnings.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/ble/ble_state.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/notify/fired_keys.dart';
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/background_sync.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/app_state_workout_harness.dart' show PlatformSpies;

const _remote = 'AA:BB:CC:DD:EE:FF';

Gen5HelloInfo _hello(String serial) {
  final b = Uint8List(Gen5HelloInfo.semanticBodyLen);
  final v = ByteData.sublistView(b);
  b[0] = 1;
  v.setUint32(1, 730, Endian.little);
  v.setUint32(6, DateTime.now().millisecondsSinceEpoch ~/ 1000, Endian.little);
  b.setRange(14, 14 + serial.length, serial.codeUnits);
  v.setUint32(87, 82, Endian.little);
  b.setRange(91, 94, [50, 40, 1]);
  b[102] = 1;
  return Gen5HelloInfo.parse(b)!;
}

class _Rig {
  final accepted = <AcceptedBatteryObservation>[];
  final writes = <Future<void>>[], events = <Future<void>>[];
  final commands = <int>[];
  late final BleEngine engine;
  String serial = 'W5AB12CD34', pairedRemote = _remote;
  bool reject = false;
  Completer<void>? persistGate;
  void Function()? duringHello;

  _Rig({BleEngine? appEngine}) {
    engine =
        appEngine ??
        BleEngine(
          onRecord: (_, _) async {},
          onState: (_) {},
          onEvent: (id, ts, hex, profile) => events.add(
            LocalDb.insertEvent(
              id,
              ts,
              hex,
              deviceId: LocalDb.kPrimaryDeviceId,
              profile: profile,
            ),
          ),
          batteryPairedRemoteId: () => pairedRemote,
          onBatteryObservation: (o) async {
            accepted.add(o);
            writes.add(() async {
              await persistGate?.future;
              await LocalDb.insertBandBatterySample(
                ts: o.ts,
                deviceId: LocalDb.kPrimaryDeviceId,
                resolutionPct: o.resolutionPct,
                batteryPct: o.batteryPct,
                charging: o.charging,
                wristOn: o.wristOn,
                source: o.source,
                physicalBandId: o.physicalBandId,
                firmwareVersion: o.firmwareVersion,
                firmwareObservedAt: o.firmwareObservedAt,
                timestampDomain: o.timestampDomain,
              );
            }());
          },
        );
    engine.debugNativeNameReader = (_) async => 'WHOOP';
    relinkGen5();
  }

  void relinkGen5() => engine.debugInstallFakeLink(
    remoteId: _remote,
    band: BandProfile.gen5,
    armDrains: false,
    onWrite: (raw) async {
      final inner = parseFrame(raw, profile: BandProfile.gen5)!.inner;
      final op = inner[2];
      commands.add(op);
      engine.debugAbsorbDecoded(
        Decoded('cmd_response', {
          'opcode': op,
          'req_seq': inner[1],
          'cmd_status': reject && op == Cmd.getHello
              ? CommandAwaiter.statusFailure
              : CommandAwaiter.statusSuccess,
          if (op == Cmd.getHello && !reject) 'gen5_hello': _hello(serial),
        }),
      );
      if (op == Cmd.getHello) duringHello?.call();
      return true;
    },
  );

  void relinkGen4() => engine.debugInstallFakeLink(
    remoteId: _remote,
    band: BandProfile.gen4,
    armDrains: false,
    onWrite: (raw) async {
      final inner = parseFrame(raw, profile: BandProfile.gen4)!.inner;
      engine.debugAbsorbDecoded(
        Decoded('cmd_response', {
          'opcode': inner[2],
          'req_seq': inner[1],
          'cmd_status': CommandAwaiter.statusSuccess,
          'clock_epoch': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        }),
      );
      return true;
    },
  );

  Future<bool> bootstrap() => engine.debugBootstrapAfterRegistration();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    BleEngine.resetBandClaimForTest();
    await LocalDb.close();
    LocalDb.dbName = 'battery_ingest.db';
    final db = await LocalDb.instance;
    for (final t in [
      'band_battery',
      'events',
      'band_events',
      'compute_freshness',
    ]) {
      await db.delete(t);
    }
  });
  tearDown(LocalDb.close);

  // why: only an accepted, paired, valid-serial session may emit battery provenance.
  test(
    'bootstrap emits accepted evidence and rejected identities emit nothing',
    () async {
      final valid = _Rig();
      expect(await valid.bootstrap(), isTrue);
      expect(valid.commands, contains(Cmd.getHello));
      for (final fault in [
        'rejected',
        'invalid',
        'zero',
        'remote',
        'replaced',
      ]) {
        final bad = _Rig();
        switch (fault) {
          case 'rejected':
            bad.reject = true;
          case 'invalid':
            bad.serial = 'W5-AB12';
          case 'zero':
            bad.serial = '0000000000';
          case 'remote':
            bad.pairedRemote = '11:22:33:44:55:66';
          case 'replaced':
            bad.duringHello = bad.relinkGen5;
        }
        await bad.bootstrap();
        expect(bad.commands, contains(Cmd.getHello), reason: fault);
        expect(bad.accepted, isEmpty, reason: fault);
      }
      expect(valid.accepted.single.remoteId, _remote);
      await Future.wait(valid.writes);
      final row = (await LocalDb.recentBandBatterySamples()).single;
      expect(
        (
          row['physical_band_id'],
          row['firmware_version'],
          row['battery_pct'],
          row['charging'],
          row['wrist_on'],
        ),
        ('W5AB12CD34', '50.40.1.0', 73, 0, 1),
      );
    },
  );

  // why: delayed persistence must save the immutable observation snapshot, not
  // mutated engine state after subsequent events or reconnect.
  test(
    'accepted observation survives state changes and session replacement',
    () async {
      final rig = _Rig()..persistGate = Completer<void>();
      await rig.bootstrap();
      final before = rig.accepted.single;
      rig.engine.debugAbsorbDecoded(Decoded('event', {'charging': true}));
      rig.engine.debugAbsorbDecoded(Decoded('event', {'on_wrist': false}));
      rig.serial = 'W5EF56GH78';
      rig.relinkGen5();
      rig.persistGate!.complete();
      await Future.wait(rig.writes);
      expect(rig.accepted, [before]);
      final row = (await LocalDb.recentBandBatterySamples()).single;
      expect(
        (
          row['physical_band_id'],
          row['firmware_version'],
          row['charging'],
          row['wrist_on'],
          row['ts'],
        ),
        ('W5AB12CD34', '50.40.1.0', 0, 1, before.ts),
      );
    },
  );

  // why: buffered, headless, and legacy event ingests must never borrow remembered
  // firmware or foreground band identity.
  test(
    'event ingest keeps buffered, headless, and legacy rows unattributed',
    () async {
      await LocalDb.noteBandFirmware('50.99.7', nowSec: 1797180000);
      const legacyHex =
          '30880300eb4f7f6a600d1400021f020000290f000000002f0602000f01000000';
      const bufferedHex =
          '306f0300c9db7b6ac235140002e50300001711000000002d1103000700000000';
      final rig = _Rig();
      expect(await rig.bootstrap(), isTrue);
      rig.engine.debugProcessImmediateFrame(
        Frame(Uint8List.fromList(hexToBytes(bufferedHex)), true, true),
      );
      await Future.wait(rig.events);
      final gen4 = _Rig();
      gen4.engine.debugInstallFakeLink(
        band: BandProfile.gen4,
        armDrains: false,
        onWrite: (_) async => true,
      );
      gen4.engine.debugProcessImmediateFrame(
        Frame(Uint8List.fromList(hexToBytes(legacyHex)), true, true),
      );
      await Future.wait(gen4.events);

      final db = await LocalDb.instance;
      await db.delete('band_battery');
      final headless = createHeadlessSyncEngine(
        paired: PairedDevice(_remote, 'W5AB12CD34', generation: 'gen5'),
      );
      headless.debugInstallFakeLink(
        band: BandProfile.gen5,
        armDrains: false,
        onWrite: (_) async => true,
      );
      headless.debugProcessImmediateFrame(
        Frame(Uint8List.fromList(hexToBytes(bufferedHex)), true, true),
      );
      await pumpEventQueue(times: 20);
      await LocalDb.insertEvent(
        3,
        1786728427,
        legacyHex,
        deviceId: LocalDb.kPrimaryDeviceId,
        profile: BandProfile.gen4,
      );
      await LocalDb.close();
      final rows = await LocalDb.recentBandBatterySamples();
      expect(rows.map((r) => r['battery_pct']), containsAll([99.7, 54.3]));
      for (final row in rows) {
        expect(
          (
            row['physical_band_id'],
            row['firmware_version'],
            row['firmware_observed_at'],
          ),
          (null, null, null),
        );
      }
      expect(
        (
          rig.accepted.single.physicalBandId,
          rig.accepted.single.resolutionPct,
          rig.accepted.single.firmwareVersion,
        ),
        ('W5AB12CD34', 0.1, '50.40.1.0'),
      );
    },
  );

  // why: AppState's BLE observation sink must recover after a failed DB write
  // and ignore non-battery events.
  test(
    'AppState sink persists immutable evidence and recovers after DB refusal',
    () async {
      SharedPreferences.setMockInitialValues({});
      final spies = PlatformSpies();
      final app = AppState.forTesting()
        ..paired = PairedDevice(_remote, 'W5AB12CD34', generation: 'gen5');
      final rig = _Rig(appEngine: app.engine);
      final db = await LocalDb.instance;
      try {
        await db.execute(
          "CREATE TRIGGER refuse_battery BEFORE INSERT ON band_battery "
          "BEGIN SELECT RAISE(ABORT, 'test refusal'); END",
        );
        expect(await rig.bootstrap(), isTrue);
        await pumpEventQueue(times: 30);
        expect(await db.query('band_battery'), isEmpty);
        await db.execute('DROP TRIGGER refuse_battery');
        app.engine.debugAbsorbDecoded(
          Decoded('cmd_response', {'battery_pct': 41.0}),
        );
        await pumpEventQueue(times: 50);
        final row = (await db.query('band_battery')).single;
        expect(
          (
            row['battery_pct'],
            row['physical_band_id'],
            row['firmware_version'],
            row['charging'],
            row['wrist_on'],
          ),
          (41.0, 'W5AB12CD34', '50.40.1.0', null, null),
        );
        app.engine.debugAbsorbDecoded(
          Decoded('event', {'charging': true, 'on_wrist': false}),
        );
        await pumpEventQueue(times: 30);
        expect(await db.query('band_battery'), hasLength(1));
      } finally {
        app.dispose();
        spies.dispose();
      }
    },
  );

  // why: events predating reconnect firmware knowledge keep strap_utc with null
  // firmware; events at/after knowledge carry the observed firmware.
  test(
    'event epochs on both sides of reconnect knowledge keep strap_utc domain',
    () async {
      final rig = _Rig();
      expect(await rig.bootstrap(), isTrue);
      final boundary = rig.accepted.single.firmwareObservedAt!;
      for (final ts in [boundary - 1, boundary + 1]) {
        rig.engine.debugAbsorbDecoded(
          Decoded('event', {'battery_pct': 63.0, 'ts_epoch': ts}),
        );
      }
      await Future.wait(rig.writes);
      expect(rig.accepted, hasLength(3));
      expect(
        (
          rig.accepted[1].timestampDomain,
          rig.accepted[1].resolutionPct,
          rig.accepted[1].firmwareVersion,
          rig.accepted[1].charging,
        ),
        ('strap_utc', 0.1, null, null),
      );
      expect(
        (rig.accepted[2].firmwareVersion, rig.accepted[2].firmwareObservedAt),
        ('50.40.1.0', boundary),
      );
      final rows = await LocalDb.recentBandBatterySamples();
      expect((rows.first['ts'], rows.last['ts']), (boundary + 1, boundary - 1));
    },
  );

  // why: gauge resolution belongs to the protocol branch (gen5 poll 1.0, gen4
  // poll 0.1, hello 0.1), and gen4 HELLO never borrows remembered gen5 firmware.
  test(
    'generation poll resolutions stay distinct and gen4 HELLO keeps firmware unknown',
    () async {
      await LocalDb.noteBandFirmware('50.99.7');
      final rig = _Rig();
      expect(await rig.bootstrap(), isTrue);
      rig.engine.debugAbsorbDecoded(
        Decoded('cmd_response', {'battery_pct': 70.0}),
      );
      expect(
        (rig.accepted.last.source, rig.accepted.last.resolutionPct),
        ('accepted_poll', 1.0),
      );

      rig.relinkGen4();
      expect(await rig.bootstrap(), isTrue);
      rig.engine.debugAbsorbDecoded(
        Decoded('cmd_response', {
          'hello': HelloInfo(serial: 'W4AB12CD34', batteryPct: 52.0),
        }),
      );
      final gen4Hello = rig.accepted.last;
      expect(
        (
          gen4Hello.physicalBandId,
          gen4Hello.batteryPct,
          gen4Hello.resolutionPct,
          gen4Hello.firmwareVersion,
          gen4Hello.charging,
          gen4Hello.wristOn,
        ),
        ('W4AB12CD34', 52.0, 0.1, null, null, null),
      );

      rig.engine.debugAbsorbDecoded(
        Decoded('cmd_response', {'battery_pct': 51.8}),
      );
      expect(
        (rig.accepted.last.source, rig.accepted.last.resolutionPct),
        ('accepted_poll', 0.1),
      );
      await Future.wait(rig.writes);
      final rows = await LocalDb.recentBandBatterySamples();
      expect(
        rows
            .where((r) => r['source'] == 'accepted_poll')
            .map((r) => r['resolution_pct']),
        containsAll([1.0, 0.1]),
      );
      expect(
        rows
            .where((r) => r['physical_band_id'] == 'W4AB12CD34')
            .every((r) => r['firmware_version'] == null),
        isTrue,
      );
    },
  );

  // why: overnight warning triggers from accepted discharge events and still fires
  // after accepted null-charging polls when the dedupe guard is released.
  test(
    'AppState overnight warning keeps accepted null-charging polls as discharge evidence',
    () async {
      SharedPreferences.setMockInitialValues({});
      final now = DateTime.now(), minute = now.hour * 60 + now.minute;
      await NotificationPrefs(
        quietEnabled: false,
        quietStartMin: minute,
      ).save();
      final spies = PlatformSpies(), center = NotificationCenter.instance;
      final original = center.presentSink, shown = <NotificationEvent>[];
      final positive = Completer<void>();
      center.presentSink = (e, {bool allowPermissionPrompt = true}) async {
        shown.add(e);
        if (e.dedupeKey.endsWith(':battery_overnight') && !positive.isCompleted)
          positive.complete();
        return true;
      };
      final app = AppState.forTesting()
        ..paired = PairedDevice(_remote, 'W4AB12CD34', generation: 'gen4');
      final db = await LocalDb.instance;
      await db.execute(
        "CREATE TRIGGER refuse_hello BEFORE INSERT ON band_battery "
        "WHEN NEW.source='accepted_hello' BEGIN SELECT RAISE(ABORT,'test refusal'); END",
      );
      final rig = _Rig(appEngine: app.engine)..relinkGen4();
      try {
        expect(await rig.bootstrap(), isTrue);
        rig.engine.debugAbsorbDecoded(
          Decoded('cmd_response', {
            'hello': HelloInfo(serial: 'W4AB12CD34', batteryPct: 73),
          }),
        );
        await pumpEventQueue(times: 40);
        await db.execute('DROP TRIGGER refuse_hello');
        final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 2;
        for (var hour = 0; hour < 5; hour++) {
          await LocalDb.insertBandBatterySample(
            ts: ts - hour * 3600,
            deviceId: LocalDb.kPrimaryDeviceId,
            resolutionPct: 0.1,
            batteryPct: 6.0 + hour * 2,
            charging: false,
            source: 'accepted_event',
            physicalBandId: 'W4AB12CD34',
            timestampDomain: 'strap_utc',
          );
        }
        await NotificationPrefs(
          quietEnabled: false,
          quietStartMin: (minute + 60) % 1440,
          quietEndMin: (minute + 600) % 1440,
        ).save();
        final key = '${todayLabel()}:battery_overnight';
        await const FiredKeyStore().release(key);
        app.engine.debugAbsorbDecoded(
          Decoded('event', {
            'battery_pct': 6.0,
            'charging': false,
            'ts_epoch': DateTime.now().millisecondsSinceEpoch ~/ 1000 - 1,
          }),
        );
        await positive.future.timeout(const Duration(seconds: 5));
        expect(
          (
            shown.where((e) => e.dedupeKey == key).length,
            await LocalDb.notifFiredExists(key),
          ),
          (1, true),
        );

        await const FiredKeyStore().release(key);
        app.engine.debugAbsorbDecoded(
          Decoded('cmd_response', {'battery_pct': 5.5}),
        );
        await pumpEventQueue(times: 40);
        final latest = (await LocalDb.recentBandBatterySamples(
          physicalBandId: 'W4AB12CD34',
        )).first;
        expect(
          (latest['source'], latest['charging'], latest['battery_pct']),
          ('accepted_poll', null, 5.5),
        );
        await app.debugWarnOvernightBattery();
        expect(
          (
            shown.where((e) => e.dedupeKey == key).length,
            await LocalDb.notifFiredExists(key),
          ),
          (2, true),
        );
      } finally {
        center.presentSink = original;
        app.dispose();
        spies.dispose();
      }
    },
  );
}

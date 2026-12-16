import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/ble/ble_state.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/app_state_workout_harness.dart' show PlatformSpies;
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';
import 'package:openstrap_edge/notify/fired_keys.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/sync/background_sync.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _remote = 'AA:BB:CC:DD:EE:FF';

// Same revision-1 layout as command_correlation_test; protocol owns decoding.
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
  final writes = <Future<void>>[];
  final commands = <int>[];
  final events = <Future<void>>[];
  late final BleEngine engine;
  String serial = 'W5AB12CD34';
  String pairedRemote = _remote;
  bool reject = false;
  Completer<void>? persistGate;
  void Function()? duringHello;

  _Rig({BleEngine? appEngine}) {
    engine = appEngine ?? BleEngine(
      onRecord: (_, _) async {}, onState: (_) {},
      onEvent: (id, ts, hex, profile) {
        final write = LocalDb.insertEvent(id, ts, hex,
            deviceId: LocalDb.kPrimaryDeviceId, profile: profile);
        events.add(write);
      },
      batteryPairedRemoteId: () => pairedRemote,
      onBatteryObservation: (o) async {
        accepted.add(o);
        final write = () async {
          await persistGate?.future;
          await LocalDb.insertBandBatterySample(
            ts: o.ts, deviceId: LocalDb.kPrimaryDeviceId,
            resolutionPct: o.resolutionPct, batteryPct: o.batteryPct, charging: o.charging, wristOn: o.wristOn,
            source: o.source, physicalBandId: o.physicalBandId,
            firmwareVersion: o.firmwareVersion, firmwareObservedAt: o.firmwareObservedAt,
            timestampDomain: o.timestampDomain,
          );
        }();
        writes.add(write);
        // Persistence may finish after another state callback or reconnect.
        // The output sink owns the immutable value, not engine.state.
      },
    );
    engine.debugNativeNameReader = (_) async => 'WHOOP';
    relink();
  }

  void relink() => engine.debugInstallFakeLink(
    remoteId: _remote, band: BandProfile.gen5, armDrains: false,
    onWrite: (raw) async {
      final inner = parseFrame(raw, profile: BandProfile.gen5)!.inner;
      final op = inner[2];
      commands.add(op);
      engine.debugAbsorbDecoded(Decoded('cmd_response', {
        'opcode': op, 'req_seq': inner[1],
        'cmd_status': reject && op == Cmd.getHello
            ? CommandAwaiter.statusFailure : CommandAwaiter.statusSuccess,
        if (op == Cmd.getHello && !reject) 'gen5_hello': _hello(serial),
      }));
      if (op == Cmd.getHello) duringHello?.call();
      return true;
    });

  Future<bool> bootstrap() => engine.debugBootstrapAfterRegistration();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() { sqfliteFfiInit(); databaseFactory = databaseFactoryFfi; });
  setUp(() async {
    BleEngine.resetBandClaimForTest();
    await LocalDb.close();
    LocalDb.dbName = 'battery_acceptance_hardening.db';
    final db = await LocalDb.instance;
    for (final t in ['band_battery', 'events', 'band_events', 'compute_freshness']) {
      await db.delete(t);
    }
  });
  tearDown(LocalDb.close);

  // why: extra test prevents irreversible wrong-band provenance; helper-only proof misses the live acceptance path.
  // catches: tagging pre-gate HELLO state, all-zero serial, or the wrong paired remote.
  test('real bootstrap emits accepted evidence but rejected identities never do', () async {
    final valid = _Rig();
    expect(await valid.bootstrap(), isTrue);
    expect(valid.commands, contains(Cmd.getHello));
    for (final fault in ['rejected', 'invalid', 'zero', 'remote', 'replaced']) {
      final bad = _Rig();
      switch (fault) {
        case 'rejected': bad.reject = true;
        case 'invalid': bad.serial = 'W5-AB12';
        case 'zero': bad.serial = '0000000000';
        case 'remote': bad.pairedRemote = '11:22:33:44:55:66';
        case 'replaced': bad.duringHello = bad.relink;
      }
      await bad.bootstrap();
      expect(bad.commands, contains(Cmd.getHello), reason: fault);
      expect(bad.accepted, isEmpty, reason: fault);
    }
    expect(valid.accepted, hasLength(1));
    expect(valid.accepted.single.remoteId, _remote);
    await Future.wait(valid.writes);
    final row = (await LocalDb.recentBandBatterySamples()).single;
    expect(row['physical_band_id'], 'W5AB12CD34');
    expect(row['firmware_version'], '50.40.1.0');
    expect(row['battery_pct'], 73);
    expect(row['charging'], 0);
    expect(row['wrist_on'], 1);
  });

  // why: extra test prevents mutable receipt snapshots from corrupting durable identity or creating duplicate battery observations.
  // catches: reading cached charging/wrist/serial after await or reemitting battery on unrelated state changes.
  test('accepted observation survives unrelated state and session replacement before persistence', () async {
    final rig = _Rig()..persistGate = Completer<void>();
    await rig.bootstrap();
    expect(rig.accepted, hasLength(1));
    final before = rig.accepted.single;
    rig.engine.debugAbsorbDecoded(Decoded('event', {'charging': true}));
    rig.engine.debugAbsorbDecoded(Decoded('event', {'on_wrist': false}));
    rig.serial = 'W5EF56GH78';
    rig.relink();
    rig.persistGate!.complete();
    await Future.wait(rig.writes);
    expect(rig.accepted, [before]);
    final rows = await LocalDb.recentBandBatterySamples();
    expect(rows, hasLength(1));
    expect(rows.single['physical_band_id'], 'W5AB12CD34');
    expect(rows.single['firmware_version'], '50.40.1.0');
    expect(rows.single['charging'], 0);
    expect(rows.single['wrist_on'], 1);
    expect(rows.single['ts'], before.ts);
  });
  // why: extra test prevents reconnect/headless receipt time permanently relabelling buffered or legacy data.
  // catches: insertEvent looks up install-wide firmware or foreground serial at write time.
  test('production event ingest keeps gen4 remembered firmware delayed headless and legacy unknown', () async {
    await LocalDb.noteBandFirmware('50.99.7', nowSec: 1797180000);
    expect(await LocalDb.bandFirmware(), '50.99.7');
    // Captured gen4 BATTERY_LEVEL, ts 1786728427, 54.3%, 3881mV.
    const legacyHex = '30880300eb4f7f6a600d1400021f020000290f000000002f0602000f01000000';
    // Captured gen5 BATTERY_LEVEL, ts 1786502089, 99.7%, 4375mV.
    const bufferedHex = '306f0300c9db7b6ac235140002e50300001711000000002d1103000700000000';
    final rig = _Rig();
    expect(await rig.bootstrap(), isTrue);
    rig.engine.debugProcessImmediateFrame(Frame(Uint8List.fromList(hexToBytes(bufferedHex)), true, true));
    await Future.wait(rig.events);
    final gen4 = _Rig();
    gen4.engine.debugInstallFakeLink(band: BandProfile.gen4, armDrains: false, onWrite: (_) async => true);
    gen4.engine.debugProcessImmediateFrame(Frame(Uint8List.fromList(hexToBytes(legacyHex)), true, true));
    await Future.wait(gen4.events);
    final db = await LocalDb.instance;
    expect(await db.query('events'), hasLength(2));
    expect(await db.query('band_events'), hasLength(2));
    final headless = createHeadlessSyncEngine(paired: PairedDevice(_remote, 'W5AB12CD34', generation: 'gen5'));
    // The real headless event callback is the supported persistence entry point.
    await db.delete('band_battery');
    headless.debugInstallFakeLink(band: BandProfile.gen5, armDrains: false, onWrite: (_) async => true);
    headless.debugProcessImmediateFrame(Frame(Uint8List.fromList(hexToBytes(bufferedHex)), true, true));
    await pumpEventQueue(times: 20);
    await LocalDb.insertEvent(3, 1786728427, legacyHex,
      deviceId: LocalDb.kPrimaryDeviceId, profile: BandProfile.gen4);
    await LocalDb.close(); // exercise repeated repair/backfill with remembered firmware present
    final rows = await LocalDb.recentBandBatterySamples();
    expect(rows, hasLength(2));
    expect(rows.map((r) => r['battery_pct']), containsAll([99.7, 54.3]));
    for (final row in rows) {
      expect(row['physical_band_id'], isNull);
      expect(row['firmware_version'], isNull);
      expect(row['firmware_observed_at'], isNull);
    }
    // Fresh supported observation is the paired positive control for all negatives.
    expect(rig.accepted, hasLength(1));
    expect(rig.accepted.single.physicalBandId, 'W5AB12CD34');
    expect(rig.accepted.single.resolutionPct, 0.1);
    expect(rig.accepted.single.firmwareVersion, '50.40.1.0');
  });
  // why: extra test proves the shipped AppState sink, and recovery after the final DB write fails.
  test(
    'AppState accepted BLE sink persists immutable evidence and recovers after DB refusal',
    () async {
      SharedPreferences.setMockInitialValues({});
      final spies = PlatformSpies();
      final app = AppState.forTesting()
        ..paired = PairedDevice(_remote, 'W5AB12CD34', generation: 'gen5');
      final rig = _Rig(appEngine: app.engine);
      final db = await LocalDb.instance;
      await db.execute(
        "CREATE TRIGGER refuse_battery BEFORE INSERT ON band_battery BEGIN SELECT RAISE(ABORT, 'test refusal'); END",
      );
      expect(await rig.bootstrap(), isTrue);
      await pumpEventQueue(times: 30);
      expect(await db.query('band_battery'), isEmpty);
      await db.execute('DROP TRIGGER refuse_battery');
      app.engine.debugAbsorbDecoded(
        Decoded('cmd_response', {'battery_pct': 41.0}),
      );
      await pumpEventQueue(times: 50);
      final rows = await db.query('band_battery');
      expect(rows, hasLength(1));
      expect(rows.single['battery_pct'], 41.0);
      expect(rows.single['physical_band_id'], 'W5AB12CD34');
      expect(rows.single['firmware_version'], '50.40.1.0');
      expect(rows.single['charging'], isNull);
      expect(rows.single['wrist_on'], isNull);
      app.engine.debugAbsorbDecoded(
        Decoded('event', {'charging': true, 'on_wrist': false}),
      );
      await pumpEventQueue(times: 30);
      expect(await db.query('band_battery'), hasLength(1));
      app.dispose();
      spies.dispose();
    },
  );

  // why: extra test rejects irreversible reconnect-time firmware backdating using the real accepted frame path.
  test(
    'accepted event epochs on both sides of reconnect knowledge retain their own domain',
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
      expect(rig.accepted[1].timestampDomain, 'strap_utc');
      expect(rig.accepted[1].resolutionPct, 0.1);
      expect(rig.accepted[1].firmwareVersion, isNull);
      expect(rig.accepted[1].charging, isNull);
      expect(rig.accepted[1].wristOn, isNull);
      expect(rig.accepted[2].firmwareVersion, '50.40.1.0');
      expect(rig.accepted[2].firmwareObservedAt, boundary);
      final rows = await LocalDb.recentBandBatterySamples();
      expect(rows, hasLength(3));
      expect(rows.first['ts'], boundary + 1);
      expect(rows.last['ts'], boundary - 1);
    },
  );

  // why: gauge belongs to the protocol branch, not the source name (S7).
  // catches: treating gen4 polls as whole-percent or hello as coarse.
  test('accepted polls preserve the resolution of each generation', () async {
    final rig = _Rig();
    expect(await rig.bootstrap(), isTrue);
    rig.engine.debugAbsorbDecoded(Decoded('cmd_response', {'battery_pct': 70.0}));
    expect(rig.accepted.last.resolutionPct, 1.0);
    rig.engine.debugInstallFakeLink(remoteId: _remote, band: BandProfile.gen4,
      armDrains: false, onWrite: (raw) async {
        final inner = parseFrame(raw, profile: BandProfile.gen4)!.inner;
        rig.engine.debugAbsorbDecoded(Decoded('cmd_response', {
          'opcode': inner[2], 'req_seq': inner[1],
          'cmd_status': CommandAwaiter.statusSuccess,
          'clock_epoch': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        }));
        return true;
      });
    expect(await rig.bootstrap(), isTrue);
    rig.engine.debugAbsorbDecoded(Decoded('cmd_response', {
      'hello': HelloInfo(serial: 'W4AB12CD34', batteryPct: 52.0),
    }));
    rig.engine.debugAbsorbDecoded(Decoded('cmd_response', {'battery_pct': 51.8}));
    expect(rig.accepted.last.source, 'accepted_poll');
    expect(rig.accepted.last.resolutionPct, 0.1);
    await Future.wait(rig.writes);
    final rows = await LocalDb.recentBandBatterySamples();
    expect(rows.where((r) => r['source'] == 'accepted_poll').map((r) => r['resolution_pct']),
      containsAll([1.0, 0.1]));
  });

  // why: extra test prevents a gen4 HELLO from borrowing the prior gen5 install-wide firmware.
  test(
    'real accepted gen4 HELLO with remembered gen5 firmware keeps unsupported fields unknown',
    () async {
      await LocalDb.noteBandFirmware('50.99.7');
      final rig = _Rig();
      rig.engine.debugInstallFakeLink(
        remoteId: _remote,
        band: BandProfile.gen4,
        armDrains: false,
        onWrite: (raw) async {
          final inner = parseFrame(raw, profile: BandProfile.gen4)!.inner;
          rig.engine.debugAbsorbDecoded(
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
      expect(await rig.bootstrap(), isTrue);
      rig.engine.debugAbsorbDecoded(
        Decoded('cmd_response', {
          'hello': HelloInfo(serial: 'W4AB12CD34', batteryPct: 52.0),
        }),
      );
      await Future.wait(rig.writes);
      expect(rig.accepted, hasLength(1));
      final o = rig.accepted.single;
      expect(o.physicalBandId, 'W4AB12CD34');
      expect(o.batteryPct, 52.0);
      expect(o.resolutionPct, 0.1);
      expect(o.firmwareVersion, isNull);
      expect(o.charging, isNull);
      expect(o.wristOn, isNull);
      expect(
        (await LocalDb.recentBandBatterySamples()).single['firmware_version'],
        isNull,
      );
    },
  );

  // why: extra test proves the actual migration backfill cannot relabel old event bytes with remembered firmware.
  test(
    'v44 event backfill preserves legacy battery data without identity or firmware',
    () async {
      const hex =
          '30880300eb4f7f6a600d1400021f020000290f000000002f0602000f01000000';
      await LocalDb.noteBandFirmware('50.99.7');
      await LocalDb.insertEvent(
        3,
        1786728427,
        hex,
        deviceId: LocalDb.kPrimaryDeviceId,
        profile: BandProfile.gen4,
      );
      final db = await LocalDb.instance;
      expect(await db.query('band_events'), hasLength(1));
      await db.delete('band_battery');
      await db.execute('PRAGMA user_version = 44');
      await LocalDb.close();
      final rows = await LocalDb.recentBandBatterySamples();
      expect(rows, hasLength(1));
      expect(rows.single['battery_pct'], 54.3);
      expect(rows.single['physical_band_id'], isNull);
      expect(rows.single['firmware_version'], isNull);
    },
  );

  // why: R3 covers the real accepted-write warning trigger, with a rearmed notification guard so silence cannot be a dedupe accident.
  test('AppState overnight warning keeps accepted null-charging polls as discharge evidence', () async {
    SharedPreferences.setMockInitialValues({});
    final now=DateTime.now(); final minute=now.hour*60+now.minute;
    await NotificationPrefs(quietEnabled:false,quietStartMin:minute).save();
    final spies=PlatformSpies(); final center=NotificationCenter.instance;
    final original=center.presentSink; final shown=<NotificationEvent>[];
    final positive=Completer<void>();
    center.presentSink=(e,{bool allowPermissionPrompt=true}) async {
      shown.add(e);
      if(e.dedupeKey.endsWith(':battery_overnight') && !positive.isCompleted) positive.complete();
      return true;
    };
    final app=AppState.forTesting()..paired=PairedDevice(_remote,'W4AB12CD34',generation:'gen4');
    final db=await LocalDb.instance;
    await db.execute("CREATE TRIGGER refuse_hello BEFORE INSERT ON band_battery WHEN NEW.source='accepted_hello' BEGIN SELECT RAISE(ABORT,'test hello refusal'); END");
    final rig=_Rig(appEngine:app.engine);
    rig.engine.debugInstallFakeLink(remoteId:_remote,band:BandProfile.gen4,armDrains:false,onWrite:(raw) async {
      final inner=parseFrame(raw,profile:BandProfile.gen4)!.inner;
      rig.engine.debugAbsorbDecoded(Decoded('cmd_response',{
        'opcode':inner[2],'req_seq':inner[1],'cmd_status':CommandAwaiter.statusSuccess,
        'clock_epoch':DateTime.now().millisecondsSinceEpoch~/1000,
      })); return true;
    });
    try {
      expect(await rig.bootstrap(),isTrue);
      rig.engine.debugAbsorbDecoded(Decoded('cmd_response',{'hello':HelloInfo(serial:'W4AB12CD34',batteryPct:73)}));
      await pumpEventQueue(times:40); await db.execute('DROP TRIGGER refuse_hello');
      final ts=DateTime.now().millisecondsSinceEpoch~/1000-2;
      for(var hour=0;hour<5;hour++) {
        await LocalDb.insertBandBatterySample(ts:ts-hour*3600,deviceId:LocalDb.kPrimaryDeviceId,
          resolutionPct:0.1,batteryPct:6.0+hour*2,charging:false,source:'accepted_event',
          physicalBandId:'W4AB12CD34',timestampDomain:'strap_utc');
      }
      await NotificationPrefs(quietEnabled:false,quietStartMin:(minute+60)%1440,quietEndMin:(minute+600)%1440).save();
      final key='${todayLabel()}:battery_overnight'; await const FiredKeyStore().release(key);
      app.engine.debugAbsorbDecoded(Decoded('event',{'battery_pct':6.0,'charging':false,
        'ts_epoch':DateTime.now().millisecondsSinceEpoch~/1000-1}));
      await positive.future.timeout(const Duration(seconds:5));
      expect(shown.where((e)=>e.dedupeKey==key),hasLength(1));
      expect(await LocalDb.notifFiredExists(key),isTrue);
      await const FiredKeyStore().release(key); expect(await LocalDb.notifFiredExists(key),isFalse);
      app.engine.debugAbsorbDecoded(Decoded('cmd_response',{'battery_pct':5.5})); await pumpEventQueue(times:40);
      final latest=(await LocalDb.recentBandBatterySamples(physicalBandId:'W4AB12CD34')).first;
      expect(latest['source'],'accepted_poll'); expect(latest['charging'],isNull); expect(latest['battery_pct'],5.5);
      await app.debugWarnOvernightBattery();
      expect(shown.where((e)=>e.dedupeKey==key),hasLength(2)); expect(await LocalDb.notifFiredExists(key),isTrue);
    } finally { center.presentSink=original; app.dispose(); spies.dispose(); }
  });
}

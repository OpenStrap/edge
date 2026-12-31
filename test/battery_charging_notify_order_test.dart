// One BATTERY_LEVEL event can carry both the percentage and the charging flag.
// The engine used to announce the new percentage first, while the flag still
// held the last state, so a listener read "low and not charging" and raised the
// low-battery alert on the very frame that put the band on the charger.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/notify/device_alerts.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_service.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;

typedef _Seen = ({double? pct, bool? charging, int? chargingTs});

class _Sink implements DeviceAlertSink {
  final List<int> shown = [];
  final List<int> cancelled = [];
  @override
  Future<bool> show(NotificationEvent e, {bool replace = false}) async {
    shown.add(e.osId!);
    return true;
  }

  @override
  Future<void> cancel(int id) async => cancelled.add(id);
}

class _Store implements DeviceAlertStore {
  final Map<String, int> values = {};
  @override
  Future<int?> readInt(String key) async => values[key];
  @override
  Future<void> writeInt(String key, int value) async => values[key] = value;
}

// A real BATTERY_LEVEL event off a strap that was on the charger (82.7%): one
// frame, both the percentage and the charging flag.
const _levelCharging =
    '30680300aebc7c6a5c6f1400023b030000ef10000001001b0203001e00000000';

void main() {
  late List<_Seen> seen;
  late BleEngine engine;
  late DeviceAlerts alerts;
  late _Sink sink;

  setUp(() {
    seen = [];
    sink = _Sink();
    alerts = DeviceAlerts(sink: sink, store: _Store());
    engine = BleEngine(
      onRecord: (_, _) async {},
      onState: (s) {
        final snap = (
          pct: s.batteryPct,
          charging: s.charging,
          chargingTs: s.chargingTs,
        );
        seen.add(snap);
        alerts.onDeviceState(
          batteryPct: snap.pct,
          charging: snap.charging,
          chargingTs: snap.chargingTs,
        );
      },
      log: (_) {},
    );
  });

  int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  test('a low reading that carries charging=true never reaches listeners as '
      'not charging', () async {
    // The band was known to be off the charger, and above the threshold.
    engine.debugAbsorbDecoded(proto.Decoded('event',
        {'battery_pct': 60.0, 'charging': false, 'ts_epoch': now() - 30}));
    await alerts.settled;
    seen.clear();

    engine.debugAbsorbDecoded(proto.Decoded('event',
        {'battery_pct': 14.0, 'charging': true, 'ts_epoch': now() - 2}));
    await alerts.settled;

    expect(seen, isNotEmpty);
    expect(
      seen.where((s) => s.pct == 14.0 && s.charging != true),
      isEmpty,
      reason: 'the percentage must arrive together with the flag',
    );
    expect(sink.shown, isNot(contains(NotificationService.idLowBattery)));
  });

  test('a reading with no charging flag still reaches listeners', () async {
    engine.debugAbsorbDecoded(proto.Decoded('event', {'battery_pct': 42.0}));
    expect(seen, hasLength(1));
    expect(seen.single.pct, 42.0);
  });

  test('the percentage rides with the first flag change, never ahead of it',
      () async {
    engine.debugAbsorbDecoded(proto.Decoded('event', {
      'battery_pct': 50.0,
      'charging': true,
      'on_wrist': false,
      'ts_epoch': now() - 2,
    }));
    // Charging and wrist are each announced, but the percentage goes out with
    // the first of them, never on its own ahead of the flag.
    expect(seen, hasLength(2));
    expect(seen.first.pct, 50.0);
    expect(seen.first.charging, true);
  });

  test('a real BATTERY_LEVEL event carries both the percentage and the flag',
      () async {
    final info = proto.parseEvent(proto.hexToBytes(_levelCharging))!;
    expect(info.decoded.containsKey('battery_pct'), isTrue);
    expect(info.decoded['charging'], isTrue);

    engine.debugAbsorbDecoded(proto.Decoded('event',
        {'battery_pct': 60.0, 'charging': false, 'ts_epoch': now() - 30}));
    await alerts.settled;
    seen.clear();

    // The same fields, with a fresh strap timestamp and a low reading.
    engine.debugAbsorbDecoded(proto.Decoded('event', {
      ...info.decoded,
      'battery_pct': 14.0,
      'ts_epoch': now() - 2,
    }));
    await alerts.settled;
    expect(seen.where((s) => s.pct == 14.0 && s.charging != true), isEmpty);
    expect(sink.shown, isNot(contains(NotificationService.idLowBattery)));
  });

  test('a gen5 HELLO on the charger is not dated by the last unplug',
      () async {
    engine.debugAbsorbDecoded(proto.Decoded('event',
        {'battery_pct': 12.0, 'charging': false, 'ts_epoch': now() - 1200}));
    await alerts.settled;
    expect(sink.shown, contains(NotificationService.idLowBattery));
    sink.cancelled.clear();

    // Plugged in while disconnected: the first word of it is the HELLO.
    engine.debugAbsorbDecoded(proto.Decoded('cmd_response', {
      'gen5_hello': const proto.Gen5HelloInfo(
        helloRevision: 1,
        batteryPct: 13,
        charging: true,
        tsSeconds: 0,
        tsSubseconds: 0,
        serial: '',
        commitHex: '',
        cpuHex: '',
        hardwareFamily: 0,
        pcbaRevision: 0,
        opticalDiscriminator: 48,
        fwMajor: 0,
        fwMinor: 0,
        fwBuild: 0,
        fwUnreleased: 0,
        sigprocMajor: 0,
        sigprocMinor: 0,
        sigprocPatch: 0,
        hrBroadcast: false,
        wristOn: false,
        errorByte: 0,
      ),
    }));
    await alerts.settled;
    expect(seen.last.charging, isTrue);
    expect(seen.last.chargingTs, isNull);
    expect(sink.cancelled, contains(NotificationService.idLowBattery));
  });

  test('a battery-pack update does not announce the percentage ahead of the '
      'flag', () async {
    engine.debugAbsorbDecoded(proto.Decoded('event',
        {'battery_pct': 60.0, 'charging': false, 'ts_epoch': now() - 30}));
    seen.clear();
    engine.debugAbsorbDecoded(proto.Decoded('event', {
      'battery_pct': 14.0,
      'pack_battery_raw': 800,
      'charging': true,
      'ts_epoch': now() - 2,
    }));
    expect(seen.where((s) => s.pct == 14.0 && s.charging != true), isEmpty);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/ble/ble_state.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;

void main() {
  test('replayed charging/wrist flags are ignored, fresh ones apply', () {
    final engine =
        BleEngine(onRecord: (_, _) async {}, onState: (_) {}, log: (_) {});
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    engine.debugAbsorbDecoded(proto.Decoded('event', {
      'battery_pct': 50.0,
      'charging': true,
      'ts_epoch': now - 86400,
    }));
    engine.debugAbsorbDecoded(proto.Decoded('event', {
      'on_wrist': true,
      'ts_epoch': now - 86400,
    }));
    expect(engine.state.charging, isNot(true));
    expect(engine.state.wristOn, isNot(true));

    engine.debugAbsorbDecoded(proto.Decoded('event', {
      'charging': true,
      'on_wrist': true,
      'ts_epoch': now - 60,
    }));
    expect(engine.state.charging, true);
    expect(engine.state.wristOn, true);
  });

  test('replayed OFF newer than last applied clears; older one does not', () {
    final engine =
        BleEngine(onRecord: (_, _) async {}, onState: (_) {}, log: (_) {});
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    engine.state.charging = true;
    engine.state.chargingTs = now - 7200;
    engine.debugAbsorbDecoded(proto.Decoded('event', {
      'charging': false,
      'ts_epoch': now - 3000,
    }));
    expect(engine.state.charging, false);
    // an older replayed event must not override it
    engine.debugAbsorbDecoded(proto.Decoded('event', {
      'charging': false,
      'ts_epoch': now - 4000,
    }));
    expect(engine.state.chargingTs, now - 3000);
  });

  test('dropped replayed ON still blocks an older replayed OFF', () {
    final engine =
        BleEngine(onRecord: (_, _) async {}, onState: (_) {}, log: (_) {});
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final ts in [now - 10800, now - 3600]) {
      final on = ts == now - 3600;
      engine.debugAbsorbDecoded(proto.Decoded(
          'event', {'charging': on, 'on_wrist': on, 'ts_epoch': ts}));
    }
    // OFF applied (nothing seen yet), then the newer ON is dropped as stale
    // and clears the OFF it outdates: unknown, not a wrong false
    expect(engine.state.charging, isNull);
    expect(engine.state.wristOn, isNull);
    // a later replayed OFF older than the dropped ON must not apply
    engine.state.charging = true;
    engine.state.wristOn = true;
    engine.debugAbsorbDecoded(proto.Decoded(
        'event', {'charging': false, 'on_wrist': false, 'ts_epoch': now - 7200}));
    expect(engine.state.charging, true);
    expect(engine.state.wristOn, true);
  });

  test('live read with no ts stamps the flags against older replayed OFF', () {
    final engine =
        BleEngine(onRecord: (_, _) async {}, onState: (_) {}, log: (_) {});
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    engine.debugAbsorbDecoded(
        proto.Decoded('event', {'charging': true, 'on_wrist': true}));
    engine.debugAbsorbDecoded(proto.Decoded(
        'event', {'charging': false, 'on_wrist': false, 'ts_epoch': now - 7200}));
    expect(engine.state.charging, true);
    expect(engine.state.wristOn, true);
  });

  test('marks reset when the link leaves listening', () {
    final engine =
        BleEngine(onRecord: (_, _) async {}, onState: (_) {}, log: (_) {});
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    engine.debugAbsorbDecoded(
        proto.Decoded('event', {'charging': true, 'on_wrist': true}));
    engine.debugSetPhase(BleConnState.idle);
    engine.debugAbsorbDecoded(proto.Decoded(
        'event', {'charging': false, 'on_wrist': false, 'ts_epoch': now - 7200}));
    expect(engine.state.charging, false);
    expect(engine.state.wristOn, false);
  });
}

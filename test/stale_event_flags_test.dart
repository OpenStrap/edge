import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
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
}

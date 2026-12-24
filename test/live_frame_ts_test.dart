// The live sink's record time is read off the frame bytes instead of a full
// decodeRecord. It has to stay what decodeRecord says for every live shape.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart'
    show Frame, decodeRecord;

import 'support/app_state_live_harness.dart';

void main() {
  test('live sink record time matches decodeRecord', () {
    const ts = 1780000000;
    final got = <int?>[];
    final engine = BleEngine(
      onRecord: (_, _) async {},
      onState: (_) {},
      onLiveFrame: (_, _, recTs) => got.add(recTs),
    );
    final r10 = r10LiveInner(ts: ts);
    final v24 = Uint8List.fromList(r10)..[1] = 24;
    final frames = [
      hr28Inner(ts: ts),
      Uint8List.sublistView(hr28Inner(ts: ts), 0, 8),
      r10,
      Uint8List.sublistView(r10, 0, 18),
      Uint8List.sublistView(r10, 0, 17),
      r10LiveInner(ts: 0),
      v24,
      r21LiveInner(unix: ts),
      imu33Inner(ts: ts),
    ];
    for (final f in frames) {
      engine.debugProcessImmediateFrame(Frame(f, true, true));
    }
    int? want(Uint8List f) {
      final t = decodeRecord(hexOf(f))?.ts;
      return t != null && t > 0 ? t : null;
    }

    expect(got, [for (final f in frames) want(f)]);
    expect(got[0], ts);
    expect(got[2], ts);
  });
}

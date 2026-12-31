// A direct connect that fails drops the OS pending connect armed for the same
// band, so the wait on that arm has to end with it.

import 'dart:async';

// ignore: depend_on_referenced_packages
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';

const _band = 'AA:BB:CC:DD:EE:FF';

/// Adapter on; a pending connect arms, a direct connect is refused.
base class _BandAway extends FlutterBluePlusPlatform {
  final connections = StreamController<BmConnectionStateResponse>.broadcast();
  final calls = <String>[];
  @override
  Stream<BmConnectionStateResponse> get onConnectionStateChanged =>
      connections.stream;
  @override
  Future<BmBluetoothAdapterState> getAdapterState(
    BmBluetoothAdapterStateRequest request,
  ) async => BmBluetoothAdapterState(adapterState: BmAdapterStateEnum.on);
  @override
  Future<bool> connect(BmConnectRequest request) async {
    calls.add(request.autoConnect ? 'arm' : 'direct');
    if (!request.autoConnect) {
      Timer.run(() => connections.add(BmConnectionStateResponse(
            remoteId: request.remoteId,
            connectionState: BmConnectionStateEnum.disconnected,
            disconnectReasonCode: 133,
            disconnectReasonString: 'GATT_ERROR',
          )));
    }
    return true;
  }

  @override
  Future<bool> disconnect(BmDisconnectRequest request) async {
    calls.add('disconnect');
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(BleEngine.resetBandClaimForTest);
  tearDown(BleEngine.resetBandClaimForTest);

  test('a failed direct connect ends the OS wait, with no late disconnect',
      () async {
    final platform = _BandAway();
    FlutterBluePlusPlatform.instance = platform;
    final engine = BleEngine(onRecord: (_, _) async {}, onState: (_) {});
    bool? waited;
    final wait =
        engine.waitForOsAutoConnect(_band).then((ok) => waited = ok);
    await pumpEventQueue();
    expect(platform.calls, ['arm']);
    expect(waited, isNull);

    expect(await engine.connectToRemoteId(_band, generationHint: 'gen4'),
        isFalse);
    await wait.timeout(const Duration(seconds: 5));
    expect(waited, isFalse);
    // Counted, not listed: off Android the plugin itself re-arms on a drop.
    expect(platform.calls.where((c) => c == 'disconnect'), hasLength(1),
        reason: 'only the failed connect itself may disconnect');
  });
}

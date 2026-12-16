// Helpers the battery test files share: a path provider rooted in a temp
// directory, a gen4 link that acknowledges every command, and a stored-row map.
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/ble/ble_state.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class TempPaths extends PathProviderPlatform {
  final String path;
  TempPaths(this.path);
  @override
  Future<String?> getTemporaryPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// Installs a fake gen4 link whose every command succeeds with the phone clock.
void installGen4AckLink(BleEngine engine) => engine.debugInstallFakeLink(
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

/// A `band_battery` row as the reader returns it; null optional columns stay
/// as null keys, `obsAt` and `domain` are left out when absent.
Map<String, dynamic> batteryRow(
  int ts,
  double pct, {
  int? charging = 0,
  double? step = 1.0,
  String? band = 'BANDA17',
  String? fw = '50.1.3',
  int? obsAt,
  String? domain,
  String? source = 'accepted_poll',
}) => {
  'ts': ts,
  'battery_pct': pct,
  'resolution_pct': step,
  'charging': charging,
  'physical_band_id': band,
  'firmware_version': fw,
  'firmware_observed_at': ?obsAt,
  'timestamp_domain': ?domain,
  'source': ?source,
};

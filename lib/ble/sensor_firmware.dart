import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;

/// Firmware reported by paired sensors during this app process.
abstract final class SensorFirmware {
  static final _reports = ValueNotifier<Map<String, String>>(const {});

  static ValueListenable<Map<String, String>> get reports => _reports;

  static void record(String deviceId, String version) {
    if (version.trim().isEmpty || _reports.value[deviceId] == version) return;
    _reports.value = Map.unmodifiable({..._reports.value, deviceId: version});
  }

  static void forget(String deviceId) {
    if (!_reports.value.containsKey(deviceId)) return;
    _reports.value = Map.unmodifiable({..._reports.value}..remove(deviceId));
  }

  static void clear() => _reports.value = const {};
}

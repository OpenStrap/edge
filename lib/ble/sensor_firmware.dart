import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;

/// Firmware reported by paired sensors during this app process.
abstract final class SensorFirmware {
  static final _reports = ValueNotifier<Map<String, String>>(const {});
  static final _lastReportingDevices = <String, String>{};

  static ValueListenable<Map<String, String>> get reports => _reports;

  static String? latestForAdapter(String adapterId) =>
      _reports.value[_lastReportingDevices[adapterId]];

  static void record(
    String deviceId,
    String version, {
    required String adapterId,
  }) {
    if (version.trim().isEmpty) return;
    _lastReportingDevices[adapterId] = deviceId;
    if (_reports.value[deviceId] == version) return;
    _reports.value = Map.unmodifiable({..._reports.value, deviceId: version});
  }

  static void forget(String deviceId) {
    _lastReportingDevices.removeWhere((_, id) => id == deviceId);
    if (!_reports.value.containsKey(deviceId)) return;
    _reports.value = Map.unmodifiable({..._reports.value}..remove(deviceId));
  }

  static void clear() {
    _lastReportingDevices.clear();
    _reports.value = const {};
  }
}

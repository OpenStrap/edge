// "Delete everything" clears prefs, so the in-memory theme, locale, units and
// clock format must reload from them (structural pin: the reset needs the
// whole plugin stack).

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reset bumps settingsRestoredSignal after the prefs clear', () {
    final src = File('lib/state/app_state.dart').readAsStringSync();
    final at = src.indexOf('Future<String?> _resetAllDataLocked');
    final body = src.substring(at, src.indexOf('BandHost _newPrimaryBandHost()', at));
    final clear = body.indexOf('prefs.clear()');
    final bump = body.indexOf('settingsRestoredSignal.value++');
    expect(clear, greaterThan(0));
    expect(bump, greaterThan(clear));
    expect(body, contains('_alarms = const []'));
    expect(body, contains('sleepStagesV2Enabled = false'));
    expect(body.indexOf('notificationRelay.reloadFromPrefs()'),
        greaterThan(clear));
    // The water buzz re-arms from memory, so it reads the cleared switch too.
    expect(body.indexOf('await armWaterReminder()'), greaterThan(clear));
    // So do the double-tap action and the low-battery levels.
    expect(body.indexOf('gestureSettings.bootstrap()'), greaterThan(clear));
    expect(body.indexOf('_deviceAlerts.refreshThreshold()'), greaterThan(clear));
    // A reminder pass already running ends before the cancel, not after it.
    final cancel = body.indexOf('NotificationService.instance.cancelAll()');
    for (final arm in ['_ensureRemindersScheduled()', 'armHabitReminders()']) {
      expect(body.indexOf('await $arm'), inExclusiveRange(0, cancel));
    }
    expect(body.indexOf('_mintInstallId()'), greaterThan(clear));
    expect(body, contains('TelemetryService.instance.deviceId = null'));
    for (final f in ['_sensors', '_flagOffSensorIds', '_hrPriority']) {
      expect(body, contains('$f = const '));
    }
  });
}

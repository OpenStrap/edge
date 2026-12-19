// NOTIFICATION SMALL ICON: OUR OWN SILHOUETTE, NEVER A BORROWED ONE.
//
// Android draws a notification's small icon (status bar, lock screen) from its
// alpha channel only. Two regressions this pins:
//   * the sync foreground service used android.R.drawable.stat_sys_data_bluetooth,
//     the system glyph that generic Bluetooth-device alerts (a headset's low
//     battery) use, so "Keeping your strap in sync" read as an OS notification;
//   * plugin notifications used @mipmap/launcher_icon, which is fully opaque and
//     so renders as a solid white square/circle instead of the logo.
// Both now use ic_stat_openstrap, a flat white vector of the "E" mark. These
// are source checks: the icon choice lives in Kotlin and in plugin strings
// that no Dart test can observe at runtime.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  const drawable = 'android/app/src/main/res/drawable/ic_stat_openstrap.xml';
  const service = 'android/app/src/main/kotlin/wtf/openstrap/openstrap_edge/'
      'EdgeTrackingService.kt';
  const dartService = 'lib/notify/notification_service.dart';

  test('the status-bar drawable exists and is a vector', () {
    final f = File(drawable);
    expect(f.existsSync(), isTrue, reason: '$drawable is missing');
    expect(f.readAsStringSync(), contains('<vector'));
  });

  test('the sync foreground notification uses ic_stat_openstrap', () {
    final src = File(service).readAsStringSync();
    final icons = RegExp(r'\.setSmallIcon\(([^)]*)\)')
        .allMatches(src)
        .map((m) => m.group(1)!.trim())
        .toList();
    expect(icons, isNotEmpty, reason: 'no setSmallIcon call found');
    expect(icons, everyElement('R.drawable.ic_stat_openstrap'));
    expect(src, isNot(contains('stat_sys_data_bluetooth')));
  });

  test('plugin notifications use ic_stat_openstrap, not the launcher icon', () {
    final src = File(dartService).readAsStringSync();
    expect(
        src,
        contains(
            "AndroidInitializationSettings('@drawable/ic_stat_openstrap')"));
    final icons = RegExp(r"icon:\s*'([^']*)'")
        .allMatches(src)
        .map((m) => m.group(1))
        .toList();
    expect(icons, isNotEmpty, reason: 'no AndroidNotificationDetails icon');
    expect(icons, everyElement('@drawable/ic_stat_openstrap'));
    expect(src, isNot(contains('@mipmap/launcher_icon')));
  });
}

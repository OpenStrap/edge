// Source checks for Android wiring no Dart test can observe at runtime.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the scheduled-notification receivers are declared', () {
    final manifest =
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    for (final name in [
      'ScheduledNotificationReceiver',
      'ScheduledNotificationBootReceiver',
    ]) {
      expect(
        manifest,
        contains('"com.dexterous.flutterlocalnotifications.$name"'),
        reason: 'without it Android drops every scheduled reminder',
      );
    }
  });

  test('save as truncates a file it overwrites', () {
    final src = File(
      'android/app/src/main/kotlin/wtf/openstrap/openstrap_edge/'
      'BackupFolderBridge.kt',
    ).readAsStringSync();
    final save = src.substring(
      src.indexOf('private fun handleSaveResult'),
      src.indexOf('fun handleActivityResult'),
    );
    expect(save, contains('openOutputStream(uri, "wt")'));
    expect(save, isNot(contains('openOutputStream(uri, "w")')));
  });
}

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

  test('the activity hosts the fragment that reports a back swipe', () {
    const dir = 'android/app/src/main/kotlin/wtf/openstrap/openstrap_edge/';
    final activity = File('${dir}MainActivity.kt').readAsStringSync();
    expect(activity, contains('BackSwipeFragment::class.java, cachedEngineId'));
    final fragment = File('${dir}BackSwipeFragment.kt').readAsStringSync();
    for (final step in ['start', 'update', 'cancel', 'commit']) {
      expect(fragment, contains('${step}BackGesture'),
          reason: 'without it the page does not follow the finger');
    }
  });
}

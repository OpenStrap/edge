// The app makes the engine itself, so Flutter does not put the launch screen
// over its view. No Dart test can see the black frames that leaves.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the launch screen covers the view before the window shows', () {
    final src = File('ios/Runner/SceneDelegate.swift').readAsStringSync();
    final splash = src.indexOf('controller.loadDefaultSplashScreenView()');
    expect(splash, isNonNegative);
    expect(splash, lessThan(src.indexOf('window.makeKeyAndVisible()')));
  });
}

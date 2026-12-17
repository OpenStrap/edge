import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gestures/device_action.dart';
import 'package:openstrap_edge/gestures/gesture_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _ch = MethodChannel('openstrap/device_actions');

void _native(Future<Object?> Function(MethodCall) h) =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_ch, h);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_ch, null));

  test('failed capability query keeps the saved native mapping', () async {
    SharedPreferences.setMockInitialValues({'gesture_double_tap': 'torch'});
    _native((_) async => throw PlatformException(code: 'boom'));
    final s = GestureSettings();
    await s.bootstrap();
    expect(s.doubleTap, DeviceAction.torch);
    expect((await SharedPreferences.getInstance()).getString('gesture_double_tap'), 'torch');
    expect(s.supported, contains(DeviceAction.torch));
  });

  test('a successful answer that lacks the saved action still resets it', () async {
    SharedPreferences.setMockInitialValues({'gesture_double_tap': 'torch'});
    _native((_) async => <String>['ringPhone']);
    final s = GestureSettings();
    await s.bootstrap();
    expect(s.doubleTap, DeviceAction.none);
    expect((await SharedPreferences.getInstance()).getString('gesture_double_tap'), 'none');
  });
}

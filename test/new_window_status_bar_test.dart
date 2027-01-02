// On Android the engine outlives the Activity. A new window starts with white
// status icons, so the style has to be sent again although nothing changed.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('a new window is told the icon color again', (t) async {
    SharedPreferences.setMockInitialValues({'theme_choice': 'light'});
    final sent = <Object?>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setSystemUIOverlayStyle') {
        sent.add((call.arguments as Map)['statusBarIconBrightness']);
      }
      return null;
    });
    await ThemeController.bootstrap();
    await t.pump();
    sent.clear();

    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
        ThemeController.window.name,
        const StandardMethodCodec()
            .encodeMethodCall(const MethodCall('created')),
        (_) {});
    await t.pump();
    expect(sent.last, 'Brightness.dark');
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  testWidgets(
      'the photo sheet uses the shared photo rows, one Save, and a close',
      (t) async {
    t.view.physicalSize = const Size(1170, 2532);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await t.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider<ThemeController>(
            create: (_) =>
                ThemeController.seed(AppThemeChoice.light, Brightness.light),
          ),
        ],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: Center(child: ProfilePhotoPicker())),
        ),
      ),
    );
    await t.tap(find.byType(ProfilePhotoPicker));
    await t.pumpAndSettle();

    // No photo yet: the Share screen's add row, no remove row, no drag hint.
    expect(find.text('Edit photo'), findsOneWidget);
    expect(find.text('Add a photo'), findsWidgets);
    expect(find.text('From this phone. Nothing is uploaded'), findsOneWidget);
    expect(find.text('Remove the photo'), findsNothing);
    expect(find.text('Drag to move, pinch to zoom'), findsNothing);
    // One BigButton — Save — instead of the old stack of three.
    expect(find.byType(BigButton), findsOneWidget);
    expect(find.widgetWithText(BigButton, 'Save'), findsOneWidget);

    // Drag-to-dismiss is off for the photo's sake, so the ✕ is the way out.
    await t.tap(find.byIcon(LucideIcons.x));
    await t.pumpAndSettle();
    expect(find.text('Edit photo'), findsNothing);
  });
}

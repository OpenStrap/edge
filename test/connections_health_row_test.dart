// Connections carries the phone's health store row, which used to sit on
// Data & storage.
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/profile/connected_apps.dart';
import 'package:openstrap_edge/ui2/profile/health_store.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// TargetPlatformVariant changes Flutter's platform, but HealthExporter reads
// dart:io Platform, which still identifies the test host on macOS.
class _AndroidApp extends AppState {
  _AndroidApp() : super.forTesting();

  @override
  bool get healthIsApple => false;

  @override
  String get healthStoreName => 'Health Connect';

  @override
  Future<void> refreshHealthPermissions() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  Future<void> pump(WidgetTester t, {AppState? app}) async {
    t.view.physicalSize = const Size(1170, 8000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final theme = ChangeNotifierProvider<ThemeController>(
      create: (_) => ThemeController.seed(AppThemeChoice.light, Brightness.light),
    );
    await t.pumpWidget(MultiProvider(
      providers: [
        theme,
        if (app != null) ChangeNotifierProvider<AppState>.value(value: app),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const ConnectedApps(),
      ),
    ));
    await t.pumpAndSettle();
  }

  testWidgets('the health store row is on Connections and opens its screen',
      (t) async {
    final app = _AndroidApp();
    addTearDown(app.dispose);
    await pump(t, app: app);
    expect(find.text('Health Connect'), findsOneWidget);
    expect(find.text('Off. Nothing is written to Health Connect'),
        findsOneWidget);
    await t.tap(find.text('Health Connect'));
    await t.pumpAndSettle();
    expect(find.byType(HealthStoreScreen), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('tapping the row text does not turn writing off', (t) async {
    final app = _AndroidApp()
      ..healthSyncEnabled = true
      ..healthState = HealthLinkState.ready;
    addTearDown(app.dispose);
    await pump(t, app: app);
    await t.tap(find.text('Health Connect'));
    await t.pumpAndSettle();

    await t.tap(find.text('Write to Health Connect'));
    await t.pumpAndSettle();
    expect(app.healthSyncEnabled, isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a host without app state draws Connections without the row',
      (t) async {
    await pump(t);
    expect(find.byType(ConnectedApps), findsOneWidget);
    expect(find.text('Health Connect'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}

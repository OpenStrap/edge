// AppState notifies about once a second with a band live. These pages must
// rebuild only when something they draw changes.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/profile/connected_apps.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/screens/ecg.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  Future<AppState> pump(WidgetTester t, Widget home) async {
    t.view.physicalSize = const Size(390 * 3, 6000 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await t.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider(
            create: (_) => UnitsController.seed(UnitSystem.metric)),
        ChangeNotifierProvider(
            create: (_) =>
                ThemeController.seed(AppThemeChoice.light, Brightness.light)),
        ChangeNotifierProvider(
            create: (_) => ClockFormatController.seed(ClockFormat.system)),
      ],
      child: MaterialApp(theme: buildTheme(Brightness.light), home: home),
    ));
    await t.pumpAndSettle();
    return app;
  }

  testWidgets('settings ignores a notify that changes nothing it draws',
      (t) async {
    final app = await pump(t, const MoreSettings());
    MoreSettingsView view() => t.widget(find.byType(MoreSettingsView));
    final before = view();
    app.notifyListeners();
    await t.pump();
    expect(identical(view(), before), isTrue);

    await app.setAutoPause(!app.autoPause);
    await t.pump();
    expect(view().autoPause, app.autoPause);
  });

  testWidgets('connections ignores a notify that changes nothing it draws',
      (t) async {
    final app = await pump(t, const ConnectedApps());
    Scaffold page() => t.widget(find.byType(Scaffold));
    final before = page();
    app.notifyListeners();
    await t.pump();
    expect(identical(page(), before), isTrue);

    app.healthSyncEnabled = true;
    app.notifyListeners();
    await t.pump();
    expect(identical(page(), before), isFalse);
  });

  testWidgets('the ECG door rebuilds its caller only when the flag flips',
      (t) async {
    var builds = 0;
    var mg = false;
    final app = await pump(t, Builder(builder: (c) {
      builds++;
      mg = pairedIsMaverickOf(c);
      return const SizedBox();
    }));
    app.notifyListeners();
    await t.pump();
    expect(builds, 1);

    app.pairedIsMaverick = true;
    app.notifyListeners();
    await t.pump();
    expect(builds, 2);
    expect(mg, isTrue);
  });
}

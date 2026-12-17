// A backup restore rewrites the barcode-lookup and workout-map prefs while a
// full Settings screen is mounted; the rows must show, and flip from, the
// stored value rather than a copy taken at mount.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/off_lookup.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/activity/tiles.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  testWidgets('rows follow prefs rewritten under a mounted screen', (t) async {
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
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const MoreSettings(),
      ),
    ));
    await t.pump();
    expect(offLookupAllowed, isTrue);

    // what a restore does: write the pref, then the app notifies.
    await Prefs.setBoolAcked(kOffConsentKey, false);
    Prefs.setBool(kWorkoutMapPref, true);
    app.notifyListeners();
    await t.pump();

    await t.tap(find.text('Look barcodes up online'));
    await t.pump();
    // stale copy (true) would have written false again
    expect(offLookupAllowed, isTrue);

    // the restore left the map on; a stale copy (false) would write true again
    await t.tap(find.text('Map on workouts'));
    await t.pump();
    expect(workoutMapOn, isFalse);
  });
}

// No-scores mode on the Sleep tab: no "Your sleep plan" section at all. Its
// three parts (a turn-in-by target, the recovery drivers, tonight's need) are
// all targets or a score's breakdown. Off, the plan is there as before.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/screens/sleep_tab.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _pump(WidgetTester t) async {
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  t.view.physicalSize = const Size(390 * 3, 4000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: ChangeNotifierProvider<AppState>.value(
      value: app,
      child: const Scaffold(body: SleepTab()),
    ),
  ));
  for (var i = 0; i < 10; i++) {
    await t.pump();
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  testWidgets('no-scores drops Your sleep plan, and it comes back live',
      (t) async {
    VitalsOnlyMode.instance.set(true);
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    await _pump(t);
    expect(find.text('Your sleep plan'), findsNothing);

    VitalsOnlyMode.instance.set(false);
    await t.pump();
    expect(find.text('Your sleep plan'), findsOneWidget);
  });
}

// A chip must not erase the typed search, and a failed read or a spectrum that
// was never computed must not be reported as something else.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/activity/exercise_picker.dart';
import 'package:openstrap_edge/ui2/screens/ecg.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';

Future<void> _pump(WidgetTester t, Widget home) async {
  t.view.physicalSize = const Size(390 * 3, 3000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: home,
  ));
}

void main() {
  testWidgets('a category chip keeps the typed search', (t) async {
    await _pump(
        t,
        Scaffold(
          body: Builder(
            builder: (c) => TextButton(
              onPressed: () =>
                  showExercisePicker(c, mode: ExercisePickMode.choose),
              child: const Text('open'),
            ),
          ),
        ));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'row');
    await t.pumpAndSettle();
    await t.tap(find.text('All'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text, 'row');
  });

  testWidgets('no spectrum envelope gives no reason for its absence', (t) async {
    await _pump(
        t, const Investigate('hrv', data: InvestigateData(series: [])));
    await t.pumpAndSettle();
    expect(find.text('No frequency-domain spectrum for this night'),
        findsNothing);
  });

  // No database factory is set up here, so the read throws.
  testWidgets('a failed ECG read is not an empty history', (t) async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await _pump(
        t,
        ChangeNotifierProvider<AppState>.value(
            value: app, child: const EcgHomeScreen()));
    for (var i = 0; i < 20; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('This could not be read'), findsOneWidget);
    expect(find.text('No readings yet.'), findsNothing);
  });
}

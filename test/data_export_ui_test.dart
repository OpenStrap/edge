// The composed Export screen: what × format, and where it goes.
import 'dart:ui' show CheckedState;

import 'package:flutter/semantics.dart' show SemanticsNode;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/profile/data.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  Future<void> pump(WidgetTester t) async {
    t.view.physicalSize = const Size(1170, 8000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await t.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<ThemeController>(
          create: (_) =>
              ThemeController.seed(AppThemeChoice.light, Brightness.light),
        ),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const DataScreen(section: DataSection.export),
      ),
    ));
    await t.pumpAndSettle();
  }

  testWidgets('Android offers Save to… beside Share', (t) async {
    await pump(t);
    for (final s in [
      'Full database', 'Specific metrics', 'Settings',
      'Database (.db)', 'Spreadsheet (CSV)', 'Encrypted',
      'Save to…', 'Share',
    ]) {
      expect(find.text(s), findsOneWidget, reason: s);
    }
    // No metric list until Specific metrics is chosen, and a .db is never
    // sliced by date.
    expect(find.text('Daily metrics'), findsNothing);
    expect(find.text('Date range'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('iOS keeps the share sheet only', (t) async {
    await pump(t);
    expect(find.text('Save to…'), findsNothing);
    expect(find.text('Share'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('specific metrics lists them and allows CSV only', (t) async {
    await pump(t);
    await t.tap(find.text('Specific metrics'));
    await t.pumpAndSettle();
    expect(find.text('Daily metrics'), findsOneWidget);
    expect(find.text('Heart rate, minute by minute'), findsOneWidget);
    // .db and Encrypted say why they are off; CSV is picked for you.
    expect(find.text('Chosen metrics export as spreadsheets only'),
        findsNWidgets(2));
    // Spreadsheets take a date range, all the data by default.
    expect(find.text('Date range'), findsOneWidget);
    expect(find.text('All data'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a screen reader hears which choices are ticked', (t) async {
    final handle = t.ensureSemantics();
    await pump(t);
    SemanticsNode node(String text) =>
        t.getSemantics(find.textContaining(text).first);
    expect(node('Full database').flagsCollection.isChecked, CheckedState.isTrue);
    expect(node('Specific metrics').flagsCollection.isChecked,
        CheckedState.isFalse);
    expect(node('Full database').flagsCollection.isInMutuallyExclusiveGroup,
        isTrue);
    await t.tap(find.text('Specific metrics'));
    await t.pumpAndSettle();
    expect(node('Daily metrics').flagsCollection.isChecked, CheckedState.isTrue);
    expect(node('Daily metrics').flagsCollection.isInMutuallyExclusiveGroup,
        isFalse);
    handle.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}

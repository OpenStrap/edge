// A refused prefs write rethrows from updateProfile. The manual-zones sheet
// used to pop first and await the write bare, so the throw escaped as an
// unhandled error, nothing told the user, and the typed numbers were gone.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/activity/zones.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Repo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getZones() async => {};
}

class _RefusingApp extends AppState {
  _RefusingApp() : super.forTesting();
  int writes = 0;
  bool refuse = true;
  final rederived = <Object?>[];

  @override
  Future<void> rederiveAfterBodyEdit(Map<String, dynamic>? before) async =>
      rederived.add(before?['hr_zone_bounds']);

  @override
  Future<Map<String, dynamic>> updateProfile(Map<String, dynamic> fields,
      {int? resetGeneration}) async {
    writes++;
    if (refuse) throw StateError('prefs write refused');
    return user = {...?user, ...fields};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a refused save says so and reopens the sheet with the typed values',
      (t) async {
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = _RefusingApp();
    addTearDown(app.dispose);
    app.repo = _Repo();
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: ChangeNotifierProvider<AppState>.value(
          value: app, child: const ZonesDetail()),
    ));
    for (var i = 0; i < 50; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 16));
    }

    await t.tap(find.text('Set your own zones'));
    await t.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(5));
    for (var i = 0; i < 5; i++) {
      await t.enterText(fields.at(i), '${100 + i * 15}');
    }
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();

    expect(app.writes, 1);
    expect(t.takeException(), isNull);
    expect(find.text('Could not save. Try again.'), findsOneWidget);
    // sheet is back, typed values kept
    expect(find.byType(TextField), findsNWidgets(5));
    expect(find.text('160'), findsOneWidget);
    // in the sheet: a snackbar would sit on the page under it
    Finder inSheet(String text) => find.descendant(
        of: find.byType(BottomSheet), matching: find.textContaining(text));
    expect(inSheet('Could not save. Try again.'), findsOneWidget);
    expect(app.rederived, isEmpty);

    await t.enterText(find.byType(TextField).at(4), '90');
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(app.writes, 1);
    expect(inSheet('Each zone must start higher'), findsOneWidget);
    expect(inSheet('Could not save'), findsNothing);

    // The stored days hold zone minutes, so a saved set re-derives them.
    app.refuse = false;
    await t.enterText(find.byType(TextField).at(4), '165');
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(app.writes, 2);
    expect(find.byType(TextField), findsNothing);
    expect(app.rederived, [null]);
  }, timeout: const Timeout(Duration(seconds: 60)));
}

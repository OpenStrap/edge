// #559: the Nutrition tab, made easier to use — search over everything ever
// logged, a meal time that can be set after the fact, entries that can be
// edited rather than only deleted, and today's protein against its target.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/food_csv_import.dart';
import 'package:openstrap_edge/data/nutrition_store.dart';
import 'package:openstrap_edge/data/off_lookup.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/screens/journal_compose.dart'
    show OsTextField;
import 'package:openstrap_edge/ui2/screens/log_food.dart';
import 'package:openstrap_edge/ui2/screens/nutrition_screen.dart';
import 'package:openstrap_edge/scan/barcode_reader.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

FoodEntry _e(String id, String label,
        {String? date, double? kcal, double? protein, int? at}) =>
    FoodEntry(
      id: id,
      date: date ?? todayLabel(),
      meal: 'lunch',
      label: label,
      atTs: at,
      kcal: kcal,
      proteinG: protein,
      sodiumMg: 400,
      note: 'kept',
    );

/// Real sqflite work runs on another isolate, so fake-async pumping alone
/// never sees it finish.
Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 30; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _pump(WidgetTester t, Widget body, {AppState? app}) async {
  t.view.physicalSize = const Size(390 * 3, 2400 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  Widget home = Scaffold(body: body);
  if (app != null) {
    home = ChangeNotifierProvider<AppState>.value(value: app, child: home);
  }
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    builder: (c, child) => MediaQuery(
      data: MediaQuery.of(c).copyWith(alwaysUse24HourFormat: true),
      child: child!,
    ),
    home: home,
  ));
  await _settle(t);
}

Finder _field(String label) => find.descendant(
      of: find.widgetWithText(OsTextField, label),
      matching: find.byType(TextField),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ClockFormatController.seed(ClockFormat.h24);
    await LocalDb.close();
    LocalDb.dbName = 'nutrition_ux_559_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    db = await LocalDb.instance;
  });
  tearDown(() async {
    ClockFormatController.debugReset();
    await LocalDb.close();
  });

  test('update rewrites in place: same id, created_at kept, totals follow',
      () async {
    await NutritionDb.put(db, _e('f1', 'Chocolate', kcal: 100, protein: 2));
    final created = (await db.query('food_entry')).single['created_at'];
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await NutritionDb.update(db, _e('f1', 'Chocolate', kcal: 500, protein: 8));
    final rows = await db.query('food_entry');
    expect(rows, hasLength(1));
    expect(rows.single['created_at'], created);
    final day = rollupDay(todayLabel(),
        await NutritionDb.entriesForDay(db, todayLabel()),
        today: todayLabel());
    expect(day.kcal.value, 500);
    expect(day.protein.value, 8);
  });

  test('recent(query) searches the whole history, not the last five',
      () async {
    for (var i = 0; i < 8; i++) {
      await NutritionDb.put(db, _e('f$i', 'Food $i', kcal: 10));
      await Future<void>.delayed(const Duration(milliseconds: 3));
    }
    expect((await NutritionDb.recent(db, limit: 5)).map((e) => e.label),
        isNot(contains('Food 0')));
    expect((await NutritionDb.recent(db, query: 'food 0')).single.label,
        'Food 0');
  });

  test('an import of an old log does not push out what was eaten today',
      () async {
    await NutritionDb.put(db, _e(NutritionDb.newId(), 'Porridge'));
    await Future<void>.delayed(const Duration(milliseconds: 3));
    await NutritionDb.put(db, _e(NutritionDb.newId(), 'Soup'));
    await Future<void>.delayed(const Duration(milliseconds: 3));
    const old = '2024-01-05';
    for (var i = 0; i < 6; i++) {
      await NutritionDb.put(
          db, _e('${importedFoodIdPrefix(old)}_csv_$i', 'Old $i', date: old));
    }
    expect((await NutritionDb.recent(db, limit: 5)).take(2).map((e) => e.label),
        ['Soup', 'Porridge']);
  });

  test('recent(query) reads % and _ as text, not wildcards', () async {
    await NutritionDb.put(db, _e('a', 'Milk 50% less fat', kcal: 10));
    await NutritionDb.put(db, _e('b', 'Milk 500 ml', kcal: 10));
    await NutritionDb.put(db, _e('c', 'a_b bar', kcal: 10));
    await NutritionDb.put(db, _e('d', 'axb bar', kcal: 10));
    expect((await NutritionDb.recent(db, query: '50%')).single.label,
        'Milk 50% less fat');
    expect((await NutritionDb.recent(db, query: 'a_b')).single.label,
        'a_b bar');
  });

  testWidgets('the log sheet searches past foods', (t) async {
    await t.runAsync(() async {
      for (var i = 0; i < 8; i++) {
        await NutritionDb.put(db, _e('f$i', 'Food $i', kcal: 10));
        await Future<void>.delayed(const Duration(milliseconds: 3));
      }
      await NutritionDb.put(db, _e('fz', 'Oat porridge', kcal: 300));
    });
    await _pump(t, const LogFoodSheet());
    expect(find.text('Food 0'), findsNothing, reason: 'only five by default');
    await t.enterText(_field('Search your foods'), 'Food 0');
    await _settle(t);
    expect(find.widgetWithText(FoodRow, 'Food 0'), findsOneWidget);
    expect(find.text('Oat porridge'), findsNothing);
    await t.enterText(_field('Search your foods'), 'zzz');
    await _settle(t);
    expect(find.text('Nothing you have logged matches that.'), findsOneWidget);
  });

  testWidgets('the meal chips wrap rather than share one row', (t) async {
    await _pump(t, const LogFoodSheet());
    expect(find.ancestor(of: find.text('Dinner'), matching: find.byType(Wrap)),
        findsOneWidget);
  });

  testWidgets('a meal can be logged at a chosen time', (t) async {
    await _pump(t, const LogFoodSheet(meal: 'breakfast'));
    await t.tap(find.text('Time'));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.keyboard_outlined));
    await t.pumpAndSettle();
    final inputs = find.descendant(
        of: find.byType(Dialog), matching: find.byType(TextField));
    await t.enterText(inputs.at(0), '07');
    await t.enterText(inputs.at(1), '15');
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    expect(find.text('07:15'), findsOneWidget);

    await t.tap(find.text('I ate breakfast'));
    await _settle(t);
    final e = (await t.runAsync(
        () => NutritionDb.entriesForDay(db, todayLabel())))!.single;
    final at = DateTime.fromMillisecondsSinceEpoch(e.atTs! * 1000);
    expect((at.hour, at.minute), (7, 15));
    expect(dayLabelOf(at), todayLabel());
  });

  testWidgets('a cursor move in Portion keeps hand-typed numbers', (t) async {
    await t.runAsync(() => NutritionDb.putFoodDef(
        db,
        const OffProduct(barcode: '123', label: 'Bar', kcal: 160, fatG: 12)
            .toDefRow()));
    await _pump(
        t,
        LogFoodSheet(
            entry: FoodEntry(
          id: 'b1',
          date: todayLabel(),
          meal: 'lunch',
          label: 'Bar',
          foodKey: '123',
          quantity: 100,
          kcal: 200,
          proteinG: 8,
          fatG: 12,
          source: FoodSource.barcode,
        )));
    TextEditingController ctl(String label) =>
        t.widget<TextField>(_field(label)).controller!;

    ctl('Portion (g)').selection = const TextSelection.collapsed(offset: 0);
    await t.pump();
    expect(ctl('Energy (kcal)').text, '200');
    expect(ctl('Protein (g)').text, '8');

    await t.enterText(_field('Portion (g)'), '50');
    await t.pump();
    expect(ctl('Fat (g)').text, '6', reason: 'the scan filled this one');
    expect(ctl('Energy (kcal)').text, '200', reason: 'corrected by hand');
    expect(ctl('Protein (g)').text, '8', reason: 'not on the product');

    // 125 g of the bar is 200 kcal: the correction still is one after it.
    await t.enterText(_field('Portion (g)'), '125');
    await t.pump();
    await t.enterText(_field('Portion (g)'), '200');
    await t.pump();
    expect(ctl('Fat (g)').text, '24');
    expect(ctl('Energy (kcal)').text, '200');
  });

  testWidgets('clearing Portion on a scanned entry keeps its grams',
      (t) async {
    await t.runAsync(() => NutritionDb.putFoodDef(
        db,
        const OffProduct(barcode: '123', label: 'Bar', kcal: 160, sugarG: 30)
            .toDefRow()));
    final entry = FoodEntry(
      id: 'b1',
      date: todayLabel(),
      meal: 'lunch',
      label: 'Bar',
      foodKey: '123',
      quantity: 33,
      kcal: 52.8,
      sugarG: 9,
      source: FoodSource.barcode,
    );
    // Cleared at once, by backspace, and after another portion was filled in.
    for (final typed in [
      <String>[],
      ['3'],
      ['66', '6'],
    ]) {
      await t.runAsync(() => NutritionDb.put(db, entry));
      await _pump(t, LogFoodSheet(key: UniqueKey(), entry: entry));
      for (final v in [...typed, '']) {
        await t.enterText(_field('Portion (g)'), v);
        await t.pump();
      }
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await _settle(t);
      final e = (await t.runAsync(
              () => NutritionDb.entriesForDay(db, todayLabel())))!
          .single;
      expect((e.quantity, e.sugarG, e.kcal), (33.0, 9.0, 52.8));
      await t.runAsync(() => NutritionDb.delete(db, 'b1'));
      await t.pumpWidget(const SizedBox()); // Save closed the root route
    }
  });

  testWidgets('clearing Portion on a new scan goes back to the filled portion',
      (t) async {
    // No camera here: permission reads as denied, the streams stay silent.
    for (final ch in ['method', 'event', 'deviceOrientation']) {
      final channel = MethodChannel('dev.steenbakker.mobile_scanner/scanner/$ch');
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async => switch (call.method) {
                'state' => 2,
                'request' => false,
                _ => null,
              });
      addTearDown(() => t.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));
    }
    await t.runAsync(() async {
      await Prefs.reload();
      await NutritionDb.putFoodDef(
          db,
          const OffProduct(barcode: '123', label: 'Bar', kcal: 500, sugarG: 30)
              .toDefRow());
    });
    await _pump(t, const LogFoodSheet());
    await t.tap(find.text('Add the numbers'));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('Scan a barcode'));
    await t.tap(find.text('Scan a barcode'));
    await t.pump(const Duration(seconds: 1));
    t
        .widget<BarcodeReaderWidget>(find.byType(BarcodeReaderWidget))
        .onDetect('123');
    await _settle(t);
    expect(t.widget<TextField>(_field('Portion (g)')).controller!.text, '100');

    for (final v in ['10', '1', '']) {
      await t.enterText(_field('Portion (g)'), v);
      await t.pump();
    }
    expect(t.widget<TextField>(_field('Energy (kcal)')).controller!.text, '500');
    await t.ensureVisible(find.text('Save'));
    await t.tap(find.text('Save'));
    await _settle(t);
    final e = (await t.runAsync(
            () => NutritionDb.entriesForDay(db, todayLabel())))!
        .single;
    expect((e.quantity, e.kcal, e.sugarG), (100.0, 500.0, 30.0));
  });

  testWidgets('a scanned entry with no cached product stays a scanned entry',
      (t) async {
    final entry = FoodEntry(
      id: 'b1',
      date: todayLabel(),
      meal: 'lunch',
      label: 'Bar',
      foodKey: '123',
      quantity: 33,
      kcal: 52.8,
      source: FoodSource.barcode,
    );
    await t.runAsync(() => NutritionDb.put(db, entry));
    await _pump(t, LogFoodSheet(entry: entry));
    await t.tap(find.text('Dinner'));
    await t.pump();
    await t.ensureVisible(find.text('Save'));
    await t.tap(find.text('Save'));
    await _settle(t);
    final e = (await t.runAsync(
            () => NutritionDb.entriesForDay(db, todayLabel())))!
        .single;
    expect((e.meal, e.source, e.foodKey, e.quantity),
        ('dinner', FoodSource.barcode, '123', 33.0));
  });

  testWidgets('backing out while a save runs closes only the sheet', (t) async {
    await _pump(
        t,
        Builder(
            builder: (c) => TextButton(
                onPressed: () => Navigator.of(c).push(MaterialPageRoute<void>(
                    builder: (_) => Scaffold(
                        body: Builder(
                            builder: (c) => TextButton(
                                onPressed: () =>
                                    LogFoodSheet.show(c, meal: 'lunch'),
                                child: const Text('open sheet')))))),
                child: const Text('open page'))));
    await t.tap(find.text('open page'));
    await t.pumpAndSettle();
    await t.tap(find.text('open sheet'));
    await _settle(t);

    await t.tap(find.text('I ate lunch'));
    await t.binding.handlePopRoute();
    await t.pump();
    // The write lands while the sheet is still on its way out.
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await t.pump();
    expect(find.byType(LogFoodSheet), findsOneWidget);
    await _settle(t);

    expect(find.byType(LogFoodSheet), findsNothing);
    expect(find.text('open sheet'), findsOneWidget);
    expect(
        await t.runAsync(() => NutritionDb.entriesForDay(db, todayLabel())),
        hasLength(1));
  });

  testWidgets('an entry is edited from the Today tab, not just deleted',
      (t) async {
    final n = DateTime.now();
    final noon =
        DateTime(n.year, n.month, n.day, 12, 30).millisecondsSinceEpoch ~/ 1000;
    await t.runAsync(() => NutritionDb.put(
        db, _e('f1', 'Chocolate bar', kcal: 120, protein: 2, at: noon)));
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await _pump(t, const NutritionScreen(), app: app);

    await t.tap(find.text('Chocolate bar'));
    await t.pumpAndSettle();
    expect(find.text('Edit this entry'), findsOneWidget);
    await t.enterText(_field('Energy (kcal)'), '480');
    await t.tap(find.descendant(
        of: find.byType(LogFoodSheet), matching: find.text('Dinner')));
    await t.pump();
    await t.ensureVisible(find.text('Save'));
    await t.tap(find.text('Save'));
    await _settle(t);

    final rows = (await t.runAsync(
        () => NutritionDb.entriesForDay(db, todayLabel())))!;
    expect(rows, hasLength(1));
    final e = rows.single;
    expect(e.id, 'f1');
    expect(e.kcal, 480);
    expect(e.meal, 'dinner');
    expect(e.atTs, noon, reason: 'an untouched time stays what it was');
    expect((e.sodiumMg, e.note), (400, 'kept'),
        reason: 'fields the form does not show survive an edit');
    expect(find.text('480'), findsOneWidget, reason: "today's total follows");
  });

  testWidgets("today's protein is shown against the target", (t) async {
    await t.runAsync(() async {
      await NutritionDb.put(db, _e('a', 'Eggs', kcal: 200, protein: 30));
      await NutritionDb.put(db, _e('b', 'Yoghurt', kcal: 100, protein: 15));
    });
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    app.user = {'protein_target': 120};
    await _pump(t, const NutritionScreen(), app: app);

    expect(find.text('Protein today'), findsOneWidget);
    expect(find.text('45 g'), findsOneWidget);
    expect(find.text('75 g to go'), findsOneWidget);
  });

  // A failed write used to be rethrown into a fire-and-forget onTap: it only
  // reached the global error log, the sheet sat there unchanged, and a save
  // that never happened looked like one that did.
  testWidgets('a meal that fails to save says so and keeps the sheet open',
      (t) async {
    await _pump(t, const LogFoodSheet(meal: 'lunch'));
    await t.runAsync(() => db.execute('DROP TABLE food_entry'));

    await t.tap(find.text('I ate lunch'));
    await _settle(t);

    expect(find.text('Not saved — the meal is still here. Try again.'),
        findsOneWidget);
    expect(find.byType(LogFoodSheet), findsOneWidget);
  });

  testWidgets('a meal that fails to remove says so and keeps the sheet open',
      (t) async {
    final e = _e('f1', 'Chocolate bar', kcal: 120);
    await t.runAsync(() => NutritionDb.put(db, e));
    await _pump(t, LogFoodSheet(entry: e));
    await t.runAsync(() => db.execute('DROP TABLE food_entry'));

    await t.ensureVisible(find.text('Remove this entry'));
    await t.tap(find.text('Remove this entry'));
    await t.pumpAndSettle();
    await t.tap(find.text('Remove'));
    await _settle(t);

    expect(find.text('Not removed — the meal is still there. Try again.'),
        findsOneWidget);
    expect(find.byType(LogFoodSheet), findsOneWidget);
  });

  // A snackbar went to the page's Scaffold, underneath the modal sheet.
  testWidgets('a refused Save says why on the sheet itself', (t) async {
    await _pump(
        t,
        Builder(
            builder: (c) => TextButton(
                onPressed: () => LogFoodSheet.show(c, meal: 'lunch'),
                child: const Text('open sheet'))));
    await t.tap(find.text('open sheet'));
    await _settle(t);
    await t.tap(find.text('Add the numbers'));
    await t.pumpAndSettle();
    Finder inSheet(String s) =>
        find.descendant(of: find.byType(LogFoodSheet), matching: find.text(s));

    await t.enterText(_field('Energy (kcal)'), '850 kcal');
    await t.ensureVisible(find.text('Save'));
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(inSheet('Say what it was first.').hitTestable(), findsOneWidget);

    await t.enterText(_field('What'), 'Toast');
    await t.ensureVisible(find.text('Save'));
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(inSheet('Say what it was first.'), findsNothing);
    expect(
        inSheet('Energy is not a number. Nothing was saved.').hitTestable(),
        findsOneWidget);
  });

  testWidgets('typed food hides the one-tap save that would drop it',
      (t) async {
    await _pump(t, const LogFoodSheet(meal: 'lunch'));
    await t.tap(find.text('Add the numbers'));
    await t.pumpAndSettle();
    await t.enterText(_field('What'), 'Toast');
    await t.pump();
    expect(find.text('I ate lunch'), findsNothing);
    await t.enterText(_field('What'), '');
    await t.pump();
    expect(find.text('I ate lunch'), findsOneWidget);
  });

  testWidgets('closing the sheet asks before dropping typed food', (t) async {
    await _pump(t, const LogFoodSheet());
    await t.tap(find.text('Add the numbers'));
    await t.pumpAndSettle();
    await t.enterText(_field('What'), 'Toast');
    await t.pump();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('Discard this entry?'), findsOneWidget);
  });
}

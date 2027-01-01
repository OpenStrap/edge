import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/live_sleep_policy.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/screens/sleep_live_tap.dart';

/// The wake tap stores the night without a database.
class _SavingApp extends AppState {
  _SavingApp() : super.forTesting();
  @override
  Future<LiveSleepResult?> endSleepLive(
      [DateTime? now, (int, int)? replacing]) async {
    final start = sleepLiveStart!;
    cancelSleepLive();
    return LiveSleepPolicy.resolve(start, start + 8 * 3600);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_live_sleep_widget_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  testWidgets('going to bed swaps to I’m awake; a quick wake saves nothing',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    var saved = 0;
    await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: app,
      child: MaterialApp(
        home: Scaffold(
          body: SleepLiveTap(onSaved: () => saved++, onTooLong: (_) {}),
        ),
      ),
    ));
    expect(find.text('Going to bed'), findsOneWidget);
    await t.tap(find.text('Going to bed'));
    await t.pump();
    expect(app.sleepLiveStart, isNotNull);
    expect(find.text('Going to bed'), findsNothing);
    expect(find.text('In bed since'), findsOneWidget);

    await t.tap(find.text('I’m awake'));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
    expect(saved, 0);
    expect(find.textContaining('under 10 minutes'), findsOneWidget);
    expect(app.sleepLiveStart, isNotNull);

    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    await t.tap(find.text('Keep it'));
    await t.pumpAndSettle();
    expect(app.sleepLiveStart, isNotNull);

    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    await t.tap(find.text('Discard'));
    await t.pumpAndSettle();
    expect(app.sleepLiveStart, isNull);
    expect(find.text('Going to bed'), findsOneWidget);
  });

  testWidgets('"Saved" on Home ends by itself, and with the next bedtime',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    final app = _SavingApp();
    addTearDown(app.dispose);
    await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: app,
      child: MaterialApp(
        home: Scaffold(
          body: SleepLiveTap(
              onlyInBed: true, onSaved: () {}, onTooLong: (_) {}),
        ),
      ),
    ));
    Future<void> sleepAndWake() async {
      await app.startSleepLive();
      await t.pump();
      await t.tap(find.text('I’m awake'));
      await t.pump();
      await t.pump();
      expect(find.textContaining('Saved.'), findsOneWidget);
    }

    await sleepAndWake();
    await t.pump(const Duration(minutes: 2));
    expect(find.textContaining('Saved.'), findsNothing);

    await sleepAndWake();
    // The Sleep tab's own button starts the next night.
    await app.startSleepLive();
    await t.pump();
    expect(find.text('In bed since'), findsOneWidget);
    expect(find.textContaining('Saved.'), findsNothing);
    app.cancelSleepLive();
    await t.pump();
    expect(find.textContaining('Saved.'), findsNothing);
  });

  testWidgets('the too-long note goes with the start it was about', (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: app,
      child: MaterialApp(
        home: Scaffold(
          body: SleepLiveTap(onSaved: () {}, onTooLong: (_) {}),
        ),
      ),
    ));
    await app.startSleepLive(
        DateTime.now().subtract(const Duration(hours: 20)));
    await t.pump();
    await t.tap(find.text('I’m awake'));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
    expect(find.textContaining('longer than a night'), findsOneWidget);

    app.cancelSleepLive();
    await t.pump();
    expect(find.textContaining('longer than a night'), findsNothing);
  });
}

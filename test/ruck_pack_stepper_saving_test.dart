// The summary's pack weight stepper while a save is in flight, off a real
// database: dimmed and deaf until the write returns, then the weight the row
// holds.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/theme.dart';

import 'support/app_state_workout_harness.dart';

const _db = 'ruck_pack_stepper_saving.db';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => workoutDbSetUp(_db));
  tearDown(() => workoutDbTearDown(_db));

  testWidgets('a press that lands while the last is saving is not taken',
      (t) async {
    t.view.physicalSize = const Size(390 * 3, 2600 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final start = DateTime(2026, 5, 20, 7, 15);
    final ts = start.millisecondsSinceEpoch ~/ 1000;

    /// Real time for the database, a fake-time pump for what it hands back.
    Future<void> settle() async {
      for (var i = 0; i < 5; i++) {
        await t.runAsync(() => settleMs(50));
        await t.pump(Motion.fast);
      }
    }

    await t.runAsync(() => LocalDb.putSession({
          'id': 'r1',
          'start_ts': ts,
          'end_ts': ts + 3120,
          'type': 'rucking',
          'status': 'done',
          'duration_min': 52,
          'load_kg': 10.0,
          'created_at': ts * 1000,
        }));
    await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ActivitySummary(ActivityResult(activityByName('rucking')!,
            start: start,
            duration: const Duration(minutes: 52),
            sessionId: 'r1',
            loadKg: 10))));
    await settle();
    expect(find.text('10 kg'), findsOneWidget);

    T above<T extends Widget>() => t.widget<T>(find
        .ancestor(of: find.text('Pack weight'), matching: find.byType(T))
        .first);
    expect(above<IgnorePointer>().ignoring, isFalse);

    final hold = (await t.runAsync(DbHold.acquire))!;
    try {
      await t.tap(find.byIcon(LucideIcons.plus));
      await t.pump();
      expect(above<IgnorePointer>().ignoring, isTrue);
      expect(above<AnimatedOpacity>().opacity, .5);
      // The second press reaches nothing, and the number is still the row's.
      await t.tap(find.byIcon(LucideIcons.plus), warnIfMissed: false);
      await t.pump();
      expect(find.text('10 kg'), findsOneWidget);
    } finally {
      // Released on a failure too: the teardown's close waits behind it.
      await t.runAsync(hold.release);
    }
    await settle();
    expect(find.text('12.5 kg'), findsOneWidget, reason: 'one step, not two');
    expect(above<IgnorePointer>().ignoring, isFalse);
    expect(above<AnimatedOpacity>().opacity, 1);
    expect((await t.runAsync(() => LocalDb.session('r1')))!['load_kg'], 12.5);
  });

  testWidgets('a save that fails says so and leaves the weight alone', (t) async {
    t.view.physicalSize = const Size(390 * 3, 2600 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final start = DateTime(2026, 5, 20, 7, 15);
    final ts = start.millisecondsSinceEpoch ~/ 1000;
    await t.runAsync(() => LocalDb.putSession({
          'id': 'r2',
          'start_ts': ts,
          'end_ts': ts + 3120,
          'type': 'rucking',
          'status': 'done',
          'duration_min': 52,
          'load_kg': 10.0,
          'created_at': ts * 1000,
        }));
    await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ActivitySummary(ActivityResult(activityByName('rucking')!,
            start: start,
            duration: const Duration(minutes: 52),
            sessionId: 'r2',
            loadKg: 10))));
    await t.runAsync(() => settleMs(50));
    await t.pump(Motion.fast);
    await t.runAsync(() async =>
        (await LocalDb.instance).execute('DROP TABLE sessions'));

    await t.tap(find.byIcon(LucideIcons.plus));
    for (var i = 0; i < 5; i++) {
      await t.runAsync(() => settleMs(50));
      await t.pump(Motion.fast);
    }
    expect(find.text('Could not save the pack weight.'), findsOneWidget);
    expect(find.text('10 kg'), findsOneWidget);
  });

  testWidgets('a typed distance that fails to save says so and stays tappable',
      (t) async {
    t.view.physicalSize = const Size(390 * 3, 2600 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final start = DateTime(2026, 5, 20, 7, 15);
    final ts = start.millisecondsSinceEpoch ~/ 1000;
    await t.runAsync(() => LocalDb.putSession({
          'id': 'r3',
          'start_ts': ts,
          'end_ts': ts + 3000,
          'type': 'treadmill_ruck',
          'status': 'done',
          'duration_min': 50,
          'load_kg': 10.0,
          'created_at': ts * 1000,
        }));
    await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ActivitySummary(ActivityResult(activityByName('treadmill_ruck')!,
            start: start,
            duration: const Duration(minutes: 50),
            sessionId: 'r3',
            enteredKm: 5,
            loadKg: 10))));
    Future<void> settle() async {
      for (var i = 0; i < 5; i++) {
        await t.runAsync(() => settleMs(50));
        await t.pump(Motion.fast);
      }
    }

    await settle();
    expect(find.text('5.00 km'), findsOneWidget);
    await t.runAsync(() async =>
        (await LocalDb.instance).execute('DROP TABLE sessions'));

    await t.tap(find.text('5.00 km'));
    await settle();
    await t.enterText(find.byType(TextField), '7');
    await t.tap(find.text('Save'));
    await settle();
    expect(find.text('Could not save the distance.'), findsOneWidget);
    expect(find.text('5.00 km'), findsOneWidget);
    expect(find.text('7.00 km'), findsNothing);
    // The tile is still there to try again.
    await t.tap(find.text('5.00 km'));
    await settle();
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  group('saving the distance dialog unchanged', () {
    Future<void> open(WidgetTester t, double? meters) async {
      t.view.physicalSize = const Size(390 * 3, 2600 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final start = DateTime(2026, 5, 20, 7, 15);
      final ts = start.millisecondsSinceEpoch ~/ 1000;
      await t.runAsync(() => LocalDb.putSession({
            'id': 'r4',
            'start_ts': ts,
            'end_ts': ts + 3000,
            'type': 'treadmill_ruck',
            'status': 'done',
            'duration_min': 50,
            'load_kg': 10.0,
            'entered_distance_m': meters,
            'created_at': ts * 1000,
          }));
      await t.pumpWidget(MaterialApp(
          theme: buildTheme(Brightness.light),
          home: ActivitySummary(ActivityResult(
              activityByName('treadmill_ruck')!,
              start: start,
              duration: const Duration(minutes: 50),
              sessionId: 'r4',
              enteredKm: meters == null ? null : meters / 1000,
              loadKg: 10))));
    }

    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 5; i++) {
        await t.runAsync(() => settleMs(50));
        await t.pump(Motion.fast);
      }
    }

    Future<double?> stored(WidgetTester t) => t.runAsync<double?>(() async {
          final rows = await (await LocalDb.instance).query('sessions',
              columns: ['entered_distance_m'],
              where: 'id = ?',
              whereArgs: ['r4']);
          return rows.single['entered_distance_m'] as double?;
        });

    testWidgets('3456 m shows as 3.46 and stays 3456 m', (t) async {
      await open(t, 3456.0);
      await settle(t);
      await t.tap(find.text('3.46 km'));
      await settle(t);
      expect(find.widgetWithText(TextField, '3.46'), findsOneWidget);
      await t.tap(find.text('Save'));
      await settle(t);
      expect(find.byType(AlertDialog), findsNothing);
      expect(await stored(t), 3456.0);
    });

    testWidgets('1 m shows as 0.00 and Save leaves the dialog', (t) async {
      await open(t, 1.0);
      await settle(t);
      await t.tap(find.text('0.00 km'));
      await settle(t);
      await t.tap(find.text('Save'));
      await settle(t);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Invalid number'), findsNothing);
      expect(await stored(t), 1.0);
    });

    testWidgets('an empty field saved untouched writes nothing', (t) async {
      await open(t, null);
      await settle(t);
      // Any write now fails, so a write would show its error.
      await t.runAsync(() async =>
          (await LocalDb.instance).execute('DROP TABLE sessions'));
      await t.tap(find.text('Read off the treadmill, entered by you'));
      await settle(t);
      await t.tap(find.text('Save'));
      await settle(t);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Could not save the distance.'), findsNothing);
    });

    testWidgets('an edited distance still saves', (t) async {
      await open(t, 3456.0);
      await settle(t);
      await t.tap(find.text('3.46 km'));
      await settle(t);
      await t.enterText(find.byType(TextField), '4');
      await t.tap(find.text('Save'));
      await settle(t);
      expect(await stored(t), 4000.0);
    });
  });

  test('no VO2max estimate on a session that carries weight', () {
    final start = DateTime(2026, 5, 20, 7, 15);
    bool shown(double? kg) => sessionStats(
            ActivityResult(activityByName('hiking')!,
                start: start,
                duration: const Duration(minutes: 52),
                vo2max: 41.0,
                loadKg: kg),
            null)
        .any((e) => e.$1 == 'VO2max (est.)');
    expect(shown(null), isTrue);
    expect(shown(12), isFalse);
  });
}

// Holds: a plank is logged in seconds, by the timer or by hand, and those
// seconds never turn into reps, volume or a 1RM.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/activity/strength_progress.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/bundled_fonts.dart';

final _at = DateTime(2026, 11, 3, 18);

Widget _frame(Widget home) => MaterialApp(
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: home,
    );

Future<void> _open(WidgetTester t,
    {List<String> plan = const ['plank'],
    Map<String, SetHistory> history = const {}}) async {
  t.view.physicalSize = const Size(1170, 7200);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  addTearDown(LiveDraft.clear);
  final a = activityByName('weight_training')!;
  LiveDraft.begin(a);
  LiveDraft.current!.put('exercise_plan', plan);
  await t.pumpWidget(_frame(LiveStrength(a, history: history)));
  await t.pumpAndSettle();
}

List<LoggedSet> get _logged =>
    loggedSetsFromDraft(LiveDraft.current!.data['sets']);

/// Seconds pass one tick at a time.
Future<void> _wait(WidgetTester t, int seconds) async {
  for (var i = 0; i < seconds; i++) {
    await t.pump(const Duration(seconds: 1));
  }
}

Map<String, Object?> _row(int day, {int? reps, int? hold, double? kg}) => {
      'session_id': 's$day',
      'exercise_key': 'plank',
      'reps': reps,
      'hold_sec': hold,
      'load_kg': kg,
      'session_ts': DateTime(2026, 11, day).millisecondsSinceEpoch ~/ 1000,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadFonts);
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    await Prefs.reload();
  });

  group('the live screen', () {
    testWidgets('Stop logs the seconds held and starts the rest', (t) async {
      await _open(t);
      await t.tap(find.text('Start'));
      await t.pump();
      await _wait(t, 45);
      expect(find.text('0:45'), findsOneWidget);
      await t.tap(find.text('Stop'));
      await t.pump();
      expect(_logged.single.holdSec, 45);
      expect(_logged.single.reps, 0);
      expect(find.text('45 s'), findsWidgets);
      expect(find.text('Skip rest'), findsOneWidget);
      expect(find.textContaining('0 reps'), findsNothing);
    });

    testWidgets('a hold without a load step can still take weight', (t) async {
      await _open(t, plan: const ['side_plank']);
      await t.tap(find.bySemanticsLabel('WEIGHT up'));
      await t.pump();
      await t.tap(find.bySemanticsLabel('WEIGHT up'));
      await t.pump();
      await t.tap(find.text('Start'));
      await t.pump();
      await _wait(t, 20);
      await t.tap(find.text('Stop'));
      await t.pump();
      expect(_logged.single.loadKg, 5);
      expect(find.text('+5 × 20 s'), findsWidgets);
    });

    testWidgets('coming back to an exercise keeps the load of its last set',
        (t) async {
      await _open(t, plan: const [
        'bench_press',
        'back_squat'
      ], history: {
        'bench_press':
            SetHistory(previous: LoggedSet('bench_press', 8, loadKg: 70, at: _at)),
      });
      await t.tap(find.bySemanticsLabel('WEIGHT up'));
      await t.pump();
      await t.tap(find.bySemanticsLabel('REPS down'));
      await t.pump();
      await t.tap(find.textContaining('Log set'));
      await t.pump();
      final first = _logged.single;
      expect(first.loadKg, greaterThan(70));
      expect(first.reps, 7);
      await t.tap(find.text('Skip rest'));
      await t.pump();
      await t.tap(find.bySemanticsLabel('Next exercise'));
      await t.pumpAndSettle();
      await t.tap(find.bySemanticsLabel('Previous exercise'));
      await t.pumpAndSettle();
      await t.tap(find.textContaining('Log set'));
      await t.pump();
      expect(_logged.last.exerciseKey, 'bench_press');
      expect(_logged.last.loadKg, first.loadKg);
      expect(_logged.last.reps, 7);
    });

    testWidgets('Cancel logs nothing', (t) async {
      await _open(t);
      await t.tap(find.text('Start'));
      await t.pump();
      await _wait(t, 5);
      await t.tap(find.text('Cancel'));
      await t.pump();
      expect(_logged, isEmpty);
      expect(find.text('Start'), findsOneWidget);
      expect(LiveDraft.current!.data['hold_from'], isNull);
    });

    testWidgets('a pause ends the hold without logging it', (t) async {
      await _open(t);
      await t.tap(find.text('Start'));
      await t.pump();
      await _wait(t, 5);
      await t.tap(find.bySemanticsLabel('Pause'));
      await _wait(t, 2);
      expect(LiveDraft.current!.data['hold_from'], isNull);
      expect(_logged, isEmpty);
    });

    testWidgets('a pause shorter than a tick still drops the hold', (t) async {
      await _open(t);
      await t.tap(find.text('Start'));
      await t.pump();
      await _wait(t, 5);
      LiveDraft.current!
        ..setPaused(true)
        ..setPaused(false);
      await t.tap(find.text('Stop'));
      await t.pump();
      expect(_logged, isEmpty);
      expect(LiveDraft.current!.data['hold_from'], isNull);
    });

    testWidgets('a hold keeps running while the screen is minimised',
        (t) async {
      await _open(t);
      await t.tap(find.text('Start'));
      await t.pump();
      await t.pumpWidget(_frame(const SizedBox()));
      await t.pump(const Duration(seconds: 20));
      LiveDraft.debugForget();
      await t.pumpWidget(
          _frame(LiveStrength(activityByName('weight_training')!)));
      await t.pump();
      expect(find.text('0:20'), findsOneWidget);
      await t.tap(find.text('Stop'));
      await t.pump();
      expect(_logged.single.holdSec, 20);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('a running hold keeps its load and effort while minimised',
        (t) async {
      await _open(t);
      await t.tap(find.bySemanticsLabel('RPE 8'));
      await t.pump();
      await t.tap(find.text('Start'));
      await t.pump();
      await t.tap(find.bySemanticsLabel('WEIGHT up'));
      await t.pump();
      await t.pumpWidget(_frame(const SizedBox()));
      await t.pump(const Duration(seconds: 20));
      LiveDraft.debugForget();
      await t.pumpWidget(
          _frame(LiveStrength(activityByName('weight_training')!)));
      await t.pump();
      await t.tap(find.text('Stop'));
      await t.pump();
      expect(_logged.single.holdSec, 20);
      expect(_logged.single.loadKg, 2.5);
      expect(_logged.single.rpe, 8);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('a hold ends with its session, never in the next one',
        (t) async {
      for (final next in [false, true]) {
        await _open(t);
        await t.tap(find.text('Start'));
        await _wait(t, 5);
        final stop = t.widget<BigButton>(find.widgetWithText(BigButton, 'Stop'));
        LiveDraft.clear();
        if (next) {
          LiveDraft.begin(activityByName('weight_training')!);
          LiveDraft.current!.put('hold_from', 7);
        }
        stop.onTap!();
        await t.pump();
        expect(find.text('Skip rest'), findsNothing, reason: 'nothing logged');
        await t.tap(find.text('Start'));
        await t.pump();
        expect(find.text('Stop'), findsNothing, reason: 'the workout is over');
        if (next) {
          expect(LiveDraft.current!.data['hold_from'], 7);
          expect(LiveDraft.current!.data['hold_entry'], isNull);
        }
        await t.pumpWidget(const SizedBox());
      }
    });

    testWidgets('changing exercise drops a running hold', (t) async {
      await _open(t, plan: ['plank', 'bench_press']);
      await t.tap(find.text('Start'));
      await t.pump();
      await _wait(t, 5);
      await t.tap(find.bySemanticsLabel('Next exercise'));
      await t.pump();
      expect(find.text('Stop'), findsNothing);
      expect(find.text('Start'), findsNothing, reason: 'a bench press has reps');
      expect(_logged, isEmpty);
    });

    testWidgets('opens at the last hold, never at reps from before holds',
        (t) async {
      await _open(t, history: {
        'plank': SetHistory(
            previous: LoggedSet('plank', 0, holdSec: 75, at: _at)),
      });
      await t.tap(find.textContaining('Log set '));
      await t.pump();
      expect(_logged.single.holdSec, 75);

      LiveDraft.clear();
      await t.pumpWidget(const SizedBox());
      await _open(t, history: {
        'plank': SetHistory(previous: LoggedSet('plank', 90, at: _at)),
      });
      expect(find.textContaining('90 reps'), findsOneWidget);
      await t.tap(find.textContaining('Log set '));
      await t.pump();
      expect(_logged.single.holdSec, 30);
    });
  });

  test('a loaded hold is not reps, volume or a lift', () {
    final hold = LoggedSet('plank', 0, loadKg: 20, holdSec: 60, at: _at);
    final log = StrengthLog(
        [hold, LoggedSet('bench_press', 5, loadKg: 60, at: _at)]);
    expect(strengthSetsToRows([hold]).single['reps'], isNull);
    expect(strengthSetsToRows([hold]).single['hold_sec'], 60);
    expect(log.volumeKg, 300);
    expect(log.repCount, 5);
    expect(log.topSet!.exerciseKey, 'bench_press');
    expect(StrengthLog([hold]).volumeKg, isNull);
    expect(StrengthLog([hold]).topSet, isNull);
    expect(oneRepMax(hold), isNull);
  });

  testWidgets('weighted holds are not summed up as "no load"', (t) async {
    for (final (kg, said) in [(20.0, findsNothing), (null, findsOneWidget)]) {
      await t.pumpWidget(_frame(ActivitySummary(
          key: ValueKey(kg),
          ActivityResult(activityByName('weight_training')!,
              start: _at,
              duration: const Duration(minutes: 5),
              strength: StrengthLog(
                  [LoggedSet('plank', 0, loadKg: kg, holdSec: 60, at: _at)])))));
      await t.pumpAndSettle();
      expect(find.text('Nothing was logged with a load'), said);
    }
  });

  test('progress keeps the longest hold, and old planks as reps', () {
    final e = strengthProgressFrom([
      _row(1, reps: 90),
      _row(2, hold: 60),
      _row(3, hold: 60, kg: 10),
      _row(4, hold: 45),
      _row(5),
    ]).single;
    expect(e.sessions, hasLength(4), reason: 'a set of nothing is dropped');
    expect(e.longestHold!.at.day, 2);
    expect(e.mostReps!.mostReps!.reps, 90);
    expect(e.heaviest, isNull);
    expect(e.mostVolume, isNull);
  });

  testWidgets('one exercise: the record in seconds', (t) async {
    t.view.physicalSize = const Size(1170, 6000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(_frame(ExerciseProgressScreen('plank',
        loader: ({exerciseKey}) async =>
            [_row(1, hold: 40), _row(2, hold: 70)])));
    await t.pump();
    await t.pump();
    expect(find.text('Longest hold'), findsWidgets);
    expect(find.text('70 s'), findsWidgets);
    expect(t.takeException(), isNull);
  });

  testWidgets('a hold is edited in seconds', (t) async {
    EditSetResult? got;
    await t.pumpWidget(_frame(Builder(
      builder: (c) => TextButton(
        onPressed: () async => got = await showEditSetDialog(c,
            set: LoggedSet('plank', 0, holdSec: 300, at: _at), setIndex: 1),
        child: const Text('open'),
      ),
    )));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '3601');
    await t.tap(find.text('Save'));
    await t.pump();
    expect(find.text('Must be 1–3600 seconds'), findsOneWidget);
    await t.enterText(find.byType(TextField), '310');
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(got!.holdSec, 310);
    expect(got!.reps, 0);
  });

  test('the database hands back holds: progress, last time and best',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'strength_hold.db';
    addTearDown(LocalDb.close);
    await (await LocalDb.instance).delete('strength_set');
    LoggedSet hold(int sec, int minute, {double? kg}) => LoggedSet('plank', 0,
        holdSec: sec, loadKg: kg, at: _at.add(Duration(minutes: minute)));
    await LocalDb.saveStrengthSets('h',
        strengthSetsToRows([hold(90, 0), hold(60, 2, kg: 20), hold(45, 4)]));

    final e = strengthProgressFrom(await LocalDb.strengthProgressRows()).single;
    expect(e.longestHold!.longestHold!.holdSec, 90);
    final h = (await loadSetHistory())['plank']!;
    expect(h.previous!.holdSec, 45);
    expect(h.best!.holdSec, 90, reason: 'the longest, not the heaviest');
  });
}

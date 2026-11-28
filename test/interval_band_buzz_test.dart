// Interval workouts: the band buzzes at every work/rest change, the setup
// screen offers the usual plans and opens on the last one you ran. The timer
// itself is older and has its own tests; these hold what was added to it.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/activity/setup.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    );

Future<void> _prefs(Map<String, Object> values) async {
  SharedPreferences.setMockInitialValues(values);
  await Prefs.ensureLoaded();
  await Prefs.reload();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('plans', () {
    test('every preset is a plan the steppers could have made', () {
      for (final (w, r, n) in kIntervalPresets) {
        expect(parseIntervalPlan('$w,$r,$n'), (w, r, n));
      }
    });

    test('a stored plan that makes no sense is ignored', () {
      for (final bad in [
        '', '45', '45,30', '45,30,8,1', 'a,b,c', '4,30,8', '45,4,8',
        '45,30,0', '45,30,100', '1000,30,8', '-45,30,8',
      ]) {
        expect(parseIntervalPlan(bad), isNull, reason: bad);
      }
      expect(parseIntervalPlan('45,30,8'), (45, 30, 8));
    });
  });

  group('the band buzz at a phase change', () {
    final a = activityByName('crossfit')!;

    Future<void> run(WidgetTester t, ActivityHost host, {bool? buzzOn}) async {
      t.view.physicalSize = const Size(390 * 3, 2200 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      addTearDown(LiveDraft.clear);
      LiveDraft.begin(a, workSec: 2, restSec: 1, rounds: 4);
      await t.pumpWidget(_frame(liveFor(a, weightKg: 72.4, host: host, intervalBuzz: buzzOn)));
      await t.pump();
    }

    Future<void> seconds(WidgetTester t, int n) async {
      for (var i = 0; i < n; i++) {
        await t.pump(const Duration(seconds: 1));
      }
    }

    testWidgets('once per change, on by default', (t) async {
      await _prefs({});
      var buzzes = 0;
      await run(t, ActivityHost(buzz: () async => buzzes++));
      await seconds(t, 1);
      expect(buzzes, 0, reason: 'mid-phase: nothing');
      await seconds(t, 1); // 2 s of work done: work -> rest
      expect(buzzes, 1);
      await seconds(t, 1); // 1 s of rest done: rest -> work
      expect(buzzes, 2);
      await seconds(t, 2);
      expect(buzzes, 3);
    });

    testWidgets('never when the user turned it off', (t) async {
      await _prefs({Prefs.intervalBuzz: false});
      var buzzes = 0;
      await run(t, ActivityHost(buzz: () async => buzzes++));
      await seconds(t, 6);
      expect(buzzes, 0);
    });

    testWidgets('the switch chosen on setup wins over what storage says',
        (t) async {
      // Off on setup, but storage still says on (a save that never landed).
      await _prefs({Prefs.intervalBuzz: true});
      var off = 0;
      await run(t, ActivityHost(buzz: () async => off++), buzzOn: false);
      await seconds(t, 6);
      expect(off, 0);
    });

    testWidgets('on from setup buzzes even if storage says off', (t) async {
      await _prefs({Prefs.intervalBuzz: false});
      var on = 0;
      await run(t, ActivityHost(buzz: () async => on++), buzzOn: true);
      await seconds(t, 2);
      expect(on, 1);
    });

    testWidgets('not while the session is paused', (t) async {
      await _prefs({});
      var buzzes = 0;
      await run(t, ActivityHost(buzz: () async => buzzes++));
      LiveDraft.current!.setPaused(true);
      await seconds(t, 6);
      expect(buzzes, 0, reason: 'a paused interval does not flip, so no cue');
    });

    testWidgets('a buzz that fails changes nothing about the timer',
        (t) async {
      await _prefs({});
      await run(t, ActivityHost(buzz: () async => throw StateError('no link')));
      await seconds(t, 4);
      expect(t.takeException(), isNull);
      expect((LiveDraft.current!.data['interval'] as Map)['round'], isNotNull);
    });

    testWidgets('no host buzz (a preview, a test) is simply silent', (t) async {
      await _prefs({});
      await run(t, ActivityHost.none);
      await seconds(t, 4);
      expect(t.takeException(), isNull);
    });
  });

  group('the setup screen', () {
    final hiit = activityByName('hiit')!;

    Future<void> open(WidgetTester t) async {
      t.view.physicalSize = const Size(390 * 3, 2600 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      addTearDown(LiveDraft.clear);
      await t.pumpWidget(_frame(ActivitySetup(hiit, key: UniqueKey())));
      await t.pump();
    }

    testWidgets('opens on the last plan, else on 45 / 30 / 8', (t) async {
      await _prefs({});
      await open(t);
      expect(find.text('45s'), findsOneWidget);
      expect(find.text('30s'), findsOneWidget);
      expect(find.text('8'), findsOneWidget);

      await _prefs({Prefs.intervalLast: '40,20,6'});
      await open(t);
      expect(find.text('40s'), findsOneWidget);
      expect(find.text('20s'), findsOneWidget);
      expect(find.text('6'), findsOneWidget);

      await _prefs({Prefs.intervalLast: 'garbage'});
      await open(t);
      expect(find.text('45s'), findsOneWidget);
    });

    testWidgets('a preset fills the steppers, and the chip shows it is on',
        (t) async {
      await _prefs({});
      await open(t);
      await t.tap(find.text('20s / 10s × 8'));
      await t.pump();
      expect(find.text('20s'), findsWidgets);
      expect(find.text('10s'), findsOneWidget);
      expect(find.text('8'), findsOneWidget);
      expect(find.text('45s'), findsNothing);
    });

    testWidgets('the band toggle is on, flips, and is remembered', (t) async {
      await _prefs({});
      await open(t);
      expect(Prefs.getBool(Prefs.intervalBuzz, true), isTrue);
      await t.tap(find.text('Buzz my band'));
      await t.pump();
      expect(Prefs.getBool(Prefs.intervalBuzz, true), isFalse);
      await t.tap(find.text('Buzz my band'));
      await t.pump();
      expect(Prefs.getBool(Prefs.intervalBuzz, true), isTrue);
    });

    testWidgets('starting remembers the plan', (t) async {
      await _prefs({});
      await open(t);
      await t.tap(find.text('60s / 60s × 10'));
      await t.pump();
      await t.tap(find.text('Start'));
      await t.pump();
      expect(Prefs.getString(Prefs.intervalLast, ''), '60,60,10');
    });
  });
}

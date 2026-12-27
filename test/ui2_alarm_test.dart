// The band alarm screen's one piece of real logic left in the screen itself:
// the mapping that decides what it is allowed to claim about confirmation.
// (The single next-occurrence picker — and its `nextAt` arithmetic — is gone;
// the weekly schedule in state/alarm_schedule.dart is now the only thing that
// arms the band, and its occurrence math is tested there, with no widget tree
// needed.)
//
// The screen is otherwise a rendering of AppState, and its layout is covered
// by the profile goldens.

import 'package:clock/clock.dart';
import 'package:flutter/cupertino.dart' show CupertinoDatePicker;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/ui2/profile/alarm.dart';

void main() {
  group('what the screen may claim', () {
    test('an unconfirmed alarm never says it will fire', () {
      // The band confirms separately (event 56) and might never do so; after a
      // relaunch there is no live confirmation at all, only the epoch on disk.
      for (final s in [AlarmArmState.unknown, AlarmArmState.pending]) {
        final view = AlarmScreenView(state: s, armedAt: DateTime(2026, 8, 22));
        expect(AlarmScreenView.stateLabel(s), isNot(contains('Confirmed')));
        expect(view.state, s);
      }
      expect(AlarmScreenView.stateLabel(AlarmArmState.confirmed),
          contains('Confirmed'));
    });
  });

  group('a fired alarm', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    Future<void> pump(WidgetTester t, DateTime now) => t.pumpWidget(
        MaterialApp(
            home: AlarmScreenView(
                firedAt: DateTime(2026, 8, 22, 6, 30), now: now)));

    testWidgets('says it fired for the rest of that day', (t) async {
      // the next alarm is armed the moment this one fires, so without this
      // the row just swaps times and a real fire reads like a fault
      await pump(t, DateTime(2026, 8, 22, 9));
      expect(find.text('Fired at 06:30'), findsOneWidget);
    });

    testWidgets('and not the day after', (t) async {
      await pump(t, DateTime(2026, 8, 23, 9));
      expect(find.textContaining('Fired at'), findsNothing);
    });
  });

  group('the alarm screen', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    testWidgets('an alarm that passed earlier today is not later today',
        (t) async {
      // band out of range, so the spent epoch is still armed at 09:00
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              armedAt: DateTime(2026, 8, 22, 7, 30),
              state: AlarmArmState.confirmed,
              now: DateTime(2026, 8, 22, 9))));
      expect(find.textContaining('In the past'), findsOneWidget);
      expect(find.text('Later today'), findsNothing);
    });

    testWidgets('one still ahead today is', (t) async {
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              armedAt: DateTime(2026, 8, 22, 21),
              state: AlarmArmState.confirmed,
              now: DateTime(2026, 8, 22, 9))));
      expect(find.text('Later today'), findsOneWidget);
    });
  });

  group('a band alarm the list no longer has', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    Future<void> pump(WidgetTester t, {required bool enabled}) =>
        t.pumpWidget(MaterialApp(
            home: AlarmScreenView(
                armedAt: DateTime(2026, 8, 22, 21),
                state: AlarmArmState.confirmed,
                now: DateTime(2026, 8, 22, 9),
                alarms: [
              AlarmItem(
                  id: 'a',
                  hour: 21,
                  minute: 0,
                  weekdaysMask: kAlarmWeekendsMask,
                  enabled: enabled)
            ])));

    testWidgets('is called old once it is turned off', (t) async {
      await pump(t, enabled: false);
      expect(find.text('The band still has an old alarm'), findsOneWidget);
      expect(find.text('The band has this alarm'), findsNothing);
    });

    testWidgets('is not while it is on', (t) async {
      await pump(t, enabled: true);
      expect(find.text('The band still has an old alarm'), findsNothing);
      // Confirmed is said once, by the pill; no card repeats it.
      expect(find.text('Confirmed'), findsOneWidget);
      expect(find.text('The band has this alarm'), findsNothing);
    });
  });

  group('the home door', () {
    // The time follows the user's clock format; pin the 24-hour one.
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    // A fixed clock: whether the alarm is still ahead is relative to now.
    Future<void> pump(WidgetTester t, DateTime? at, AlarmArmState s,
            {DateTime? now}) =>
        t.pumpWidget(MaterialApp(
            home: Scaffold(
                body: Builder(
                    builder: (c) => alarmDoor(c, at, s,
                        now: now ?? DateTime(2026, 8, 21, 22))))));

    testWidgets('no alarm offers to set one', (t) async {
      await pump(t, null, AlarmArmState.none);
      expect(find.text('Set an alarm'), findsOneWidget);
    });

    testWidgets('an armed alarm shows its day, time and real state',
        (t) async {
      // 2026-08-22 is a Saturday.
      await pump(t, DateTime(2026, 8, 22, 7, 30), AlarmArmState.unknown);
      expect(find.text('Sat 07:30 · Not confirmed'), findsOneWidget);
    });

    testWidgets('a spent alarm says so instead of passing as the next one',
        (t) async {
      // Fired (or missed) while the link was down: the epoch is still saved.
      await pump(t, DateTime(2026, 8, 22, 7, 30), AlarmArmState.confirmed,
          now: DateTime(2026, 8, 22, 9));
      expect(find.textContaining('Confirmed'), findsNothing);
      expect(find.textContaining('Sat 07:30 · In the past'), findsOneWidget);
    });
  });

  group('the at-a-glance tile', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    Future<void> pump(WidgetTester t, DateTime? at, AlarmArmState s,
            {DateTime? now}) =>
        t.pumpWidget(MaterialApp(
            home: Scaffold(
                body: Builder(
                    builder: (c) => alarmGlanceCard(c, at, s,
                        now: now ?? DateTime(2026, 8, 21, 22))))));

    testWidgets('no alarm says it is not set', (t) async {
      await pump(t, null, AlarmArmState.none);
      expect(find.text('Not set'), findsOneWidget);
      expect(find.text('Set an alarm'), findsOneWidget);
    });

    testWidgets('an armed alarm shows its time, day and real state',
        (t) async {
      await pump(t, DateTime(2026, 8, 22, 7, 30), AlarmArmState.unknown);
      expect(find.text('07:30'), findsOneWidget);
      expect(find.text('Tomorrow · Not confirmed'), findsOneWidget);
    });

    testWidgets('a spent alarm does not pass as the next one', (t) async {
      await pump(t, DateTime(2026, 8, 22, 7, 30), AlarmArmState.confirmed,
          now: DateTime(2026, 8, 22, 9));
      expect(find.textContaining('Confirmed'), findsNothing);
      expect(find.text('Fired or missed'), findsOneWidget);
    });

    // Home rebuilds only on new data or a changed alarm. With the band out of
    // range neither comes, so the tile has to notice the time passing itself.
    testWidgets('turns to fired or missed when the alarm passes on screen',
        (t) async {
      final at = clock.now().add(const Duration(minutes: 5));
      await t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: Builder(
                  builder: (c) =>
                      alarmGlanceCard(c, at, AlarmArmState.confirmed)))));
      expect(find.textContaining('Confirmed'), findsOneWidget);

      await t.pump(const Duration(minutes: 6));
      expect(find.textContaining('Confirmed'), findsNothing);
      expect(find.text('Fired or missed'), findsOneWidget);
    });
  });
  group('the test buzz', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    // The app gets no signal when the strap stops buzzing, so the confirmation
    // may only say the command was sent, and repeat taps must not queue one
    // 4-second snackbar each and keep "buzzing" on screen long after the band
    // has stopped.
    testWidgets('says the buzz was sent, once, however often it is tapped',
        (t) async {
      final now = DateTime(2026, 8, 22, 9);
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              armedAt: DateTime(2026, 8, 23, 6, 30),
              state: AlarmArmState.confirmed,
              connected: true,
              now: now,
              onTest: () async {})));
      final button = find.text('Test the buzz');
      await t.ensureVisible(button);
      for (var i = 0; i < 3; i++) {
        await t.tap(button);
        await t.pump();
      }
      await t.pump(const Duration(milliseconds: 750));
      expect(find.text('Buzz sent to the band'), findsOneWidget);
      expect(find.textContaining('Buzzing'), findsNothing);
      // One snackbar's lifetime later nothing is left waiting in the queue.
      await t.pump(const Duration(seconds: 5));
      await t.pump(const Duration(seconds: 1));
      expect(find.text('Buzz sent to the band'), findsNothing);
    });

    testWidgets('a result that lands while the last one is leaving replaces it',
        (t) async {
      // Tap, let the message show, tap again (its exit starts), and tap a
      // third time mid-exit: only the latest may follow, not a queue of two.
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              armedAt: DateTime(2026, 8, 23, 6, 30),
              state: AlarmArmState.confirmed,
              connected: true,
              now: DateTime(2026, 8, 22, 9),
              onTest: () async {})));
      final button = find.text('Test the buzz');
      await t.ensureVisible(button);
      Future<void> step(int ms) async {
        for (var i = 0; i < ms ~/ 50; i++) {
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      await t.tap(button);
      await step(1000);
      await t.tap(button);
      await step(50);
      await t.tap(button);
      await step(1000);
      // The latest message is up, alone.
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('Buzz sent to the band'), findsOneWidget);
      // One message's enter, 4 s on screen and exit, with a second of slack;
      // a second queued message would still be showing here.
      await step(6000);
      expect(find.text('Buzz sent to the band'), findsNothing);
    });

    testWidgets('turning every alarm off asks first', (t) async {
      var offs = 0;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              armedAt: DateTime(2026, 8, 23, 6, 30),
              state: AlarmArmState.confirmed,
              connected: true,
              now: DateTime(2026, 8, 22, 9),
              onDisableAll: () async => offs++)));
      final button = find.text('Turn off all alarms');
      await t.ensureVisible(button);
      await t.pumpAndSettle();
      await t.tap(button);
      await t.pumpAndSettle();
      await t.tap(find.text('Keep them'));
      await t.pumpAndSettle();
      expect(offs, 0);
      await t.tap(button);
      await t.pumpAndSettle();
      await t.tap(find.text('Turn off all'));
      await t.pumpAndSettle();
      expect(offs, 1);
    });

    testWidgets('the fall-back-asleep row shows only with an alarm on',
        (t) async {
      await t.binding.setSurfaceSize(const Size(800, 3000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      var taps = 0;
      Future<void> pump(List<AlarmItem> alarms) => t.pumpWidget(
          MaterialApp(
              home: AlarmScreenView(
                  connected: true,
                  alarms: alarms,
                  onToggleBackToSleep: () async => taps++)));
      const row = 'Buzz again if my heart rate drops back to sleep level';
      await pump(const [
        AlarmItem(
            id: 'a1',
            hour: 6,
            minute: 30,
            weekdaysMask: kAlarmEveryDayMask,
            enabled: false),
      ]);
      expect(find.text(row), findsNothing);
      await pump(const [
        AlarmItem(
            id: 'a1',
            hour: 6,
            minute: 30,
            weekdaysMask: kAlarmEveryDayMask,
            enabled: true),
      ]);
      await t.tap(find.text(row));
      await t.pump();
      expect(taps, 1);
    });
  });

  group('multi-alarm screen and editor', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    testWidgets('lists recurring and one-time alarms with labels and toggles',
        (t) async {
      String? toggledId;
      bool? toggledTo;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  label: 'Work',
                  smartWindowMinutes: 15,
                ),
                AlarmItem(
                  id: 'a2',
                  hour: 5,
                  minute: 15,
                  weekdaysMask: kAlarmOneTime,
                  onceDate: '2026-12-16',
                  label: 'Flight',
                ),
              ],
              onToggleAlarm: (id, on) async {
                toggledId = id;
                toggledTo = on;
              })));
      expect(find.text('Alarms'), findsOneWidget);
      expect(find.text('06:30'), findsOneWidget);
      expect(find.text('Work · Weekdays'), findsOneWidget);
      expect(find.text('Smart wake · 15 min'), findsOneWidget);
      expect(find.text('05:15'), findsOneWidget);
      expect(find.textContaining('Flight · One-time'), findsOneWidget);
      expect(find.text('Add alarm'), findsOneWidget);

      await t.tap(find.bySemanticsLabel('06:30 · On'));
      await t.pump();
      expect(toggledId, 'a1');
      expect(toggledTo, isFalse);
    });

    testWidgets('empty state shows Add alarm and allows offline editing',
        (t) async {
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: false,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [])));
      expect(find.text('The band is not connected'), findsOneWidget);
      expect(find.text('Add alarm'), findsOneWidget);
    });

    testWidgets('editor creates a recurring multi-day alarm or a one-time alarm',
        (t) async {
      AlarmItem? saved;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [],
              onSaveAlarm: (a) async => saved = a)));

      // Open editor and switch to Weekends + Smart wake 30 min + label.
      await t.tap(find.text('Add alarm'));
      await t.pumpAndSettle();
      expect(find.text('New alarm'), findsOneWidget);
      await t.tap(find.text('Weekends'));
      await t.pump();
      await t.ensureVisible(find.text('30 min'));
      await t.tap(find.text('30 min'));
      await t.pump();
      await t.ensureVisible(find.byType(TextField));
      await t.enterText(find.byType(TextField), 'Sleep in');
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.isRecurring, isTrue);
      expect(saved!.weekdaysMask, kAlarmWeekendsMask);
      expect(saved!.smartWindowMinutes, 30);
      expect(saved!.label, 'Sleep in');

      // Open editor again and switch to One-time.
      saved = null;
      await t.tap(find.text('Add alarm'));
      await t.pumpAndSettle();
      await t.tap(find.text('One-time'));
      await t.pump();
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.isOneTime, isTrue);
      expect(saved!.weekdaysMask, kAlarmOneTime);
      expect(saved!.onceDate, '2026-12-15');
    });

    testWidgets('smart wake window offers 15/30/45/60 and saves 60',
        (t) async {
      AlarmItem? saved;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [],
              onSaveAlarm: (a) async => saved = a)));

      await t.tap(find.text('Add alarm'));
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('60 min'));
      expect(find.text('60 min'), findsOneWidget);
      await t.tap(find.text('60 min'));
      await t.pump();
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.smartWindowMinutes, 60);
    });

    testWidgets(
        'a recurring alarm with a window loses it when made one-time',
        (t) async {
      // The chips vanish on One-time; the saved value must drop to 0 too,
      // or the row would claim a window the detector never uses.
      AlarmItem? saved;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  smartWindowMinutes: 60,
                ),
              ],
              onSaveAlarm: (a) async => saved = a)));

      await t.tap(find.text('06:30'));
      await t.pumpAndSettle();
      await t.tap(find.text('One-time'));
      await t.pump();
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.isOneTime, isTrue);
      expect(saved!.smartWindowMinutes, 0);
    });

    testWidgets('one-time alarm editor explains why smart wake is missing',
        (t) async {
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [])));

      await t.tap(find.text('Add alarm'));
      await t.pumpAndSettle();
      await t.tap(find.text('One-time'));
      await t.pump();
      // No chips, but the reason is on the sheet instead of silence.
      expect(find.text('60 min'), findsNothing);
      expect(
          find.textContaining('Smart Wake is for recurring alarms.'),
          findsOneWidget);
    });

    testWidgets(
        'armed alarm with a window shows its interval, not just a tag',
        (t) async {
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: AlarmScreenView(
              connected: true,
              armedAt: DateTime(2026, 12, 15, 6, 30),
              state: AlarmArmState.confirmed,
              now: DateTime(2026, 12, 14, 21),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  smartWindowMinutes: 30,
                ),
              ])));
      // The armed card names the window: 06:00 – 06:30, between the
      // wake time and the window length — not just the tag. Confirmed arm:
      // the note may repeat that the alarm still fires at the wake time.
      const note = 'Smart Wake · 06:00 – 06:30 · may buzz early in light '
          'sleep and still fires at the wake time.';
      expect(find.text(note), findsOneWidget);
    });

    testWidgets('an elapsed arm keeps the interval only, no future promise',
        (t) async {
      // The epoch is behind now (it fired or was missed while offline);
      // prior confirmation does not make it fire again.
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: AlarmScreenView(
              connected: true,
              armedAt: DateTime(2026, 12, 14, 6, 30),
              state: AlarmArmState.confirmed,
              now: DateTime(2026, 12, 14, 21),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  smartWindowMinutes: 30,
                ),
              ])));
      expect(find.text('Smart Wake · 06:00 – 06:30'), findsOneWidget);
      expect(find.textContaining('still fires at the wake time'), findsNothing);
    });

    testWidgets('an unconfirmed arm shows the interval, not the promise',
        (t) async {
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: AlarmScreenView(
              connected: true,
              armedAt: DateTime(2026, 12, 15, 6, 30),
              state: AlarmArmState.unknown,
              now: DateTime(2026, 12, 14, 21),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  smartWindowMinutes: 30,
                ),
              ])));
      expect(find.text('Smart Wake · 06:00 – 06:30'), findsOneWidget);
      expect(find.textContaining('still fires at the wake time'), findsNothing);
    });

    testWidgets('the note drops the promise when the wake time passes',
        (t) async {
      // The screen can stay open across the wake time while disconnected;
      // the tick must drop the note's promise without any other rebuild.
      // `clock.now()` is the wall clock here (the test only rounds it down to
      // the minute), so the alarm must not be limited to weekdays — on a
      // weekend the armed instant would fall on a day the mask excludes and
      // the note would never render.
      final now = clock.now();
      final armed = DateTime(now.year, now.month, now.day, now.hour, now.minute)
          .add(const Duration(minutes: 2));
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: AlarmScreenView(
              connected: true,
              armedAt: armed,
              state: AlarmArmState.confirmed,
              alarms: [
                AlarmItem(
                  id: 'a1',
                  hour: armed.hour,
                  minute: armed.minute,
                  weekdaysMask: kAlarmEveryDayMask,
                  smartWindowMinutes: 30,
                ),
              ])));
      expect(find.textContaining('may buzz early'), findsOneWidget);

      await t.pump(const Duration(minutes: 3));
      expect(find.textContaining('may buzz early'), findsNothing);
      expect(find.textContaining('Smart Wake · '), findsOneWidget);
    });

    testWidgets('armed alarm without a smart wake window shows no interval',
        (t) async {
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: AlarmScreenView(
              connected: true,
              armedAt: DateTime(2026, 12, 15, 6, 30),
              state: AlarmArmState.confirmed,
              now: DateTime(2026, 12, 14, 21),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                ),
              ])));
      expect(find.textContaining('Smart Wake ·'), findsNothing);
    });

    testWidgets('german alarm screen and editor read in german', (t) async {
      // Same screen under the real German catalogue: the title, the hint and
      // the one-time line must not fall back to English.
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('de'),
          home: AlarmScreenView(
              connected: true,
              armedAt: DateTime(2026, 12, 15, 6, 30),
              state: AlarmArmState.confirmed,
              now: DateTime(2026, 12, 14, 21),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  smartWindowMinutes: 30,
                ),
              ])));
      expect(find.textContaining('Smart Wake · 06:00 – 06:30'),
          findsOneWidget);
      expect(find.textContaining('vibriert früher im Leichtschlaf'),
          findsOneWidget);

      await t.tap(find.text('06:30'));
      await t.pumpAndSettle();
      expect(find.text('Smart Wake'), findsOneWidget);
      expect(
          find.textContaining('Vibriert im Leichtschlaf früher'),
          findsOneWidget);
      await t.tap(find.text('Einmalig'));
      await t.pump();
      expect(find.textContaining('Smart Wake gibt es nur bei wiederkehrenden'),
          findsOneWidget);
    });

    testWidgets('shows same-day note when two alarms share a day', (t) async {
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 5), // Monday 05:00
              alarms: const [
                AlarmItem(
                    id: 'a1',
                    hour: 6,
                    minute: 30,
                    weekdaysMask: kAlarmWeekdaysMask),
                AlarmItem(
                    id: 'a2',
                    hour: 14,
                    minute: 0,
                    weekdaysMask: kAlarmOneTime,
                    onceDate: '2026-12-14'),
              ])));
      expect(find.textContaining('holds one alarm at a time'), findsOneWidget);
    });

    testWidgets('editing a disabled alarm preserves enabled=false', (t) async {
      AlarmItem? saved;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [
                AlarmItem(
                  id: 'paused',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  label: 'Old',
                  enabled: false,
                ),
              ],
              onSaveAlarm: (a) async => saved = a)));

      await t.tap(find.text('06:30'));
      await t.pumpAndSettle();
      await t.ensureVisible(find.byType(TextField));
      await t.enterText(find.byType(TextField), 'Renamed');
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.label, 'Renamed');
      expect(saved!.enabled, isFalse);
      expect(find.text('Alarm sent to the band'), findsNothing);
    });

    testWidgets('a new time on a disabled alarm switches it on', (t) async {
      AlarmItem? saved;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [
                AlarmItem(
                  id: 'spent',
                  hour: 7,
                  minute: 0,
                  weekdaysMask: kAlarmOneTime,
                  onceDate: '2026-12-14',
                  enabled: false,
                ),
              ],
              onSaveAlarm: (a) async => saved = a)));

      await t.tap(find.text('07:00'));
      await t.pumpAndSettle();
      t
          .widget<CupertinoDatePicker>(find.byType(CupertinoDatePicker))
          .onDateTimeChanged(DateTime(2000, 1, 15, 6, 30));
      await t.pump();
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();

      expect(saved!.enabled, isTrue);
      expect(saved!.minute, 30);
      expect(saved!.onceDate, '2026-12-15');
      expect(find.text('Alarm sent to the band'), findsOneWidget);
    });

    // A spent alarm shows its next day, not the stored one.
    for (final (stored, shown) in [
      ('2026-12-16', '2026-12-16'),
      ('2026-12-10', '2026-12-15'),
    ]) {
      testWidgets('confirming the shown date leaves an off alarm off ($stored)',
          (t) async {
        AlarmItem? saved;
        await t.pumpWidget(MaterialApp(
            home: AlarmScreenView(
                connected: true,
                now: DateTime(2026, 12, 14, 9),
                alarms: [
                  AlarmItem(
                    id: 'off',
                    hour: 7,
                    minute: 0,
                    weekdaysMask: kAlarmOneTime,
                    onceDate: stored,
                    enabled: false,
                  ),
                ],
                onSaveAlarm: (a) async => saved = a)));

        await t.tap(find.text('07:00'));
        await t.pumpAndSettle();
        await t.ensureVisible(find.text('Date'));
        await t.tap(find.text('Date'));
        await t.pumpAndSettle();
        await t.tap(find.text('OK'));
        await t.pumpAndSettle();
        await t.ensureVisible(find.text('Save'));
        await t.tap(find.text('Save'));
        await t.pumpAndSettle();

        expect(saved!.onceDate, shown);
        expect(saved!.enabled, isFalse);
      });
    }

    testWidgets('failed swipe-to-delete keeps row intact without crashing',
        (t) async {
      var attempts = 0;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  label: 'Work',
                ),
              ],
              onDeleteAlarm: (_) async {
                attempts++;
                throw Exception('Band busy');
              })));

      await t.drag(find.text('06:30'), const Offset(-400, 0));
      await t.pumpAndSettle();
      await t.tap(find.text('Remove'));
      await t.pumpAndSettle();

      expect(attempts, 1);
      expect(find.text('06:30'), findsOneWidget);
      expect(find.text('Band busy'), findsOneWidget);
    });

    testWidgets('date picker clamps stored one-time date > 365 days ahead',
        (t) async {
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
        connected: true,
        now: DateTime(2026, 12, 17, 9),
        alarms: const [
          AlarmItem(
            id: 'far_once',
            hour: 7,
            minute: 30,
            weekdaysMask: kAlarmOneTime,
            onceDate: '2028-06-01', // > 365 days ahead of 2026-12-17
            enabled: true,
          ),
        ],
        onSaveAlarm: (_) async {},
      )));

      await t.tap(find.text('07:30'));
      await t.pumpAndSettle();
      await t.tap(find.text('Date'));
      await t.pumpAndSettle();

      // Picker opened without asserting initialDate <= lastDate.
      expect(find.byType(DatePickerDialog), findsOneWidget);
    });

    testWidgets('editor validates one-time save against live clock',
        (t) async {
      var current = DateTime(2026, 12, 17, 7, 29);
      AlarmItem? saved;
      await withClock(Clock(() => current), () async {
        await t.pumpWidget(MaterialApp(
            home: AlarmScreenView(
          connected: true,
          alarms: const [
            AlarmItem(
              id: 'once_730',
              hour: 7,
              minute: 30,
              weekdaysMask: kAlarmOneTime,
              onceDate: '2026-12-17',
              enabled: true,
            ),
          ],
          onSaveAlarm: (a) async => saved = a,
        )));

        // Open editor while 07:30 is still ahead (07:29).
        await t.tap(find.text('07:30'));
        await t.pumpAndSettle();

        // Advance clock past 07:30 before tapping Save.
        current = DateTime(2026, 12, 17, 7, 31);
        await t.tap(find.text('Save'));
        await t.pumpAndSettle();

        expect(saved, isNull);
        expect(find.text('Pick a time that is still ahead'), findsOneWidget);
      });
    });

    testWidgets(
        'spent disabled one-time alarm earlier today drops Today suffix',
        (t) async {
      await withClock(Clock.fixed(DateTime(2026, 12, 17, 14, 0)), () async {
        await t.pumpWidget(const MaterialApp(
            home: AlarmScreenView(
          connected: true,
          alarms: [
            AlarmItem(
              id: 'spent_today',
              hour: 7,
              minute: 0,
              weekdaysMask: kAlarmOneTime,
              onceDate: '2026-12-17',
              enabled: false,
            ),
            AlarmItem(
              id: 'ahead_today',
              hour: 18,
              minute: 0,
              weekdaysMask: kAlarmOneTime,
              onceDate: '2026-12-17',
              enabled: true,
            ),
          ],
        )));

        expect(find.text('One-time'), findsOneWidget);
        expect(find.text('One-time · Today'), findsOneWidget);
      });
    });
  });
}

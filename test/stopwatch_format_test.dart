// The stopwatch display and lap splits are pure; pin them so the readout and
// the per-lap times can't quietly drift.

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:openstrap_edge/ui2/activity/stopwatch.dart'
    show StopwatchScreen, formatStopwatch, lapSplits;

void main() {
  group('formatStopwatch', () {
    test('zero', () => expect(formatStopwatch(Duration.zero), '00:00.00'));

    test('sub-minute with centiseconds', () {
      expect(
        formatStopwatch(const Duration(seconds: 9, milliseconds: 870)),
        '00:09.87',
      );
    });

    test('centiseconds truncate, not round', () {
      expect(formatStopwatch(const Duration(milliseconds: 1999)), '00:01.99');
    });

    test('minutes and seconds', () {
      expect(
        formatStopwatch(const Duration(minutes: 12, seconds: 5)),
        '12:05.00',
      );
    });

    test('gains an hours field past 1 h', () {
      expect(
        formatStopwatch(const Duration(hours: 1, minutes: 2, seconds: 3)),
        '1:02:03.00',
      );
    });
  });

  group('lapSplits', () {
    test('empty', () => expect(lapSplits(const []), isEmpty));

    test('first split is the first mark; the rest are differences', () {
      final marks = [
        const Duration(seconds: 30),
        const Duration(seconds: 70),
        const Duration(seconds: 75),
      ];
      expect(lapSplits(marks), [
        const Duration(seconds: 30),
        const Duration(seconds: 40),
        const Duration(seconds: 5),
      ]);
    });
  });

  testWidgets('short screen at 3x text does not overflow', (t) async {
    t.view.physicalSize = const Size(320, 360);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (c, w) => MediaQuery(
          data: MediaQuery.of(c).copyWith(textScaler: const TextScaler.linear(3)),
          child: w!),
      home: const StopwatchScreen(),
    ));
    await t.pump();
    expect(t.takeException(), isNull);
  });

  testWidgets('time the phone spent asleep counts', (t) async {
    var now = DateTime(2026, 12, 14, 9);
    await withClock(Clock(() => now), () async {
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const StopwatchScreen(),
      ));
      await t.tap(find.text('Start'));
      await t.pump(const Duration(milliseconds: 400));
      now = now.add(const Duration(minutes: 20));
      await t.tap(find.text('Stop'));
      await t.pump(const Duration(milliseconds: 400));
      expect(find.text('20:00.00'), findsOneWidget);
      now = now.add(const Duration(minutes: 5));
      await t.pump();
      expect(find.text('20:00.00'), findsOneWidget);
    });
  });

  testWidgets('start ticks the clock; leaving the screen stops the ticker',
      (t) async {
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const StopwatchScreen(),
    ));
    await t.tap(find.text('Start'));
    await t.pump(const Duration(milliseconds: 100));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text('00:00.00'), findsNothing);
    await t.pumpWidget(const SizedBox());
    expect(t.takeException(), isNull);
  });
}

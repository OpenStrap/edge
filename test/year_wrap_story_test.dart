import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/yearwrap/year_cards.dart';
import 'package:openstrap_edge/ui2/yearwrap/year_data.dart';
import 'package:openstrap_edge/ui2/yearwrap/year_story.dart';

YearWrap _wrap({double? kg = 446510, int run = 163, int days = 362}) => YearWrap(
      window: (year: 2026, open: true),
      first: DateTime(2026, 12, 29 - days),
      last: DateTime(2026, 12, 28),
      daysToGo: 3,
      steps: 12308775,
      bestSteps: 31204,
      bestDay: DateTime(2026, 9, 12),
      liftedKg: kg,
      liftDays: 102,
      run: run,
      sleepHours: 2671,
      line: [for (var i = 0; i < days; i++) (steps: .6, sleep: i / days)],
    );

Future<void> _pump(WidgetTester t, YearWrap wrap,
    {String lang = 'en',
    Size size = const Size(390, 844),
    bool still = false}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    locale: Locale(lang),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    builder: (c, child) => MediaQuery(
        data: MediaQuery.of(c).copyWith(
            disableAnimations: still, textScaler: const TextScaler.linear(2)),
        child: child!),
    home: YearStory(wrap, art: const YearArt()),
  ));
  await t.pump();
}

void main() {
  testWidgets('plays through every card by itself and stops on the last',
      (t) async {
    await _pump(t, _wrap());
    expect(find.text('3 days to go'), findsOneWidget);
    for (final (secs, label) in [
      (5, 'steps'),
      (6, 'kg lifted'),
      (7, 'hours asleep'),
      (7, null),
    ]) {
      await t.pump(Duration(milliseconds: secs * 1000 + 50));
      await t.pump();
      if (label != null) expect(find.text(label), findsOneWidget);
    }
    expect(find.text('Share'), findsOneWidget);
    await t.pumpAndSettle();
    expect(find.text('Share'), findsOneWidget);
  });

  testWidgets('tap right goes on, tap left goes back', (t) async {
    await _pump(t, _wrap());
    await t.tapAt(const Offset(300, 420));
    await t.pump();
    expect(find.text('steps'), findsOneWidget);
    await t.tapAt(const Offset(40, 420));
    await t.pump();
    expect(find.text('3 days to go'), findsOneWidget);
  });

  testWidgets('a tap right on the last card stays there', (t) async {
    await _pump(t, _wrap(), still: true);
    for (var i = 0; i < 8; i++) {
      await t.tapAt(const Offset(300, 420));
      await t.pump();
    }
    expect(find.text('Share'), findsOneWidget);
  });

  testWidgets('a new text size does not restart a held card', (t) async {
    await _pump(t, _wrap());
    await t.pump(const Duration(seconds: 4));
    final g = await t.startGesture(const Offset(300, 420));
    await t.pump(const Duration(seconds: 1));
    t.platformDispatcher.textScaleFactorTestValue = 1.2;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pump(const Duration(seconds: 20));
    expect(find.text('3 days to go'), findsOneWidget);
    await g.up();
    await t.pump();
    // Under a second was left when it was held; a restart would need five.
    await t.pump(const Duration(milliseconds: 1500));
    await t.pump();
    expect(find.text('steps'), findsOneWidget);
  });

  testWidgets('on its side the card keeps its shape', (t) async {
    for (final size in const [Size(844, 390), Size(667, 375)]) {
      await _pump(t, _wrap(), size: size, still: true);
      for (var i = 0; i < 5; i++) {
        expect(t.takeException(), isNull, reason: '$size card $i');
        await t.tapAt(Offset(size.width / 2 + 40, size.height / 2));
        await t.pump();
      }
      expect(find.text('Share'), findsOneWidget);
    }
  });

  testWidgets('holding stops the clock', (t) async {
    await _pump(t, _wrap());
    final g = await t.startGesture(const Offset(300, 420));
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 20));
    expect(find.text('3 days to go'), findsOneWidget);
    await g.up();
    await t.pump();
    await t.pump(const Duration(milliseconds: 5100));
    await t.pump();
    expect(find.text('steps'), findsOneWidget);
  });

  testWidgets('reduced motion: settled, waits, and has buttons to move on',
      (t) async {
    final semantics = t.ensureSemantics();
    await _pump(t, _wrap(), still: true);
    await t.pump(const Duration(seconds: 30));
    expect(find.text('3 days to go'), findsOneWidget);
    expect(t.binding.hasScheduledFrame, isFalse);
    expect(find.bySemanticsLabel('Back'), findsNothing);
    t.semantics.tap(find.semantics.byLabel('Next'));
    await t.pump();
    expect(find.text('steps'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('12,308,775 steps')), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('no lifting shows the run instead', (t) async {
    await _pump(t, _wrap(kg: null), still: true);
    await t.tapAt(const Offset(300, 420));
    await t.pump();
    await t.tapAt(const Offset(300, 420));
    await t.pump();
    expect(find.text('days in a row'), findsOneWidget);
  });

  testWidgets('every card fits every language on a small phone, large text',
      (t) async {
    for (final l in AppLocalizations.supportedLocales) {
      await _pump(t, _wrap(days: 60),
          lang: l.languageCode, size: const Size(320, 568), still: true);
      for (var i = 0; i < 5; i++) {
        expect(t.takeException(), isNull, reason: '$l card $i');
        await t.tapAt(const Offset(300, 284));
        await t.pump();
      }
    }
  });

  test('one peg for each day, whatever the run', () {
    for (final n in [20, 45, 77, 100, 163, 211, 299, 366]) {
      final (pegs, gap) = pegsFor(n, const Rect.fromLTWH(24, 110, 342, 350));
      expect(pegs, hasLength(n));
      expect(gap, greaterThan(4), reason: '$n');
    }
  });

  testWidgets('the shared picture is 1080 by 1920', (t) async {
    await t.runAsync(() async {
      final png = await yearShareImage(_wrap(), const YearArt(), 'en');
      final image =
          (await (await ui.instantiateImageCodec(png)).getNextFrame()).image;
      expect((image.width, image.height), (1080, 1920));
    });
  });
}

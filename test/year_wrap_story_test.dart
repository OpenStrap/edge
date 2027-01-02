// Who gets which story, what is left out of it, and that every screen and card
// holds together: long names, large text, all languages, reduced motion.

import 'dart:ui' show PictureRecorder;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/gps/route_models.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/yearwrap/wrap_card.dart';
import 'package:openstrap_edge/ui2/yearwrap/wrap_pen.dart';
import 'package:openstrap_edge/ui2/yearwrap/wrap_pictures.dart';
import 'package:openstrap_edge/ui2/yearwrap/wrap_screen.dart';
import 'package:openstrap_edge/ui2/yearwrap/wrap_story.dart';
import 'package:openstrap_edge/ui2/yearwrap/wrap_year.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'year_wrap_fixture.dart';

WrapYear yearOf(FakeYear f, {bool january = false}) => WrapYear(f.rows,
    window: (year: 2026, open: !january),
    now: january ? DateTime(2027, 1, 3, 12) : DateTime(2026, 12, 29, 12));

WrapStory? tell(WrapYear y, {String lang = 'en', String? name = 'Ines'}) =>
    WrapWriter(y, lookupAppLocalizations(Locale(lang)),
        units: null, time: (m) => '${m ~/ 60}:${'${m % 60}'.padLeft(2, '0')}', name: name).write();

Widget player(WrapStory s, {int at = 0, bool still = true, double text = 1, String lang = 'en'}) =>
    MaterialApp(
      locale: Locale(lang),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (c, w) => MediaQuery(
          data: MediaQuery.of(c).copyWith(
              disableAnimations: still, textScaler: TextScaler.linear(text)),
          child: w!),
      home: WrapPlayer(s, start: at, key: ValueKey((s, at, text, lang))),
    );

/// Counts the discs drawn in each colour.
class _Coins extends Pen {
  final drawn = <Color, int>{};
  _Coins(super.c);

  @override
  void disc(double x, double y, double r, Color color) =>
      drawn[color] = (drawn[color] ?? 0) + 1;
}

void main() {
  test('the window: 26 to 31 December, then January for the year before', () {
    expect(yearWindowOf(DateTime(2026, 12, 25, 23)), isNull);
    expect(yearWindowOf(DateTime(2026, 12, 26)), (year: 2026, open: true));
    expect(yearWindowOf(DateTime(2027, 1, 1)), (year: 2026, open: false));
    expect(yearWindowOf(DateTime(2027, 2, 1)), isNull);
    expect(yearInProfile(DateTime(2027, 6, 1)), (year: 2026, open: false));
  });

  test('each person gets their own story', () {
    expect({
      for (final e in fakePeople().entries) e.key: storyKindOf(yearOf(e.value)),
    }, {
      'runner': StoryKind.distance,
      'lifter': StoryKind.lifter,
      'walker': StoryKind.walker,
      'steps': StoryKind.walker,
      'sleeper': StoryKind.sleeper,
      'all': StoryKind.sports,
      'patchy': StoryKind.onOff,
      'new': StoryKind.fresh,
      'new2': StoryKind.fresh,
      'new3': StoryKind.fresh,
      'active': StoryKind.active,
    });
  });

  test('a new user gets as much as there is, and one day is no story', () {
    final p = fakePeople();
    expect(tell(yearOf(p['new']!))!.scenes, hasLength(7));
    expect(tell(yearOf(p['new2']!))!.scenes, hasLength(5));
    expect(tell(yearOf(p['new3']!))!.scenes, hasLength(3));
    final day = FakeYear()
      ..hasEarlier = false
      ..body(DateTime(2026, 12, 28), DateTime(2026, 12, 28));
    expect(storyKindOf(yearOf(day)), isNull);
    expect(storyKindOf(yearOf(FakeYear())), isNull);
  });

  test('what was never recorded is left out, not shown as zero', () {
    final f = FakeYear()..body(DateTime(2026), DateTime(2026, 12, 28));
    f.series.updateAll((k, v) => k == 'steps' ? v : {});
    final said = [
      for (final s in tell(yearOf(f))!.scenes) '${s.headline} ${s.body}',
    ].join(' ');
    expect(said, isNot(contains('asleep')));
    expect(said, isNot(contains('beats a minute')));
    expect(said, isNot(matches(RegExp(r'\b0 (steps|workouts|naps|h)\b'))));
  });

  test('the total and the last number are the same number', () {
    for (final january in [false, true]) {
      final people = fakePeople(january: january);
      final run = tell(yearOf(people['runner']!, january: january))!;
      expect(run.scenes.map((s) => s.headline.replaceAll(',', '')),
          contains('${run.ending.number} km'));
      final lift = tell(yearOf(people['lifter']!, january: january))!;
      expect(lift.scenes[1].headline, startsWith('${lift.ending.number}.'));
    }
  });

  test('no two screens in a row share a ground, in either window', () {
    for (final january in [false, true]) {
      fakePeople(january: january).forEach((who, f) {
        final s = tell(yearOf(f, january: january))!.scenes;
        for (var i = 1; i < s.length; i++) {
          expect(s[i].ground, isNot(s[i - 1].ground), reason: '$who $i');
        }
      });
    }
  });

  test('nothing asks a question, in any language', () {
    for (final l in AppLocalizations.supportedLocales) {
      fakePeople().forEach((who, f) {
        final s = tell(yearOf(f), lang: l.languageCode)!;
        for (final q in s.scenes) {
          expect('${q.headline}${q.body}${q.lines}', isNot(matches(RegExp('[?？]'))), reason: '$l $who');
        }
      });
    }
  });

  test('the card keeps the name, the heart rate and the recovery to itself', () {
    fakePeople().forEach((who, f) {
      final s = tell(yearOf(f), name: 'Zyxwv')!;
      final card = [s.cardLabel, s.since, for (final m in s.moments) '${m.big} ${m.small}'].join(' ');
      expect(card, isNot(contains('Zyxwv')), reason: who);
      expect(card, isNot(contains('beats')), reason: who);
      expect(card, isNot(contains('recovery')), reason: who);
      expect(s.moments, isNotEmpty, reason: who);
    });
  });

  test('first names', () {
    expect(wrapFirstName('  Ana Maria Silva '), 'Ana');
    expect(wrapFirstName('عبد الله'), 'عبد الله');
    expect(wrapFirstName(null), '');
  });

  test('plates add up to the bar', () {
    expect(platesFor(140), [25, 25, 10]);
    expect(platesFor(20), isEmpty);
    expect(platesFor(61.235, imperial: true), [45]);
  });

  test('a route keeps its corners and loses the rest', () {
    RoutePoint at(int i, double lat, double lng) => RoutePoint(seq: i, tsMs: i, lat: lat, lng: lng);
    final square = [
      for (var i = 0; i <= 40; i++)
        at(i, i < 10 ? 0 : i < 20 ? (i - 10) * .001 : i < 30 ? .01 : (40 - i) * .001,
            i < 10 ? i * .001 : i < 20 ? .01 : i < 30 ? (30 - i) * .001 : 0),
    ];
    expect(routeShape(square).length, inInclusiveRange(4, 7));
    expect(routeShape([for (var i = 0; i < 9; i++) at(i, 1, 1)]), isEmpty);
    // Out and back on one road: the far end stays.
    final back = routeShape([for (final (i, x) in [0.0, .01, .02, .01, .001].indexed) at(i, 0, x)]);
    expect(back.map((p) => p.dx), [0, .02, .001]);
    // The same square over the dateline is the same square.
    final over = routeShape([
      for (final r in square)
        at(r.seq, r.lat, r.lng + 179.995 > 180 ? r.lng - 180.005 : r.lng + 179.995),
    ]);
    expect(over.length, routeShape(square).length);
    final xs = [for (final p in over) p.dx]..sort();
    expect(xs.last - xs.first, closeTo(.01, 1e-6));
  });

  test('football and soccer are one sport everywhere', () {
    final f = FakeYear()
      ..workout('soccer', DateTime(2026, 5, 1, 9))
      ..workout('football', DateTime(2026, 5, 1, 12))
      ..workout('running', DateTime(2026, 5, 1, 15));
    expect(yearOf(f).busiest, isNull);
    expect(yearOf(FakeYear()..workout('soccer', DateTime(2026, 5, 1))).once, isNotNull);
  });

  test('a sleep from 15:00 to 23:00 goes forward', () {
    final f = FakeYear();
    f.series['tst_min']!['2026-05-01'] = 480;
    f.series['sleep_onset_sec']!['2026-05-01'] = 39600;
    f.series['midsleep_sec']!['2026-05-01'] = -32400;
    final n = yearOf(f).firstNight!;
    expect((n.from, n.to), (900, 1380));
  });

  test('only a run before the longest sleep is followed by it', () {
    String said(DateTime run) {
      final f = fakePeople()['runner']!
        ..workout('running', run, minutes: 170, meters: 30000);
      // Asleep from 00:30 to 10:50 on 10 May.
      f.series['tst_min']!['2026-05-10'] = 620;
      f.series['sleep_onset_sec']!['2026-05-10'] = -12600;
      f.series['midsleep_sec']!['2026-05-10'] = 6000;
      final said = tell(yearOf(f))!.scenes.map((x) => x.headline).join(' ');
      expect(said, contains('30 km'));
      return said;
    }

    expect(said(DateTime(2026, 5, 9, 18)), contains('Then you slept'));
    expect(said(DateTime(2026, 5, 10, 18)), isNot(contains('Then you slept')));
  });

  test('a coin is one time', () {
    for (final (few, most) in [(7, 25), (14, 25), (15, 29), (7, 41), (3, 10)]) {
      final pen = _Coins(Canvas(PictureRecorder()));
      race(
        v: [most, few],
        cols: const [Color(0xFF00FF00), Color(0xFFFF0000)],
        labels: const ['', ''],
        winner: '',
        look: Lane.coins,
      )(pen, const Stage(400, 60, Color(0xFFFFFFFF), Color(0xFF000000)));
      expect(pen.drawn[const Color(0xFFFF0000)], few, reason: '$few of $most');
      expect(pen.drawn[const Color(0xFF000000)], most, reason: '$most');
    }
  });

  test('a drink is never the food of the year', () {
    for (final drink in ['Whisky', 'whiskey', 'Beer']) {
      final f = FakeYear();
      for (final d in FakeYear.days(DateTime(2026), DateTime(2026, 4, 30))) {
        f.foods.add({'label': drink, 'date': dayLabelOf(d), 'n': 1});
      }
      expect(yearOf(f).food, isNull, reason: drink);
    }
  });

  test('with vitals only on, no recovery score', () async {
    SharedPreferences.setMockInitialValues({Prefs.vitalsOnly: true});
    await Prefs.reload();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.reload();
    });
    expect(VitalsOnlyMode.instance.on, isTrue);
    for (final f in fakePeople().values) {
      for (final s in tell(yearOf(f))!.scenes) {
        expect('${s.headline} ${s.body}', isNot(contains('recovery')));
      }
    }
  });

  testWidgets('every screen and card, in every language and at 200% text', (t) async {
    t.view.physicalSize = const Size(360, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    for (final (lang, text, name) in [
      for (final l in AppLocalizations.supportedLocales) (l.languageCode, 2.0, 'Venkatanarasimharajuvaripeta'),
      ('en', 1.0, ''),
      ('en', 1.0, 'Александр'),
    ]) {
      for (final e in fakePeople(january: text == 1).entries) {
        final story = tell(yearOf(e.value, january: text == 1), lang: lang, name: name)!;
        for (var i = 0; i < story.scenes.length; i++) {
          await t.pumpWidget(player(story, at: i, text: text, lang: lang));
          expect(t.takeException(), isNull, reason: '$lang ${e.key} $i');
        }
        await t.runAsync(() async => (await wrapCardImage(story, width: 90)).dispose());
      }
    }
  });

  testWidgets('tap right for the next, left to go back, and it never moves by itself', (t) async {
    final story = tell(yearOf(fakePeople()['new3']!))!;
    await t.pumpWidget(player(story, still: false));
    await t.pump(const Duration(seconds: 30));
    expect(find.text('Hi,'), findsOneWidget);
    final size = t.getSize(find.byType(WrapPlayer));
    await t.tapAt(Offset(size.width * .7, size.height * .5));
    await t.pump(const Duration(seconds: 5));
    expect(find.text('Hi,'), findsNothing);
    expect(find.text('in one day'), findsOneWidget);
    await t.tapAt(Offset(size.width * .34, size.height * .5));
    await t.pump(const Duration(seconds: 5));
    expect(find.text('Hi,'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('holding stops the drawing and stays on the screen', (t) async {
    final story = tell(yearOf(fakePeople()['runner']!))!;
    await t.pumpWidget(player(story, at: 2, still: false));
    final hold = await t.startGesture(t.getCenter(find.byType(WrapPlayer)));
    await t.pump(const Duration(milliseconds: 600));
    await t.pump(const Duration(seconds: 5));
    expect(t.hasRunningAnimations, isFalse);
    expect(find.text(story.scenes[2].headline), findsNothing);
    await hold.up();
    await t.pump();
    await t.pump(const Duration(seconds: 5));
    expect(find.text(story.scenes[2].headline), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a number counts up to where it stands', (t) async {
    final story = tell(yearOf(fakePeople()['runner']!))!;
    await t.pumpWidget(player(story, at: 2, still: false));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text(story.scenes[2].headline), findsNothing);
    await t.pump(const Duration(seconds: 3));
    expect(find.text(story.scenes[2].headline), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('reduced motion stands finished; a screen reader gets buttons and the number', (t) async {
    final handle = t.ensureSemantics();
    final story = tell(yearOf(fakePeople()['new3']!))!;
    await t.pumpWidget(player(story));
    expect(t.hasRunningAnimations, isFalse);
    expect(find.bySemanticsLabel('Next page'), findsOneWidget);
    expect(find.bySemanticsLabel('Close'), findsOneWidget);
    await t.pumpWidget(player(story, at: 2));
    expect(find.bySemanticsLabel(RegExp('^${story.ending.number} hours asleep')), findsOneWidget);
    expect(find.text('Share wrap'), findsOneWidget);
    await t.tap(find.text('Watch again'));
    await t.pump();
    expect(find.text('Hi,'), findsOneWidget);
    handle.dispose();
  });
}

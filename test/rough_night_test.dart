// The two things about the rough-night card that must not regress: the gate
// that decides a night is worth saying anything about, and the fact that
// nobody meets the tag vocabulary before asking for it.
//
// The series below are the REAL 17-day export, `metric_series` verbatim. It is
// the only honest calibration available: the gate fires zero times on it, and a
// change that makes this file's first test fail has loosened a gate that exists
// to stop the app guessing at somebody's night.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/grammar.dart';
import 'package:openstrap_edge/ui2/screens/rough_night.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/failing_preferences_store.dart';

/// The longest state the card can reach: every sign fired, every knowable
/// known, the full chip vocabulary. The fixtures here are deliberately the
/// longest realistic value, never the tidiest — the same rule the gallery runs.
const _longest = RoughNight(
  day: '2026-08-15',
  signs: 4,
  descriptor:
      'a rougher night than usual for you — your body worked harder overnight',
  moved: [
    'your resting heart rate ran higher',
    'your HRV ran lower',
    'your heart rate dropped less overnight than it usually does',
    'your skin ran warmer',
  ],
  knows: [
    'You trained until 9:40 PM, which often does this on its own.',
    'You are in the luteal phase, which lifts resting heart rate and skin '
        'temperature by itself.',
    'Your skin ran warmer than your usual — a warm room does this too.',
  ],
);

/// Real nights: date → (rhr, rmssd, dip_pct, skin_temp_z). A null is a night
/// the pipeline published no value for, and it stays out of the window rather
/// than being filled.
const _export = <String, (double?, double?, double?, double?)>{
  '2026-07-31': (87.951, null, null, null),
  '2026-08-01': (59.348, 58.865, 29.673, null),
  '2026-08-02': (58.076, 56.787, 33.307, null),
  '2026-08-03': (59.750, 67.404, 32.191, null),
  '2026-08-04': (62.925, 44.420, 26.027, -0.756),
  '2026-08-05': (55.673, 62.682, 28.890, -0.263),
  '2026-08-06': (56.728, 54.581, 27.980, -1.255),
  '2026-08-07': (78.291, null, null, null),
  '2026-08-08': (57.858, 56.651, 29.096, 0.082),
  '2026-08-09': (56.921, 71.737, 36.840, 0.069),
  '2026-08-10': (61.098, 46.023, 20.444, 0.176),
  '2026-08-11': (56.275, 58.757, 31.162, -0.157),
  '2026-08-12': (60.797, 51.680, 26.719, 0.014),
  '2026-08-13': (56.842, 55.476, 34.859, 0.335),
  '2026-08-14': (61.425, 41.187, 30.354, -0.951),
  '2026-08-15': (64.231, 43.103, 20.653, 0.147),
};

Map<String, Map<String, double>> _series([
  Map<String, (double?, double?, double?, double?)> src = _export,
]) {
  final out = {
    'rhr': <String, double>{},
    'rmssd': <String, double>{},
    'dip_pct': <String, double>{},
    'skin_temp_z': <String, double>{},
  };
  src.forEach((d, v) {
    if (v.$1 != null) out['rhr']![d] = v.$1!;
    if (v.$2 != null) out['rmssd']![d] = v.$2!;
    if (v.$3 != null) out['dip_pct']![d] = v.$3!;
    if (v.$4 != null) out['skin_temp_z']![d] = v.$4!;
  });
  return out;
}

/// A journal that keeps what it is given.
class _Repo extends LocalRepository {
  final journal = <String, (List<String>, String)>{};
  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(
    String date,
  ) async => {};
  bool failWrites = false;
  Completer<void>? gate;
  int writes = 0;

  @override
  Future<List<Map<String, dynamic>>> getJournal({String range = '30d'}) async =>
      [
        for (final e in journal.entries)
          {'date': e.key, 'tags': [...e.value.$1], 'note': e.value.$2},
      ];
  @override
  Future<void> postJournal(String date, List<String> tags, String note) async {
    writes++;
    await gate?.future;
    if (failWrites) throw StateError('disk');
    journal[date] = ([...tags], note);
  }
}

/// Nine ordinary nights, then 2026-09-10 with a high resting heart rate and a
/// low HRV. [temp] is that night's skin temperature; the nights before it sit
/// at -0.1, 0 and 0.1, so 3 is a rise and 0 is not.
Map<String, (double?, double?, double?, double?)> _rough({double? temp}) => {
  for (var i = 1; i <= 9; i++)
    '2026-09-0$i': (58.0 + i % 3, 50.0 - i % 4, 30.0 + i % 3, (i % 3 - 1) / 10),
  '2026-09-10': (75.0, 20.0, 31.0, temp),
};

void main() {
  group('late training', () {
    int sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
    Map<String, Object?> session(DateTime from, DateTime to) =>
        {'start_ts': sec(from), 'end_ts': sec(to)};

    test('only the evening before the night counts', () {
      final latest = lateTrainingEnd('2026-08-15', [
        // The evening before: this is the one that ran into the night.
        session(DateTime(2026, 8, 14, 20), DateTime(2026, 8, 14, 21, 10)),
        // This evening, hours after the night ended. Never its cause.
        session(DateTime(2026, 8, 15, 18, 30), DateTime(2026, 8, 15, 19, 40)),
      ]);
      expect(latest, DateTime(2026, 8, 14, 21, 10));
    });

    test('an early session the day before is not late', () {
      expect(
        lateTrainingEnd('2026-08-15', [
          session(DateTime(2026, 8, 14, 7), DateTime(2026, 8, 14, 8)),
        ]),
        isNull,
      );
    });

    test('a session that ran past midnight still counts', () {
      expect(
        lateTrainingEnd('2026-08-15', [
          session(DateTime(2026, 8, 14, 23, 30), DateTime(2026, 8, 15, 0, 20)),
        ]),
        DateTime(2026, 8, 15, 0, 20),
      );
    });
  });

  group('the gate', () {
    test('never fires on 17 days of the real export', () {
      final s = _series();
      final fired = <String>[];
      var decidable = 0;
      for (final day in _export.keys) {
        final r = roughNightSignCount(day, s);
        if (r == null) continue;
        decidable++;
        if (r.signs >= 2) fired.add(day);
      }
      // Seven nights had enough of the user's own record behind them to be
      // judged at all; none of them cleared two signs. If this ever fails,
      // read the MDC gate before "fixing" the number.
      expect(decidable, 7);
      expect(fired, isEmpty);
    });

    test('a short record is undecidable, never quiet', () {
      // Before the floor there is no state — and specifically not "signs: 0",
      // which would read as a night that was checked and found ordinary.
      expect(roughNightSignCount('2026-08-08', _series()), isNull);
    });

    test('a night whose baseline is one flat value cannot fire', () {
      // MAD is zero, so there is no minimal detectable change and therefore no
      // honest claim, however far tonight sits from the centre.
      final flat = {
        for (var i = 1; i <= 9; i++)
          '2026-09-0$i': (60.0, 50.0, 30.0, null as double?),
      }..['2026-09-10'] = (110.0, 5.0, 2.0, null);
      final r = roughNightSignCount('2026-09-10', _series(flat));
      expect(r?.signs, 0);
    });

    test('fires on a night that moved past its own detectable change', () {
      // The same flat window with a little real spread in it, so an MDC exists.
      final src = <String, (double?, double?, double?, double?)>{
        for (var i = 1; i <= 9; i++)
          '2026-09-0$i': (58.0 + i % 3, 50.0 - i % 4, 30.0 + i % 3, null),
      };
      src['2026-09-10'] = (75.0, 20.0, 30.0, null);
      final r = roughNightSignCount('2026-09-10', _series(src));
      expect(r, isNotNull);
      expect(r!.signs, greaterThanOrEqualTo(2));
      expect(r.moved, contains('your resting heart rate ran higher'));
      expect(r.moved, contains('your HRV ran lower'));
    });

    test('tonight is never inside its own baseline window', () {
      // A night included in the window it is measured against drags the median
      // toward itself and can never look unusual. Dropping the day from the
      // series entirely must not change the other nights' verdicts.
      final s = _series();
      final before = roughNightSignCount('2026-08-15', s)!.signs;
      s.forEach((_, m) => m.remove('2026-08-15'));
      s['rhr']!['2026-08-15'] = 64.231;
      s['rmssd']!['2026-08-15'] = 43.103;
      expect(roughNightSignCount('2026-08-15', s)!.signs, before);
    });
  });

  group('whether a drink is asked about', () {
    RoughNightDrink of({bool settled = true, bool? rose, bool? logged}) =>
        roughNightDrink(settled: settled, tempRose: rose, logged: logged);

    test('only on a settled night whose temperature did not rise', () {
      expect(of(rose: false, logged: false), RoughNightDrink.ask);
      expect(of(rose: true, logged: false), RoughNightDrink.none);
      expect(of(rose: null, logged: false), RoughNightDrink.none);
      expect(
        of(settled: false, rose: false, logged: false),
        RoughNightDrink.none,
      );
      // The journal could not be read, so the answer may already be in it.
      expect(of(rose: false, logged: null), RoughNightDrink.unread);
      expect(of(rose: true, logged: null), RoughNightDrink.none);
    });

    test('a logged drink is not asked about again', () {
      expect(of(rose: false, logged: true), RoughNightDrink.yes);
      expect(of(rose: null, logged: true), RoughNightDrink.none);
      expect(of(rose: true, logged: true), RoughNightDrink.none);
      expect(
        of(settled: false, rose: false, logged: true),
        RoughNightDrink.none,
      );
    });

    test('a missing temperature is not a temperature that held', () {
      bool? rose(double? temp) =>
          roughNightSignCount('2026-09-10', _series(_rough(temp: temp)))!
              .tempRose;
      expect(rose(null), isNull);
      expect(rose(0), isFalse);
      expect(rose(3), isTrue);
    });

    test('the numbers are the night and the centre it was judged against', () {
      final r = roughNightSignCount('2026-09-10', _series(_rough(temp: 0)))!;
      // The dip did not move past its own change, so it has no row.
      expect(r.shifts, [
        (key: 'rhr', value: 75.0, usual: 59.0),
        (key: 'rmssd', value: 20.0, usual: 49.0),
      ]);
    });
  });

  group('where the attribution is written', () {
    // The correlation engine pairs a behaviour tag dated D with the night
    // ending D+1. A cause picked on the wake day for the night it ended must
    // go on the evening before, or it explains the next night instead.
    test('behaviour tags go on the evening before the night', () {
      final days = roughNightTagDays('2026-10-10', ['alcohol', 'late meal']);
      expect(days, {
        '2026-10-09': ['alcohol', 'late meal'],
      });
    });

    test('retrospective tags stay on the night itself', () {
      final days = roughNightTagDays('2026-10-10', ['alcohol', 'sick']);
      expect(days['2026-10-09'], ['alcohol']);
      expect(days['2026-10-10'], ['sick']);
    });

    test('crosses a month boundary', () {
      expect(roughNightTagDays('2026-11-01', ['caffeine']).keys,
          ['2026-10-31']);
    });
  });

  group('what the card says', () {
    const night = RoughNight(
      day: '2026-08-15',
      signs: 2,
      descriptor: 'a rougher night than usual for you — your body worked '
          'harder overnight',
      moved: ['your resting heart rate ran higher', 'your HRV ran lower'],
      knows: ['You trained until 9:40 PM, which often does this on its own.'],
    );

    Future<void> pump(WidgetTester t, Widget w) => t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(body: SingleChildScrollView(child: w)),
    ));

    testWidgets('offers no tag vocabulary until it is asked for', (t) async {
      await pump(t, const RoughNightCard(night: night, ask: 'unset'));
      // THE test. Every other assertion in this file is arithmetic; this one is
      // the product decision. A card that names alcohol unasked is the thing
      // the analytics refusal is about, and neutral phrasing does not fix it.
      expect(find.text('alcohol'), findsNothing);
      expect(find.text('caffeine'), findsNothing);
      expect(find.text('Tell it what happened'), findsOneWidget);
    });

    testWidgets('states what it knows instead of asking it', (t) async {
      await pump(t, const RoughNightCard(night: night, ask: 'on'));
      expect(
        find.text(
          'You trained until 9:40 PM, which often does this on its own.',
        ),
        findsOneWidget,
      );
      expect(find.text('alcohol'), findsOneWidget);
      // Never pre-selected, and never the headline.
      expect(find.text('Anything else?'), findsOneWidget);
    });

    testWidgets('declining ends the question for good', (t) async {
      await pump(t, const RoughNightCard(night: night, ask: 'never'));
      expect(find.text('alcohol'), findsNothing);
      expect(find.text('Tell it what happened'), findsNothing);
    });

    testWidgets('declining can be undone while the card is up', (t) async {
      await pump(t, const RoughNightCard(night: night, ask: 'on'));
      await t.ensureVisible(find.text('Do not ask again'));
      await t.tap(find.text('Do not ask again'));
      await t.pump();
      expect(find.text('alcohol'), findsNothing);
      await t.tap(find.text('Will not ask again. Undo'));
      await t.pump();
      expect(find.text('alcohol'), findsOneWidget);
    });

    testWidgets('joins the moved signs in the reader\'s language', (t) async {
      await t.pumpWidget(MaterialApp(
        locale: const Locale('de'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildTheme(Brightness.light),
        home: const Scaffold(
          body: SingleChildScrollView(
            child: RoughNightCard(
              night: RoughNight(
                day: '2026-08-15',
                signs: 3,
                descriptor: 'x',
                moved: ['a', 'b', 'c'],
                knows: [],
              ),
              ask: 'never',
            ),
          ),
        ),
      ));
      await t.pumpAndSettle();
      expect(find.textContaining('A, b und c'), findsOneWidget);
      expect(find.textContaining(' and '), findsNothing);
    });

    // The gallery sweeps cover this too, once every case in it compiles. This
    // one is here because the card's own longest state — four moved
    // measurements, four knowns, thirteen chips — is the thing worth pinning to
    // the file it lives in.
    for (final scale in const [1.0, 2.0, 3.1]) {
      testWidgets('nothing overflows at ${scale}x', (t) async {
        t.view.physicalSize = const Size(390 * 3, 6000 * 3);
        t.view.devicePixelRatio = 3;
        addTearDown(t.view.reset);
        final errors = <String>[];
        final previous = FlutterError.onError;
        FlutterError.onError = (d) => errors.add(d.exceptionAsString());
        await t.pumpWidget(MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(scale)),
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: const Scaffold(
              body: SingleChildScrollView(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: RoughNightCard(night: _longest, ask: 'on'),
                ),
              ),
            ),
          ),
        ));
        await t.pump();
        FlutterError.onError = previous;
        expect(errors.where((e) => e.contains('overflowed')), isEmpty);
      });
    }

    testWidgets('every control clears 44 pt', (t) async {
      t.view.physicalSize = const Size(390 * 3, 6000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await pump(t, const RoughNightCard(night: _longest, ask: 'on'));
      final small = <String>[];
      for (final w in t.widgetList<Pressable>(find.byType(Pressable))) {
        if (w.onTap == null) continue;
        final s = t.getSize(find.byWidget(w));
        if (s.height < S.tap || s.width < S.tap) {
          small.add('${w.semanticLabel ?? 'unlabelled'} ${s.width}x${s.height}');
        }
      }
      expect(small, isEmpty, reason: small.join('\n'));
    });

    testWidgets('drops the illness tag once the illness watch answered it',
        (t) async {
      const flagged = RoughNight(
        day: '2026-08-15',
        signs: 2,
        descriptor: 'a rougher night than usual for you — x',
        moved: ['your HRV ran lower'],
        knows: ['Your resting heart rate flagged this night too — a rise.'],
        illnessFlagged: true,
      );
      expect(flagged.ask, isNot(contains('sick')));
      // And the one it never offers on any night: the card IS the sleep
      // measurement, so asking the user to confirm it grades the sensor.
      expect(night.ask, isNot(contains('poor sleep')));
      await pump(t, const RoughNightCard(night: flagged, ask: 'on'));
      expect(find.text('sick'), findsNothing);
    });
  });

  group('the drink question on the card', () {
    RoughNight night(
      RoughNightDrink drink, {
      int? revision,
      String day = '2026-09-10',
    }) =>
        RoughNight(
      day: day,
      signs: 2,
      descriptor: 'x',
      moved: const ['your resting heart rate ran higher', 'your HRV ran lower'],
      knows: const [],
      shifts: const [
        (key: 'rhr', value: 61.4, usual: 53.6),
        (key: 'rmssd', value: 38, usual: 62),
      ],
      drink: drink,
      revision: revision,
    );
    const question = 'Had a drink last night?';
    const heading = 'How it affected your night';
    const invite = 'Tell it what happened';

    late _Repo repo;
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.reload();
      repo = _Repo();
    });

    Future<void> pump(
      WidgetTester t,
      RoughNight n, {
      String? ask,
      Key? key,
      VoidCallback? onDismiss,
    }) async {
      final app = AppState.forTesting()..repo = repo;
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ChangeNotifierProvider<AppState>.value(
          value: app,
          child: Scaffold(
            body: SingleChildScrollView(
              // A new key each time, so a second pump is a reopened screen.
              child: RoughNightCard(
                key: key ?? UniqueKey(),
                night: n,
                ask: ask,
                onDismiss: onDismiss,
              ),
            ),
          ),
        ),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('takes the place of the open question', (t) async {
      await pump(t, night(RoughNightDrink.ask));
      expect(find.text(question), findsOneWidget);
      expect(find.text(invite), findsNothing);
      expect(find.text(heading), findsNothing);
    });

    testWidgets('is not asked where the night does not call for it',
        (t) async {
      await pump(t, night(RoughNightDrink.none));
      expect(find.text(question), findsNothing);
      expect(find.text(invite), findsOneWidget);
    });

    testWidgets('is not asked once questions were declined for good',
        (t) async {
      await pump(t, night(RoughNightDrink.ask), ask: 'never');
      expect(find.text(question), findsNothing);
    });

    testWidgets('yes tags the evening before and shows what moved', (t) async {
      repo.journal['2026-09-09'] = (['gym'], 'leg day');
      await pump(t, night(RoughNightDrink.ask));
      await t.tap(find.text('Yes'));
      await t.pumpAndSettle();

      expect(repo.journal.keys, ['2026-09-09']);
      expect(repo.journal['2026-09-09']!.$1, ['gym', 'alcohol']);
      expect(repo.journal['2026-09-09']!.$2, 'leg day');
      expect(find.text(question), findsNothing);
      expect(find.text(heading), findsOneWidget);
      // 61 and 54 are what is printed, so the difference is 7 and not 8.
      expect(
        find.text('Resting heart rate 61, usually 54 (+7 bpm)'),
        findsOneWidget,
      );
      expect(find.text('HRV 38, usually 62 (−24 ms)'), findsOneWidget);
    });

    testWidgets('a yes that could not be saved is still a question',
        (t) async {
      repo.failWrites = true;
      await pump(t, night(RoughNightDrink.ask));
      await t.tap(find.text('Yes'));
      await t.pumpAndSettle();
      expect(find.text(question), findsOneWidget);
      expect(find.text('That has not been applied'), findsOneWidget);
      expect(find.text(heading), findsNothing);
    });

    testWidgets('no is remembered and leaves the plain card', (t) async {
      await pump(t, night(RoughNightDrink.ask));
      await t.tap(find.text('No'));
      await t.pumpAndSettle();
      expect(repo.journal, isEmpty);
      expect(find.text(question), findsNothing);
      expect(find.text(invite), findsOneWidget);

      await pump(t, night(RoughNightDrink.ask));
      expect(find.text(question), findsNothing);
      expect(find.text(invite), findsOneWidget);
    });

    testWidgets('a no that could not be stored is still a question',
        (t) async {
      final store = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
        store,
        key: kRoughNightNoDrink,
        throws: false,
        lands: false,
      );
      addTearDown(() => SharedPreferencesStorePlatform.instance = store);
      await pump(t, night(RoughNightDrink.ask));
      await t.tap(find.text('No'));
      await t.pumpAndSettle();
      expect(find.text(question), findsOneWidget);
      expect(find.text('That has not been applied'), findsOneWidget);

      // Reopened, it is asked again: a refused answer is not an answer.
      await pump(t, night(RoughNightDrink.ask));
      expect(find.text(question), findsOneWidget);

      // The store fails once, so the same button is the retry.
      await t.tap(find.text('No'));
      await t.pumpAndSettle();
      expect(find.text(question), findsNothing);
      expect(find.text(invite), findsOneWidget);
    });

    testWidgets('the card follows the journal, not its own memory of a yes',
        (t) async {
      final key = GlobalKey();
      await pump(t, night(RoughNightDrink.ask), key: key);
      await t.tap(find.text('Yes'));
      await t.pumpAndSettle();
      // A load that began before the tag was written: read again, still a yes.
      await pump(t, night(RoughNightDrink.ask, revision: -1), key: key);
      expect(find.text(heading), findsOneWidget);
      // The tag was taken off, and an equally old load must not hide that.
      repo.journal.clear();
      await pump(t, night(RoughNightDrink.ask, revision: -1), key: key);
      expect(find.text(question), findsOneWidget);
      // The night stopped fitting the question at all.
      await pump(t, night(RoughNightDrink.none), key: key);
      expect(find.text(question), findsNothing);
      expect(find.text(invite), findsOneWidget);
    });

    testWidgets('a journal that could not be read is read again', (t) async {
      repo.journal['2026-09-09'] = (['alcohol'], '');
      await pump(t, night(RoughNightDrink.unread), ask: 'on');
      expect(find.text(question), findsNothing);
      expect(find.text(heading), findsNothing);
      // Anything written from a card moves every card to read again.
      await t.tap(find.text('caffeine'));
      await t.pump();
      await t.ensureVisible(find.text('Log it for that night'));
      await t.tap(find.text('Log it for that night'));
      await t.pumpAndSettle();
      expect(find.text(heading), findsOneWidget);
    });

    testWidgets('a save only dismisses the night it was for', (t) async {
      final gate = repo.gate = Completer<void>();
      final key = GlobalKey();
      var dismissed = 0;
      Future<void> show(String day) => pump(
            t,
            night(RoughNightDrink.none, day: day),
            ask: 'on',
            key: key,
            onDismiss: () => dismissed++,
          );
      await show('2026-09-10');
      await t.tap(find.text('caffeine'));
      await t.pump();
      await t.ensureVisible(find.text('Log it for that night'));
      await t.tap(find.text('Log it for that night'));
      await t.pump();
      await show('2026-09-11');
      gate.complete();
      await t.pumpAndSettle();
      expect(repo.writes, 1);
      expect(dismissed, 0);
      expect(Prefs.getString(kRoughNightDismissed, ''), '2026-09-10');
    });

    testWidgets('a drink picked from the tags answers the other card',
        (t) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final app = AppState.forTesting()..repo = repo;
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ChangeNotifierProvider<AppState>.value(
          value: app,
          child: Scaffold(
            body: SingleChildScrollView(
              child: Column(children: [
                RoughNightCard(night: night(RoughNightDrink.none), ask: 'on'),
                RoughNightCard(night: night(RoughNightDrink.ask)),
              ]),
            ),
          ),
        ),
      ));
      await t.pump();
      expect(find.text(question), findsOneWidget);
      await t.tap(find.text('alcohol'));
      await t.pump();
      await t.tap(find.text('Log it for that night'));
      await t.pumpAndSettle();
      expect(repo.journal['2026-09-09']!.$1, ['alcohol']);
      expect(find.text(question), findsNothing);
      expect(find.text(heading), findsOneWidget);
    });

    testWidgets('two cards for one night share one save and one answer',
        (t) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final gate = repo.gate = Completer<void>();
      final app = AppState.forTesting()..repo = repo;
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ChangeNotifierProvider<AppState>.value(
          value: app,
          child: Scaffold(
            body: SingleChildScrollView(
              child: Column(children: [
                RoughNightCard(night: night(RoughNightDrink.ask)),
                RoughNightCard(night: night(RoughNightDrink.ask)),
              ]),
            ),
          ),
        ),
      ));
      await t.pump();
      await t.tap(find.text('Yes').first);
      await t.pump();
      // The other card cannot answer over a save that is on its way.
      await t.tap(find.text('No').last, warnIfMissed: false);
      await t.tap(find.text('Yes').last, warnIfMissed: false);
      await t.pump();
      expect(repo.writes, 1);
      expect(Prefs.getString(kRoughNightNoDrink, ''), isEmpty);

      gate.complete();
      await t.pumpAndSettle();
      expect(find.text(heading), findsNWidgets(2));
      expect(find.text(question), findsNothing);
    });

    testWidgets('a night already logged goes straight to what moved',
        (t) async {
      await pump(t, night(RoughNightDrink.yes));
      expect(find.text(question), findsNothing);
      expect(find.text(invite), findsNothing);
      expect(find.text(heading), findsOneWidget);
    });
  });
}

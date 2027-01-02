// When readiness has no input to score, analytics notes it as developer text:
// `no readiness inputs present — "—" (never imputed).` Home printed that note
// as the reason, in English and through a lookup in every other language.
//
// Pinned here:
//   - the note reads "Not enough overnight readings." in every language;
//   - with " Refused: …" after it the night DID have readings, each refused
//     because its baseline was too flat to compare against, so it gives no
//     reason rather than say there were too few;
//   - a short night with heart rate alone gets that note too, so the sentence
//     must not say there were no readings;
//   - the card's title fits the day: today's says "today", a past day's does
//     not.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/presentation_text.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _note = 'no readiness inputs present — "—" (never imputed).';
const _refused =
    '$_note Refused: rhr: baseline_dispersion_below_quantum:'
    'sd=0.5,quantum=1,n=14.';
const _plain = 'Not enough overnight readings.';

final _today = todayLabel();
final _yesterday = dayLabelOf(DateTime.now().subtract(const Duration(days: 1)));

/// Today scores; yesterday was worn awake only: steps, no night, so readiness
/// is absent with the no-inputs note.
class _Repo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getToday() async => {
    'daily': {
      'readiness': {'value': 70, 'confidence': .8, 'tier': 'HIGH'},
      'steps': {'value': 1000, 'confidence': .8, 'tier': 'ESTIMATE'},
    },
    'status': {'today_day': _today},
  };
  @override
  Future<Map<String, dynamic>> getInsights() async => const {};
  @override
  Future<Map<String, dynamic>> getProfile() async => const {'name': 'Alex'};
  @override
  Future<List<String>> availableDays() async => [_today, _yesterday];
  @override
  Future<Map<String, dynamic>> getDayOverview(String date) async => {
    'readiness': {
      'value': '—',
      'confidence': 0,
      'tier': 'HIGH',
      'inputs_used': const [],
      'note': _note,
    },
    'resting_hr': null,
  };
  @override
  Future<Map<String, dynamic>> getDayStrain(String date) async => {
    'strain': null,
    'steps': 2500,
  };
  @override
  Future<Map<String, dynamic>> getDaySleepV2(String date) async => {
    'has_sleep': false,
  };
}

/// Today's Home with readiness absent for [note] and only steps besides, so
/// the card shows in place of the rings (as on a real no-night day).
Widget _todayHome(String note, {Locale? locale}) => MaterialApp(
  locale: locale,
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  theme: buildTheme(Brightness.light),
  home: Scaffold(
    body: HomeScreen(
      hour: 10,
      data: HomeData(
        dayId: _today,
        readiness: Metric(note: note),
        steps: const Metric(
          value: 4200,
          unit: 'steps',
          confidence: .9,
          tier: MetricTier.high,
        ),
      ),
    ),
  ),
);

Future<void> _pump(WidgetTester t, Widget w) async {
  t.view.physicalSize = const Size(390 * 3, 2400 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(w);
  await t.pumpAndSettle();
}

/// Pumps in the real zone, so the database read a past day starts finishes,
/// until [f] is on screen.
Future<void> _until(WidgetTester t, Finder f) async {
  await t.runAsync(() async {
    for (var i = 0; i < 200 && f.evaluate().isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await t.pump();
    }
  });
  await t.pump();
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'home_readiness_no_inputs_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  group('whyFromNote', () {
    test('the no-inputs note becomes a plain sentence', () {
      expect(whyFromNote(_note), _plain);
    });

    test('a two-hour night with heart rate alone gets the same note', () {
      const t0 = 1786700000, n = 7200;
      final ts = [for (var i = 0; i < n; i++) t0 + i];
      final hr = List.filled(n, 60);
      final b = deriveDayBundle(DayBundleInput(
        date: '2026-08-14',
        dayTsSec: ts,
        dayHr: hr,
        sleepTsSec: ts,
        sleepHr: hr,
        sleepRrTsMs: const [],
        sleepRrMs: const [],
        sleepSkinTemp: List.filled(n, 0),
        sleepJson: const {'tst_sec': n},
        hypnoStages: const [],
        sleepOnsetSec: t0,
        sleepOffsetSec: t0 + n,
        profile: const {'age': 30, 'sex': 'm'},
        deviceFamily: 'gen4',
      ).toJson());
      final diag = b['readiness_absent_diag'] as Map;
      expect(whyFromNote(diag['note'] as String), _plain);
    });

    test('with refused inputs it gives no reason: the night had readings', () {
      expect(whyFromNote(_refused), isNull);
    });
  });

  test('every language has the plain sentence, not the developer note', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final l = lookupAppLocalizations(locale);
      if (l.localeName == 'en') continue;
      final s = presentationText(l, _plain);
      expect(
        s,
        l.presentationNoReadinessInputsPresentNeverImputed,
        reason: l.localeName,
      );
      expect(s, isNot(_plain), reason: l.localeName);
      // Every old translation kept the note's `"—"` and "(never imputed)".
      expect(s, isNot(contains('—')), reason: l.localeName);
    }
  });

  testWidgets('today: the plain sentence under today\'s title', (t) async {
    await _pump(t, _todayHome(_note));
    expect(find.text('Recovery is not scored today'), findsOneWidget);
    expect(find.text(_plain), findsOneWidget);
    expect(find.textContaining('never imputed'), findsNothing);
  });

  testWidgets('today, in German: the sentence is translated', (t) async {
    await _pump(t, _todayHome(_note, locale: const Locale('de')));
    expect(find.text('Heute keine Erholung berechnet'), findsOneWidget);
    expect(find.text('Zu wenig Messwerte über Nacht.'), findsOneWidget);
    expect(find.textContaining('nie geschätzt'), findsNothing);
  });

  testWidgets('today, refused inputs: no developer text, no false reason', (
    t,
  ) async {
    await _pump(t, _todayHome(_refused));
    expect(find.text('Recovery is not scored today'), findsOneWidget);
    expect(find.text('No reason recorded.'), findsOneWidget);
    expect(find.textContaining('Refused'), findsNothing);
    expect(find.textContaining('never imputed'), findsNothing);
    expect(find.text(_plain), findsNothing);
  });

  testWidgets('with strain scored, the Recovery ring row says the same', (
    t,
  ) async {
    await _pump(
      t,
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: HomeScreen(
            hour: 15,
            data: HomeData(
              dayId: _today,
              readiness: const Metric(note: _note),
              strain: const Metric(
                value: 7.2,
                confidence: .8,
                tier: MetricTier.estimate,
              ),
            ),
          ),
        ),
      ),
    );
    final row = find.byKey(const ValueKey('home-note:gap:recovery'));
    expect(row, findsOneWidget);
    expect(
      find.descendant(
        of: row,
        matching: find.textContaining(_plain, findRichText: true),
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('never imputed', findRichText: true),
      findsNothing,
    );
  });

  testWidgets('the Recovery detail says the same', (t) async {
    await _pump(
      t,
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const Scaffold(
          body: ReadinessDetail(
            data: ReadinessData(readiness: Metric(note: _note)),
          ),
        ),
      ),
    );
    expect(find.text(_plain), findsOneWidget);
    expect(find.textContaining('never imputed'), findsNothing);
  });

  testWidgets('a past day with no night: the past-day title, same sentence', (
    t,
  ) async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    app.repo = _Repo();
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ChangeNotifierProvider<AppState>.value(
          value: app,
          child: const Scaffold(body: HomeScreen(hour: 9)),
        ),
      ),
    );

    final back = find.bySemanticsLabel('Previous day');
    await _until(t, back);
    await t.runAsync(() => t.tap(back));
    await _until(t, find.text('Recovery is not scored'));

    expect(t.widget<DayNav>(find.byType(DayNav)).day, _yesterday);
    expect(find.text('Recovery is not scored'), findsOneWidget);
    expect(find.text('Recovery is not scored today'), findsNothing);
    expect(find.text(_plain), findsOneWidget);
    expect(find.textContaining('never imputed'), findsNothing);
  });
}

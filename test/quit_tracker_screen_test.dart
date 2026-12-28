// The quit tracker screen: not started, enough nights, too few nights, reset,
// and the read behind it.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/quit_compare.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/screens/quit_tracker.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _today = '2026-06-12';
const _quit = '2026-06-01';

Map<String, double> _nights(String last, int n, double v) =>
    {for (var i = 0; i < n; i++) dayLabelBefore(last, i)!: v};

QuitNights _data({required int before, required int now}) => (
      imported: const {},
      series: {
        for (final (key, was, isNow) in [
          ('rhr', 60.0, 56.0),
          ('rmssd', 40.0, 45.0),
          ('tst_min', 400.0, 430.0),
        ])
          key: {
            ..._nights('2026-05-31', before, was),
            ..._nights(_today, now, isNow),
          },
      },
    );

Future<void> _prefs(Map<String, Object> values) async {
  SharedPreferences.setMockInitialValues(values);
  await Prefs.reload();
}

/// Refuses every change to the quit date while [refuse] is set, and stores
/// nothing, the way a full disk does.
class _RefusingStore extends InMemorySharedPreferencesStore {
  _RefusingStore(super.data) : super.withData();
  bool refuse = true;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      refuse && key == 'flutter.$kQuitDate'
          ? false
          : super.setValue(valueType, key, value);

  @override
  Future<bool> remove(String key) async =>
      refuse && key == 'flutter.$kQuitDate' ? false : super.remove(key);
}

Future<_RefusingStore> _refusing(Map<String, Object> stored) async {
  SharedPreferences.setMockInitialValues({});
  final store = _RefusingStore(
      {for (final e in stored.entries) 'flutter.${e.key}': e.value});
  SharedPreferencesStorePlatform.instance = store;
  await Prefs.reload();
  return store;
}

Future<void> _pump(WidgetTester t, QuitNights nights,
    {DateTime Function()? now}) async {
  t.view.physicalSize = const Size(440, 1600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: buildTheme(Brightness.light),
    home: QuitTracker(
        nights: nights, now: now ?? () => DateTime(2026, 6, 12, 12)),
  ));
  await t.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('not started: pick, start, and the choice is stored', (t) async {
    await _prefs({});
    await _pump(t, _data(before: 14, now: 7));
    expect(find.text('What did you stop?'), findsOneWidget);
    expect(find.textContaining('Day '), findsNothing);
    await t.tap(find.text('Vaping'));
    await t.pump();
    await t.tap(find.text('Start'));
    await t.pumpAndSettle();
    expect(find.text('Day 1'), findsOneWidget);
    expect(readQuit(), (kind: 'vaping', date: _today));
  });

  testWidgets('started with enough nights: before, now and the difference',
      (t) async {
    await _prefs({kQuitKind: 'smoking', kQuitDate: _quit});
    await _pump(t, _data(before: 14, now: 7));
    expect(find.text('Day 12'), findsOneWidget);
    expect(find.text('Before 60 bpm, now 56 bpm'), findsOneWidget);
    expect(find.text('−4'), findsOneWidget);
    expect(find.text('Before 40 ms, now 45 ms'), findsOneWidget);
    expect(find.text('+5'), findsOneWidget);
    expect(find.text('+30m'), findsOneWidget);
    expect(find.textContaining('Other things change these numbers too'),
        findsOneWidget);
  });

  testWidgets('too few nights now: says how many more, no difference',
      (t) async {
    await _prefs({kQuitKind: 'smoking', kQuitDate: _quit});
    await _pump(t, _data(before: 14, now: 1));
    expect(find.text('Needs 2 more nights'), findsNWidgets(3));
    expect(find.text('−4'), findsNothing);
  });

  testWidgets('nothing or too little from before: said, with no difference',
      (t) async {
    await _prefs({kQuitKind: 'alcohol', kQuitDate: _quit});
    await _pump(t, _data(before: 0, now: 7));
    expect(
        find.text('No data from the 14 days before you quit\nNow 56 bpm'),
        findsOneWidget);
    expect(find.text('−4'), findsNothing);

    await t.pumpWidget(const SizedBox());
    await _pump(t, _data(before: 3, now: 1));
    expect(
        find.text('Too few nights from before you quit: 3 of 5 needed\n'
            'Now: needs 2 more nights'),
        findsNWidgets(3));
  });

  testWidgets('only imported readings before: says so, not "no data"', (t) async {
    await _prefs({kQuitKind: 'smoking', kQuitDate: _quit});
    final d = _data(before: 14, now: 7);
    await _pump(t, (
      series: d.series,
      imported: _nights('2026-05-31', 14, 0).keys.toSet(),
    ));
    expect(
        find.text('For this metric, only imported readings in the 14 days '
            'before you quit, and those are not compared\nNow 56 bpm'),
        findsOneWidget);
    expect(find.textContaining('No data'), findsNothing);
  });

  testWidgets('an open screen moves to the next day at midnight', (t) async {
    await _prefs({kQuitKind: 'smoking', kQuitDate: _quit});
    var now = DateTime(2026, 6, 12, 23, 59, 30);
    await _pump(t, _data(before: 14, now: 7), now: () => now);
    expect(find.text('Day 12'), findsOneWidget);
    now = DateTime(2026, 6, 13, 0, 0, 1);
    await t.pump(const Duration(seconds: 31));
    expect(find.text('Day 13'), findsOneWidget);
  });

  testWidgets('a refused start stays on setup and can be tried again',
      (t) async {
    final store = await _refusing({});
    await _pump(t, _data(before: 14, now: 7));
    await t.tap(find.text('Start'));
    await t.pumpAndSettle();
    expect(find.textContaining('Could not save'), findsOneWidget);
    expect(find.text('Day 1'), findsNothing);
    store.refuse = false;
    await t.tap(find.text('Start'));
    await t.pumpAndSettle();
    expect(find.text('Day 1'), findsOneWidget);
    expect(find.textContaining('Could not save'), findsNothing);
  });

  testWidgets('a refused end keeps the tracker and can be tried again',
      (t) async {
    final store = await _refusing({kQuitKind: 'smoking', kQuitDate: _quit});
    await _pump(t, _data(before: 14, now: 7));
    Future<void> end() async {
      await t.tap(find.text('Stop tracking'));
      await t.pumpAndSettle();
      await t.tap(find.text('Remove'));
      await t.pumpAndSettle();
    }

    await end();
    expect(find.textContaining('Could not save'), findsOneWidget);
    expect(find.text('Day 12'), findsOneWidget);
    store.refuse = false;
    await end();
    expect(find.text('What did you stop?'), findsOneWidget);
  });

  testWidgets('ending it asks first, then goes back to the start', (t) async {
    await _prefs({kQuitKind: 'smoking', kQuitDate: _quit});
    await _pump(t, _data(before: 14, now: 7));
    await t.tap(find.text('Stop tracking'));
    await t.pumpAndSettle();
    await t.tap(find.text('Keep it'));
    await t.pumpAndSettle();
    expect(find.text('Day 12'), findsOneWidget);

    await t.tap(find.text('Stop tracking'));
    await t.pumpAndSettle();
    await t.tap(find.text('Remove'));
    await t.pumpAndSettle();
    expect(find.text('What did you stop?'), findsOneWidget);
    final sp = await SharedPreferences.getInstance();
    expect(sp.containsKey(kQuitKind), isFalse);
    expect(sp.containsKey(kQuitDate), isFalse);
  });

  test('a stored value that is not a kind and a real date is no tracker',
      () async {
    await _prefs({kQuitKind: 'smoking', kQuitDate: '2026-02-31'});
    expect(readQuit(), isNull);
    await _prefs({kQuitKind: 'smoking', kQuitDate: '999999999-01-01'});
    expect(readQuit(), isNull);
    await _prefs({kQuitKind: 'other', kQuitDate: _quit});
    expect(readQuit(), isNull);
    await _prefs({kQuitKind: 'smoking'});
    expect(readQuit(), isNull);
    await _prefs({kQuitKind: 'smoking', kQuitDate: _quit});
    expect(readQuit(), (kind: 'smoking', date: _quit));
  });

  test('the read takes the three series from the before window on', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'quit_tracker_$pid.db';
    addTearDown(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(
          '${await databaseFactory.getDatabasesPath()}/${LocalDb.dbName}');
    });
    await LocalDb.putMetricSeriesValue('2026-05-17', 'rhr', 70);
    await LocalDb.putMetricSeriesValue('2026-05-18', 'rhr', 60);
    await LocalDb.putMetricSeriesValue('2026-06-10', 'tst_min', 420);
    final d = await loadQuitNights(_quit);
    expect(d.series['rhr'], {'2026-05-18': 60.0});
    expect(d.series['rmssd'], isEmpty);
    expect(d.series['tst_min'], {'2026-06-10': 420.0});
    expect(d.imported, isEmpty);
    expect(dayLabelBefore(_quit, kQuitBeforeDays), '2026-05-18');
  });
}

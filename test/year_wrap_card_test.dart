// The way in to the year wrap: the rows it is built from, and when Home shows
// its card.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/yearwrap/year_card.dart';
import 'package:openstrap_edge/ui2/yearwrap/year_story.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Repo extends LocalRepository {
  var reads = 0;
  Future<void>? wait;
  @override
  Future<
      ({
        List<({String date, double? steps, double? sleepMin})> days,
        Map<String, double> lifted,
      })> yearWrapRows(int year) async {
    reads++;
    await wait;
    return (
      days: [
        for (var d = 1; d <= 28; d++)
          (date: '$year-11-${'$d'.padLeft(2, '0')}', steps: 9000.0, sleepMin: 450.0),
      ],
      lifted: <String, double>{},
    );
  }
}

Future<void> _lift(String id, DateTime at,
    {String status = 'done', int private = 0}) async {
  final db = await LocalDb.instance;
  final ts = at.millisecondsSinceEpoch ~/ 1000;
  await db.insert('sessions', {
    'id': id,
    'start_ts': ts,
    'end_ts': ts + 1800,
    'type': 'weights',
    'status': status,
    'source': 'manual',
    'private': private,
    'created_at': ts,
  });
  for (final (seq, reps, kg) in [(0, 10, 50.0), (1, 5, 60.0), (2, 12, null)]) {
    await db.insert('strength_set', {
      'session_id': id,
      'seq': seq,
      'exercise_key': 'squat',
      'set_index': seq,
      'reps': reps,
      'load_kg': kg,
    });
  }
}

void main() {
  test('rows: the year only, no live or private lifting', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'year_wrap_card_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    addTearDown(LocalDb.close);
    await LocalDb.putMetricSeriesValue('2025-12-31', 'steps', 1);
    await LocalDb.putMetricSeriesValue('2026-01-01', 'steps', 7000);
    await LocalDb.putMetricSeriesValue('2026-01-01', 'tst_min', 430);
    await LocalDb.putMetricSeriesValue('2026-12-31', 'tst_min', 400);
    await LocalDb.putMetricSeriesValue('2027-01-01', 'steps', 2);
    await _lift('a', DateTime(2026, 3, 2, 9));
    await _lift('b', DateTime(2026, 3, 2, 18));
    await _lift('live', DateTime(2026, 3, 3), status: 'live');
    await _lift('secret', DateTime(2026, 3, 4), private: 1);
    await _lift('old', DateTime(2025, 12, 31, 23));

    final r = await LocalDb.yearWrapRows(2026);
    expect(
        r.days.toSet(),
        {
          (date: '2026-01-01', steps: 7000.0, sleepMin: 430.0),
          (date: '2026-12-31', steps: null, sleepMin: 400.0),
        });
    expect(r.lifted, {'2026-03-02': 1600.0});
  });

  group('the Home card', () {
    late _Repo repo;
    Future<void> pump(WidgetTester t, DateTime now) async {
      repo = _Repo();
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: YearWrapCard(now: () => now, repo: repo)),
      ));
      await t.pumpAndSettle();
    }

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.reload();
    });

    testWidgets('outside the window: no card and nothing read', (t) async {
      await pump(t, DateTime(2026, 12, 20));
      expect(find.text('Your 2026'), findsNothing);
      expect(repo.reads, 0);
    });

    testWidgets('December: stays after it was watched', (t) async {
      await pump(t, DateTime(2026, 12, 29));
      await t.tap(find.text('Watch'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(YearStory), findsOneWidget);
      t.state<NavigatorState>(find.byType(Navigator)).pop();
      await t.pumpAndSettle();
      expect(find.text('Your 2026'), findsOneWidget);
    });

    testWidgets('coming back on another day shows and changes it', (t) async {
      var now = DateTime(2026, 12, 25, 20);
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: YearWrapCard(now: () => now, repo: _Repo())),
      ));
      await t.pumpAndSettle();
      expect(find.text('Your 2026'), findsNothing);
      Future<void> backOn(DateTime day) async {
        for (final s in const [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
        ]) {
          t.binding.handleAppLifecycleStateChanged(s);
        }
        now = day;
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pumpAndSettle();
      }

      await backOn(DateTime(2026, 12, 26, 9));
      expect(find.text('Steps, sleep and lifting so far.'), findsOneWidget);
      await backOn(DateTime(2027, 1, 1, 9));
      expect(find.text('Steps, sleep and lifting.'), findsOneWidget);
    });

    testWidgets('January: last year, until it was watched', (t) async {
      await pump(t, DateTime(2027, 1, 2));
      expect(find.text('Your 2026'), findsOneWidget);
      await t.tap(find.text('Watch'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      t.state<NavigatorState>(find.byType(Navigator)).pop();
      await t.pumpAndSettle();
      expect(find.text('Your 2026'), findsNothing);
      await pump(t, DateTime(2027, 1, 3));
      expect(find.text('Your 2026'), findsNothing);
    });

    testWidgets('a read still out when it was watched does not bring it back',
        (t) async {
      await pump(t, DateTime(2027, 1, 2));
      final gate = Completer<void>();
      repo.wait = gate.future;
      t.binding
        ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
        ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(repo.reads, 2);
      await t.tap(find.text('Watch'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      t.state<NavigatorState>(find.byType(Navigator)).pop();
      await t.pumpAndSettle();
      gate.complete();
      await t.pumpAndSettle();
      expect(find.text('Your 2026'), findsNothing);
    });
  });
}

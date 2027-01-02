// The way in to the year wrap: the rows it is built from, and when Home shows
// its card.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/year_wrap_rows.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/yearwrap/wrap_entry.dart';
import 'package:openstrap_edge/ui2/yearwrap/wrap_screen.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'year_wrap_fixture.dart';

class _Repo extends LocalRepository {
  final FakeYear Function(int year)? of;
  _Repo([this.of]);
  var reads = 0;
  Future<void>? wait;
  @override
  Future<YearWrapRows> yearWrapRows(int year) async {
    reads++;
    await wait;
    if (of != null) return of!(year).rows;
    return (FakeYear(year)
          ..body(DateTime(year, 9, 1), DateTime(year, 12, 25)))
        .rows;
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

    final db = await LocalDb.instance;
    var n = 0;
    for (final (date, label) in [('2026-05-01', 'Eggs'), ('2026-05-01', 'Eggs'), ('2025-05-01', 'Rice')]) {
      await db.insert('food_entry', {
        'date': date,
        'id': 'f${n++}',
        'at_ts': 1,
        'meal': 'lunch',
        'label': label,
        'created_at': 1,
        'updated_at': 1,
      });
    }

    final r = await LocalDb.yearWrapRows(2026);
    // The first days of the next year are for "asleep already".
    expect(r.series['steps'], {'2026-01-01': 7000.0, '2027-01-01': 2.0});
    expect(r.series['tst_min'], {'2026-01-01': 430.0, '2026-12-31': 400.0});
    expect(r.hasEarlier, isTrue);
    expect([for (final s in r.sessions) s['id']], ['a', 'b']);
    expect({for (final s in r.sets) s['session_id']}, {'a', 'b'});
    expect(r.sets, hasLength(6));
    expect(r.foods, [
      {'label': 'Eggs', 'date': '2026-05-01', 'n': 2},
    ]);
    expect((await LocalDb.yearWrapRows(2025)).hasEarlier, isFalse);

    // A route without a heart rate has no splits; it still has a distance.
    final ts = DateTime(2026, 3, 2, 9).millisecondsSinceEpoch ~/ 1000;
    await LocalDb.appendRoutePoints('a', [
      for (var i = 0; i < 3; i++)
        {'session_id': 'a', 'seq': i, 'ts_ms': (ts + i * 300) * 1000, 'lat': 0.0, 'lng': i * .005},
    ]);
    await db.update('sessions', {'entered_distance_m': 5000.0}, where: "id = 'b'");
    for (final (at, source) in [(1, 'confirmed'), (2, 'rejected')]) {
      await db.insert('sleep_nap', {
        'start_ts': ts + at * 7200,
        'end_ts': ts + at * 7200 + 1800,
        'day_id': '2026-03-02',
        'source': source,
        'created_at': ts,
      });
    }
    // The breathing screen stores its start in milliseconds.
    for (final (at, seconds) in [
      (DateTime(2025, 6, 1), 60),
      (DateTime(2026, 3, 2, 21), 300),
      (DateTime(2027, 6, 1), 90),
    ]) {
      await LocalDb.putBreathingSession(
        startedAt: at.millisecondsSinceEpoch,
        endedAt: at.millisecondsSinceEpoch + seconds * 1000,
        pattern: 'box',
        seconds: seconds,
      );
    }
    final full = await LocalRepositoryImpl(getProfileMap: () => const {}).yearWrapRows(2026);
    expect(full.sessions[0]['meters'], closeTo(1113, 5));
    expect(full.sessions[1]['meters'], 5000);
    expect(full.naps, hasLength(1));
    expect(full.breathing, [
      {
        'started_at':
            DateTime(2026, 3, 2, 21).millisecondsSinceEpoch ~/ 1000,
        'seconds': 300,
      },
    ]);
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
      expect(find.byType(WrapPlayer), findsOneWidget);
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
      expect(find.text('Your 2026'), findsOneWidget);
      await backOn(DateTime(2027, 1, 1, 9));
      expect(find.text('Your 2026'), findsOneWidget);
      await backOn(DateTime(2027, 2, 1, 9));
      expect(find.text('Your 2026'), findsNothing);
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

    testWidgets('watched from Profile, it leaves Home too', (t) async {
      await pump(t, DateTime(2027, 1, 2));
      final c = t.element(find.byType(YearWrapCard));
      final year = (await loadWrap(repo, (year: 2026, open: false), now: DateTime(2027, 1, 2)))!;
      unawaited(openWrap(c, year));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      t.state<NavigatorState>(find.byType(Navigator)).pop();
      await t.pumpAndSettle();
      expect(find.text('Your 2026'), findsNothing);
    });

    test('a year with nothing to tell is not offered', () async {
      final two = _Repo((year) => FakeYear(year)
        ..hasEarlier = false
        ..workout('running', DateTime(year, 12, 27, 9))
        ..workout('running', DateTime(year, 12, 28, 9)));
      expect(await loadWrap(two, (year: 2026, open: true), now: DateTime(2026, 12, 29)), isNull);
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

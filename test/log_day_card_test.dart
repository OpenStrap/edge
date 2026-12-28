// The Today "Log your day" card: shows until the day has a reflection, opens
// the Journal on the same label the Journal itself uses, and collapses to a
// one-line row once logged.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/grammar.dart';
import 'package:openstrap_edge/ui2/screens/journal_compose.dart';
import 'package:openstrap_edge/ui2/screens/log_day_card.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

DateTime _noon() => DateTime(2026, 3, 11, 12);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    await LocalDb.close();
    LocalDb.dbName = 'log_day_card_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDown(() async {
    Prefs.logDayRolloverMax = 360;
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  Future<void> mount(WidgetTester t, {DateTime Function()? now}) async {
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(body: LogDayCard(now: now ?? _noon)),
      ),
    );
    // The first check reads the real DB, which may be creating it.
    await t.runAsync(() async {
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await t.pump();
        if ((t.any(find.byType(ActionCard)) ||
            t.any(find.text('Logged today')))) {
          break;
        }
      }
    });
    await t.pump();
  }

  Future<void> settle(WidgetTester t) async {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await t.pump(const Duration(milliseconds: 600));
  }

  testWidgets('nothing logged: shows the card', (t) async {
    await mount(t);
    expect(find.byType(ActionCard), findsOneWidget);
    expect(find.text('Log your day'), findsOneWidget);
    expect(find.text('Open'), findsOneWidget);
    expect(find.text('Logged today'), findsNothing);
  });

  testWidgets('renders nothing while the first check is pending', (t) async {
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(body: LogDayCard(now: _noon)),
      ),
    );
    expect(find.byType(ActionCard), findsNothing);
    expect(find.text('Logged today'), findsNothing);
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await t.pump();
  });

  testWidgets('already logged: one-line row, no card', (t) async {
    await t.runAsync(
      () => LocalDb.putJournalMetrics('2026-03-11', {
        'mood': const JournalMetricValue(4),
      }),
    );
    await mount(t);
    expect(find.byType(ActionCard), findsNothing);
    expect(find.text('Logged today'), findsOneWidget);
    expect(find.text('Edit'), findsOneWidget);
  });

  testWidgets('tap opens the Journal on its own day; logging collapses it', (
    t,
  ) async {
    await mount(t);
    await t.tap(find.byType(ActionCard));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    final compose = t.widget<JournalCompose>(find.byType(JournalCompose));
    expect(compose.date, isNull);

    await t.runAsync(
      () => LocalDb.putJournalMetrics('2026-03-11', {
        'mood': const JournalMetricValue(3),
      }),
    );
    Navigator.of(t.element(find.byType(JournalCompose))).pop();
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    await settle(t);
    expect(find.byType(ActionCard), findsNothing);
    expect(find.text('Logged today'), findsOneWidget);
  });

  testWidgets('rollover: at 01:00 the check uses yesterday, like the Journal', (
    t,
  ) async {
    Prefs.logDayRolloverMax = 360;
    Prefs.setInt(Prefs.logDayRolloverMin, 180);
    await t.runAsync(
      () => LocalDb.putJournalMetrics('2026-03-10', {
        'mood': const JournalMetricValue(5),
      }),
    );
    await mount(t, now: () => DateTime(2026, 3, 11, 1));
    expect(find.text('Logged today'), findsOneWidget);
    expect(find.byType(ActionCard), findsNothing);
  });

  // Real DB turns with a pump between each, so the card's reads settle.
  Future<void> real(WidgetTester t) => t.runAsync(() async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await t.pump();
    }
  });

  testWidgets('a new day after resume brings the card back', (t) async {
    var now = DateTime(2026, 3, 11, 12);
    await t.runAsync(
      () => LocalDb.putJournalMetrics('2026-03-11', {
        'mood': const JournalMetricValue(4),
      }),
    );
    await mount(t, now: () => now);
    expect(find.text('Logged today'), findsOneWidget);

    now = DateTime(2026, 3, 12, 9);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await real(t);
    await t.pump();
    expect(find.byType(ActionCard), findsOneWidget);
    expect(find.text('Logged today'), findsNothing);
  });

  testWidgets('logged elsewhere while covered: collapses on pop', (t) async {
    await mount(t);
    expect(find.byType(ActionCard), findsOneWidget);
    final nav = Navigator.of(t.element(find.byType(LogDayCard)));
    unawaited(
      nav.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('x')),
        ),
      ),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    await t.runAsync(
      () => LocalDb.putJournalMetrics('2026-03-11', {
        'mood': const JournalMetricValue(2),
      }),
    );
    nav.pop();
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    await real(t);
    await t.pump();
    expect(find.text('Logged today'), findsOneWidget);
  });

  testWidgets('an IndexedStack tab switch re-checks', (
    t,
  ) async {
    final tab = ValueNotifier(0);
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ValueListenableBuilder<int>(
          valueListenable: tab,
          builder: (_, i, _) => Scaffold(
            body: IndexedStack(
              index: i,
              children: [
                LogDayCard(now: _noon),
                const Text('other'),
              ],
            ),
          ),
        ),
      ),
    );
    await real(t);
    await t.pump();
    expect(find.byType(ActionCard), findsOneWidget);
    tab.value = 1;
    await t.pump();
    await t.runAsync(
      () => LocalDb.putJournalMetrics('2026-03-11', {
        'mood': const JournalMetricValue(2),
      }),
    );
    tab.value = 0;
    await t.pump();
    await real(t);
    await t.pump();
    expect(find.text('Logged today'), findsOneWidget);
  });
}

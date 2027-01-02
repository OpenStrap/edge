// The opt-in "How was yesterday?" sheet: when it shows, what it opens, and the
// ways it must stay quiet.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/daily_log_prompt.dart';
import 'package:openstrap_edge/ui2/screens/journal_compose.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _yesterday = '2026-03-10';
const _title = 'How was yesterday?';
DateTime _now() => DateTime(2026, 3, 11, 9);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  Future<void> reset({bool enabled = true, String shownOn = ''}) async {
    SharedPreferences.setMockInitialValues({
      'notif_daily_log_prompt': enabled,
      if (shownOn.isNotEmpty) Prefs.dailyLogPromptShownOn: shownOn,
    });
    await Prefs.reload();
  }

  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'daily_log_prompt_sheet_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    await reset();
  });

  tearDown(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  late BuildContext hostContext;

  Future<void> mount(WidgetTester t) async {
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Builder(
          builder: (c) {
            hostContext = c;
            return const Scaffold(body: Text('host'));
          },
        ),
      ),
    );
  }

  // Runs the call on the real event loop (it reads the real DB) and lets it
  // settle, without awaiting it: it completes when the sheet is dismissed.
  Future<void> fire(WidgetTester t, {bool Function()? locked}) async {
    await t.runAsync(() async {
      unawaited(
        maybeShowDailyLogPrompt(hostContext, now: _now, isLocked: locked),
      );
      await Future<void>.delayed(const Duration(milliseconds: 1500));
    });
    await t.pump();
    await t.pump(const Duration(milliseconds: 1500));
  }

  testWidgets('enabled and nothing logged: shows the sheet', (t) async {
    await mount(t);
    await fire(t);
    expect(find.text(_title), findsOneWidget);
    expect(find.text('Log yesterday'), findsOneWidget);
    expect(find.text('Not today'), findsOneWidget);
  });

  testWidgets('writes the stamp when the sheet shows', (t) async {
    await mount(t);
    await fire(t);
    expect(Prefs.getString(Prefs.dailyLogPromptShownOn, ''), '2026-03-11');
  });

  testWidgets('Log yesterday opens the journal on yesterday', (t) async {
    await mount(t);
    await fire(t);
    await t.tap(find.text('Log yesterday'));
    // The prompt's future lives on the real event loop: it resumes after the
    // sheet's route is gone, then pushes the journal.
    for (var i = 0; i < 2; i++) {
      await t.pump(const Duration(milliseconds: 500));
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
    }
    await t.pump(const Duration(milliseconds: 500));
    final compose = t.widget<JournalCompose>(find.byType(JournalCompose));
    expect(compose.date, _yesterday);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('Not today closes the sheet', (t) async {
    await mount(t);
    await fire(t);
    await t.tap(find.text('Not today'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 1500));
    expect(find.text(_title), findsNothing);
    expect(find.byType(JournalCompose), findsNothing);
  });

  testWidgets('a second call the same day shows nothing', (t) async {
    await mount(t);
    await fire(t);
    await t.tap(find.text('Not today'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 1500));
    await fire(t);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('two overlapping calls show one sheet', (t) async {
    await mount(t);
    await t.runAsync(() async {
      unawaited(maybeShowDailyLogPrompt(hostContext, now: _now));
      unawaited(maybeShowDailyLogPrompt(hostContext, now: _now));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
    });
    await t.pump();
    await t.pump(const Duration(milliseconds: 1500));
    expect(find.text(_title), findsOneWidget);
  });

  testWidgets('disabled shows nothing and writes no stamp', (t) async {
    await reset(enabled: false);
    await mount(t);
    await fire(t);
    expect(find.text(_title), findsNothing);
    expect(Prefs.getString(Prefs.dailyLogPromptShownOn, ''), '');
  });

  testWidgets('yesterday already rated shows nothing', (t) async {
    await mount(t);
    await t.runAsync(
      () => LocalDb.putJournalMetrics(_yesterday, {
        'mood': const JournalMetricValue(4),
      }),
    );
    await fire(t);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('a route pushed over the host shows nothing', (t) async {
    await mount(t);
    unawaited(
      Navigator.of(
        hostContext,
      ).push(MaterialPageRoute<void>(builder: (_) => const Text('over'))),
    );
    await t.pumpAndSettle();
    await fire(t);
    expect(find.text(_title), findsNothing);
    expect(Prefs.getString(Prefs.dailyLogPromptShownOn, ''), '');
  });

  testWidgets('app locked shows nothing and writes no stamp', (t) async {
    await mount(t);
    await fire(t, locked: () => true);
    expect(find.text(_title), findsNothing);
    expect(Prefs.getString(Prefs.dailyLogPromptShownOn, ''), '');
  });

  testWidgets('shows after unlock when an earlier call found it locked', (
    t,
  ) async {
    await mount(t);
    var locked = true;
    await fire(t, locked: () => locked);
    expect(find.text(_title), findsNothing);
    locked = false;
    await fire(t, locked: () => locked);
    expect(find.text(_title), findsOneWidget);
  });
}

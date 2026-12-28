// "Try again" on an unsaved session stores the session, then its edited sets.
// When the sets fail, the screen has to keep saying so, and the next retry
// must not store the session a second time.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _notSaved = 'This session is not saved yet';

void main() {
  late Database db;

  Future<void> deleteDb() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
  }

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_retry_save_sets_test.db';
    await deleteDb();
    db = await LocalDb.instance;
  });

  tearDown(deleteDb);

  testWidgets('a retry whose sets fail stays unsaved, then writes only the sets',
      (tester) async {
    tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    final start = DateTime(2026, 5, 20, 7, 15);
    final draft = ActivityResult(
      allActivities.firstWhere((a) => archOf(a) == Arch.strength),
      start: start,
      duration: const Duration(minutes: 45),
      strength: StrengthLog([LoggedSet('bench_press', 8, loadKg: 50, at: start)]),
    );
    var sessionSaves = 0;
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: ActivitySummary(draft, weightKg: 75, onRetrySave: () async {
        sessionSaves++;
        return draft.copyWith(sessionId: 'sess-1');
      }),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Splits'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('50 kg × 8'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '55');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Overview'));
    await tester.pumpAndSettle();

    // The write runs on a real isolate, so wait for it outside the fake clock.
    Future<void> retry() async {
      await tester.tap(find.text('Try again'));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    await tester.runAsync(() => db.execute(
        'CREATE TRIGGER fail_sets BEFORE INSERT ON strength_set '
        "BEGIN SELECT RAISE(ABORT, 'disk'); END"));
    await retry();
    expect(find.text(_notSaved), findsOneWidget);
    expect(find.text('Failed to save changes'), findsOneWidget);

    await tester.runAsync(() => db.execute('DROP TRIGGER fail_sets'));
    await retry();
    expect(find.text(_notSaved), findsNothing);
    expect(find.text('Failed to save changes'), findsNothing);
    expect(sessionSaves, 1);
    final rows = await tester.runAsync(() => LocalDb.strengthSets('sess-1'));
    expect(rows!.map((s) => s['load_kg']), [55.0]);
  });
}

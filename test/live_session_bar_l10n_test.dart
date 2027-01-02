// The bar above the tabs during a workout speaks the user's language.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/live_guide_harness.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'live_session_bar_l10n_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });
  tearDownAll(() async => LocalDb.close());

  Future<void> show(WidgetTester t, LiveGuideApp app, String type) async {
    app.state.activeWorkout = LiveWorkoutState(
      startTime: DateTime.now(),
      targetKcal: 300,
      workoutId: 'w',
      type: type,
    );
    app.state.notifyListeners();
    await settleLiveGuide(t);
  }

  testWidgets('a German user gets a German running-workout bar', (t) async {
    tolerateKnownNextOverflows();
    final app = await pumpLiveGuideApp(t, locale: const Locale('de'));
    await show(t, app, 'walking');
    expect(find.text('Training läuft'), findsOneWidget);
    expect(find.text('Gehen'), findsWidgets);
    expect(find.text('Walking'), findsNothing);
    expect(find.bySemanticsLabel(RegExp('Back to your')), findsNothing);

    // A type this build does not know.
    app.state.activeWorkout = null;
    app.state.notifyListeners();
    await settleLiveGuide(t);
    await show(t, app, 'no_such_activity');
    expect(find.text('Training läuft – zum Beenden tippen'), findsOneWidget);
    app.state.activeWorkout = null;
  });
}

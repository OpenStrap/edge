// WHY: History is the only way into "Log a past workout". Once sessions exist,
// the full card sat below every one of them, so a month of workouts hid it
// (#1340). With sessions, a row under the summary tiles replaces that card.
// With none, the full card stays: its explanation is useful when nothing else
// is on screen.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/guides/help_entry.dart';
import 'package:openstrap_edge/ui2/screens/log_workout.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 07:00, [ago] days back: inside the 30 days History opens on.
DateTime _day(int ago) {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day - ago, 7);
}

class _Repo extends LocalRepository {
  _Repo(this.sessions);
  final int sessions;

  @override
  Future<Map<String, dynamic>> getProfile() async => {'weight_kg': 70.0};
  @override
  Future<Map<String, dynamic>> getInsights() async => {};
  @override
  Future<Map<String, dynamic>> getRecords() async => {
    'workouts_tracked': sessions,
  };
  @override
  Future<Map<String, dynamic>> getChart(
    String metric, {
    int? from,
    int? to,
    Set<String> signals = const {},
  }) async => {'points': []};
  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async => {
    'workouts': [
      for (var i = 0; i < sessions; i++)
        {
          'id': 'session-$i',
          'type': 'running',
          'start_ts':
              _day(i + 1).millisecondsSinceEpoch ~/ 1000,
          'duration_min': 40,
          'strain': 8.0,
          'calories': 400,
          'max_hr': 170,
        },
    ],
  };
}

const _screen = Size(390, 844);

/// Activity, opened on History, as a phone shows it: 390 × 844, no scrolling.
Future<AppLocalizations> _history(
  WidgetTester t,
  int sessions, {
  double textScale = 1,
}) async {
  SharedPreferences.setMockInitialValues({});
  await Prefs.ensureLoaded();
  t.view.physicalSize = _screen;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final app = AppState.forTesting()..repo = _Repo(sessions);
  addTearDown(app.dispose);
  await t.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<UnitsController>(
          create: (_) => UnitsController.seed(UnitSystem.metric),
        ),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: const Scaffold(body: WorkoutScreen()),
      ),
    ),
  );
  await t.pumpAndSettle();
  final l = lookupAppLocalizations(const Locale('en'));
  // At large text the History tab can sit past the right edge. Bring it into
  // view, open it, then put the page back at its top: what a user sees on
  // opening History.
  await t.ensureVisible(find.text(l.workoutTabHistory));
  await t.pumpAndSettle();
  await t.tap(find.text(l.workoutTabHistory));
  await t.pumpAndSettle();
  t.state<ScrollableState>(_list).position.jumpTo(0);
  await t.pumpAndSettle();
  expect(
    find.text(sessions > 0 ? l.workoutTrackedLabel : l.workoutNoSessionsTitle),
    findsOneWidget,
    reason: 'History is open',
  );
  return l;
}

final _list = find
    .descendant(of: find.byType(ListView), matching: find.byType(Scrollable))
    .first;

void main() {
  setUpAll(() async {
    // The default test font is a block one em wide per glyph. At 3.1x the
    // session cards overflow in it, and in the font the app ships they don't.
    final fonts = Directory(
      'assets/fonts/Manrope',
    ).listSync().whereType<File>().where((f) => f.path.endsWith('.ttf'));
    for (final family in const ['Manrope', '.SF Pro Text']) {
      final loader = FontLoader(family);
      for (final file in fonts) {
        loader.addFont(file.readAsBytes().then(ByteData.sublistView));
      }
      await loader.load();
    }

    sqfliteFfiInit();
    // Keep SQLite replies on the widget test's event loop, as the History
    // layout test does, so no real-time waits are needed.
    databaseFactory = databaseFactoryFfiNoIsolate;
    await LocalDb.close();
    LocalDb.dbName = 'ui2_workout_history_log_past_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    await LocalDb.instance;
  });
  tearDownAll(() async => LocalDb.close());

  testWidgets(
    'with 20 sessions, "Log a past workout" is on the first screen and '
    'the card below the list is gone',
    (t) async {
      final l = await _history(t, 20);
      final row = find.text(l.workoutLogPastFix);
      expect(
        t.state<ScrollableState>(_list).position.pixels,
        0,
        reason: 'nothing has scrolled',
      );
      expect(
        row.hitTestable(),
        findsOneWidget,
        reason: 'reachable without scrolling past every session',
      );
      expect(t.getRect(row).bottom, lessThanOrEqualTo(_screen.height));

      // The row replaces the bottom card; it does not add a second entry.
      // The help link is the list's last child: the old card sat just above it.
      await t.scrollUntilVisible(
        find.byType(HelpEntry),
        600,
        scrollable: _list,
      );
      await t.pumpAndSettle();
      expect(find.text(l.workoutLogPastTitle), findsNothing);
      // The row is still built up there: History builds its whole list.
      expect(find.text(l.workoutLogPastFix).hitTestable(), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('with 20 sessions, tapping the row opens LogWorkout', (t) async {
    final l = await _history(t, 20);
    final row = find.text(l.workoutLogPastFix);
    expect(row.hitTestable(), findsOneWidget);
    await t.tap(row);
    await t.pumpAndSettle();
    expect(find.byType(LogWorkout), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('with no sessions, the full card stays', (t) async {
    final l = await _history(t, 0);
    expect(find.text(l.workoutLogPastTitle), findsOneWidget);
    expect(find.text(l.workoutLogPastBody), findsOneWidget);
    expect(
      find.text(l.workoutLogPastFix),
      findsOneWidget,
      reason: 'the card alone, with no row beside it',
    );
    await t.tap(find.text(l.workoutLogPastFix));
    await t.pumpAndSettle();
    expect(find.byType(LogWorkout), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('at 3.1x text, the row lays out whole and starts on the first '
      'screen', (t) async {
    final l = await _history(t, 20, textScale: 3.1);
    final row = find.text(l.workoutLogPastFix);
    expect(t.takeException(), isNull, reason: 'no overflow');
    expect(row.hitTestable(), findsOneWidget);
    expect(t.getRect(row).top, lessThan(_screen.height));
    await t.pumpWidget(const SizedBox());
  });
}

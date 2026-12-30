// A detected workout has no sport, so one tap on Confirm always saved it as
// "Other". The card now offers what this user logs most, one tap each.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/manual_session.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/screens/detected_activities.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _start = 1787157000;

ActivitySuggestion _found(ActivityKind kind, {String? sport}) =>
    ActivitySuggestion(
        id: kind.name,
        kind: kind,
        startTs: _start,
        endTs: _start + 1800,
        revision: 0,
        details: {'sport': ?sport});

class _Repo extends LocalRepository {
  _Repo(this.items);
  List<ActivitySuggestion> items;
  String? savedType;
  @override
  Future<List<ActivitySuggestion>> pendingActivities() async => items.toList();
  @override
  Future<int> pendingActivityCount() async => items.length;
  @override
  Future<List<SessionSpan>> savedSessionSpans() async => [];
  @override
  Future<void> confirmActivity(ActivitySuggestion s,
      {int? startTs,
      int? endTs,
      String? workoutType,
      List<ActivitySuggestion> mergeWith = const []}) async {
    savedType = workoutType;
    items.removeWhere((i) => i.id == s.id);
  }
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    LocalDb.dbName = 'detected_workout_sport_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
  });
  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
  });

  /// [logged] is how many finished sessions of each type the user has.
  Future<_Repo> pump(WidgetTester t, List<ActivitySuggestion> items,
      Map<String, int> logged) async {
    SharedPreferences.setMockInitialValues({'notify_auto_detect': false});
    t.view.physicalSize = const Size(1170, 3000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      final db = await LocalDb.instance;
      await db.delete('sessions');
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var n = 0;
      for (final MapEntry(key: type, value: count) in logged.entries) {
        for (var i = 0; i < count; i++) {
          n++;
          await db.insert('sessions', {
            'id': 's$n',
            'type': type,
            'status': 'done',
            'source': 'manual',
            'start_ts': now - n * 86400,
            'end_ts': now - n * 86400 + 1800,
            'created_at': now,
          });
        }
      }
    });
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final repo = _Repo(items);
    app.repo = repo;
    await t.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<ThemeController>(
            create: (_) =>
                ThemeController.seed(AppThemeChoice.light, Brightness.light)),
      ],
      child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const DetectedActivitiesScreen()),
    ));
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    await t.pumpAndSettle();
    return repo;
  }

  testWidgets('offers the three most logged, and one tap saves that sport',
      (t) async {
    final repo = await pump(t, [_found(ActivityKind.workout)],
        {'running': 4, 'cycling': 3, 'padel': 2, 'yoga': 1});
    expect(find.text('Log as'), findsOneWidget);
    expect(find.text('Running'), findsOneWidget);
    expect(find.text('Padel'), findsOneWidget);
    expect(find.text('Yoga'), findsNothing);

    await t.tap(find.text('Cycling'));
    await t.pumpAndSettle();
    expect(repo.savedType, 'cycling');
    expect(repo.items, isEmpty);
  });

  testWidgets('Confirm still saves it as Other', (t) async {
    final repo =
        await pump(t, [_found(ActivityKind.workout)], {'running': 1});
    await t.tap(find.text('Confirm'));
    await t.pumpAndSettle();
    expect(repo.savedType, 'other');
  });

  testWidgets('a sport the detector named is on the card Confirm saves it from',
      (t) async {
    final repo = await pump(
        t, [_found(ActivityKind.workout, sport: 'walking')], {});
    expect(find.text('30 min · Walking'), findsOneWidget);
    await t.tap(find.text('Confirm'));
    await t.pumpAndSettle();
    expect(repo.savedType, 'walking');
  });

  testWidgets('merging a workout with a walk does not call it all walking',
      (t) async {
    final repo = await pump(t, [
      const ActivitySuggestion(
          id: 'walk',
          kind: ActivityKind.workout,
          startTs: _start + 2100,
          endTs: _start + 3600,
          revision: 0,
          details: {'sport': 'walking'}),
      _found(ActivityKind.workout),
    ], {});
    await t.tap(find.text('Merge into one workout'));
    await t.pumpAndSettle();
    await t.tap(find.text('Merge 2 workouts'));
    await t.pumpAndSettle();
    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();
    expect(repo.savedType, 'other');
  });

  testWidgets('a sport used meanwhile is offered on the next read', (t) async {
    await pump(t, [_found(ActivityKind.workout)], {});
    expect(find.text('Log as'), findsNothing);
    await t.runAsync(() async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await (await LocalDb.instance).insert('sessions', {
        'id': 'new',
        'type': 'running',
        'status': 'done',
        'source': 'manual',
        'start_ts': now - 3600,
        'end_ts': now - 1800,
        'created_at': now,
      });
      t
          .state<RevisionReload>(find.byType(DetectedActivitiesScreen))
          .reload();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pumpAndSettle();
    expect(find.text('Running'), findsOneWidget);
  });

  testWidgets('nothing to offer: no history, a nap, or a sport already named',
      (t) async {
    await pump(t, [_found(ActivityKind.workout)], {});
    expect(find.text('Log as'), findsNothing);
    await pump(t, [_found(ActivityKind.nap)], {'running': 1});
    expect(find.text('Log as'), findsNothing);
    await pump(t, [_found(ActivityKind.workout, sport: 'running')],
        {'cycling': 1});
    expect(find.text('Log as'), findsNothing);
  });
}

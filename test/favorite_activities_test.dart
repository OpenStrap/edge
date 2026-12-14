import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/locale_controller.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/favorites.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/activity/picker.dart';
import 'package:openstrap_edge/ui2/activity/setup.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

import 'backup/backup_support.dart';

class _EmptyRepo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getProfile() async => {'weight_kg': 70.0};

  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async =>
      {'workouts': const <Map<String, dynamic>>[]};
}

final _liveHost = ActivityHost(onStart: (_) async => true);

Widget _frame(Widget child, {Locale? locale}) => MaterialApp(
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: buildTheme(Brightness.light),
      home: child,
    );

Widget _workoutApp(AppState app) => MaterialApp(
      theme: buildTheme(Brightness.light),
      home: MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider<LocaleController>.value(
            value: LocaleController.seed(null),
          ),
        ],
        child: const Scaffold(body: WorkoutScreen()),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  group('pure favorite activity helpers', () {
    test('decode canonicalizes, drops unknowns, and deduplicates in order', () {
      expect(decodeFavoriteActivities(''), isEmpty);
      expect(decodeFavoriteActivities('not json'), isEmpty);
      expect(decodeFavoriteActivities('{"walking": true}'), isEmpty);
      expect(
        decodeFavoriteActivities(
          '["Walking", "", 42, "does_not_exist", "running", "walking"]',
        ),
        ['walking', 'running'],
      );
    });

    test('toggle adds at the end, removes in place, and canonicalizes', () {
      var keys = const <String>[];
      keys = toggleFavoriteKey(keys, 'walking');
      keys = toggleFavoriteKey(keys, 'yoga');
      keys = toggleFavoriteKey(keys, 'running');
      expect(keys, ['walking', 'yoga', 'running']);

      keys = toggleFavoriteKey(keys, 'yoga');
      expect(keys, ['walking', 'running']);

      // Non-canonical stored key is cleanly removed instead of stranded.
      expect(toggleFavoriteKey(['Walking'], 'walking'), isEmpty);
      expect(toggleFavoriteKey(keys, ''), ['walking', 'running']);
    });

    test('forYouQuickActivities puts favorites first and pads up to 3', () {
      final walking = activityByName('walking')!;
      final cycling = activityByName('cycling')!;
      final yoga = activityByName('yoga')!;
      final hiking = activityByName('hiking')!;
      final swimming = activityByName('swimming')!;

      expect(
        forYouQuickActivities(const []).map((a) => a.typeKey).toList(),
        ['running', 'weight_training', 'cycling'],
      );
      expect(
        forYouQuickActivities([walking]).map((a) => a.typeKey).toList(),
        ['walking', 'running', 'weight_training'],
      );
      expect(
        forYouQuickActivities([cycling]).map((a) => a.typeKey).toList(),
        ['cycling', 'running', 'weight_training'],
      );
      expect(
        forYouQuickActivities([walking, yoga, hiking, swimming])
            .map((a) => a.typeKey)
            .toList(),
        ['walking', 'yoga', 'hiking'],
      );
    });
  });

  group('FavoriteActivities store', () {
    test('toggle persists to Prefs and removes non-canonical restored keys',
        () async {
      SharedPreferences.setMockInitialValues({
        Prefs.favoriteActivities: '["Walking"]',
      });
      await Prefs.reload();

      final walking = activityByName('walking')!;
      expect(FavoriteActivities.instance.keys, ['walking']);
      expect(FavoriteActivities.instance.isFavorite(walking), isTrue);

      var calls = 0;
      void listener() => calls++;
      FavoriteActivities.instance.addListener(listener);
      addTearDown(() => FavoriteActivities.instance.removeListener(listener));

      FavoriteActivities.instance.toggle(walking);
      expect(calls, 1);
      expect(FavoriteActivities.instance.isFavorite(walking), isFalse);
      expect(FavoriteActivities.instance.keys, isEmpty);
      expect(Prefs.getString(Prefs.favoriteActivities, ''), '[]');
    });
  });

  group('ActivityPicker and ActivitySetup favorites', () {
    testWidgets('starring from search shows FAVORITES with only starred items',
        (t) async {
      t.view.physicalSize = const Size(390 * 3, 1400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);

      final mostUsed = [
        activityByName('running')!,
        activityByName('cycling')!,
      ];
      await t.pumpWidget(
        _frame(
          ActivityPicker(weightKg: 70, host: _liveHost, mostUsed: mostUsed),
        ),
      );
      await t.pumpAndSettle();

      expect(find.text('MOST DONE'), findsOneWidget);
      expect(find.text('FAVORITES'), findsNothing);

      await t.enterText(find.byType(TextField), 'Walking');
      await t.pumpAndSettle();

      await t.tap(find.bySemanticsLabel('Add Walking to favorites'));
      await t.pumpAndSettle();
      expect(FavoriteActivities.instance.keys, ['walking']);

      await t.enterText(find.byType(TextField), '');
      await t.pumpAndSettle();

      expect(find.text('FAVORITES'), findsOneWidget);
      expect(find.text('MOST DONE'), findsNothing);
      expect(find.text('QUICK START'), findsNothing);
      expect(find.text('Walking'), findsOneWidget);
      expect(find.text('Running'), findsNothing);
    });

    testWidgets('ActivitySetup star button in NavBar toggles favorite state',
        (t) async {
      t.view.physicalSize = const Size(390 * 3, 1400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);

      final walking = activityByName('walking')!;
      await t.pumpWidget(
        _frame(ActivitySetup(walking, weightKg: 70, host: _liveHost)),
      );
      await t.pumpAndSettle();

      await t.tap(find.bySemanticsLabel('Add Walking to favorites'));
      await t.pumpAndSettle();
      expect(FavoriteActivities.instance.isFavorite(walking), isTrue);

      await t.tap(find.bySemanticsLabel('Remove Walking from favorites'));
      await t.pumpAndSettle();
      expect(FavoriteActivities.instance.isFavorite(walking), isFalse);
    });

    testWidgets('gallery previews with ActivityHost.none never write favorites',
        (t) async {
      t.view.physicalSize = const Size(390 * 3, 1400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);

      final walking = activityByName('walking')!;
      await t.pumpWidget(_frame(ActivitySetup(walking)));
      await t.pumpAndSettle();
      expect(find.byType(FavoriteStarButton), findsNothing);

      await t.pumpWidget(_frame(const ActivityPicker()));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), 'Walking');
      await t.pumpAndSettle();
      expect(find.byType(ActivityRow), findsWidgets);
      expect(find.byType(FavoriteStarButton), findsNothing);
      expect(Prefs.getString(Prefs.favoriteActivities, ''), isEmpty);
    });

    testWidgets(
        'narrow localized retag picker keeps star toggle and row pick separate',
        (t) async {
      t.view.physicalSize = const Size(320 * 3, 1400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);

      Activity? picked;
      await t.pumpWidget(
        _frame(
          ActivityPicker(
            weightKg: 70,
            onPick: (_, a) => picked = a,
          ),
          locale: const Locale('de'),
        ),
      );
      await t.pumpAndSettle();

      await t.enterText(find.byType(TextField), 'Gehen');
      await t.pumpAndSettle();

      final star = find.bySemanticsLabel('Gehen zu Favoriten hinzufügen');
      expect(star, findsOneWidget);
      await t.tap(star);
      await t.pumpAndSettle();
      expect(FavoriteActivities.instance.keys, ['walking']);
      expect(picked, isNull);

      final row = find.ancestor(
        of: find.text('Gehen'),
        matching: find.byType(ActivityRow),
      );
      await t.tapAt(t.getRect(row).center);
      await t.pumpAndSettle();
      expect(picked?.typeKey, 'walking');
      expect(FavoriteActivities.instance.keys, ['walking']);
      expect(t.takeException(), isNull);
    });
  });

  group('WorkoutScreen favorites and backup restore', () {
    testWidgets(
        'For you puts favorites first padded to 3; Activities shows only starred items under FAVORITES',
        (t) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);

      final app = AppState.forTesting();
      addTearDown(app.dispose);
      app.repo = _EmptyRepo();

      await t.pumpWidget(_workoutApp(app));
      await t.pumpAndSettle();

      List<String> quickTileNames() => t
          .widgetList<WorkoutQuickTile>(find.byType(WorkoutQuickTile))
          .map((w) => w.a.name)
          .toList();

      expect(quickTileNames(), ['Running', 'Weight training', 'Cycling']);

      await t.tap(find.text('Activities'));
      await t.pumpAndSettle();
      expect(find.text('QUICK START'), findsOneWidget);
      expect(find.text('FAVORITES'), findsNothing);
      expect(quickTileNames().length, 6);

      final starWalking = find.bySemanticsLabel('Add Walking to favorites');
      await t.scrollUntilVisible(
        starWalking,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await t.tap(starWalking);
      await t.pumpAndSettle();

      await t.drag(find.byType(ListView).first, const Offset(0, 1200));
      await t.pumpAndSettle();
      expect(find.text('FAVORITES'), findsOneWidget);
      expect(find.text('QUICK START'), findsNothing);
      expect(quickTileNames(), ['Walking']);

      await t.tap(find.text('For you'));
      await t.pumpAndSettle();
      expect(quickTileNames(), ['Walking', 'Running', 'Weight training']);
    });

    testWidgets(
        'backup restore updates ordered favorites on an already-mounted WorkoutScreen',
        (t) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);

      late BackupEnv env;
      late String backupPath;
      await t.runAsync(() async {
        env = await BackupEnv.create('fav_backup_roundtrip.db');
        await env.seedData();
        await Prefs.reload();
        FavoriteActivities.instance.toggle(activityByName('yoga')!);
        FavoriteActivities.instance.toggle(activityByName('walking')!);
        backupPath = await LocalDb.exportCopy();
        await env.wipe();
        await Prefs.reload();
      });
      addTearDown(() => t.runAsync(() => env.dispose()));

      final app = AppState.forTesting();
      addTearDown(app.dispose);
      app.repo = _EmptyRepo();

      await t.pumpWidget(_workoutApp(app));
      // LocalDb uses sqfliteFfi (real isolate I/O), so let _loadWorkoutData
      // finish outside FakeAsync before asserting on the loaded screen.
      for (var i = 0; i < 20; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await t.pump();
        if (find.byType(WorkoutQuickTile).evaluate().isNotEmpty) break;
      }

      List<String> quickTileNames() => t
          .widgetList<WorkoutQuickTile>(find.byType(WorkoutQuickTile))
          .map((w) => w.a.name)
          .toList();

      expect(quickTileNames(), ['Running', 'Weight training', 'Cycling']);

      await t.runAsync(() async {
        await LocalDb.importFromDbFile(backupPath);
        await Prefs.reload();
      });
      FavoriteActivities.instance.reloaded();
      await t.pump();

      expect(quickTileNames(), ['Yoga', 'Walking', 'Running']);
    });
  });
}

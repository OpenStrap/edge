import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/coach.dart';
import 'package:openstrap_edge/ui2/screens/journal_compose.dart';
import 'package:openstrap_edge/ui2/screens/nutrition_screen.dart';
import 'package:openstrap_edge/ui2/screens/wellness_screen.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Documents extends PathProviderPlatform {
  var path = Completer<String>();
  @override
  Future<String> getApplicationDocumentsPath() => path.future;
}

class _Config extends CoachConfig {
  @override
  bool get configured => true;
}

class _Repo extends LocalRepository {
  final fields = Completer<List<JournalFieldSpec>>();
  final insights = Completer<Map<String, dynamic>>();

  @override
  Future<List<JournalFieldSpec>> getJournalFields() => fields.future;
  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(
    String date,
  ) async => {};
  @override
  Future<List<Map<String, dynamic>>> getJournal({String range = '30d'}) async =>
      [
        {'date': todayLabel(), 'note': 'Walk by the lake'},
      ];
  @override
  Future<Map<String, dynamic>> getJournalInsights({String range = '90d'}) =>
      insights.future;
  @override
  Future<Map<String, dynamic>> getWeekdayEffect({
    String key = 'readiness',
  }) async => {};
  @override
  Future<Map<String, dynamic>> getToday() async => {};
}

Future<void> _show(WidgetTester t, Widget screen, _Repo repo) async {
  t.view.physicalSize = const Size(440, 1600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(
          create: (_) => AppState.forTesting()..repo = repo,
        ),
        ChangeNotifierProvider<CoachConfig>(create: (_) => _Config()),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(body: screen),
      ),
    ),
  );
  await t.pump();
}

final _pending = find.byWidgetPredicate(
  (w) => w is PendingContent && w.pending,
);

Future<void> _until(WidgetTester t, Finder target) async {
  final timer = Stopwatch()..start();
  while (target.evaluate().isEmpty &&
      timer.elapsed < const Duration(seconds: 10)) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await t.pump(const Duration(milliseconds: 20));
  }
  expect(target, findsOneWidget);
  await t.pumpAndSettle();
  expect(_pending, findsNothing);
}

// Keep a transaction open so store reads wait while the widget clock advances.
Future<void> _holdStore(WidgetTester t, Future<void> Function() check) async {
  late Completer<void> release;
  late Future<void> transaction;
  await t.runAsync(() async {
    final db = await LocalDb.instance;
    release = Completer<void>();
    final entered = Completer<void>();
    transaction = db.transaction<void>((_) {
      entered.complete();
      return release.future;
    });
    await entered.future;
  });
  try {
    await check();
  } finally {
    release.complete();
    await t.runAsync(() => transaction);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'stored_screen_loading_$pid.db';
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      '${await databaseFactory.getDatabasesPath()}/${LocalDb.dbName}',
    );
  });

  // Why: until the stored note arrives, an editable blank can overwrite it.
  testWidgets('Journal keeps the editor closed until the entry arrives', (
    t,
  ) async {
    // catches: exposing Save or leaving the form on a spinner during the read.
    final repo = _Repo();
    await _show(t, JournalCompose(date: todayLabel()), repo);
    expect(find.text('Journal'), findsOneWidget);
    expect(_pending, findsOneWidget);
    expect(find.text('Save'), findsNothing);
    repo.fields.complete([]);
    await _until(t, find.text('Walk by the lake'));
    expect(find.text('Save'), findsWidgets);
  });

  // Why: the history can be slow even after the journal itself has opened.
  testWidgets('Weight waits for history before deciding there is no trend', (
    t,
  ) async {
    // catches: reporting too few entries while SQLite is busy.
    final repo = _Repo()..fields.complete([kJournalFieldsByKey['weight_kg']!]);
    await _show(t, JournalCompose(date: todayLabel()), repo);
    await t.pumpAndSettle();
    await _holdStore(t, () async {
      await t.tap(find.text('See the trend'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(_pending, findsOneWidget);
      expect(find.text('Not enough entries for a trend'), findsNothing);
    });
    await _until(t, find.text('Not enough entries for a trend'));
  });

  // Why: missing evidence for a link is a result of the analysis.
  testWidgets('Journal findings wait for the history analysis', (t) async {
    // catches: showing a negative finding before the analysis returns.
    final repo = _Repo();
    await _show(t, const JournalFindings(), repo);
    expect(find.text('What you log'), findsOneWidget);
    expect(_pending, findsOneWidget);
    expect(find.text('Nothing separated itself yet'), findsNothing);
    repo.insights.complete({});
    await _until(t, find.text('Nothing separated itself yet'));
  });

  // Why: tabs are usable during a read, but the empty meal list is unknown.
  testWidgets('Nutrition keeps its tabs while the day is unread', (t) async {
    // catches: hiding all navigation or treating an unread day as empty.
    await _holdStore(t, () async {
      await _show(t, const NutritionScreen(), _Repo());
      expect(find.text('Week'), findsOneWidget);
      expect(_pending, findsOneWidget);
      expect(find.text('Nothing logged today'), findsNothing);
    });
    await _until(t, find.text('Nothing logged today'));
  });

  // Why: the transcript and the menu each read the chat store independently.
  testWidgets('Coach waits separately for restore and past chats', (t) async {
    // catches: treating a held directory lookup as a first conversation.
    final previous = PathProviderPlatform.instance;
    final docs = _Documents();
    final root = Directory.systemTemp.createTempSync('coach_read');
    PathProviderPlatform.instance = docs;
    addTearDown(() {
      PathProviderPlatform.instance = previous;
      root.deleteSync(recursive: true);
    });
    await t.runAsync(() => LocalDb.instance);
    await _show(t, const CoachScreen(), _Repo());
    final restoring = _pending.evaluate().length;
    final composers = find.byType(TextField).evaluate().length;
    docs.path.complete(root.path);
    await _until(t, find.byType(TextField));
    docs.path = Completer<String>();
    await t.tap(
      find.byWidgetPredicate(
        (w) => w is Pressable && w.semanticLabel == 'Chats and AI settings',
      ),
    );
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(find.text('New chat'), findsOneWidget);
    final reading = _pending.evaluate().length;
    final empty = find.textContaining('Nothing yet').evaluate().length;
    docs.path.complete(root.path);
    await _until(t, find.textContaining('Nothing yet'));
    expect((restoring, composers, reading, empty), (1, 0, 1, 0));
  });
}

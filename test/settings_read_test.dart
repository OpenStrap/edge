import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/profile/data.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart';
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<Database> _open(WidgetTester t, AppState app) async {
  SharedPreferences.setMockInitialValues({Prefs.devMode: true});
  await Prefs.reload();
  final db = await t.runAsync(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'settings_${DateTime.now().microsecondsSinceEpoch}.db';
    return LocalDb.instance;
  });
  addTearDown(() async {
    app.dispose();
    await LocalDb.close();
    await databaseFactory.deleteDatabase(db!.path);
  });
  return db!;
}

Widget _frame(AppState app, Widget screen) => ChangeNotifierProvider.value(
  value: app,
  child: MaterialApp(
    theme: buildTheme(Brightness.dark),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: screen,
  ),
);

Future<void> _held(
  WidgetTester t,
  Database db,
  Future<void> Function() check,
) async {
  late Completer<void> release;
  late Future<void> transaction;
  await t.runAsync(() async {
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

Future<void> _until(WidgetTester t, Finder target) async {
  final deadline = Stopwatch()..start();
  // A visible category can finish before the disk and retention reads.
  // Their placeholders keep animating until real I/O gets a turn.
  final pending = find.byWidgetPredicate((w) => w is PendingContent && w.pending);
  while ((target.evaluate().isEmpty || pending.evaluate().isNotEmpty) &&
      deadline.elapsed < const Duration(seconds: 10)) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await t.pump(const Duration(milliseconds: 20));
  }
  expect(target, findsOneWidget);
  expect(pending, findsNothing);
  await t.pumpAndSettle();
}

class _TwoSensors extends AppState {
  _TwoSensors() : super.forTesting();

  bool refuseRead = false;
  @override
  List<Map<String, Object?>> get sensors {
    if (refuseRead) throw StateError('devices unavailable');
    return const [
      {'id': 'a', 'adapter_id': 'polar_pmd', 'label': 'First'},
      {'id': 'b', 'adapter_id': 'polar_pmd', 'label': 'Second'},
    ];
  }
}

void main() {
  // Why: the editor may report an empty list only after a successful read.
  // catches: a refused read leaves the editor spinning or hides retry.
  testWidgets('source priorities recover after the store refuses a read', (
    t,
  ) async {
    final app = AppState.forTesting();
    final db = await _open(t, app);
    await t.runAsync(
      () => db.execute('ALTER TABLE signal_priority RENAME TO held_priority'),
    );
    await t.pumpWidget(_frame(app, const SignalPriorityScreen()));
    await _until(t, find.text('This could not be read'));
    expect(find.textContaining('Nothing to order.'), findsNothing);
    await t.runAsync(
      () => db.execute('ALTER TABLE held_priority RENAME TO signal_priority'),
    );
    await _held(t, db, () async {
      await t.tap(find.text('Try again'));
      await t.pump();
      expect(find.text('Which source wins'), findsOneWidget);
      expect(
        t.widget<PendingContent>(find.byType(PendingContent)).pending,
        isTrue,
      );
      expect(find.textContaining('Nothing to order.'), findsNothing);
      expect(find.text('This could not be read'), findsNothing);
    });
    await _until(t, find.textContaining('Nothing to order.'));
    expect(
      t.widget<PendingContent>(find.byType(PendingContent)).pending,
      isFalse,
    );
  });

  testWidgets('a saved order survives a refused background read', (t) async {
    final app = _TwoSensors();
    final db = await _open(t, app);
    await t.pumpWidget(_frame(app, const SignalPriorityScreen()));
    final list = find.byType(ReorderableListView).first;
    await _until(t, find.textContaining('Drag to reorder'));
    List<Key?> keys() => [
      for (final tile in t.widgetList<ListTile>(
        find.descendant(of: list, matching: find.byType(ListTile)),
      )) tile.key,
    ];
    final original = keys();
    expect(original, hasLength(2));
    app.refuseRead = true;
    final reorder = t.widget<ReorderableListView>(list).onReorder;
    await t.runAsync(() async {
      await (reorder as Future<void> Function(int, int))(0, 2);
      expect(await db.query('signal_priority', where: 'user_set = 1'),
          hasLength(2));
    });
    await t.pumpAndSettle();
    expect(find.text('This could not be read'), findsNothing);
    expect(keys(), original.reversed.toList());
    expect(find.text('Back to the default order'), findsOneWidget);
  });

  // Why: a held measurement must not hide the names or publish zero bytes.
  // catches: replacing the whole group with a spinner during measurement.
  testWidgets('storage retains category labels while measuring sizes', (
    t,
  ) async {
    final app = AppState.forTesting();
    final db = await _open(t, app);
    await t.runAsync(
      () => db.insert('decoded_onehz', {
        'device_id': '',
        'ts_ms': 1700000000000,
        'rec_ts': 1700000000,
        'counter': 1,
        'hr': 73,
      }),
    );
    const category = 'Second-by-second readings';
    final row = find.byWidgetPredicate(
      (w) => w is SetRow && w.title == category,
    );
    final value = find.descendant(
      of: row,
      matching: find.byType(PendingContent),
    );
    await _held(t, db, () async {
      await t.pumpWidget(
        _frame(app, const DataScreen(section: DataSection.storage)),
      );
      expect(find.text(category), findsOneWidget);
      expect(t.widget<PendingContent>(value).pending, isTrue);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
    await _until(
      t,
      find.descendant(of: row, matching: find.textContaining(RegExp(r'\d'))),
    );
    expect(t.widget<PendingContent>(value).pending, isFalse);
  });

  testWidgets('wearable day retries a refused read in place', (t) async {
    final app = AppState.forTesting();
    final db = await _open(t, app);
    await t.runAsync(
      () => db.execute('ALTER TABLE observation RENAME TO held_observation'),
    );
    await t.pumpWidget(_frame(app,
        const WearableDayScreen(deviceId: 'watch', adapterId: 'garmin')));
    await _until(t, find.text('This could not be read'));
    await t.runAsync(
      () => db.execute('ALTER TABLE held_observation RENAME TO observation'),
    );
    await t.tap(find.text('Try again'));
    await _until(t, find.text('Use this wearable (developer)'));
    expect(find.text('This could not be read'), findsNothing);
  });

  // Why: even two watches of the same model must never share a score or action.
  // catches: keeping the old device's score and use action until the next read.
  testWidgets('changing wearable hides prior numbers and actions', (t) async {
    final app = AppState.forTesting();
    final db = await _open(t, app);
    await t.runAsync(
      () => db.insert('observation', {
        'device_id': 'first',
        'date': todayLabel(),
        'ts_ms': 1,
        'source_kind': 'watch',
        'vendor_key': 'body_battery',
        'value': 71,
        'attribution': 'device',
      }),
    );
    Widget watch(String id) =>
        _frame(app, WearableDayScreen(deviceId: id, adapterId: 'garmin'));
    await t.pumpWidget(watch('first'));
    final score = find.textContaining('71');
    final use = find.text('Use this wearable (developer)');
    await _until(t, score);
    expect(use, findsOneWidget);
    await _held(t, db, () async {
      await t.pumpWidget(watch('second'));
      expect(find.byType(NavBar), findsOneWidget);
      expect(score, findsNothing);
      expect(use, findsNothing);
      expect(
        t.widget<PendingContent>(find.byType(PendingContent)).pending,
        isTrue,
      );
    });
    await _until(t, use);
    expect(score, findsNothing);
  });
}

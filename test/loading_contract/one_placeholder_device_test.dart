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
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart';
import 'package:openstrap_edge/ui2/skeleton/load_memory.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

import '../support/placeholder_frames.dart';

const _capture = ValueKey('loading-tab-capture');

Future<Database> _open(WidgetTester t, AppState app) async {
  SharedPreferences.setMockInitialValues({Prefs.devMode: true});
  await Prefs.reload();
  final db = await t.runAsync(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'one_placeholder_${DateTime.now().microsecondsSinceEpoch}.db';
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
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: RepaintBoundary(key: _capture, child: screen),
  ),
);

Future<void> _realFrame(WidgetTester t) async {
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
  await t.pump(const Duration(milliseconds: 20));
}

void main() {
  setUp(LoadMemory.reset);

  // why: the owner, on the same-brand-watch capture: "We are again seeing that
  // same issue of loading text lines and then a card-based layout, whereas
  // the card-based layout is the correct placeholder."
  testWidgets('ACCEPTANCE: a wearable switch shows only the card-shaped '
      'placeholder and the card surface never fades', (t) async {
    final app = AppState.forTesting();
    final db = await _open(t, app);
    await t.runAsync(() async {
      for (final watch in [('first', 71), ('second', 38)]) {
        await db.insert('observation', {
          'device_id': watch.$1,
          'date': todayLabel(),
          'ts_ms': 1,
          'source_kind': 'watch',
          'vendor_key': 'body_battery',
          'value': watch.$2,
          'attribution': 'device',
        });
      }
    });
    Widget watch(String id) =>
        _frame(app, WearableDayScreen(deviceId: id, adapterId: 'garmin'));
    const id = 'wearable-day';
    final pending = find.byWidgetPredicate((w) =>
        w is RememberedLayout && w.id.endsWith(id) && w.pending);
    await t.pumpWidget(watch('first'));
    for (var i = 0; i < 400 &&
        (find.textContaining('71').evaluate().isEmpty ||
            pending.evaluate().isNotEmpty); i++) {
      await _realFrame(t);
    }
    expect(find.textContaining('71'), findsWidgets);
    final card = await settledCardColour(t, id);

    // Hold the store so the second watch's read stays out.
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
    final held = <PlaceholderFrame>[];
    try {
      await t.pumpWidget(watch('second'));
      for (var ms = 0; ms <= 400; ms += 20) {
        await t.pump(const Duration(milliseconds: 20));
        expect(find.textContaining('71'), findsNothing,
            reason: 'the first watch\'s number under the second at $ms ms');
        held.add(await classifyFrame(t, ms, id, card));
      }
    } finally {
      release.complete();
      await t.runAsync(() => transaction);
    }
    final after = <PlaceholderFrame>[];
    for (var i = 0; i < 400 &&
        (find.textContaining('38').evaluate().isEmpty ||
            pending.evaluate().isNotEmpty || after.length < 40); i++) {
      await _realFrame(t);
      after.add(await classifyFrame(t, 420 + i * 20, id, card));
    }
    expect(find.textContaining('38'), findsWidgets);
    expect(held.where((f) => f.kind != 'card-shaped').map((f) => '$f'),
        isEmpty, reason: 'every held frame plans the cards');
    expect([...held, ...after].where((f) => !f.cardSolid).map((f) => '$f'),
        isEmpty, reason: 'the card surface is solid in every frame');
  });
}

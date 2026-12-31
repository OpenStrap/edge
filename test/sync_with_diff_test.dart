import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// the old per-family skeleton, kept as the oracle
Future<void> _old(BuildContext c, String start, Future<bool> Function() sync,
    String Function(AppLocalizations?) fail) async {
  final l = AppLocalizations.of(c);
  final messenger = ScaffoldMessenger.maybeOf(c);
  messenger?.showSnackBar(SnackBar(content: Text(start)));
  final ok = await sync();
  if (!c.mounted) return;
  messenger?.hideCurrentSnackBar();
  messenger?.showSnackBar(
      SnackBar(content: Text(ok ? (l?.devicesSynced ?? 'Synced.') : fail(l))));
}

String _text(WidgetTester t) {
  final f = find.byType(SnackBar);
  if (f.evaluate().isEmpty) return '';
  return t
      .widget<Text>(find.descendant(of: f.first, matching: find.byType(Text)))
      .data!;
}

class _RestoredApp extends AppState {
  _RestoredApp() : super.forTesting();

  @override
  final List<Map<String, Object?>> sensors = const [
    {'id': 'ring-old', 'adapter_id': 'colmi', 'remote_id': null},
  ];
}

void main() {
  testWidgets('Sync now on a ring restored from a backup says to pair it again',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = _RestoredApp();
    addTearDown(app.dispose);
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: ChangeNotifierProvider<AppState>.value(
        value: app,
        child: const Scaffold(
          body: DeviceDetail(HealthSource(
            name: 'Ring',
            kind: 'ring',
            tier: null,
            icon: Icons.circle_outlined,
            deviceId: 'ring-old',
            family: 'colmi',
          )),
        ),
      ),
    ));
    await t.pump();
    await t.tap(find.text('Sync now'));
    await t.pump();
    expect(_text(t), contains('Pair it again'));
    await t.pumpWidget(const SizedBox());
  });

  test('a ring paired again is the one a sync reaches', () {
    const old = HealthSource(
        name: 'Ring', kind: 'ring', tier: null, icon: Icons.circle_outlined,
        deviceId: 'ring-old', family: 'colmi');
    const gone = {'id': 'ring-old', 'adapter_id': 'colmi', 'remote_id': ''};
    expect(
        sensorNeedsPairing(old, const [
          gone,
          {'id': 'watch', 'adapter_id': 'garmin', 'remote_id': 'AA'},
        ]),
        isTrue);
    expect(
        sensorNeedsPairing(old, const [
          gone,
          {'id': 'ring-new', 'adapter_id': 'colmi', 'remote_id': 'BB'},
        ]),
        isFalse);
  });

  for (final ok in [true, false]) {
    testWidgets('same snackbars as the old skeleton, ok=$ok', (t) async {
      late BuildContext ctx;
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: Builder(builder: (c) {
          ctx = c;
          return const SizedBox();
        })),
      ));
      Future<List<String>> run(Future<void> Function() f) async {
        final seen = <String>[];
        final fut = f();
        await t.pump();
        seen.add(_text(t));
        await fut;
        for (var i = 0; i < 4; i++) {
          await t.pump(const Duration(milliseconds: 500));
        }
        seen.add(_text(t));
        return seen;
      }

      // fail text is read after the sync ran, in both
      var state = 'pre';
      final oldR = await run(() => _old(
          ctx, 'go', () async { state = 'post'; return ok; }, (l) => state));
      state = 'pre';
      ScaffoldMessenger.of(ctx).removeCurrentSnackBar();
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(SnackBar), findsNothing);
      final newR = await run(() => syncWith(ctx,
          start: (_) => 'go',
          sync: () async { state = 'post'; return ok; },
          fail: (l) => state));
      expect(newR, oldR);
      expect(newR.last, ok ? 'Synced.' : 'post');
    });
  }

  testWidgets('a second tap while a sync runs does not start another',
      (t) async {
    late BuildContext ctx;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      })),
    ));
    final gate = Completer<bool>();
    var calls = 0;
    Future<void> tap() => syncWith(ctx,
        start: (_) => 'go',
        sync: () {
          calls++;
          return gate.future;
        },
        fail: (_) => 'failed');
    final first = tap();
    await tap();
    expect(calls, 1);
    await t.pump();
    expect(_text(t), startsWith('A sync is still running'));
    gate.complete(true);
    await first;
    await t.pumpAndSettle();
  });

  testWidgets('a tap during a sync no tap started is told to wait', (t) async {
    late BuildContext ctx;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      })),
    ));
    var busy = true, calls = 0;
    Future<void> tap() => syncWith(ctx,
        start: (_) => 'go',
        busy: () => busy,
        sync: () async {
          calls++;
          return true;
        },
        fail: (_) => 'failed');
    await tap();
    await t.pump();
    expect(calls, 0);
    expect(_text(t), startsWith('A sync is still running'));
    // The refused tap leaves nothing behind that blocks the next one.
    busy = false;
    await tap();
    expect(calls, 1);
    await t.pumpAndSettle();
  });

  testWidgets('the end of a sync leaves another screen\'s message up',
      (t) async {
    late BuildContext ctx;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      })),
    ));
    final gate = Completer<bool>();
    final run = syncWith(ctx,
        start: (_) => 'go', sync: () => gate.future, fail: (_) => 'failed');
    await t.pump();
    final m = ScaffoldMessenger.of(ctx)..removeCurrentSnackBar();
    m.showSnackBar(const SnackBar(
        content: Text('other'), duration: Duration(minutes: 1)));
    await t.pump();
    gate.complete(true);
    await run;
    await t.pump(const Duration(seconds: 1));
    expect(_text(t), 'other');
    m.clearSnackBars();
    await t.pumpAndSettle();
  });
}

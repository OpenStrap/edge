import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';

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

void main() {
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

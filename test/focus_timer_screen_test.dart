// The focus timer screen's states, and the reset wiring that stops the timer.
// AppState.forTesting has no notification plugin, so a started timer ends up
// with a refused notification: that is the failure state a real denied
// permission produces.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/grammar.dart';
import 'package:openstrap_edge/ui2/screens/focus_timer.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:provider/provider.dart';

Widget _host(AppState app) => ChangeNotifierProvider<AppState>.value(
      value: app,
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildTheme(Brightness.light),
        home: const FocusTimerScreen(),
      ),
    );

void main() {
  late AppState app;
  setUp(() => app = AppState.forTesting());
  tearDown(() => app.dispose());

  testWidgets('idle: meta says about the end time, no failure notices',
      (t) async {
    await t.pumpWidget(_host(app));
    expect(find.textContaining('at about the end time'), findsOneWidget);
    expect(find.text('Start'), findsOneWidget);
    expect(find.textContaining('could not be cleared'), findsNothing);
  });

  testWidgets('Custom has its own row under the presets', (t) async {
    await t.pumpWidget(_host(app));
    expect(find.byType(ChoiceTiles<int>), findsNWidgets(2));
  });

  testWidgets('a custom length states its range', (t) async {
    await t.pumpWidget(_host(app));
    await t.tap(find.text('Custom'));
    await t.pump();
    expect(find.text('1–240'), findsOneWidget);
  });

  testWidgets('running without a band or a notification says both plainly',
      (t) async {
    await t.pumpWidget(_host(app));
    await t.tap(find.text('Start'));
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    await t.pump();
    expect(find.text('Stop'), findsOneWidget);
    expect(find.textContaining('band is not connected'), findsOneWidget);
    expect(find.textContaining('notification could not be set'),
        findsOneWidget);
    await t.tap(find.text('Stop'));
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    await t.pump();
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('a cancel that failed is shown with a retry after stop',
      (t) async {
    await t.pumpWidget(_host(app));
    await t.tap(find.text('Start'));
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    await t.pump();
    // No plugin in tests: the cancel is refused.
    await t.tap(find.text('Stop'));
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    await t.pump();
    expect(app.focusTimer.cancelFailed, isTrue);
    expect(find.textContaining('could not be cleared'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('running shows the cancel warning next to the set-up warning',
      (t) async {
    await t.pumpWidget(_host(app));
    await t.tap(find.text('Start'));
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    await t.pump();
    // No plugin: the failed schedule's cleanup cancel is refused too.
    expect(app.focusTimer.cancelFailed, isTrue);
    expect(find.textContaining('notification could not be set'),
        findsOneWidget);
    expect(find.textContaining('could not be cleared'), findsOneWidget);
    await t.tap(find.text('Stop'));
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    await t.pump();
  });

  test('focusTimerMeta is set in every locale and drops the unconditional buzz',
      () {
    final en = File('lib/l10n/app_en.arb').readAsStringSync();
    expect(en.contains('Your band buzzes only while the app is still running'),
        isTrue);
    expect(en.contains('Buzzes your band and sends'), isFalse);
    // Each locale's wording of "only while the app is still running", so an
    // outdated unconditional-buzz copy fails here instead of passing on length.
    const appRunning = {
      'de': 'solange die App noch läuft',
      'es': 'mientras la app sigue abierta',
      'fr': "si l'app tourne encore",
      'hi': 'जब ऐप चल रहा हो',
      'it': "solo se l'app è ancora in esecuzione",
      'pt': 'enquanto o app ainda estiver em execução',
      'ru': 'только если приложение ещё работает',
      'th': 'เฉพาะเมื่อแอปยังทำงานอยู่',
      'zh': '只有应用仍在运行',
    };
    for (final code in ['de', 'es', 'fr', 'hi', 'it', 'pt', 'ru', 'th', 'zh']) {
      final f = File('lib/l10n/app_$code.arb').readAsStringSync();
      final m = RegExp(r'"focusTimerMeta": "([^"]+)"').firstMatch(f);
      expect(m, isNotNull, reason: code);
      expect(m!.group(1)!.length, greaterThan(20), reason: code);
      expect(m.group(1), contains(appRunning[code]!), reason: code);
    }
  });

  test('reset clears the timer cancel warning only after cancelAll succeeds',
      () {
    final src = File('lib/state/app_state.dart').readAsStringSync();
    final at = src.indexOf('await NotificationService.instance.cancelAll();');
    expect(at, greaterThanOrEqualTo(0));
    final next = src.indexOf('focusTimer.confirmClearedByReset();', at);
    expect(next, greaterThan(at));
    expect(src.substring(at, next).contains('catch'), isFalse);
  });

  test('reset stops the timer before the long cleanup, not after', () {
    final src = File('lib/state/app_state.dart').readAsStringSync();
    final guarded = src.substring(src.indexOf('Future<String?> _resetAllDataGuarded()'));
    final stop = guarded.indexOf('unawaited(focusTimer.stop());');
    final locked = guarded.indexOf('withBackupsQuiescedForReset(');
    expect(stop, greaterThanOrEqualTo(0));
    expect(stop, lessThan(locked));
  });
}

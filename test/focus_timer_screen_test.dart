// The focus timer screen's states, and the reset wiring that stops the timer.
// AppState.forTesting has no notification plugin, so a started timer ends up
// with a refused notification: that is the failure state a real denied
// permission produces.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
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

  test('reset stops the timer before the long cleanup, not after', () {
    final src = File('lib/state/app_state.dart').readAsStringSync();
    final guarded = src.substring(src.indexOf('Future<String?> _resetAllDataGuarded()'));
    final stop = guarded.indexOf('unawaited(focusTimer.stop());');
    final locked = guarded.indexOf('withBackupsQuiescedForReset(');
    expect(stop, greaterThanOrEqualTo(0));
    expect(stop, lessThan(locked));
  });
}

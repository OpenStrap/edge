// Community nudges (Discord / sponsor) under Home's rings. Home is kept alive
// in the shell's IndexedStack, so these pump the nudge inside one and switch
// tabs the way the shell does.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _discord = 'Come say hi';
const _dontShow = "Don't show this again";

Widget _shell(int index) => MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(
        body: IndexedStack(index: index, children: const [
          SingleChildScrollView(child: CommunityNudge()),
          SizedBox.shrink(),
        ]),
      ),
    );

Future<void> _pump(WidgetTester t, int index) async {
  t.view.physicalSize = const Size(390 * 3, 2000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(_shell(index));
  await t.pumpAndSettle();
}

Future<void> _revisitHome(WidgetTester t) async {
  await t.pumpWidget(_shell(1));
  await t.pumpAndSettle();
  await t.pumpWidget(_shell(0));
  await t.pumpAndSettle();
}

void main() {
  setUp(CommunityNudge.resetSession);

  testWidgets('a due card survives being scrolled out of a lazy list',
      (t) async {
    SharedPreferences.setMockInitialValues({
      'nudge.discord.last_shown_ms': 1,
      'nudge.donate.last_shown_ms': 1,
    });
    await Prefs.reload();
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(
        body: ListView(children: const [
          CommunityNudge(),
          SizedBox(height: 4000),
        ]),
      ),
    ));
    await t.pumpAndSettle();
    expect(find.text(_discord), findsOneWidget);

    await t.drag(find.byType(ListView), const Offset(0, -3000));
    await t.pumpAndSettle();
    expect(find.text(_discord), findsNothing);
    await t.drag(find.byType(ListView), const Offset(0, 3000));
    await t.pumpAndSettle();
    expect(find.text(_discord), findsOneWidget);
  });

  testWidgets('dev mode: a button takes the card down, revisiting Home brings it back',
      (t) async {
    SharedPreferences.setMockInitialValues({Prefs.devMode: true});
    await Prefs.reload();
    await _pump(t, 0);

    expect(find.text(_discord), findsOneWidget);
    await t.tap(find.text(_dontShow).first);
    await t.pumpAndSettle();
    expect(find.text(_discord), findsNothing);

    await _revisitHome(t);
    expect(find.text(_discord), findsOneWidget);
  });

  testWidgets('dev mode off: a dismissed card stays down when Home is revisited',
      (t) async {
    // Last shown long ago, so both asks are due.
    SharedPreferences.setMockInitialValues({
      'nudge.discord.last_shown_ms': 1,
      'nudge.donate.last_shown_ms': 1,
    });
    await Prefs.reload();
    await _pump(t, 0);

    expect(find.text(_discord), findsOneWidget);
    await t.tap(find.text(_dontShow).first);
    await t.pumpAndSettle();
    expect(find.text(_discord), findsNothing);

    await _revisitHome(t);
    expect(find.text(_discord), findsNothing);
    expect(Prefs.getBool('nudge.discord.dismissed', false), isTrue);
  });

  testWidgets('a dismissed card does not come back after dev mode is off',
      (t) async {
    SharedPreferences.setMockInitialValues({
      Prefs.devMode: true,
      'nudge.discord.dismissed': true,
      'nudge.discord.last_shown_ms': 1,
    });
    await Prefs.reload();
    await _pump(t, 0);
    expect(find.text(_discord), findsOneWidget);

    await t.pumpWidget(const SizedBox.shrink());
    Prefs.setBool(Prefs.devMode, false);
    await _pump(t, 0);
    expect(find.text(_discord), findsNothing);
  });
}

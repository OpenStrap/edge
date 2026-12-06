// The journal-in-the-why switch on the briefing screen: a tap drops the note
// written under the other setting and rewrites it now; a write storage refuses
// shows an error.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ai/ai_prefs.dart';
import 'package:openstrap_edge/ai/briefing.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_prompt.dart' show appLanguageCode;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/screens/ai_briefing.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _Repo extends LocalRepository {}

class _RefusingStore extends SharedPreferencesStorePlatform {
  @override
  Future<bool> clear() async => false;
  @override
  Future<Map<String, Object>> getAll() async => {};
  @override
  Future<bool> remove(String key) async => false;
  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;
}

Future<void> _pump(WidgetTester t) async {
  t.view.physicalSize = const Size(390 * 3, 2400 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  app.repo = _Repo();
  await t.pumpWidget(MultiProvider(
    providers: [
      ChangeNotifierProvider<AppState>.value(value: app),
      // unconfigured: a regenerate ends in a visible "Add your AI key" error
      ChangeNotifierProvider<CoachConfig>(create: (_) => CoachConfig()),
    ],
    child: MaterialApp(
      theme: buildTheme(Brightness.light),
      home: const AiBriefingScreen(period: BriefingPeriod.morning),
    ),
  ));
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await t.pump();
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    BriefingStore.write(Briefing(
      day: todayLabel(),
      period: BriefingPeriod.morning,
      oneLiner: 'old note',
      breakdownMd: '',
      generatedAtMs: 0,
      inputs: const {},
      lang: appLanguageCode(),
      journalReasons: false,
    ));
  });

  testWidgets('with no model a tap saves the switch and does not try to write one',
      (t) async {
    await _pump(t);
    expect(BriefingStore.read(BriefingPeriod.morning), isNotNull);
    await t.tap(find.byType(Switch));
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
    expect(AiPrefs.journalReasonsNow(), isTrue);
    expect(t.widget<Switch>(find.byType(Switch)).value, isTrue);
    expect(find.text('Add your AI key to enable briefings.'), findsNothing);
  });

  testWidgets('a refused write tells the user it was not saved',
      (t) async {
    await _pump(t);
    final real = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _RefusingStore();
    addTearDown(() => SharedPreferencesStorePlatform.instance = real);
    await t.tap(find.byType(Switch));
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
    expect(find.text("Couldn't save that setting. Try again."),
        findsOneWidget);
    expect(t.widget<Switch>(find.byType(Switch)).value, isFalse);
    expect(AiPrefs.journalReasonsNow(), isFalse);
  });

  testWidgets('a refused turn-off shows the error and reads as off',
      (t) async {
    await t.runAsync(() => AiPrefs.setJournalReasons(true));
    await _pump(t);
    expect(t.widget<Switch>(find.byType(Switch)).value, isTrue);
    final real = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _RefusingStore();
    addTearDown(() => SharedPreferencesStorePlatform.instance = real);
    await t.tap(find.byType(Switch));
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
    expect(find.text("Couldn't save that setting. Try again."),
        findsOneWidget);
    expect(AiPrefs.journalReasonsNow(), isFalse);
  });
}

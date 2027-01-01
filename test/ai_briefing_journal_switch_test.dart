// The journal-in-the-why switch on the briefing screen: a tap drops the note
// written under the other setting and rewrites it now; a write storage refuses
// shows an error.

import 'dart:async';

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
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/ai_briefing.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

// Delegates to the real store; the first write lands late and is refused.
class _SlowFirstStore extends SharedPreferencesStorePlatform {
  _SlowFirstStore(this.inner);
  final SharedPreferencesStorePlatform inner;
  bool _first = true;
  final release = Completer<void>();
  @override
  Future<bool> clear() => inner.clear();
  @override
  Future<Map<String, Object>> getAll() => inner.getAll();
  @override
  Future<bool> remove(String key) => inner.remove(key);
  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (_first) {
      _first = false;
      await release.future;
      return false;
    }
    return inner.setValue(valueType, key, value);
  }
}

class _Repo extends LocalRepository {
  int reads = 0;
  @override
  Future<Map<String, dynamic>> getToday() async {
    reads++;
    throw StateError('stop here');
  }
}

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

class _ReadyCoach extends CoachConfig {
  @override
  bool get configured => true;
}

Future<_Repo> _pump(
  WidgetTester t, {
  CoachConfig? coach,
  BriefingPeriod period = BriefingPeriod.morning,
}) async {
  t.view.physicalSize = const Size(390 * 3, 2400 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  final repo = _Repo();
  app.repo = repo;
  await t.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        // unconfigured: a regenerate ends in a visible "Add your AI key" error
        ChangeNotifierProvider<CoachConfig>.value(
          value: coach ?? CoachConfig(),
        ),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: AiBriefingScreen(period: period),
      ),
    ),
  );
  await t.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 50)),
  );
  await t.pump();
  return repo;
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    BriefingStore.write(
      Briefing(
        day: todayLabel(),
        period: BriefingPeriod.morning,
        oneLiner: 'old note',
        breakdownMd: '',
        generatedAtMs: 0,
        inputs: const {},
        lang: appLanguageCode(),
        journalReasons: false,
      ),
    );
  });

  testWidgets(
    'with no model a tap saves the switch and does not try to write one',
    (t) async {
      await _pump(t);
      expect(BriefingStore.read(BriefingPeriod.morning), isNotNull);
      await t.tap(find.byType(Switch));
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await t.pump();
      expect(AiPrefs.journalReasonsNow(), isTrue);
      expect(t.widget<Switch>(find.byType(Switch)).value, isTrue);
      expect(find.text('Add your AI key to enable briefings.'), findsNothing);
    },
  );

  testWidgets('in Vitals only the journal switch names no recovery', (t) async {
    VitalsOnlyMode.instance.set(true);
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    await _pump(t);
    expect(find.textContaining('what you logged yesterday'), findsOneWidget);
    expect(find.textContaining('recovery'), findsNothing);
  });

  testWidgets('a quiet night shows no "what was sent" section', (t) async {
    BriefingStore.write(
      Briefing(
        day: todayLabel(),
        period: BriefingPeriod.evening,
        oneLiner: 'quiet note',
        breakdownMd: '',
        generatedAtMs: 0,
        inputs: const {},
        lang: appLanguageCode(),
        journalReasons: false,
      ),
    );
    await _pump(t, period: BriefingPeriod.evening, coach: _ReadyCoach());
    expect(find.text('quiet note'), findsOneWidget);
    expect(find.byType(SentPayload), findsNothing);
  });

  testWidgets('a refused write tells the user it was not saved', (t) async {
    await _pump(t);
    final real = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _RefusingStore();
    addTearDown(() => SharedPreferencesStorePlatform.instance = real);
    await t.tap(find.byType(Switch));
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await t.pump();
    expect(find.text("Couldn't save that setting. Try again."), findsOneWidget);
    expect(t.widget<Switch>(find.byType(Switch)).value, isFalse);
    expect(AiPrefs.journalReasonsNow(), isFalse);
  });

  testWidgets('a refused turn-off shows the error and reads as off', (t) async {
    await t.runAsync(() => AiPrefs.setJournalReasons(true));
    await _pump(t);
    expect(t.widget<Switch>(find.byType(Switch)).value, isTrue);
    final real = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _RefusingStore();
    addTearDown(() => SharedPreferencesStorePlatform.instance = real);
    await t.tap(find.byType(Switch));
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await t.pump();
    expect(find.text("Couldn't save that setting. Try again."), findsOneWidget);
    expect(AiPrefs.journalReasonsNow(), isFalse);
  });

  testWidgets('opting in with a model keeps the note when the rewrite fails', (
    t,
  ) async {
    final repo = await _pump(t, coach: _ReadyCoach());
    expect(find.text('old note'), findsOneWidget);
    await t.tap(find.byType(Switch));
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await t.pump();
    expect(find.text('old note'), findsOneWidget);
    expect(repo.reads, 1);
  });

  testWidgets('a slower earlier write that fails does not undo the later one', (
    t,
  ) async {
    await _pump(t, coach: _ReadyCoach());
    final real = SharedPreferencesStorePlatform.instance;
    final slow = _SlowFirstStore(real);
    SharedPreferencesStorePlatform.instance = slow;
    addTearDown(() => SharedPreferencesStorePlatform.instance = real);
    final sw = find.byType(Switch);
    await t.tap(sw);
    await t.tap(sw); // switch has not repainted yet, so this is a second "on"
    await t.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      slow.release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await t.pump();
    expect(t.widget<Switch>(sw).value, isTrue);
    expect(AiPrefs.journalReasonsNow(), isTrue);
    expect(find.text("Couldn't save that setting. Try again."), findsNothing);
  });
}

// Saved strength routines: what is stored, and naming, choosing, editing and
// deleting one from the setup screen.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/activity/routine_sheet.dart';
import 'package:openstrap_edge/ui2/activity/routines.dart';
import 'package:openstrap_edge/ui2/activity/setup.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/bundled_fonts.dart';

const _bench = 'bench_press', _press = 'overhead_press', _row = 'barbell_row';

Widget _frame(Widget child, {double textScale = 1, Locale? locale}) =>
    MaterialApp(
      locale: locale,
      debugShowCheckedModeBanner: false,
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (c, w) => MediaQuery(
        data: MediaQuery.of(c)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: w!,
      ),
      home: child,
    );

Future<void> _prefs(List<Routine> routines) async {
  SharedPreferences.setMockInitialValues(
      {Prefs.routines: encodeRoutines(routines)});
  await Prefs.ensureLoaded();
  await Prefs.reload();
}

void _size(WidgetTester tester, double width) {
  tester.view.physicalSize = Size(width * 3, 2600 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
}

/// Storage whose writes answer when, and as, the test says.
class _HeldStore extends SharedPreferencesStorePlatform {
  _HeldStore(this.data);
  final Map<String, Object> data;
  final writes = <Completer<bool>>[];
  @override
  Future<bool> clear() async => false;
  @override
  Future<Map<String, Object>> getAll() async => {...data};
  @override
  Future<bool> remove(String key) async => false;
  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key != 'flutter.${Prefs.routines}') return true;
    final answer = Completer<bool>();
    writes.add(answer);
    final ok = await answer.future;
    if (ok) data[key] = value;
    return ok;
  }
}

_HeldStore _holdWrites(List<Routine> stored) {
  final before = SharedPreferencesStorePlatform.instance;
  final held =
      _HeldStore({'flutter.${Prefs.routines}': encodeRoutines(stored)});
  SharedPreferencesStorePlatform.instance = held;
  addTearDown(() => SharedPreferencesStorePlatform.instance = before);
  return held;
}

Future<void> _summary(WidgetTester tester, List<LoggedSet> sets) async {
  _size(tester, 390);
  await tester.pumpWidget(_frame(ActivitySummary(ActivityResult(
      activityByName('weight_training')!,
      start: DateTime(2026, 12, 1, 18),
      duration: const Duration(minutes: 30),
      strength: StrengthLog(sets)))));
  await tester.pumpAndSettle();
}

LoggedSet _set(String key) =>
    LoggedSet(key, 8, loadKg: 60, at: DateTime(2026, 12, 1, 18, 5));

Future<void> _setup(WidgetTester tester, List<Routine> routines,
    {double textScale = 1, double width = 390, Locale? locale}) async {
  _size(tester, width);
  addTearDown(LiveDraft.clear);
  await _prefs(routines);
  await tester.pumpWidget(_frame(
      ActivitySetup(activityByName('weight_training')!,
          host: ActivityHost(onStart: (_) async => true)),
      textScale: textScale,
      locale: locale));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text).last);
  await tester.pumpAndSettle();
}

const _push = Routine([_bench, _press], name: 'Push');
const _unnamed = Routine([_row]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadFonts);

  group('stored', () {
    test('a routine saved before names still reads', () {
      final r = decodeRoutines('[["bench_press","barbell_row"]]').single;
      expect(r.keys, [_bench, _row]);
      expect(r.name, isEmpty);
    });

    test('names survive, and an unnamed one keeps the old shape', () {
      final raw = encodeRoutines([_push, _unnamed]);
      expect(raw, contains('["barbell_row"]'));
      final back = decodeRoutines(raw);
      expect([for (final r in back) r.name], ['Push', '']);
      expect(back.first.keys, _push.keys);
      expect(hasRoutine(back, [_bench, _press]), isTrue);
      expect(hasRoutine(back, [_press, _bench]), isFalse);
    });

    test('junk is left out, the rest is kept', () {
      for (final s in ['', 'x', '{}', '[[]]', '[[1]]', '[{"name":"a"}]',
          '[{"keys":[]}]', '[null]']) {
        expect(decodeRoutines(s), isEmpty, reason: s);
      }
      expect(decodeRoutines('[["a"],[""],{"name":1,"keys":["b","b"]}]')
          .map((r) => r.keys), [['a'], ['b']]);
    });
  });

  group('setup', () {
    testWidgets('no routine saved, no card', (tester) async {
      await _setup(tester, []);
      expect(find.text('ROUTINE'), findsNothing);
    });

    testWidgets('Start is a free session until a routine is chosen',
        (tester) async {
      await _setup(tester, [_push]);
      await _tap(tester, 'Start');
      expect(find.byType(LiveStrength), findsOneWidget);
      expect(LiveDraft.current!.data['exercise_plan'], isNull);
    });

    testWidgets('a chosen routine shows its exercises and starts on them',
        (tester) async {
      await _setup(tester, [_push, _unnamed]);
      expect(find.text('Bench press'), findsNothing);
      await _tap(tester, 'Push');
      expect(find.text('Bench press'), findsOneWidget);
      expect(find.text('Overhead press'), findsOneWidget);
      await _tap(tester, 'Start Push');
      expect(LiveDraft.current!.data['exercise_plan'], [_bench, _press]);
    });

    testWidgets('an unnamed routine goes by its exercises', (tester) async {
      await _setup(tester, [_unnamed]);
      await _tap(tester, 'Barbell row');
      expect(find.text('Start this routine'), findsOneWidget);
      await _tap(tester, 'None');
      expect(find.text('Start'), findsOneWidget);
    });
  });

  group('editing', () {
    testWidgets('name, order and removal are kept, the others untouched',
        (tester) async {
      await _setup(tester, [_push, _unnamed]);
      await _tap(tester, 'Push');
      await _tap(tester, 'Edit routine');
      await tester.enterText(find.byType(TextField), '  Heavy push ');
      await tester.timedDrag(find.byType(ReorderableDragStartListener).first,
          const Offset(0, 60), const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await _tap(tester, 'Save');

      expect(find.text('Start Heavy push'), findsOneWidget);
      var all = loadRoutines();
      expect(all.first.name, 'Heavy push');
      expect(all.first.keys, [_press, _bench]);
      expect(all.last.keys, [_row]);

      await _tap(tester, 'Edit routine');
      await tester.tap(find.byIcon(LucideIcons.x).last);
      await tester.pumpAndSettle();
      await _tap(tester, 'Save');
      all = loadRoutines();
      expect(all.first.keys, [_press]);
    });

    testWidgets('closing the sheet changes nothing, an empty one cannot save',
        (tester) async {
      await _setup(tester, [_unnamed]);
      await _tap(tester, 'Barbell row');
      await _tap(tester, 'Edit routine');
      await tester.tap(find.byIcon(LucideIcons.x));
      await tester.pumpAndSettle();
      await _tap(tester, 'Save');
      expect(find.text('Delete routine'), findsOneWidget, reason: 'still open');
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(loadRoutines().single.keys, [_row]);
    });

    testWidgets('deleting asks first and goes back to a free session',
        (tester) async {
      await _setup(tester, [_push, _unnamed]);
      await _tap(tester, 'Push');
      await _tap(tester, 'Edit routine');
      await _tap(tester, 'Delete routine');
      await _tap(tester, 'Keep it');
      expect(loadRoutines(), hasLength(2));
      await _tap(tester, 'Delete routine');
      await _tap(tester, 'Delete');
      expect(loadRoutines().single.keys, [_row]);
      expect(find.text('Push'), findsNothing);
      expect(find.text('Start'), findsOneWidget);
    });
  });

  testWidgets('a refused write keeps the edit, to try again', (tester) async {
    await _setup(tester, [_push, _unnamed]);
    final store = _holdWrites([_push, _unnamed]);
    await _tap(tester, 'Push');
    await _tap(tester, 'Edit routine');
    await tester.enterText(find.byType(TextField), 'Heavy push');
    await _tap(tester, 'Save');
    store.writes.single.complete(false);
    await tester.pumpAndSettle();
    expect(find.text('Failed to save changes'), findsOneWidget);
    expect(find.text('Heavy push'), findsOneWidget);
    expect([for (final r in loadRoutines()) r.name], ['Push', '']);

    await _tap(tester, 'Save');
    expect(find.text('Failed to save changes'), findsNothing);
    store.writes.last.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('Delete routine'), findsNothing);
    expect(find.text('Start Heavy push'), findsOneWidget);
    expect([for (final r in loadRoutines()) r.name], ['Heavy push', '']);
  });

  testWidgets('nothing else can be edited while a write is pending',
      (tester) async {
    await _setup(tester, [_push, _unnamed]);
    final store = _holdWrites([_push, _unnamed]);
    await _tap(tester, 'Push');
    await _tap(tester, 'Edit routine');
    await _tap(tester, 'Delete routine');
    await _tap(tester, 'Delete');
    await _tap(tester, 'Save');
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.text('Delete routine'), findsOneWidget, reason: 'still open');
    expect(store.writes, hasLength(1));

    store.writes.single.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('Delete routine'), findsNothing);
    expect(find.text('Push'), findsNothing);
    expect(loadRoutines().single.keys, [_row]);
  });

  testWidgets('dragging to the edge scrolls a long routine', (tester) async {
    _size(tester, 390);
    await _prefs([]);
    await tester.pumpWidget(_frame(const Scaffold()));
    final keys = [for (var i = 0; i < 30; i++) 'exercise_$i'];
    Routine? saved;
    tester.view.physicalSize = const Size(390 * 3, 800 * 3);
    showRoutineSheet(tester.element(find.byType(Scaffold)), Routine(keys),
        save: (r) async {
      saved = r;
      return true;
    });
    await tester.pumpAndSettle();
    final drag = await tester.startGesture(
        tester.getCenter(find.byType(ReorderableDragStartListener).first));
    await tester.pump(const Duration(milliseconds: 100));
    await drag.moveTo(const Offset(40, 790));
    for (var i = 0; i < 400; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await drag.up();
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Save'), 200,
        scrollable: find.byType(Scrollable).first);
    await _tap(tester, 'Save');
    expect(saved!.keys.indexOf(keys.first), greaterThan(20));
  });

  testWidgets('a finished session is named as it is saved', (tester) async {
    await _prefs([_push]);
    await _summary(tester, [_set(_row)]);
    await tester.ensureVisible(find.text('Save as routine'));
    await _tap(tester, 'Save as routine');
    expect(find.text('Delete routine'), findsNothing);
    await tester.enterText(find.byType(TextField), 'Pull');
    await _tap(tester, 'Save');
    expect(find.text('Saved as a routine'), findsOneWidget);
    expect([for (final r in loadRoutines()) r.name], ['Pull', 'Push']);
  });

  testWidgets('removing an exercise from the session lets it be saved again',
      (tester) async {
    await _prefs([]);
    await _summary(tester, [_set(_bench), _set(_row)]);
    await _tap(tester, 'Save as routine');
    await _tap(tester, 'Save');
    expect(find.text('Saved as a routine'), findsOneWidget);
    await _tap(tester, 'Splits');
    await _tap(tester, '60 kg × 8');
    await tester.tap(find.byIcon(LucideIcons.trash2));
    await tester.pumpAndSettle();
    await _tap(tester, 'Delete');
    await _tap(tester, 'Overview');
    expect(find.text('Save as routine'), findsOneWidget);
  });

  testWidgets('another session does not inherit the saved mark',
      (tester) async {
    await _prefs([]);
    await _summary(tester, [_set(_bench), _set(_row)]);
    await _tap(tester, 'Save as routine');
    // Stored without the row, so only the mark says this session was saved.
    await tester.tap(find.byIcon(LucideIcons.x).last);
    await tester.pumpAndSettle();
    await _tap(tester, 'Save');
    expect(find.text('Saved as a routine'), findsOneWidget);
    // Same place in the tree: the summary's state is kept.
    await _summary(tester, [_set(_bench), _set(_row)]);
    expect(find.text('Save as routine'), findsOneWidget);
  });

  for (final code in ['en', 'it', 'de', 'ru']) {
    testWidgets('fits a small phone at 200% text ($code)', (tester) async {
      await _setup(tester, [
        const Routine([_bench, _press], name: 'A rather long name for a routine'),
        const Routine([_bench, _press, _row]),
      ], textScale: 2, width: 320, locale: Locale(code));
      expect(tester.takeException(), isNull);
      await _tap(tester, 'A rather long name for a routine');
      expect(tester.takeException(), isNull);
      final c = tester.element(find.byType(ActivitySetup));
      showRoutineSheet(c, _push, save: (_) async => true);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}

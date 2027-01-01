// Widget tests for the compare-two-days screen, with a fake data source.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/compare_days.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart' show prettyDay;
import 'package:openstrap_edge/ui2/onboarding/profile_setup.dart' show formatDay;
import 'package:openstrap_edge/ui2/theme.dart';


/// A repository whose three day getters return canned maps.
class _Repo implements LocalRepository {
  _Repo({required this.heart, this.strain = const {}, this.sleep = const {}});
  final Map<String, dynamic> heart, strain, sleep;
  @override
  Future<T> sharingDayReads<T>(Future<T> Function() body) => body();
  @override
  Future<Map<String, dynamic>> getDayHeart(String d) async => heart;
  @override
  Future<Map<String, dynamic>> getDayStrain(String d) async => strain;
  @override
  Future<Map<String, dynamic>> getDaySleep(String d) async => sleep;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class FakeSource implements CompareDaysSource {
  FakeSource(this.byDay, {this.daysList = const ['2026-05-20', '2026-05-19']});
  final List<String> daysList;
  final Map<String, Map<String, num?>> byDay;
  Future<Map<String, num?>> Function(String day)? onFigures;
  Object? daysError;
  final calls = <String>[];

  @override
  Future<List<String>> days() async {
    if (daysError != null) throw daysError!;
    return daysList;
  }

  @override
  Future<Map<String, num?>> figures(String day) {
    calls.add(day);
    return onFigures != null ? onFigures!(day) : Future.value(byDay[day]!);
  }
}

/// Holds each day-list read on the next queued gate.
class _HeldDays extends FakeSource {
  _HeldDays(super.byDay, {super.daysList});
  final held = <Completer<void>>[];
  Completer<void> hold() {
    final c = Completer<void>();
    held.add(c);
    return c;
  }

  @override
  Future<List<String>> days() async {
    if (held.isNotEmpty) await held.removeAt(0).future;
    return super.days();
  }
}

const full = <String, num?>{
  'recovery': 70, 'strain': 10.0, 'sleep': 420, 'rhr': 55, 'hrv': 60,
};

Future<void> pump(WidgetTester t, CompareDaysSource src) async {
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
    value: app,
    child: MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: buildTheme(Brightness.light),
      home: CompareDays(source: src),
    ),
  ));
  await t.pump();
}

String lbl(String day) => formatDay(
    DateTime.parse(day), lookupAppLocalizations(const Locale('en')));

/// Opens the left or right dropdown and taps the item for [label].
Future<void> choose(WidgetTester t, int picker, String label) async {
  await t.tap(find.byType(DropdownButton<String>).at(picker));
  await t.pump();
  await t.pump(const Duration(milliseconds: 400));
  await t.tap(find.text(label).last);
  await t.pump(); // a held read keeps animating until the test releases it
  await t.pump(const Duration(milliseconds: 400));
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    VitalsOnlyMode.instance.reloaded();
  });

  testWidgets('renders two days as a table with the difference', (t) async {
    final src = FakeSource({
      '2026-05-19': {...full, 'rhr': 55},
      '2026-05-20': {...full, 'rhr': 52},
    });
    await pump(t, src);
    await t.pumpAndSettle();
    expect(find.text('Difference'), findsOneWidget);
    expect(find.text('Resting heart rate'), findsOneWidget);
    expect(find.text('\u22123'), findsOneWidget); // second minus first
    expect(find.textContaining('7'), findsWidgets);
  });

  testWidgets('changing a day clears the old figures and shows loading',
      (t) async {
    final src = FakeSource({
      '2026-05-19': full,
      '2026-05-20': {...full, 'rhr': 52},
      '2026-05-18': {...full, 'rhr': 61},
    }, daysList: const ['2026-05-20', '2026-05-19', '2026-05-18']);
    await pump(t, src);
    await t.pumpAndSettle();
    expect(find.text('52'), findsOneWidget);
    final gate = Completer<Map<String, num?>>();
    src.onFigures = (d) => d == '2026-05-18' ? gate.future : Future.value(full);
    await choose(t, 0, lbl('2026-05-18'));
    expect(find.bySemanticsLabel('Loading'), findsOneWidget);
    // The rows card stays as the placeholder: its labels are mounted under
    // the mask, so none is announced, and no old figure is mounted at all.
    expect(find.bySemanticsLabel('Resting heart rate'), findsNothing);
    expect(find.text('52'), findsNothing);
    gate.complete({...full, 'rhr': 61});
    await t.pumpAndSettle();
    expect(find.text('61'), findsOneWidget);
  });

  testWidgets('a stale response never overwrites a newer pick', (t) async {
    final days = ['2026-05-20', '2026-05-19', '2026-05-18'];
    final src = FakeSource({for (final d in days) d: full}, daysList: days);
    await pump(t, src);
    // initial load: left 19, right 20
    await t.pumpAndSettle();
    final slow = Completer<Map<String, num?>>();
    final fast = Completer<Map<String, num?>>();
    src.onFigures = (d) {
      if (d == '2026-05-18') return slow.future;
      if (d == '2026-05-19') return fast.future;
      return Future.value(full);
    };
    await choose(t, 0, lbl('2026-05-18')); // left = 18 (slow)
    await choose(t, 0, lbl('2026-05-19')); // left = 19 (newest)
    fast.complete({...full, 'rhr': 40});
    await t.pumpAndSettle();
    expect(find.text('40'), findsOneWidget);
    slow.complete({...full, 'rhr': 99});
    await t.pumpAndSettle();
    expect(find.text('99'), findsNothing);
    expect(find.text('40'), findsOneWidget);
  });

  testWidgets('a read error shows retry and clears on success', (t) async {
    final src = FakeSource({'2026-05-19': full, '2026-05-20': full});
    var fail = true;
    src.onFigures = (d) async {
      if (fail) throw StateError('boom');
      return full;
    };
    await pump(t, src);
    await t.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Resting heart rate'), findsNothing);
    fail = false;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(find.text('Try again'), findsNothing);
    expect(find.text('Resting heart rate'), findsOneWidget);
  });

  testWidgets('a day-list failure shows retry', (t) async {
    final src = FakeSource({'2026-05-19': full, '2026-05-20': full})
      ..daysError = StateError('boom');
    await pump(t, src);
    await t.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
    src.daysError = null;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(find.text('Resting heart rate'), findsOneWidget);
  });

  testWidgets('Vitals only hides score rows, keeps vitals and sleep',
      (t) async {
    SharedPreferences.setMockInitialValues({Prefs.vitalsOnly: true});
    await Prefs.reload();
    VitalsOnlyMode.instance.reloaded();
    final src = FakeSource({'2026-05-19': full, '2026-05-20': full});
    await pump(t, src);
    await t.pumpAndSettle();
    expect(find.text('Recovery'), findsNothing);
    expect(find.text('Strain'), findsNothing);
    expect(find.text('Resting heart rate'), findsOneWidget);
    expect(find.text('Time asleep'), findsOneWidget);
    expect(find.text('HRV'), findsOneWidget);
  });

  testWidgets('a missing figure is a dash with no difference', (t) async {
    final src = FakeSource({
      '2026-05-19': {...full, 'sleep': null},
      '2026-05-20': {...full, 'sleep': 400},
    });
    await pump(t, src);
    await t.pumpAndSettle();
    // sleep: one dash for the first day and one for the difference
    final sleepRow = find.ancestor(
        of: find.text('Time asleep'), matching: find.byType(Row)).first;
    expect(
        find.descendant(of: sleepRow, matching: find.text('—')), findsNWidgets(2));
  });

  testWidgets('picking the other side\'s day swaps the two', (t) async {
    final src = FakeSource({
      '2026-05-19': {...full, 'rhr': 55},
      '2026-05-20': {...full, 'rhr': 52},
    });
    await pump(t, src);
    await t.pumpAndSettle();
    expect(find.text('\u22123'), findsOneWidget);
    await choose(t, 0, lbl('2026-05-20')); // left takes the right's day
    expect(find.text('+3'), findsOneWidget);
    // never a day against itself (the rows with equal figures do read 0)
    final rhrRow = find.ancestor(
        of: find.text('Resting heart rate'), matching: find.byType(Row)).first;
    expect(
        find.descendant(of: rhrRow, matching: find.text('0')), findsNothing);
    expect(src.calls.sublist(src.calls.length - 2), ['2026-05-20', '2026-05-19']);
  });

  testWidgets('at big text nothing overflows and a value is spoken with its day',
      (t) async {
    t.view.physicalSize = const Size(360, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    t.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final src = FakeSource({
      '2026-05-19': {...full, 'rhr': 55},
      '2026-05-20': {...full, 'rhr': 52},
    });
    await pump(t, src);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    final en = lookupAppLocalizations(const Locale('en'));
    expect(
        find.bySemanticsLabel(
            RegExp(RegExp.escape('${prettyDay('2026-05-19', en)}: 55'))),
        findsOneWidget);
  });

  group('compareFiguresFrom', () {
    final heart = {
      'recovery': 72,
      'resting_hr': 52,
      'hrv': {'rmssd': 64.0},
    };
    final strain = {'strain': 11.5};
    final sleep = {'has_sleep': true, 'duration_min': 431};

    test('reads the figures when the repository served the asked day', () async {
      final f = await compareFiguresFrom(
          _Repo(heart: {...heart, 'served_day': '2026-05-20'}, strain: strain, sleep: sleep),
          '2026-05-20');
      expect(f['recovery'], 72);
      expect(f['sleep'], 431);
      expect(f['hrv'], 64.0);
    });

    test('another day served under this label (today fell back) means no figures', () async {
      final f = await compareFiguresFrom(
          _Repo(heart: {...heart, 'served_day': '2026-05-19'}, strain: strain, sleep: sleep),
          '2026-05-20');
      expect(f.values.every((v) => v == null), isTrue,
          reason: 'the earlier day\'s numbers must not sit under today');
    });

    test('a repository that does not report served_day is trusted', () async {
      final f = await compareFiguresFrom(
          _Repo(heart: heart, strain: strain, sleep: sleep), '2026-05-20');
      expect(f['strain'], 11.5);
    });
  });

  // why: CodeRabbit on #1213 and #1214: two Try again activations in one
  // frame start two day-list reads. The older one, landing last, used to
  // reset both pickers to their defaults and compare again.
  // catches: acting on a day-list read that a newer one replaced.
  testWidgets('a superseded day-list read leaves the pickers alone', (t) async {
    const days = ['2026-05-20', '2026-05-19', '2026-05-18'];
    final src = _HeldDays(
        {for (final d in days) d: full}, daysList: days)
      ..daysError = StateError('boom');
    await pump(t, src);
    await t.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);

    src.daysError = null;
    final older = src.hold(), newer = src.hold();
    await t.tap(find.text('Try again'));
    await t.tap(find.text('Try again'), warnIfMissed: false);
    newer.complete();
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await choose(t, 0, lbl('2026-05-18'));
    final left = find.descendant(
        of: find.byType(DropdownButton<String>).at(0),
        matching: find.text(lbl('2026-05-18')));
    expect(left, findsOneWidget);

    older.complete();
    await t.pumpAndSettle();
    expect(left, findsOneWidget, reason: 'the older read published nothing');
  });
}

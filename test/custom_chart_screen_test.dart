// Widget tests for the build-your-own chart screen, with a fake series source.
import 'dart:async';

import 'package:fl_chart/fl_chart.dart' as fl;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/onboarding/profile_setup.dart' show formatDay;
import 'package:openstrap_edge/ui2/screens/custom_chart.dart';
import 'package:openstrap_edge/ui2/theme.dart';

String dayAgo(int n) {
  final d = DateTime.now();
  return dayLabelOf(DateTime(d.year, d.month, d.day - n));
}

/// A map of local day -> value, keyed by "days ago".
Map<String, double> vals(Map<int, double> byAgo) =>
    {for (final e in byAgo.entries) dayAgo(e.key): e.value};

Map<String, double> steady([double v = 50]) =>
    vals({for (var i = 0; i < 90; i++) i: v + i % 3});

class FakeSource implements CustomChartSource {
  Map<String, int> have;
  Future<Map<String, double>> Function(String key, String from)? onSeries;
  final calls = <String>[];
  FakeSource(this.have, [this.onSeries]);

  @override
  Future<Map<String, int>> counts(List<String> keys) async => have;

  @override
  Future<Map<String, double>> series(String key, String from) {
    calls.add('$key|$from');
    return onSeries != null
        ? onSeries!(key, from)
        : Future.value(Map.of(steady())..removeWhere((d, _) => d.compareTo(from) < 0));
  }
}

Future<void> pumpScreen(WidgetTester t, CustomChartSource src) async {
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  await t.pumpWidget(const SizedBox());
  await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
    value: app,
    child: MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: buildTheme(Brightness.light),
      home: CustomChartScreen(source: src),
    ),
  ));
  await settle(t);
}

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 20));
  }
}

fl.LineChartData chartData(WidgetTester t) =>
    t.widget<fl.LineChart>(find.byType(fl.LineChart)).data;

const twoKeys = {'rhr': 40, 'rmssd': 40};

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    VitalsOnlyMode.instance.reloaded();
  });
  tearDown(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  testWidgets('renders two metrics over the whole window', (t) async {
    await pumpScreen(t, FakeSource(twoKeys));
    final d = chartData(t);
    expect(d.lineBarsData, hasLength(2));
    expect(d.minX, 0);
    expect(d.maxX, 29);
  });

  testWidgets('the end dates sit under the plot, inside the screen', (t) async {
    await pumpScreen(t, FakeSource(twoKeys));
    expect(chartData(t).titlesData.bottomTitles.sideTitles.showTitles, isFalse);
    final en = lookupAppLocalizations(const Locale('en'));
    final width = t.getSize(find.byType(MaterialApp)).width;
    for (final ago in [29, 0]) {
      final date = find.text(formatDay(DateTime.parse(dayAgo(ago)), en));
      expect(date, findsOneWidget);
      expect(t.getRect(date).left, greaterThanOrEqualTo(0));
      expect(t.getRect(date).right, lessThanOrEqualTo(width));
    }
  });

  testWidgets('x bounds stay the full window when values are sparse',
      (t) async {
    final src = FakeSource(twoKeys,
        (k, f) async => vals({10: 50, 12: 52, 14: 51}));
    await pumpScreen(t, src);
    final d = chartData(t);
    expect(d.minX, 0);
    expect(d.maxX, 29);
  });

  testWidgets('an older range response never replaces a newer one', (t) async {
    final pending = <String, Completer<Map<String, double>>>{};
    final src = FakeSource(twoKeys, (k, f) {
      return (pending['$k|$f'] = Completer()).future;
    });
    await pumpScreen(t, src); // 30 d load pending
    await t.tap(find.text('90 days'));
    await settle(t);
    await t.tap(find.text('7 days'));
    await settle(t);
    Future<void> finish(int range) async {
      final from = dayAgo(range - 1);
      for (final k in ['rhr', 'rmssd']) {
        final c = pending['$k|$from'];
        if (c != null && !c.isCompleted) {
          c.complete(steady());
          await settle(t);
        }
      }
    }

    expect(find.bySemanticsLabel('Loading'), findsOneWidget);
    expect(find.byType(fl.LineChart), findsNothing);
    await finish(7);
    expect(chartData(t).maxX, 6);
    await finish(90);
    await finish(30);
    expect(chartData(t).maxX, 6, reason: 'stale 90/30 day result must be dropped');
  });

  testWidgets('a failed load shows a retry, and a later success clears it',
      (t) async {
    var fail = true;
    final src = FakeSource(twoKeys, (k, f) async {
      if (fail) throw StateError('db');
      return steady();
    });
    await pumpScreen(t, src);
    expect(find.text('This could not be read'), findsOneWidget);
    expect(find.byType(fl.LineChart), findsNothing);
    fail = false;
    await t.tap(find.text('Try again'));
    await settle(t);
    expect(find.text('This could not be read'), findsNothing);
    expect(find.byType(fl.LineChart), findsOneWidget);
  });

  testWidgets('a failed pick change ends the loading announcement',
      (t) async {
    var fail = false;
    final src = FakeSource({...twoKeys, 'hrv_cv': 40}, (k, f) async {
      if (fail) throw StateError('db');
      return steady();
    });
    await pumpScreen(t, src);
    fail = true;
    await t.tap(find.text('7 days'));
    await settle(t);
    expect(find.text('This could not be read'), findsOneWidget);
    expect(find.bySemanticsLabel('Loading'), findsNothing);
  });

  testWidgets('Vitals only hides scores and replaces a hidden pick',
      (t) async {
    final src = FakeSource({'steps': 40, 'strain': 40, 'trimp': 40, 'worn_min': 40});
    await pumpScreen(t, src); // steps + strain picked
    expect(src.calls.any((c) => c.startsWith('strain|')), isTrue);
    src.calls.clear();
    SharedPreferences.setMockInitialValues({Prefs.vitalsOnly: true});
    await Prefs.reload();
    VitalsOnlyMode.instance.reloaded();
    await settle(t);
    expect(src.calls.any((c) => c.startsWith('strain|')), isFalse);
    expect(src.calls.any((c) => c.startsWith('worn_min|')), isTrue);
    for (final dd in t.widgetList<DropdownButton<(String, String)>>(
        find.byType(DropdownButton<(String, String)>))) {
      expect(dd.items!.map((i) => i.value!.$2),
          everyElement(isNot(anyOf('strain', 'trimp'))));
    }
  });

  testWidgets('Vitals only on at open: fewer than two vitals shows need-two',
      (t) async {
    SharedPreferences.setMockInitialValues({Prefs.vitalsOnly: true});
    await Prefs.reload();
    await pumpScreen(t, FakeSource({'steps': 40, 'strain': 40, 'trimp': 40}));
    expect(find.textContaining('Two metrics with stored history'), findsOneWidget);
  });

  testWidgets('zero median reads differently from too few days', (t) async {
    final src = FakeSource(twoKeys, (k, f) async => k == 'rhr'
        ? vals({0: 0, 1: 0, 2: 30, 3: 0})
        : vals({0: 50, 1: 51}));
    await pumpScreen(t, src);
    expect(find.textContaining('zero or less'), findsNothing,
        reason: 'rhr has 4 days; rmssd short is reported first');
    expect(find.textContaining('Not enough data for'), findsOneWidget);

    final src2 = FakeSource(twoKeys, (k, f) async => vals({0: 0, 1: 0, 2: 30, 3: 0}));
    await pumpScreen(t, src2);
    expect(find.textContaining('zero or less'), findsNWidgets(2));
    expect(find.textContaining('Not enough data for'), findsNothing);
  });

  testWidgets('negative values are not clipped below the axis', (t) async {
    final src = FakeSource(twoKeys,
        (k, f) async => vals({0: 50, 1: 50, 2: 50, 3: -10}));
    await pumpScreen(t, src);
    expect(chartData(t).minY, lessThan(0));
  });

  testWidgets('an isolated day gets a dot, a connected one does not',
      (t) async {
    final src = FakeSource(twoKeys,
        (k, f) async => vals({0: 50, 1: 50, 3: 50, 5: 50, 6: 50}));
    await pumpScreen(t, src);
    final bar = chartData(t).lineBarsData.first;
    // days ago 3 is index 26 (isolated); 0 and 1 are indexes 29 and 28 (joined).
    expect(bar.dotData.checkToShowDot(fl.FlSpot(26, 100), bar), isTrue);
    expect(bar.dotData.checkToShowDot(fl.FlSpot(29, 100), bar), isFalse);
  });

  testWidgets('a metric picked in one slot is not offered in the other',
      (t) async {
    await pumpScreen(t, FakeSource({...twoKeys, 'hrv_cv': 40}));
    final dds = t.widgetList<DropdownButton<(String, String)>>(
        find.byType(DropdownButton<(String, String)>)).toList();
    expect(dds, hasLength(2));
    for (final dd in dds) {
      expect(dd.items, hasLength(2));
    }
  });
}

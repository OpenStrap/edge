// Vitals only puts last night's HRV where the stress score sits on the Mind
// tab. getDayHeart falls back to the latest complete day when today's is not
// in yet, so the reading it serves can be older than last night: the section
// heading must not call it "HRV last night" then, and the card names its
// night instead. A night that was measured and refused as too noisy says so,
// rather than that it "produced no reading".

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

/// [served] is the day getDayHeart actually read.
class _Repo extends LocalRepository {
  _Repo(this.served, {this.hrv = const {'rmssd': 47.0}, this.stressDay});
  final String served;
  final String? stressDay;
  final Map<String, dynamic> hrv;

  @override
  Future<Map<String, dynamic>> getToday() async => const {};

  @override
  Future<Map<String, dynamic>> getDayStress(String date) async => stressDay == null
      ? const {}
      : {
          'served_day': stressDay,
          'stress': {'score': 61},
        };

  @override
  Future<Map<String, dynamic>> getInsights() async => const {};

  @override
  Future<Map<String, dynamic>> getDayHeart(String date) async => {
        'served_day': served,
        'hrv': hrv,
      };

  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      const {'points': []};

  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(
          String date) async =>
      {};

  @override
  Future<List<JournalFieldSpec>> getJournalFields() async => const [];
}

/// sqflite answers on a real event loop: real time for the queries, a pump
/// to commit the setState they land in, polled rather than guessed.
Future<void> _settle(WidgetTester t, Finder ready) async {
  for (final sw = Stopwatch()..start();
      sw.elapsed < const Duration(seconds: 10);) {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 16));
    // The placeholder before the read already shows the no-HRV card, so
    // "ready" alone is not enough: the load has to have landed too.
    if (ready.evaluate().isNotEmpty &&
        find.bySemanticsLabel('Loading').evaluate().isEmpty) {
      return;
    }
  }
}

Future<void> _pump(WidgetTester t, String served,
    {String? stressDay,
    Map<String, dynamic> hrv = const {'rmssd': 47.0},
    Finder? ready}) async {
  t.view.physicalSize = const Size(390 * 3, 844 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  app.repo = _Repo(served, hrv: hrv, stressDay: stressDay);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    home: ChangeNotifierProvider<AppState>.value(
      value: app,
      child: const Scaffold(body: WellnessScreen()),
    ),
  ));
  await _settle(t, ready ?? find.text('47'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({Prefs.vitalsOnly: true});
    await Prefs.reload();
  });
  tearDown(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  testWidgets('an older night reads as latest, dated on the card', (t) async {
    await _pump(t, '2026-08-14');
    expect(find.text('47'), findsOneWidget);
    expect(find.text('Latest HRV'), findsOneWidget);
    expect(find.text('HRV last night'), findsNothing);
    expect(find.textContaining('AUG 14'), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 60)));

  testWidgets("today's own reading keeps the last-night heading", (t) async {
    await _pump(t, todayLabel());
    expect(find.text('47'), findsOneWidget);
    expect(find.text('HRV last night'), findsOneWidget);
    expect(find.text('Latest HRV'), findsNothing);
    expect(find.textContaining('AUG 14'), findsNothing);
  }, timeout: const Timeout(Duration(seconds: 60)));

  testWidgets("an older day's stress score is not last night's", (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    await _pump(t, todayLabel(),
        stressDay: '2026-08-14', ready: find.text('No stress reading last night'));
    expect(find.text('No stress reading last night'), findsOneWidget);
    expect(find.text('61'), findsNothing);
  }, timeout: const Timeout(Duration(seconds: 60)));

  testWidgets('a night refused as noisy says why, and what helps', (t) async {
    await _pump(t, todayLabel(),
        hrv: const {'refusal': 'noisy_beats'},
        ready: find.text('No HRV reading last night'));
    expect(find.text('No HRV reading last night'), findsOneWidget);
    expect(find.textContaining('measurement noise'), findsOneWidget);
    expect(find.textContaining('snugger'), findsOneWidget);
    expect(find.textContaining('produced no reading'), findsNothing);
  }, timeout: const Timeout(Duration(seconds: 60)));

  testWidgets('a night with no reading for another reason keeps its copy',
      (t) async {
    await _pump(t, todayLabel(),
        hrv: const {}, ready: find.text('No HRV reading last night'));
    expect(find.textContaining('produced no reading'), findsOneWidget);
    expect(find.textContaining('snugger'), findsNothing);
  }, timeout: const Timeout(Duration(seconds: 60)));
}

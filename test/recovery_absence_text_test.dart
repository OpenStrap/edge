// The Recovery page's empty states: what they claim has to match what the
// night actually had.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/readiness_detail.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _wear = 'Wear your device overnight';
const _missing = 'What was missing';
const _learning = 'Learning your usual';

Map<String, dynamic> _diag(String note, int nights, {bool hrv = true}) => {
      for (final k in ['hrv', 'rhr', 'resp', 'temp'])
        k: {'value': k != 'hrv' || hrv, 'baseline_n': nights},
      'note': note,
    };

Future<void> _show(WidgetTester t, ReadinessData d) async {
  t.view.physicalSize = const Size(390 * 3, 1600 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(body: ReadinessDetail(data: d))));
  await t.pumpAndSettle();
}

/// Serves one two-hour night [nightDaysAgo] days back: time asleep, but no
/// resting heart rate, which a night that short never gets. No recovery at all.
class _Repo extends LocalRepository {
  final int? nightDaysAgo;
  _Repo(this.nightDaysAgo);

  @override
  Future<Map<String, dynamic>> getToday() async => const {};
  @override
  Future<Map<String, dynamic>> getInsights() async => const {};
  @override
  Future<Map<String, dynamic>> getDayOverview(String date) async => const {};
  @override
  Future<Map<String, dynamic>> getChart(String metric,
      {int? from, int? to, Set<String> signals = const {}}) async {
    final ago = nightDaysAgo;
    if (metric != 'tst' || ago == null) return const {'points': []};
    final n = DateTime.now();
    final noon = DateTime(n.year, n.month, n.day - ago, 12);
    return {
      'points': [
        {'t': noon.millisecondsSinceEpoch ~/ 1000, 'v': 120},
      ],
    };
  }
}

class _BrokenSleep extends _Repo {
  _BrokenSleep() : super(null);
  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      metric == 'tst'
          ? throw StateError('unreadable')
          : const {'points': []};
}

void main() {
  testWidgets('all measured, one night short: nothing was missing', (t) async {
    const note = 'need_baseline:have=13,need=14';
    await _show(
        t,
        ReadinessData(
            readiness: const Metric(note: note),
            absentDiag: _diag(note, 13),
            measuredLately: true));
    expect(find.text(_missing), findsNothing);
    expect(find.text(_learning), findsOneWidget);
    expect(find.text('13 of 14 nights'), findsNWidgets(4));
    expect(find.textContaining('Need 1 more night'), findsOneWidget);
    expect(find.text(_wear), findsNothing);
  });

  testWidgets('an input not measured is still named as missing', (t) async {
    const note = 'need_baseline:have=13,need=14';
    await _show(
        t,
        ReadinessData(
            readiness: const Metric(note: note),
            absentDiag: _diag(note, 13, hrv: false),
            measuredLately: true));
    expect(find.text(_missing), findsOneWidget);
    expect(find.text('Not measured · 13 of 14 nights'), findsOneWidget);
    expect(find.text('Measured · 13 of 14 nights'), findsNWidgets(3));
  });

  testWidgets('a met night count is not printed', (t) async {
    await _show(
        t,
        ReadinessData(
            absentDiag: _diag('need_inputs:have=1,need=2', 30, hrv: false)));
    expect(find.text('Not measured'), findsOneWidget);
    expect(find.textContaining('of 14 nights'), findsNothing);
  });

  for (final held in [null, '2026-05-16']) {
    testWidgets('a withheld score lists no inputs, keeps its reason ($held)',
        (t) async {
      await _show(
          t,
          ReadinessData(
              heldOverNight: held,
              absentDiag: _diag('unstable_baseline:z=5.1,cap=4', 30)));
      expect(find.text(_missing), findsNothing);
      expect(find.text(_learning), findsNothing);
      expect(find.text('Measured'), findsNothing);
      expect(find.textContaining('too extreme to trust'), findsOneWidget);
    });
  }

  testWidgets('no measured night: the page says to wear it', (t) async {
    await _show(t, const ReadinessData());
    expect(find.text(_wear), findsOneWidget);
  });

  // The morning before a sync has no diagnostic, so the nights come from the
  // stored series. Fourteen days is the baseline's own floor.
  for (final (ago, worn) in [(1, true), (13, true), (14, false), (null, false)]) {
    test('a short night $ago days ago: measured lately is $worn', () async {
      final repo = _Repo(ago);
      expect((await ReadinessData.load(repo)).measuredLately, worn);
      expect((await ReadinessData.loadForDay(repo, '2026-05-16')).measuredLately,
          worn);
    });
  }

  // Time asleep only decides about one hint here. Without it the page
  // still loads, and does not tell anyone to wear a band they may have worn.
  test('an unreadable sleep history costs the hint, not the page',
      () async {
    final repo = _BrokenSleep();
    expect((await ReadinessData.load(repo)).measuredLately, isTrue);
    expect((await ReadinessData.loadForDay(repo, '2026-05-16')).measuredLately,
        isTrue);
  });
}

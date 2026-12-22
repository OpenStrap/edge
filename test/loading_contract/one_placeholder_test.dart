import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/day_steps.dart';
import 'package:openstrap_edge/ui2/screens/metric_detail.dart';
import 'package:openstrap_edge/ui2/skeleton/load_memory.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/loading_tabs_repo.dart';
import '../support/placeholder_frames.dart';

class _Repo extends LoadingTabsRepo {
  Completer<Map<String, dynamic>>? stepsGate, chartGate;
  Map<String, dynamic> steps(String day) {
    final ts = DateTime.parse('${day}T09:00:00').millisecondsSinceEpoch ~/ 1000;
    final n = day == loadingYesterday ? 4321 : 2678;
    return {'total': n, 'phone': n, 'spans': [
      {'start_ts': ts, 'end_ts': ts + 1800, 'steps': n, 'source': 'phone'}]};
  }

  @override
  Future<Map<String, dynamic>> getDaySteps(String day) async =>
      stepsGate?.future ?? steps(day);
  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      chartGate?.future ?? {};
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LoadMemory.reset();
  });

  // why: the owner, on the Steps capture: "the card-based layout is the
  // correct placeholder". A held day step first showed a lone dash stretched
  // into text bars, then the cards only once the read had finished, and the
  // card surface itself faded with the reading.
  testWidgets('ACCEPTANCE: a day step shows only the card-shaped placeholder '
      'and the card surface never fades', (t) async {
    final repo = _Repo();
    await mountLoadingTab(t, repo, const DayStepsDetail(day: null));
    selectLoadingDay(t, loadingYesterday);
    await t.pumpAndSettle();
    expect(find.textContaining('4,321'), findsWidgets);
    const id = 'read:day_steps';
    final card = await settledCardColour(t, id);
    final held = Completer<Map<String, dynamic>>();
    repo.stepsGate = held;
    final frames = await filmHeldRead(t, id, card,
        start: () => selectLoadingDay(t, loadingOlder),
        release: () => held.complete(repo.steps(loadingOlder)),
        // Never the previous day's figure under the new date, even masked.
        whileHeld: (ms) => expect(find.textContaining('4,321'), findsNothing,
            reason: 'previous day mounted at $ms ms'));
    await t.pumpAndSettle();
    expect(find.textContaining('2,678'), findsWidgets);
    final pending = frames.where((f) => f.ms < 600);
    expect(pending.where((f) => f.kind != 'card-shaped').map((f) => '$f'),
        isEmpty, reason: 'every held frame plans the cards');
    expect(frames.where((f) => !f.cardSolid).map((f) => '$f'), isEmpty,
        reason: 'the card surface is solid in every frame');
  });

  testWidgets('ACCEPTANCE: heart rate on a first visit shows only the '
      'card-shaped placeholder and the card surface never fades', (t) async {
    final repo = _Repo()..chartGate = Completer<Map<String, dynamic>>();
    // First visit: nothing remembered, nothing accepted yet.
    await mountLoadingTab(t, repo, const MetricDetail('resting_hr'));
    const id = 'read:metric_detail';
    final held = <PlaceholderFrame>[];
    for (var ms = 240; ms <= 580; ms += 20) {
      held.add(await classifyFrame(t, ms, id, null));
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(held.where((f) => f.kind != 'card-shaped').map((f) => '$f'),
        isEmpty, reason: 'every held frame plans the cards');
    // The card colour is the theme's: sample it from the masked plan, whose
    // surfaces keep their own paint.
    final card = await settledCardColour(t, id);
    repo.chartGate!.complete({});
    await t.pump();
    final after = <PlaceholderFrame>[];
    for (var ms = 600; ms <= 1200; ms += 20) {
      after.add(await classifyFrame(t, ms, id, card));
      await t.pump(const Duration(milliseconds: 20));
    }
    await t.pumpAndSettle();
    expect(after.where((f) => !f.cardSolid).map((f) => '$f'), isEmpty,
        reason: 'the card surface is solid in every frame');
  });
}

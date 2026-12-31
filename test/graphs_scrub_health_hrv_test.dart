// SCRUB + PANEL ON THE HEALTH HRV CHART (Graphs PR phase 5, red tests).
//
// An earlier day's "Heart rate variability" deep-dive card draws thirty nights
// of RMSSD as a line, with no scrub at all on upstream, and the whole card is a
// tap target that opens Investigate. The fork made this chart scroll-first
// scrubbable (87f9654f). The chart must read a night under the finger without
// the card navigating, and the page must still scroll from the chart.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';

import 'support/scrub_surface_laws.dart';

const _nights = 30, _gapBack = 3, _scrubbedBack = 10;

/// RMSSD of 80 - back on every night except a hole at [_gapBack]; noon local
/// on each calendar day.
HealthData _data() {
  final n = DateTime.now();
  return HealthData(charts: {
    'hrv': [
      for (var back = _nights - 1; back >= 0; back--)
        if (back != _gapBack)
          (
            t: DateTime(n.year, n.month, n.day - back, 12)
                    .millisecondsSinceEpoch ~/
                1000,
            v: 80.0 - back,
          ),
    ],
  });
}

/// One earlier day, so Health can step back to it.
class _Repo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getToday() async => const {};
  @override
  Future<List<String>> availableDays() async => const ['2026-01-01'];
  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async => const {};
  @override
  Future<Map<String, dynamic>> getDayLungs(String date) async => const {};
  @override
  Future<Map<String, dynamic>> getDayWear(String date) async => const {};
  @override
  Future<Map<String, dynamic>> getDayHrv(String date) async =>
      const {'rmssd': 80};
}

Future<void> _mount(WidgetTester t, double scale) async {
  phone(t, 390, 640);
  final app = AppState.forTesting()..repo = _Repo();
  addTearDown(app.dispose);
  await t.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<ThemeController>.value(
            value: ThemeController.seed(AppThemeChoice.light, Brightness.light)),
      ],
      child: scaledApp(
          scale, Scaffold(body: HealthScreen(data: _data(), vitals: const VitalsData(day: '2026-01-01', days: ['2026-01-01']))))));
  await t.pumpAndSettle();
  await t.tap(find.bySemanticsLabel('Previous day'));
  await t.pumpAndSettle();
  // Controls: the card and its chart frame are on screen.
  expect(find.text('Heart rate variability'), findsWidgets);
  expect(find.byType(ChartFrame), findsOneWidget);
}

void main() {
  final rig = SurfaceRig(
    name: 'health HRV',
    mount: _mount,
    plot: () => find.descendant(
        of: find.byType(ChartFrame), matching: find.byType(Scrubber)),
    slots: _nights,
    bars: false,
    scrubbed: _nights - 1 - _scrubbedBack,
    gap: _nights - 1 - _gapBack,
    lastWord: 'last night',
    valueAt: (slot) => '^${(80 - (_nights - 1 - slot))}ms',
  );
  defineSurfaceLaws(rig);

  testWidgets('a tap on the chart reads a night and does not open the card',
      (t) async {
    await _mount(t, 1);
    final plot = rig.plot();
    expect(plot, findsOneWidget, reason: 'the chart has no Scrubber');
    await t.ensureVisible(plot);
    await t.pumpAndSettle();
    await t.tapAt(t.getCenter(plot));
    await t.pumpAndSettle();
    expect(t.widget<Scrubber>(plot).value, isNotNull);
    expect(find.byType(HealthScreen), findsOneWidget,
        reason: 'the card navigates only from outside the chart');
    expect(find.text('Heart rate variability'), findsWidgets);
  });

  testWidgets('the card opens Investigate on the day it shows', (t) async {
    await _mount(t, 1);
    final card = find.byType(DeepDiveCard);
    await t.ensureVisible(card);
    await t.pumpAndSettle();
    await t.tap(card);
    await t.pump();
    await t.pump();
    expect(t.widget<Investigate>(find.byType(Investigate)).day, '2026-01-01');
  });
}

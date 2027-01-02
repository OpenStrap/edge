// Vitals only on the Health tab: no Stress row (nor its gap card), no
// Strain or heart points in All measures, and no low readiness finding under
// Observations. Off, all three are back, live.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/compute/findings.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/health_screen.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart' show prettyDay;
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _pump(WidgetTester t,
    {int tab = 0,
    List<Finding> findings = const [],
    ExploreData explore =
        const ExploreData(counts: {'strain': 5, 'trimp': 5})}) async {
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  t.view.physicalSize = const Size(800 * 3, 4000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: ChangeNotifierProvider<AppState>.value(
      value: app,
      child: Scaffold(
        body: HealthScreen(
          tab: tab,
          data: HealthData(
            charts: {
              'sleep': [(t: now, v: 420.0)],
            },
            findings: findings,
          ),
          explore: explore,
        ),
      ),
    ),
  ));
  for (var i = 0; i < 10; i++) {
    await t.pump();
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  testWidgets('Overview drops the Stress row, and it comes back live',
      (t) async {
    VitalsOnlyMode.instance.set(true);
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    await _pump(t);
    expect(find.text('No stress'), findsNothing);

    VitalsOnlyMode.instance.set(false);
    await t.pump();
    expect(find.text('No stress'), findsOneWidget);
  });

  testWidgets('All measures drops Strain and heart points', (t) async {
    VitalsOnlyMode.instance.set(true);
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    await _pump(t, tab: 1);
    expect(find.text('Strain'), findsNothing);

    VitalsOnlyMode.instance.set(false);
    await t.pump();
    expect(find.text('Strain'), findsOneWidget);
  });

  testWidgets('All measures dates a value that is not from today or last night',
      (t) async {
    final n = DateTime.now();
    final yesterday = dayLabelOf(DateTime(n.year, n.month, n.day - 1));
    await _pump(t,
        tab: 1,
        explore: ExploreData(counts: const {
          'rhr': 5,
          'rmssd': 5
        }, latest: {
          'rhr': (value: 51, day: todayLabel()),
          'rmssd': (value: 62, day: yesterday),
        }));
    final l = AppLocalizations.of(t.element(find.byType(HealthScreen)))!;
    expect(find.textContaining(' · ${prettyDay(yesterday, l)}'), findsOneWidget,
        reason: 'the night before last must not read as last night');
    expect(find.textContaining(' · ${prettyDay(todayLabel(), l)}'), findsNothing,
        reason: "last night's value carries today's date and stays undated");
  });

  testWidgets('Observations drops a low readiness finding', (t) async {
    VitalsOnlyMode.instance.set(true);
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    await _pump(t, findings: [
      Finding(FindingKind.lowReadiness, todayLabel(), score: 20),
    ]);
    expect(find.text('Observations'), findsNothing);

    VitalsOnlyMode.instance.set(false);
    await t.pump();
    expect(find.text('Observations'), findsOneWidget);
  });
}

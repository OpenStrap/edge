import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/poster.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/activity/tiles.dart';
import 'package:openstrap_edge/ui2/paint_activity.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

Activity _first(Arch a) => allActivities.firstWhere((x) => archOf(x) == a);

ActivityResult _run({String? id, bool geo = true}) => ActivityResult(
      _first(Arch.route),
      start: DateTime(2026, 5, 20, 7, 15),
      duration: const Duration(minutes: 40),
      sessionId: id,
      route: [for (var i = 0; i < 20; i++) Offset(.1 + i / 25, .5)],
      geo: geo ? [for (var i = 0; i < 20; i++) (52.0 + i / 1000, 13.0)] : const [],
      distanceKm: 5.2,
    );

Widget _app(Widget child) => MaterialApp(theme: buildTheme(Brightness.light), home: child);

final _routeMap =
    find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RouteMap);

Future<void> _pump(WidgetTester t, ActivityResult r) async {
  t.view.physicalSize = const Size(390 * 3, 4000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(_app(ActivitySummary(r)));
  await t.pumpAndSettle();
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues(const {});
    await Prefs.ensureLoaded();
  });

  test('map on workouts defaults off', () {
    expect(workoutMapOn, isFalse);
    expect(kWorkoutMapPref, 'workout.show_map');
  });

  testWidgets('a saved route gets all three share rows, in the list only',
      (t) async {
    await _pump(t, _run(id: 's1'));
    final list = find.byType(ListView);
    for (final label in ['Upload to Strava', 'Export GPX']) {
      expect(find.text(label), findsOneWidget, reason: label);
      expect(find.descendant(of: list, matching: find.text(label)),
          findsOneWidget, reason: '$label is not pinned above the tabs');
    }
    expect(find.text('Share'), findsOneWidget); // section header
    expect(find.text('Share image'), findsOneWidget);
  });

  testWidgets('the shared card has no underlined text', (t) async {
    // Built straight into the overlay, where no Material sits above it.
    await _pump(t, _run());
    await t.tap(find.text('Share image'));
    await t.pump();
    final texts = find.descendant(
        of: find.byType(PosterCard), matching: find.byType(RichText));
    expect(texts, findsWidgets);
    for (final w in t.widgetList<RichText>(texts)) {
      expect(w.text.style?.decoration ?? TextDecoration.none,
          TextDecoration.none,
          reason: '"${w.text.toPlainText()}" would be underlined');
    }
  });

  testWidgets('no recorded route: no GPX row', (t) async {
    await _pump(t, _run(id: 's1', geo: false));
    expect(find.text('Upload to Strava'), findsOneWidget);
    expect(find.text('Export GPX'), findsNothing);
  });

  testWidgets('unsaved session: only the share row', (t) async {
    await _pump(t, _run());
    expect(find.text('Upload to Strava'), findsNothing);
    expect(find.text('Export GPX'), findsNothing);
    expect(find.text('Share image'), findsOneWidget);
  });

  testWidgets('map off: a single start pin and no route line', (t) async {
    await _pump(t, _run(id: 's1'));
    expect(find.byKey(const ValueKey('route-start-pin')), findsOneWidget);
    expect(_routeMap, findsNothing);
    expect(find.textContaining('Route line is off'), findsOneWidget);
  });

  testWidgets('map on: the route is drawn as before', (t) async {
    setWorkoutMapOn(true);
    addTearDown(() => setWorkoutMapOn(false));
    await _pump(t, _run(id: 's1'));
    expect(find.byKey(const ValueKey('route-start-pin')), findsNothing);
    expect(_routeMap, findsOneWidget);
  });

  testWidgets('totals without a trace are not blamed on the band', (t) async {
    await _pump(
        t,
        ActivityResult(_first(Arch.match),
            start: DateTime(2026, 5, 20, 7, 15),
            duration: const Duration(minutes: 40),
            avgHr: 142));
    expect(find.text('No heart-rate trace for this session'), findsOneWidget);
    expect(find.text('Check band connection'), findsNothing);
  });
}

// Intervals used to be locked to interval SPORTS (HIIT, Jump rope). This pins
// the change that lets any activity (a run) opt into timed work/rest rounds:
// a non-interval sport shows an "Add intervals" toggle that reveals the config,
// and an interval sport shows the config straight away with no toggle.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/setup.dart';
import 'package:openstrap_edge/ui2/theme.dart';

Future<void> _pump(WidgetTester t, Activity a) async {
  // A tall viewport so the whole setup list lays out — the interval config
  // sits below the fold and a short viewport would never build it.
  t.view.physicalSize = const Size(1000, 5000);
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: ActivitySetup(a),
  ));
  await t.pump();
  await t.pump(const Duration(milliseconds: 350));
}

void main() {
  testWidgets('a non-interval sport can opt into intervals', (t) async {
    await _pump(t, activityByName('Running')!);
    // The opt-in is offered; the work/rest config is hidden until it is on.
    expect(find.text('Add intervals'), findsOneWidget);
    expect(find.text('Work'), findsNothing);
    expect(find.text('Rounds'), findsNothing);

    await t.tap(find.text('Add intervals'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));

    expect(find.text('Work'), findsOneWidget);
    expect(find.text('Rounds'), findsOneWidget);
  });

  testWidgets('an interval sport shows the config with no opt-in', (t) async {
    await _pump(t, activityByName('HIIT')!);
    expect(find.text('Add intervals'), findsNothing);
    expect(find.text('Work'), findsOneWidget);
    expect(find.text('Rounds'), findsOneWidget);
  });
}

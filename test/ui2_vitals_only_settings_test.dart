// The Vitals only setting: off is the four tabs, on is one screen of vitals.
// Off by default, saved across launches, and an On/Off row in Settings › App
// between Appearance and Time format that toggles on tap.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show SetRow;
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _pump(WidgetTester t, {bool vitalsOnly = false, VoidCallback? onTap}) async {
  // Tall enough that the lazy list builds every group.
  t.view.physicalSize = const Size(390 * 3, 3000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    home: MoreSettingsView(
        units: 'Metric',
        appearance: 'Dark',
        vitalsOnly: vitalsOnly,
        onToggleVitalsOnly: onTap),
  ));
  await t.pump();
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  tearDown(() => VitalsOnlyMode.instance.set(false));

  test('off by default', () {
    expect(VitalsOnlyMode.instance.on, isFalse);
  });

  test('set persists and notifies', () {
    var calls = 0;
    void count() => calls++;
    VitalsOnlyMode.instance.addListener(count);
    addTearDown(() => VitalsOnlyMode.instance.removeListener(count));

    VitalsOnlyMode.instance.set(true);

    expect(VitalsOnlyMode.instance.on, isTrue);
    expect(calls, 1);
    expect(Prefs.getBool(Prefs.vitalsOnly, false), isTrue);
  });

  testWidgets('the row sits in the Appearance group, after Theme and before '
      'the Workouts group', (t) async {
    await _pump(t);
    final theme = t.getTopLeft(find.text('Theme')).dy;
    final row = t.getTopLeft(find.text('Vitals only')).dy;
    final workouts = t.getTopLeft(find.text('Workouts')).dy;
    expect(theme < row && row < workouts, isTrue);
  });

  // The value sits on the same row as the title, so find it within the row.
  Finder valueOf(String v) => find.descendant(
      of: find.ancestor(
          of: find.text('Vitals only'), matching: find.byType(SetRow)),
      matching: find.text(v));

  testWidgets('shows Off or On with its sub-line, and a tap toggles',
      (t) async {
    var tapped = false;
    await _pump(t, onTap: () => tapped = true);
    expect(valueOf('Off'), findsOneWidget);
    expect(find.text('Only shows vitals and hides scores. Scores are '
        'still calculated and saved'), findsOneWidget);
    await t.tap(find.text('Vitals only'));
    expect(tapped, isTrue);

    await _pump(t, vitalsOnly: true);
    expect(valueOf('On'), findsOneWidget);
  });
}

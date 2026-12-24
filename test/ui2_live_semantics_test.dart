// What a screen reader gets from the live workout screens: the clock, the
// stepper values and which chip is selected.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _pump(WidgetTester t, Widget home) async {
  SharedPreferences.setMockInitialValues({});
  await Prefs.ensureLoaded();
  t.view.physicalSize = const Size(390 * 3, 2400 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  addTearDown(LiveDraft.clear);
  await t.pumpWidget(
      MaterialApp(theme: buildTheme(Brightness.light), home: home));
  await t.pump();
}

void main() {
  testWidgets('a run speaks its elapsed time', (t) async {
    final handle = t.ensureSemantics();
    final a = activityByName('running')!;
    LiveDraft.begin(a);
    await _pump(t, LiveMeasured(a));
    expect(find.semantics.byValue('0 min'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('the strength stepper speaks its values', (t) async {
    final handle = t.ensureSemantics();
    final a = activityByName('weight_training')!;
    LiveDraft.begin(a);
    LiveDraft.current!.put('exercise_plan', ['bench_press']);
    await _pump(t, LiveStrength(a));
    expect(find.bySemanticsLabel(RegExp('WEIGHT 40 kg')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('REPS 8')), findsOneWidget);
    handle.dispose();
  });

  testWidgets('the chosen pool length is announced as selected', (t) async {
    final handle = t.ensureSemantics();
    final a = activityByName('swimming')!;
    LiveDraft.begin(a);
    await _pump(t, LiveSwim(a));
    expect(t.getSemantics(find.bySemanticsLabel(RegExp('25 metre pool'))),
        isSemantics(isSelected: true));
    expect(t.getSemantics(find.bySemanticsLabel(RegExp('50 metre pool'))),
        isSemantics(isSelected: false));
    handle.dispose();
  });
}

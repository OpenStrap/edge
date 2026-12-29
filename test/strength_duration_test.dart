// #1147 — the strength (weight-training) live screen was the one activity type
// that never showed its running duration. It is clock-free on purpose (the set
// list is typed and must not redraw each second), and the elapsed readout was
// dropped along with the per-second rebuild. It now carries a DURATION block,
// driven by the shell's tick so only that readout updates.

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('the strength live screen shows a running duration readout',
      (t) async {
    final sem = t.ensureSemantics();
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);

    final a = activityByName('weight_training')!;
    LiveDraft.begin(a);
    addTearDown(LiveDraft.clear);

    await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light), home: LiveStrength(a)));
    await t.pump();

    // Before the fix this screen had neither a DURATION header nor an elapsed
    // clock; every other archetype shows one.
    expect(find.bySemanticsLabel('Duration'), findsOneWidget);
    // A mm:ss (or h:mm:ss) readout is present. Don't assert the exact second:
    // elapsedSec is real wall-clock, so a slow build can tick it past 00:00.
    expect(
      find.byWidgetPredicate((w) =>
          w is Text &&
          w.data != null &&
          RegExp(r'^\d{1,2}:\d{2}(:\d{2})?$').hasMatch(w.data!)),
      findsWidgets,
    );
    // Screen readers get the duration, but only at minute granularity.
    expect(find.semantics.byValue('0 min'), findsOneWidget);
    // Focusing the node snapshots exact mm:ss; it then stays put (no 1 Hz
    // churn) until focus leaves.
    final dur = find.semantics.byValue('0 min');
    t.semantics.performAction(dur, SemanticsAction.didGainAccessibilityFocus);
    await t.pump();
    expect(find.semantics.byValue(RegExp(r'^\d{2}:\d{2}$')), findsOneWidget);
    final held =
        find.semantics.byValue(RegExp(r'^\d{2}:\d{2}$')).evaluate().first.value;
    await t.pump(const Duration(seconds: 3));
    expect(find.semantics.byValue(held), findsOneWidget);
    t.semantics.performAction(
        find.semantics.byValue(RegExp(r'^\d{2}:\d{2}$')),
        SemanticsAction.didLoseAccessibilityFocus);
    await t.pump();
    expect(find.semantics.byValue('0 min'), findsOneWidget);
    sem.dispose();
  });

  testWidgets('a weight step leaves bodyweight mode', (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);

    final a = activityByName('weight_training')!;
    LiveDraft.begin(a);
    LiveDraft.current!.put('exercise_plan', ['push_up']);
    addTearDown(LiveDraft.clear);

    await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light), home: LiveStrength(a)));
    await t.pump();

    expect(find.text('BW'), findsOneWidget);
    await t.tap(find.byWidgetPredicate(
        (w) => w is Pressable && w.semanticLabel == 'WEIGHT up'));
    await t.pump();
    expect(find.text('BW'), findsNothing);
    // On top of the body, so it starts from nothing.
    expect(find.text('+2.5'), findsOneWidget);
  });
}

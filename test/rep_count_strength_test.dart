// The band's count on the strength screen: a counted set is logged as it
// lands, with no tap, and a typed set still logs the typed number.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/theme.dart';

void main() {
  // Real type, so the layout is the app's and not the wide test font's.
  setUpAll(() async {
    final files = Directory('assets/fonts/Manrope')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.ttf'));
    for (final family in const ['Manrope', '.SF Pro Text']) {
      final loader = FontLoader(family);
      for (final f in files) {
        loader.addFont(f.readAsBytes().then(ByteData.sublistView));
      }
      await loader.load();
    }
  });

  testWidgets('a counted set logs itself; a typed set still logs by tap',
      (tester) async {
    tester.view.physicalSize = const Size(390 * 3, 2400 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    addTearDown(LiveDraft.clear);

    final activity = activityByName('weight_training')!;
    LiveDraft.begin(activity);
    LiveDraft.current!.put('exercise_plan', ['barbell_curl']);

    String? armed;
    void Function(int)? count;
    var sets = <LoggedSet>[];
    await tester.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: LiveStrength(activity, onSets: (s) => sets = s,
            countReps: (key, onReps) {
          armed = key;
          count = onReps;
        })));
    await tester.pumpAndSettle();
    expect(armed, 'barbell_curl');

    count!(11);
    await tester.pump();
    expect(sets.single.reps, 11, reason: 'logged with no tap');
    expect(find.text('Skip rest'), findsOneWidget);

    // The next set started before rest ran out.
    count!(9);
    await tester.pump();
    expect([for (final s in sets) s.reps], [11, 9]);

    await tester.tap(find.text('Skip rest'));
    await tester.pump();
    await tester.tap(find.byIcon(LucideIcons.minus).at(1)); // load, reps, rest
    await tester.pump();
    await tester.tap(find.textContaining('Log set'));
    await tester.pump();
    expect(sets.last.reps, 8, reason: 'a typed number logs by tap');

    await tester.pumpWidget(const SizedBox());
    expect(armed, isNull, reason: 'leaving the screen stops the count');
  });
}

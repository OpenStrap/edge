// A strength session shows Finish behind Pause, and asks before it ends. The
// guide's last step is done when the session is, not on the way there.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/guides/guide_run.dart';
import 'package:openstrap_edge/ui2/guides/guide_runner.dart';
import 'package:openstrap_edge/ui2/guides/guide_start_stop_workout.dart';

import '../support/guide_r2_scenes.dart';
import '../support/live_guide_harness.dart';

void main() {
  setUpAll(() => r2OpenDb('guide_strength_finish.db'));
  tearDownAll(LocalDb.close);
  tearDown(LiveDraft.clear);

  testWidgets('pausing or cancelling does not finish the guide, finishing does', (t) async {
    final app = await pumpLiveGuideApp(t);
    final started = await app.runner.start(startStopWorkoutGuide, band: null);
    final run = (started as GuideStarted).run;
    app.navigator.push(MaterialPageRoute<void>(
        builder: (_) => liveFor(activityByName('weight_training')!, weightKg: 70)));
    await settleLiveGuide(t, frames: 18);
    expect(run.currentStep?.id, 'finish');

    final finish = find.text(r2Locale.activityLiveFinishSessionLabel);
    await t.tap(find.bySemanticsLabel(r2Locale.activityLivePauseLabel).first);
    await settleLiveGuide(t, frames: 18);
    expect(finish, findsOneWidget);
    expect(run.state, isNot(isA<GuideFinished>()));

    await t.tap(finish);
    await settleLiveGuide(t, frames: 18);
    await t.tap(find.text(r2Locale.actionCancel));
    await settleLiveGuide(t, frames: 18);
    expect(run.state, isNot(isA<GuideFinished>()));

    await t.tap(finish);
    await settleLiveGuide(t, frames: 18);
    await t.tap(finish.last);
    await settleLiveGuide(t, frames: 30);
    expect(run.state, isA<GuideFinished>());
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a workout with its own finish button finishes the guide too', (t) async {
    final app = await pumpLiveGuideApp(t);
    final started = await app.runner.start(startStopWorkoutGuide, band: null);
    final run = (started as GuideStarted).run;
    app.navigator.push(MaterialPageRoute<void>(
        builder: (_) => liveFor(quickStart.first, weightKg: 70)));
    await settleLiveGuide(t, frames: 18);
    expect(run.currentStep?.id, 'finish');
    await t.tap(find.bySemanticsLabel(r2Locale.activityLiveFinishSessionLabel).first);
    await settleLiveGuide(t, frames: 18);
    expect(run.state, isNot(isA<GuideFinished>()));
    await t.tap(find.text(r2Locale.activitySummaryFinish).last);
    await settleLiveGuide(t, frames: 30);
    expect(run.state, isA<GuideFinished>());
    await t.pumpWidget(const SizedBox());
  });
}

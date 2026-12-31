// GUIDE #8: log a workout you forgot to record.
//
//   Activity tab  ->  sub-tab "History"  ->  "Log a past workout"  ->  the
//   form: activity, date, started, ended, length (the "When" group)  ->
//   "Log it".
//
// "Log a past workout" is on History as a row under the summary tiles, or the
// full card when there are no sessions (and on "For you"). Both carry the
// same label, so one 'any' variant. Step 3 is the form; it keeps the "When"
// group readable.

import '../../state/vitals_only.dart';
import 'guide.dart';
import 'guide_navigation.dart';
import 'guide_copy.dart';
import 'guide_labels.dart';
import 'guide_target.dart';

final _historyTab = GuideTarget.label(ScreenLabel.workoutTabHistory);
final _logPast = GuideTarget.label(ScreenLabel.workoutLogPastFix);
final _logIt = GuideTarget.label(ScreenLabel.logWorkoutLogIt);

Guide get logPastWorkoutGuide => Guide(
      id: 'log-past-workout',
      title: GuideCopy.logPastTitle,
      start: GuideStart.activity,
      variants: [
        GuideVariant(steps: [
          GuideStep(
            id: 'open-history',
            node: GuideNode.activityOverview,
            target: _historyTab,
            anchor: _historyTab,
            action: GuideAction.tap,
            caption: GuideCopy.logPastCaptionOpenHistory,
          ),
          GuideStep(
            id: 'log-past',
            node: GuideNode.activityHistory,
            target: _logPast,
            anchor: GuideTarget.anyLabel([
              ScreenLabel.workoutTrackedLabel,
              ScreenLabel.workoutNoSessionsTitle,
            ]),
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.logPastCaptionLogPast,
          ),
          GuideStep(
            id: 'log-it',
            node: GuideNode.logWorkout,
            target: _logIt,
            // The button sits at the bottom of the form: on a phone with larger text
            // (and longer words, as in French) it can be below the fold, where an anchor
            // on it is not built and the run would read as having left the path. The
            // "When" group is at the top of the form and always built.
            anchor: GuideTarget.label(ScreenLabel.logWorkoutWhenGroup),
            alsoKeep: [GuideTarget.label(ScreenLabel.logWorkoutWhenGroup)],
            action: GuideAction.tap,
            caption: GuideCopy.logPastCaptionLogIt,
          ),
        ]),
      ],
      footers: [
        // Vitals only shows no workout score, so nothing to say about one.
        if (!VitalsOnlyMode.instance.on)
          GuideFooter(
            kind: GuideFooterKind.note,
            title: GuideCopy.logPastFooter0Title,
            body: GuideCopy.logPastFooter0Body,
          ),
        GuideFooter(
          kind: GuideFooterKind.missingTarget,
          title: GuideCopy.logPastFooter1Title,
          body: GuideCopy.logPastFooter1Body,
        ),
      ],
    );

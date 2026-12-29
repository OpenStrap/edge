// GUIDE #4: remove a nap or workout that wasn't real.
//
//   Activity: "Log a past workout"  ->  the log screen, whose first list is what
//   the band spotted: "Not a workout". Naps wait the same way on Sleep > Naps.
//
// A nap or workout already saved lives elsewhere (footer 1): Sleep > Naps ("Not
// a nap" on a nap the band found, "Delete" only on one you logged yourself,
// naps.dart:480) and Activity > History (footer 2). One 'any' variant.
//
// The list exists only while a workout is waiting; with none, or only a nap,
// step 2's target is absent and the missing-target help names Sleep > Naps.

import 'guide.dart';
import 'guide_navigation.dart';
import 'guide_content.dart';
import 'guide_target.dart';
import 'guide_copy.dart';
import 'guide_labels.dart';

final _card = GuideTarget.label(ScreenLabel.workoutLogPastFix);
final _notANap = GuideTarget.firstAnyLabel([ScreenLabel.napsNotANapLabel, ScreenLabel.activityNotAWorkout]);

Guide get removeDetectedGuide => Guide(
      id: 'remove-detected',
      title: GuideCopy.removeTitle,
      start: GuideStart.activity,
      variants: [
        GuideVariant(steps: [
          GuideStep(
            id: 'open-detected',
            node: GuideNode.activityOverview,
            target: _card,
            anchor: _card,
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.removeCaptionOpenDetected,
          ),
          GuideStep(
            id: 'discard',
            node: GuideNode.logWorkout,
            target: _notANap,
            anchor: _notANap,
            alsoTap: [EveryLabelled([ScreenLabel.napsNotANapLabel, ScreenLabel.activityNotAWorkout])],
            action: GuideAction.tap,
            caption: GuideCopy.removeCaptionDiscard,
            stillCaption: GuideCopy.removeCaptionDiscardStill,
            multi: const GuideMultiTarget(targets: ReviewRowButtons(), visit: GuideVisit.list, label: GuideCopy.tapOneOfLabel),
          ),
        ]),
      ],
      footers: [
        GuideFooter(
          kind: GuideFooterKind.anotherWay,
          title: GuideCopy.removeFooter0Title,
          body: GuideCopy.removeFooter0Body,
        ),
        GuideFooter(
          kind: GuideFooterKind.missingTarget,
          title: GuideCopy.removeFooter1Title,
          body: GuideCopy.removeFooter1Body,
        ),
      ],
    );

// GUIDE #5: fix your sleep times.
//
// All on the Sleep tab, in the night's window card (sleep_detail.dart:977):
//   "Change the times" (once the times are yours; "Set the times myself" on an
//   automatic night) opens two time pickers, bed then wake.
// One step, accepting either label. "Back to automatic" is never pointed at:
// it drops the correction with no confirm, so it is only named on the end card.
// One 'any' variant.

import 'guide.dart';
import 'guide_navigation.dart';
import 'guide_copy.dart';
import 'guide_labels.dart';
import 'guide_target.dart';

/// The button's text flips with the source, so both labels.
final _timesButton = GuideTarget.anyLabel([
  ScreenLabel.sleepDetailChangeTimes,
  ScreenLabel.sleepDetailSetTimesMyself,
]);

Guide get fixSleepTimesGuide => Guide(
      id: 'fix-sleep-times',
      title: GuideCopy.fixTimesTitle,
      start: GuideStart.sleep,
      variants: [
        GuideVariant(steps: [
          GuideStep(
            id: 'change-times',
            node: GuideNode.sleep,
            target: _timesButton,
            anchor: _timesButton,
            action: GuideAction.tap,
            caption: GuideCopy.fixTimesCaptionChangeTimes,
          ),
        ]),
      ],
      footers: [
        GuideFooter(
          kind: GuideFooterKind.missingTarget,
          title: GuideCopy.fixTimesFooter0Title,
          body: GuideCopy.fixTimesFooter0Body,
        ),
        GuideFooter(
          kind: GuideFooterKind.note,
          title: GuideCopy.fixTimesFooter1Title,
          body: GuideCopy.fixTimesCaptionBackToAutomatic,
        ),
      ],
    );

// GUIDE #2: set an alarm, or a different time each day.
//
//   Sleep tab, the "Tonight" card  ->  "Alarm"  ->  Alarm screen
//   "Alarms": tap "Add alarm" to pick time, recurring days or one-time date.
//
// Also: Profile -> Settings -> "The band" -> "Alarm" (footer 0).
//
// One path serves both band generations: alarm.dart and sleep_detail.dart never
// branch on generation, so ONE 'any' variant.

import 'guide.dart';
import 'guide_navigation.dart';
import 'guide_target.dart';
import 'guide_copy.dart';
import 'guide_labels.dart';

final _alarmRow = GuideTarget.label(ScreenLabel.settingsAlarmRowTitle);
final _addAlarm = GuideTarget.label(ScreenLabel.alarmAdd);

Guide get alarmScheduleGuide => Guide(
      id: 'alarm-schedule',
      title: GuideCopy.alarmTitle,
      start: GuideStart.sleep,
      variants: [
        GuideVariant(steps: [
          GuideStep(
            id: 'open-alarm',
            node: GuideNode.sleep,
            target: _alarmRow,
            anchor: GuideTarget.firstLabel(ScreenLabel.sleepDetailNavTitle),
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.alarmCaptionOpenAlarm,
          ),
          GuideStep(
            id: 'add-alarm',
            node: GuideNode.alarm,
            target: _addAlarm,
            anchor: GuideTarget.firstLabel(ScreenLabel.alarmListGroup),
            action: GuideAction.tap,
            caption: GuideCopy.alarmCaptionAddAlarm,
          ),
        ]),
      ],
      footers: [
        // The Alarm row is not drawn without a paired band, nor on an older night.
        GuideFooter(
          kind: GuideFooterKind.missingTarget,
          title: GuideCopy.alarmFooter1Title,
          body: GuideCopy.alarmFooter1Body,
        ),
        GuideFooter(
          kind: GuideFooterKind.anotherWay,
          title: GuideCopy.alarmFooter0Title,
          body: GuideCopy.alarmFooter0Body,
        ),
      ],
    );

// The Sleep tab.
//
// Sleep used to be spread over the Home ring, a Health row that opened a
// generic chart, Wellness's "Recovery" sub-tab (need, debt, bedtime), Health's
// Body clock and the alarm in Settings. This tab is the Sleep screen itself,
// with those pieces under the night. The screens are the same ones; only
// where they live changed.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../profile/alarm.dart';
import '../ui2.dart';
import '../guides/help_entry.dart';
import 'circadian_detail.dart';
import 'metric_detail.dart' show detailLinkRow;
import 'sleep_detail.dart';
import 'wellness_screen.dart';
import '../../state/vitals_only.dart';

class SleepTab extends StatelessWidget {
  const SleepTab({super.key});

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    // No-scores mode (Settings › Vitals only) drops the whole plan: a turn-in
    // target, the recovery score's drivers and tonight's need are all targets
    // or a score's breakdown. Rebuilt live when the setting flips.
    return ListenableBuilder(
      listenable: VitalsOnlyMode.instance,
      builder: (c, _) => SleepDetail(
      embedded: true,
      todayFooter: [
        if (!VitalsOnlyMode.instance.on)
        Section(
          l?.sleepTabPlanTitle ?? 'Your sleep plan',
          const WellnessScreen(sleepPlanOnly: true),
        ),
      ],
      footer: [
        Section(
          l?.sleepTabMoreTitle ?? 'Alarm and body clock',
          Column(children: [
            // The alarm buzzes the band; without one it has nothing to arm.
            if (_hasBand(c)) ...[
            detailLinkRow(
                c,
                LucideIcons.alarmClock,
                l?.settingsAlarmRowTitle ?? 'Alarm',
                l?.settingsAlarmRowSub ??
                    'Buzzes on your wrist, on the band’s own clock',
                () => Navigator.of(c).push(MaterialPageRoute<void>(
                    builder: (_) => const AlarmScreen()))),
            const SizedBox(height: S.x3),
            ],
            detailLinkRow(
                c,
                LucideIcons.sunMoon,
                l?.healthBodyClockTitle ?? 'Body clock',
                l?.healthChronotypeJetlagRegularity ??
                    'Natural bedtime, weekend shift and schedule consistency',
                () => Navigator.of(c).push(MaterialPageRoute<void>(
                    builder: (_) => const CircadianDetail()))),
          ]),
        ),
        const HelpEntry(topic: GuideTopic.sleep),
      ],
    ),
    );
  }
}

/// A band is paired, or there is no AppState above (gallery, goldens: as
/// before). Selected, so pairing or forgetting a band redraws the tab.
bool _hasBand(BuildContext c) {
  try {
    return c.select<AppState, bool>((a) => a.isPaired);
  } catch (_) {
    return true;
  }
}

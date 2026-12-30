// streak_unlock.dart: shows the unlock sheet once per tier.
//
// The gate (streak_unlock_gate.dart) decides WHETHER: a tier above the one last
// shown, seeded silently on the first run so an old streak does not celebrate.
// This file decides WHEN and wraps the sheet in its modal route. It is called
// after the streak loads on the Activity tab and Home, and a workout that has
// just been saved reaches it through the screen's own reload.

import 'package:flutter/material.dart';

import '../../data/day_label.dart';
import '../theme.dart';
import 'streak_card.dart';
import 'streak_logic.dart';
import 'streak_unlock_gate.dart';
import 'streak_unlock_sheet.dart';

bool _showing = false;

/// Offers the unlock sheet when [d] reached a tier above the one last shown.
/// Does nothing while another route covers this screen or a sheet is up.
///
/// Returns true when a tier is waiting but another route covers the screen, so
/// it was held back: the caller asks again, with fresh data, once it is
/// uncovered. The marker is not written for a held-back tier.
bool maybeShowStreakUnlock(BuildContext context, StreakData d) {
  if (_showing) return false;
  if (!TickerMode.valuesOf(context).enabled) return hasPendingStreakTier(d);
  final t = tierToCelebrate(d);
  if (t == null) return false;
  _showing = true;
  // Marked first: a reload that lands while the sheet is open must not queue
  // a second one.
  markStreakTierShown(t);
  final levels = [
    for (var k = 13; k >= 0; k--)
      heatLevelOf(d.minutes[dayLabelBefore(d.today, k)] ?? 0),
  ];
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    sheetAnimationStyle: sheetMotion(context),
    backgroundColor: P.of(context).card,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
    ),
    // The top inset comes from useSafeArea; the bottom one is added here.
    builder: (s) => SafeArea(
      top: false,
      child: StreakUnlockSheet(
        tier: t,
        days: d.days,
        next: d.next,
        levels: levels,
        onShare: () => shareStreakCard(s, d),
        onDone: () => Navigator.of(s).pop(),
      ),
    ),
  ).whenComplete(() {
    _showing = false;
    // Written again on close, in case a settings re-read undid the first write.
    markStreakTierShown(t);
  });
  return false;
}

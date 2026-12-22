// streak_unlock_gate.dart: decides when the unlock sheet is shown.
//
// One persisted int (Prefs.streakTierShown) holds the highest tier already
// shown. The sheet plays once per tier, only for a tier above it, and on the
// first run of the feature the value is seeded silently from history so an
// existing streak does not celebrate retroactively.

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../state/prefs.dart';
import 'award_tier.dart';
import 'streak_logic.dart';

// The highest tier shown or seeded since launch. Several parts of the app
// re-read SharedPreferences (derive, notifications, background sync); a re-read
// that starts just before our write can finish just after it and put the old
// value back, which would replay the sheet on the next screen. This cannot be
// undone by a reload.
int _session = -2;

@visibleForTesting
void debugResetStreakGate() => _session = -2;

void _remember(int v) {
  if (v > _session) _session = v;
  Prefs.setInt(Prefs.streakTierShown, v);
}

/// Reads the marker, or null when the feature has never run here.
int? streakTierShown() {
  const unset = -2;
  final v = Prefs.getInt(Prefs.streakTierShown, unset);
  final m = v > _session ? v : _session;
  return m == unset ? null : m;
}

/// The tier to celebrate now, or null. Seeds the marker silently on first run.
/// Pure over [shown] so it can be tested; [markShown] persists.
AwardTier? tierToCelebrate(StreakData d, {int? shown, void Function(int)? markShown}) {
  final mark = markShown ?? _remember;
  final seen = shown ?? streakTierShown();
  if (seen == null) {
    // First run: whatever the history already earned is "seen".
    mark(d.bestTier > d.tier ? d.bestTier : d.tier);
    return null;
  }
  if (d.tier > seen) return AwardTier.at(d.tier);
  return null;
}

/// A tier above the marker is waiting to be shown. No side effects (unlike
/// [tierToCelebrate], which also seeds the marker on the first run).
bool hasPendingStreakTier(StreakData d) {
  final seen = streakTierShown();
  return seen != null && d.tier > seen;
}

/// Records that [t] was shown, so it never plays again.
void markStreakTierShown(AwardTier t) => _remember(t.index);

// award_tier.dart: the five streak tiers, in ladder order.
//
// Every tier subject is a nature element or creature. Days come from
// kStreakTierDays so the ladder lives in one place.

import 'streak_logic.dart';

enum AwardTier {
  spark,
  fire,
  thunder,
  comet,
  phoenix;

  /// Streak length that earns this tier.
  int get days => kStreakTierDays[index];

  /// The tier at [i], or null when [i] is -1 (no tier held yet).
  static AwardTier? at(int i) => i < 0 ? null : values[i];
}

// THE personal quiet-waking level for scoring anything OUTSIDE a derive sweep
// — a saved/edited session, the on-read re-score, the live gauge, the strain
// rescale. A day's own derive reads the same window from its sweep snapshot
// (`_BaselineHistoryCache.valuesBefore('quiet_hrr', date)`); this is that read
// against the database, so a session and the day it sits in are priced on one
// level.

import 'package:openstrap_analytics/onehz.dart' as ana;

import 'derivation_engine.dart' show quietHrrLevelsBefore;

/// The median of the `quiet_hrr` levels from the trailing 28 calendar days (at most 28 rows) strictly before
/// [dayLabel] (a LOCAL day label). Absent — never a stand-in — below three
/// days, or when the read fails. Per method family like the day derive:
/// [deviceFamily] is the strap/wearable that measured the session (null reads
/// as a band's, as the derive does).
Future<ana.Metric<ana.QuietLevel>> personalQuietLevelBefore(
  String dayLabel, {
  String? deviceFamily,
}) async {
  try {
    return ana.personalQuietWakingHrr(
      await quietHrrLevelsBefore(dayLabel, deviceFamily),
    );
  } catch (_) {
    return ana.personalQuietWakingHrr(const []); // abstains, never a stand-in
  }
}

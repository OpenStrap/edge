// The standing VO2max and fitness age the Health overview shows, read from the
// per-run estimates already stored on `sessions` (`vo2max_estimate`). Pure: the
// caller passes the session rows and the profile, so it is testable without a
// database. The maths is analytics' `vo2maxStanding` / `fitnessAge`.
import 'package:openstrap_analytics/onehz.dart'
    show fitnessAge, vo2maxStanding, vo2maxStandingWindowDays;

typedef Vo2maxStandingView = ({
  double vo2max,

  /// Null when the profile has no sex, or the VO2max sits beyond the
  /// reference table (the age would then be the table's edge, not a reading).
  double? fitnessAge,
});

/// Null until enough recent runs have an estimate (see analytics).
/// [sessions] are `sessions` rows (already sensor-masked by
/// `LocalDb.sessionsInRange`); [profile] is the profile map (`sex`: 'm'|'f').
Vo2maxStandingView? readVo2maxStanding(
  List<Map<String, dynamic>> sessions,
  Map<String, dynamic> profile, {
  required int nowSec,
}) {
  final estimates = <({int tsSec, double vo2max})>[];
  for (final r in sessions) {
    // A private run stays out of every summary.
    if (r['private'] == 1) continue;
    final v = r['vo2max_estimate'];
    final ts = r['start_ts'];
    if (v is num && ts is int) estimates.add((tsSec: ts, vo2max: v.toDouble()));
  }
  final s = vo2maxStanding(estimates, nowSec: nowSec);
  final standing = s.value;
  if (standing == null) return null;
  final age = fitnessAge(
    vo2max: standing.vo2max,
    sex: (profile['sex'] as String?)?.toLowerCase(),
    vo2maxConfidence: s.confidence,
  ).value;
  return (
    vo2max: standing.vo2max,
    fitnessAge: age == null || age.clamped ? null : age.ageYears,
  );
}

/// How far back the caller reads sessions for [readVo2maxStanding].
const int kVo2maxStandingWindowSec = vo2maxStandingWindowDays * 86400;

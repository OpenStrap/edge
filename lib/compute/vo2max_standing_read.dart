// The standing VO2max the Health overview shows, read from the per-run estimates
// already stored on `sessions` (`vo2max_estimate`), and the VO2max-based age
// from it. Pure: the caller passes the session rows (already sensor-masked and
// without carried-load sessions) so it is testable without a database. The
// maths is analytics' `vo2maxStanding` / `fitnessAge`.
import 'package:openstrap_analytics/onehz.dart'
    show fitnessAge, vo2maxStanding, vo2maxStandingWindowDays;

/// mL/kg/min, or null until enough recent runs have an estimate (see
/// analytics).
double? readVo2maxStanding(
  List<Map<String, dynamic>> sessions, {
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
  return vo2maxStanding(estimates, nowSec: nowSec).value?.vo2max;
}

/// The VO2max-based age for [vo2max], or null without an age and sex in
/// [profile] (`age`, `sex`: 'm'|'f').
double? fitnessAgeFor(double vo2max, Map<String, dynamic> profile) => fitnessAge(
      vo2max: vo2max,
      ageYears: (profile['age'] as num?)?.round(),
      sex: (profile['sex'] as String?)?.toLowerCase(),
    ).value?.ageYears;

/// How far back the caller reads sessions for [readVo2maxStanding].
const int kVo2maxStandingWindowSec = vo2maxStandingWindowDays * 86400;

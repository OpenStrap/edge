// Energy ceiling for resistance training priced from heart rate.
//
// Keytel 2005 is fitted on steady-state aerobic exercise. In a lifting session
// heart rate is raised by the pressor response and isometric effort between
// sets without a matching oxygen cost, so the equation over-reads: a 95 min
// session billed 907 kcal. The Compendium of Physical Activities gives the
// published energy cost for the activity (kcal = MET x kg x hours, gross), so
// the HR-priced figure is never allowed above it. Below the ceiling the HR
// figure stands, so a light session still reads light.

/// [kcal] limited to `met * weightKg * durationSec / 3600`. A null or
/// non-positive [met] (not a strength activity) returns [kcal] unchanged.
double capKcalAtMet({
  required double kcal,
  required double? met,
  required double weightKg,
  required num durationSec,
}) {
  if (met == null || met <= 0 || weightKg <= 0 || durationSec <= 0) return kcal;
  final ceiling = met * weightKg * durationSec / 3600.0;
  return kcal < ceiling ? kcal : ceiling;
}

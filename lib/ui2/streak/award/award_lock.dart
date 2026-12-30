// award_lock.dart: locked tiers are a teaser, not a dashed outline.
//
// The silhouette is the tier's own t = 0 frame of the unlock (the pose the
// unlock starts from) painted with a slate palette override and a ghost
// shield, so there is no second painter per tier. The next tier, once it has
// progress, gets an ember behind it whose warmth follows the progress and
// breathes over 3240 ms; every other locked tier is one still Picture.

import 'dart:math' as math;
import 'dart:ui';

import '../../theme.dart';
import 'award_art.dart';
import 'award_core.dart';

/// Body palette of a locked silhouette. Slate until warmth passes .3, then
/// toward the ember tones. [rim] is the lighter copy that shows a thin lit edge.
List<Color> lockPal(bool light, double w, {bool rim = false}) {
  final base = light ? Award.lockSlateLt : Award.unlitDk;
  final ember = light ? Award.lockEmberLt : Award.lockEmberDk;
  final t = math.min(1.0, math.max(0.0, w - .3) * 1.6);
  final u = [
    for (var i = 0; i < 3; i++) t > 0 ? lerpC(base[i], ember[i], t) : base[i],
  ];
  if (!rim) return u;
  final tone = lerpC(Award.white, Award.lockRimWarm, math.min(1.0, w * 1.4));
  return [for (final x in u) lerpC(x, tone, light ? .5 : .4)];
}

/// Ember alpha: .7 x warmth, breathing +-(12 + 10 warmth) percent over 3240 ms.
double lockGlowAlpha(double w, double ms) =>
    .7 * w * (1 + (.12 + .1 * w) * math.sin(kTau * ms / 3240));

void paintLockGlow(Canvas c, bool light, double w, double ms) => glow(
  c,
  kCX,
  kCY + 4,
  92,
  lockGlowAlpha(w, ms) * (light ? .8 : 1),
  Award.lockGlow,
  !light,
);

/// Ghost hairline width (shield units): 1.3 css px at least, at [k] css px per stage unit.
double lockHairline(double k) => math.max(1.5, 1.3 / (kShK * k));

/// The silhouette drawn twice: a lighter copy 1.2 css px toward the light, then
/// the body, so only a thin lit edge shows. [u] = stage units per css px.
void paintLockSilhouette(
  Canvas c,
  AwardArt art,
  bool light,
  double w,
  double u,
) {
  c.save();
  c.translate(-1.2 * u, -1.2 * u);
  art.paint(
    c,
    0,
    idle: false,
    env: AwardEnv(light: light, unl: lockPal(light, w, rim: true), ghostA: 0),
  );
  c.restore();
  art.paint(
    c,
    0,
    idle: false,
    env: AwardEnv(
      light: light,
      unl: lockPal(light, w),
      ghostW: w,
      ghostLw: lockHairline(1 / u),
    ),
  );
}

final Map<String, Picture> _cache = {};

/// The still part of a locked tier (ghost shield + silhouette), recorded once
/// per tier, theme, warmth and scale.
Picture lockedPicture(AwardArt art, bool light, double w, double k) {
  final key =
      '${art.tier.index}|$light|${w.toStringAsFixed(2)}|${(k * 20).round()}';
  final hit = _cache[key];
  if (hit != null) return hit;
  if (_cache.length > 48) _cache.clear();
  final r = PictureRecorder();
  paintLockSilhouette(Canvas(r), art, light, w, 1 / k);
  return _cache[key] = r.endRecording();
}

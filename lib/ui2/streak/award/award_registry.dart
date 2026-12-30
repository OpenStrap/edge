// award_registry.dart: tier -> painter. Tiers without art fall back to the
// bare shield material so the app always builds.

import 'dart:ui';

import '../../theme.dart';
import '../award_tier.dart';
import 'award_art.dart';
import 'award_core.dart';
import 'award_comet.dart';
import 'award_fire.dart';
import 'award_phoenix.dart';
import 'award_shield.dart';
import 'award_spark.dart';
import 'award_thunder.dart';

class _ShieldOnly extends AwardArt {
  @override
  Color get sheetLight => Award.phoenixGlow;
  @override
  final AwardTier tier;
  _ShieldOnly(this.tier);
  late final AwardTrack _t = AwardTrack(
    poses: const {
      'A': [0],
    },
    lagw: const [0],
    unlockKeys: const [UnlockKey(0, 'A', .5), UnlockKey(kAwardSettle, 'A', .5)],
    idleKeys: const [IdleKey(0, 'A', .5), IdleKey(1620, 'A', .5)],
  );
  @override
  AwardTrack get track => _t;
  @override
  List<Offset> pts(AwardSample s) => const [Offset.zero];
  @override
  AwardSample paint(
    Canvas c,
    double ms, {
    required bool idle,
    required AwardEnv env,
    bool reduce = false,
  }) {
    final s = _t.sample(reduce ? 0 : ms, idle: idle || reduce);
    paintShield(c, s, env, tier.index);
    return s;
  }
}

final Map<AwardTier, AwardArt> _arts = {
  AwardTier.spark: sparkArt,
  AwardTier.fire: fireArt,
  AwardTier.thunder: thunderArt,
  AwardTier.comet: cometArt,
  AwardTier.phoenix: phoenixArt,
};

AwardArt awardArtOf(AwardTier t) => _arts[t] ??= _ShieldOnly(t);

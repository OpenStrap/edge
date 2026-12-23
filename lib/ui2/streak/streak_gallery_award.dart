// streak_gallery_award.dart: gallery cases for the five tier painters.
//
// The lead merges [awardGalleryCases] into the component gallery. One case per
// tier and theme: locked (far, next at warmth .3 and .8, 64 pt), idle and
// frozen at 64 pt, idle at 120 pt. Nothing here reads a database or Provider.

import 'package:flutter/material.dart';

import '../theme.dart';
import 'award_hero.dart';
import 'award_tier.dart';

Map<String, Widget> awardGalleryCases() => {
  for (final t in AwardTier.values)
    for (final dark in [false, true])
      'award_${t.name}_${dark ? 'dark' : 'light'}': _case(t, dark),
};

Widget _case(AwardTier t, bool dark) => Theme(
  data: buildTheme(dark ? Brightness.dark : Brightness.light),
  child: Builder(
    builder: (c) => Container(
      color: P.of(c).card,
      padding: const EdgeInsets.all(S.x2),
      child: Wrap(
        spacing: S.x2,
        runSpacing: S.x2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          AwardHero(
            tier: t,
            size: 64,
            mode: AwardMode.locked,
            semanticLabel: '${t.name}, locked',
          ),
          AwardHero(
            tier: t,
            size: 64,
            mode: AwardMode.locked,
            next: true,
            warmth: .3,
            semanticLabel: '${t.name}, next',
          ),
          AwardHero(
            tier: t,
            size: 64,
            mode: AwardMode.locked,
            next: true,
            warmth: .8,
            semanticLabel: '${t.name}, next, warm',
          ),
          AwardHero(tier: t, size: 64, semanticLabel: t.name),
          AwardHero(
            tier: t,
            size: 64,
            mode: AwardMode.frozen,
            forceDark: dark,
            semanticLabel: '${t.name}, frozen',
          ),
          AwardHero(tier: t, size: 120, semanticLabel: t.name),
        ],
      ),
    ),
  ),
);

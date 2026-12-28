// streak_tile.dart: the Activity-tab streak tile and the Home badge.
//
// One Surface after the quick-start tiles. Three states:
//   none   no streak (0 days): the locked Spark teaser, "No streak yet".
//   open   the streak is alive and today has no workout yet.
//   done   today already has a workout.
// Below 7 days (no tier held) the art is the locked Spark teaser and the
// next-tier line carries the progress; from 7 days the art is the tier held.
// The next-tier line is a 32 pt locked teaser, a progress bar, "{tier} in {n}
// days" at the left and "{n} of {need}" at the right.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../grammar.dart';
import '../skeleton/shown.dart';
import '../theme.dart';
import 'award_hero.dart';
import 'award_tier.dart';
import 'streak_logic.dart';
import 'streak_strings.dart';

/// The next-tier progress bar (tile and sheet): the app's own [progressBar] in
/// the accent. 8 high under the sheet's count, 6 in the tile's compact line.
/// [fraction] is NextTier.fraction, 0..1.
Widget streakBar(BuildContext c, double fraction, {bool compact = false}) =>
    progressBar(frac: fraction, color: C.orange, height: compact ? 6 : 8);

/// The art for the streak as it stands: the tier held, or the locked Spark
/// teaser (warm by progress) while no tier is held yet.
Widget streakArt(StreakData d, double size, {String? label}) {
  if (d.tier >= 0) {
    return AwardHero(
      tier: AwardTier.values[d.tier],
      size: size,
      mode: AwardMode.idle,
      semanticLabel: label,
    );
  }
  return AwardHero(
    tier: AwardTier.spark,
    size: size,
    mode: AwardMode.locked,
    next: true,
    warmth: lockWarmth(d.days, AwardTier.spark.days),
    semanticLabel: label,
  );
}

class StreakTile extends StatelessWidget {
  final StreakData data;
  final VoidCallback? onTap;
  const StreakTile(this.data, {super.key, this.onTap});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final d = data;
    final none = d.days == 0;
    final next = d.next;
    final status = none
        ? (l?.streakNoneSub ?? 'Record a workout today (not private) to start one')
        : d.doneToday
        ? (l?.streakDone ?? 'Done today')
        : (l?.streakOpen ?? 'Today still open');

    final title = none
        ? Text(
            l?.streakNone ?? 'No streak yet',
            style: F.head.copyWith(color: p.ink),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          )
        : streakCount(c, d.days, F.n34);

    final statusLine = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!none && d.doneToday) ...[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(LucideIcons.check, size: 14, color: p.on(C.orange)),
          ),
          const SizedBox(width: S.x1),
        ],
        Flexible(
          child: Text(
            status,
            style: F.cap.copyWith(color: p.ink2),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );

    // One label for the whole tile; the pieces inside are excluded so a screen
    // reader says it once.
    final label = [
      if (none)
        l?.streakNone ?? 'No streak yet'
      else if (d.tier >= 0)
        streakTierA11y(l, AwardTier.values[d.tier], d.days)
      else
        streakDaysText(l, d.days),
      status,
      if (!none && next != null)
        streakLockedA11y(l, AwardTier.values[next.tier], d.days, next: true),
    ].join('. ');

    return Surface(
      onTap: onTap,
      semanticLabel: label,
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                streakArt(d, 56),
                const SizedBox(width: S.x4),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [title, statusLine],
                  ),
                ),
                const SizedBox(width: S.x2),
                Icon(LucideIcons.chevronRight, size: 20, color: p.ink3),
              ],
            ),
            if (!none && next != null) ...[
              const SizedBox(height: S.x3),
              _NextLine(d, next, l),
            ],
          ],
        ),
      ),
    );
  }
}

/// The number and its unit: "12 day streak". Side by side on a baseline, or
/// stacked once the text is large enough that they no longer fit one line.
/// [center] is for the streak screen, where they stand under the award.
Widget streakCount(
  BuildContext c,
  int days,
  TextStyle numStyle, {
  double gap = S.x2,
  bool center = false,
}) {
  final p = P.of(c);
  final number = FittedBox(
    fit: BoxFit.scaleDown,
    alignment: center ? Alignment.center : AlignmentDirectional.centerStart,
    child: Text(
      '$days',
      style: streakNumStyle(numStyle).copyWith(color: p.ink),
      maxLines: 1,
    ),
  );
  final unit = Text(
    AppLocalizations.of(c)?.streakUnit(days) ?? 'day streak',
    style: F.head.copyWith(color: p.ink),
    textAlign: center ? TextAlign.center : null,
    maxLines: 2,
    overflow: TextOverflow.ellipsis,
  );
  if (bigText(c)) {
    return Column(
      crossAxisAlignment:
          center ? CrossAxisAlignment.center : CrossAxisAlignment.start,
      children: [number, unit],
    );
  }
  return Row(
    mainAxisAlignment:
        center ? MainAxisAlignment.center : MainAxisAlignment.start,
    crossAxisAlignment: CrossAxisAlignment.baseline,
    textBaseline: TextBaseline.alphabetic,
    children: [
      Flexible(child: number),
      SizedBox(width: gap),
      Flexible(child: unit),
    ],
  );
}

class _NextLine extends StatelessWidget {
  final StreakData data;
  final NextTier next;
  final AppLocalizations? l;
  const _NextLine(this.data, this.next, this.l);

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final tier = AwardTier.values[next.tier];
    final style = F.cap.copyWith(color: p.ink3);
    return Row(
      children: [
        AwardHero(
          tier: tier,
          size: 32,
          mode: AwardMode.locked,
          next: true,
          warmth: lockWarmth(data.days, next.need),
        ),
        const SizedBox(width: S.x3),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              streakBar(c, next.fraction, compact: true),
              const SizedBox(height: S.x2),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: S.x2,
                children: [
                  Text(streakNextInText(l, tier, next.left), style: style),
                  Text(streakNextOfText(l, data.days, next.need), style: style),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The shield alone, sized for [SignalCard.trailing] on Home. The lead builds
/// the card; this is only its trailing slot.
class StreakHomeBadge extends StatelessWidget {
  final StreakData data;
  const StreakHomeBadge(this.data, {super.key});

  @override
  Widget build(BuildContext c) => ExcludeSemantics(child: streakArt(data, 28));
}

/// The Today card. [Fast]: it is drawn from the workout list, which the load
/// model behind the other cards does not read.
class StreakHomeCard extends StatelessWidget {
  final StreakData data;
  final VoidCallback onTap;
  const StreakHomeCard(this.data, {super.key, required this.onTap});

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    return Fast(
      child: SignalCard(LucideIcons.award, C.orange, l?.streakTitle ?? 'Streak',
          '${data.days}',
          unit: l?.streakDaysUnit(data.days) ?? (data.days == 1 ? 'day' : 'days'),
          sub: data.days == 0
              ? (l?.streakHomeNoneSub ?? 'Record a workout (not private) to start one')
              : data.doneToday
                  ? (l?.streakDone ?? 'Done today')
                  : (l?.streakOpen ?? 'Today still open'),
          trailing: StreakHomeBadge(data),
          onTap: onTap),
    );
  }
}

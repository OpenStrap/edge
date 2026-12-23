// streak_sheet.dart: the streak detail screen.
//
// A pushed page in the app's detail frame (back bar with the title, share icon
// once a tier is held) that opens from the Activity tile or the Home card.
// Top to bottom: number and shield, next-tier bar, three rows (Best streak,
// Active days, Tiers earned), the 26-week heat map and the tier shelf. No
// cards inside it; rows and spacing do the structure. [StreakSheetBody] is the
// content; the name is from when this was a bottom sheet.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../data/local_repository.dart';
import '../../l10n/display_text.dart';
import '../../state/app_state.dart';
import '../grammar.dart';
import '../screens/metric_detail.dart' show detailScaffold;
import '../theme.dart';
import 'award_hero.dart';
import 'award_tier.dart';
import 'streak_card.dart';
import 'streak_heatmap.dart';
import 'streak_loader.dart';
import 'streak_logic.dart';
import 'streak_strings.dart';
import 'streak_tile.dart';

const bool _kShowHeatMap = false;

/// Opens the streak screen. Share goes straight to the system share sheet.
Future<void> openStreak(BuildContext c, StreakData data) =>
    Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => StreakScreen(data)));

/// The streak as a page: the app's detail frame around [StreakSheetBody]. It
/// opens on the snapshot it was given and re-reads when the app comes back to
/// the foreground, so a page left open overnight does not still say "Done
/// today" (nor share yesterday's numbers).
class StreakScreen extends StatefulWidget {
  final StreakData data;
  const StreakScreen(this.data, {super.key});

  @override
  State<StreakScreen> createState() => _StreakScreenState();
}

class _StreakScreenState extends State<StreakScreen> {
  late StreakData _data = widget.data;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onRestart: _refresh);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final LocalRepository? repo;
    try {
      repo = context.read<AppState>().repo;
    } catch (_) {
      return; // no app state above (a gallery or a test): keep the snapshot
    }
    final d = await loadStreak(repo);
    if (mounted && d != null) setState(() => _data = d);
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final data = _data;
    return detailScaffold(
      c,
      l?.streakTitle ?? 'Streak',
      [StreakSheetBody(data, header: false)],
      trailing: AwardTier.at(data.tier) == null
          ? null
          : _ShareButton((bc) => shareStreakCard(bc, data)),
    );
  }
}

/// The 44 pt share target.
class _ShareButton extends StatelessWidget {
  final void Function(BuildContext)? onShare;
  const _ShareButton(this.onShare);

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Builder(
      builder: (bc) => Pressable(
        onTap: onShare == null ? null : () => onShare!(bc),
        semanticLabel: l?.streakShareA11y ?? 'Share streak',
        child: SizedBox(
          width: S.tap,
          height: S.tap,
          child: Center(
            child: Icon(LucideIcons.share, size: 20, color: p.on(C.orange)),
          ),
        ),
      ),
    );
  }
}

class StreakSheetBody extends StatelessWidget {
  final StreakData data;

  /// Called with the share button's own context (so the iPad popover points at
  /// it). Null hides nothing; the button shows whenever a tier is held.
  final void Function(BuildContext)? onShare;

  /// The title row with the share icon. Off on the screen, whose back bar
  /// carries both.
  final bool header;

  const StreakSheetBody(this.data, {super.key, this.onShare, this.header = true});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final d = data;
    final next = d.next;
    final tier = AwardTier.at(d.tier);
    final unitDays = l == null ? 'days' : localizedText(l, 'days');
    final status = d.doneToday
        ? (l?.streakDone ?? 'Done today')
        : (l?.streakOpen ?? 'Today still open');
    final sec = F.head.copyWith(color: p.ink);
    final cap = F.cap.copyWith(color: p.ink3);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (header)
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: S.tap),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l?.streakTitle ?? 'Streak',
                    style: sec,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (tier != null)
                  // flush with the content edge: the 44 pt target hangs 12 pt
                  // into the padding, the icon stays on the edge
                  Transform.translate(
                    offset: Offset(
                      Directionality.of(c) == TextDirection.rtl ? -S.x3 : S.x3,
                      0,
                    ),
                    child: _ShareButton(onShare),
                  ),
              ],
            ),
          ),
        // number and shield
        Padding(
          padding: const EdgeInsets.only(top: S.x1, bottom: S.x4),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    streakCount(c, d.days, F.n48),
                    const SizedBox(height: S.x2),
                    _Status(d.doneToday, status),
                  ],
                ),
              ),
              const SizedBox(width: S.x3),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Semantics(
                    image: true,
                    label: tier == null
                        ? streakLockedA11y(
                            l,
                            AwardTier.spark,
                            d.days,
                            next: true,
                          )
                        : streakTierA11y(l, tier, d.days),
                    child: ExcludeSemantics(child: streakArt(d, 88)),
                  ),
                  if (tier != null) ...[
                    const SizedBox(height: S.x1),
                    ExcludeSemantics(
                      child: Text(
                        awardTierName(l, tier),
                        style: F.body.copyWith(
                          color: p.ink,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
        // next tier
        if (next != null) ...[
          streakBar(c, next.fraction),
          Padding(
            padding: const EdgeInsets.only(top: S.x2, bottom: S.x1),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: S.x2,
              children: [
                Text(
                  streakNextInText(l, AwardTier.values[next.tier], next.left),
                  style: cap,
                ),
                Text(streakNextOfText(l, d.days, next.need), style: cap),
              ],
            ),
          ),
        ],
        // rows
        const SizedBox(height: S.x3),
        _Row(l?.streakBest ?? 'Best streak',
            l?.streakDaysCount(d.best) ?? '${d.best} $unitDays'),
        _Row(
          l?.streakActive ?? 'Active days, last 26 weeks',
          l?.monthGridCoverage(d.activeDays, d.windowDays) ??
              '${d.activeDays} of ${d.windowDays} days',
        ),
        _Row(
          l?.streakTiersEarned ?? 'Tiers earned',
          l?.streakTiersOf(d.bestTier + 1, kStreakTierDays.length) ??
              '${d.bestTier + 1} of ${kStreakTierDays.length}',
        ),
        // The 26-week heat map is off for now (the owner is undecided on it,
        // 2026-12-23). Flip _kShowHeatMap to bring it back; the widget, its
        // strings and its tests stay.
        if (_kShowHeatMap) ...[
        Padding(
          padding: const EdgeInsets.only(top: S.x5, bottom: S.x2),
          child: Text(l?.streakHeat ?? 'Last 26 weeks', style: sec),
        ),
        StreakHeatMap(d),
        Padding(
          padding: const EdgeInsets.only(top: S.x3),
          child: Text(
            l?.streakHeatNote ??
                'Stronger orange means more workout minutes. An outlined day was '
                    'missed but did not break the current streak; one a week '
                    'is kept.',
            style: cap,
          ),
        ),
        ],
        // tiers shelf
        Padding(
          padding: const EdgeInsets.only(top: S.x5, bottom: S.x2),
          child: Text(l?.streakTiers ?? 'Tiers', style: sec),
        ),
        _Shelf(d),
      ],
    );
  }
}

/// "Done today" with a check, or "Today still open".
class _Status extends StatelessWidget {
  final bool done;
  final String text;
  const _Status(this.done, this.text);

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (done) ...[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(LucideIcons.check, size: 14, color: p.on(C.orange)),
          ),
          const SizedBox(width: S.x1),
        ],
        Flexible(
          child: Text(
            text,
            style: F.cap.copyWith(color: p.ink2),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

/// A label with its value, ruled off above. The value takes what it needs up
/// to 55 % of the row, so a short value leaves the label its line and a long
/// one (large text) wraps instead of pushing the label to a sliver.
class _Row extends StatelessWidget {
  final String label, value;
  const _Row(this.label, this.value);

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: p.line)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x3),
        child: LayoutBuilder(
          builder: (c, box) => Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Expanded(
                child: Text(label, style: F.body.copyWith(color: p.ink2)),
              ),
              const SizedBox(width: S.x3),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: box.maxWidth * .55),
                child: Text(
                  value,
                  style: streakNumStyle(F.n17).copyWith(color: p.ink),
                  textAlign: TextAlign.end,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// All five tiers: earned ones lit, the next one a warm teaser with its
/// countdown, the rest cold with the days they need.
class _Shelf extends StatelessWidget {
  final StreakData d;
  const _Shelf(this.d);

  @override
  Widget build(BuildContext c) {
    final earned = d.bestTier + 1;
    // Three across, two once the text is large enough that a tier name and its
    // caption no longer fit a third of the sheet.
    final cols = bigText(c) ? 2 : 3;
    return LayoutBuilder(
      builder: (c, box) {
        final w = box.maxWidth / cols;
        return Wrap(
          runSpacing: S.x4,
          children: [
            for (final t in AwardTier.values)
              SizedBox(
                width: w,
                child: _ShelfCell(
                  t,
                  d,
                  earned: t.index < earned,
                  next: t.index == earned,
                ),
              ),
          ],
        );
      },
    );
  }
}

class _ShelfCell extends StatelessWidget {
  final AwardTier tier;
  final StreakData d;
  final bool earned, next;
  const _ShelfCell(
    this.tier,
    this.d, {
    required this.earned,
    required this.next,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final name = awardTierName(l, tier);
    final caption = earned
        ? null
        : next
        ? streakNextInText(l, tier, tier.days - d.days)
        : streakLockedDaysText(l, tier.days);
    final label = earned
        ? streakTierA11y(l, tier, tier.days)
        : streakLockedA11y(l, tier, d.days, next: next);
    return Semantics(
      image: true,
      label: label,
      child: ExcludeSemantics(
        child: Column(
          children: [
            AwardHero(
              tier: tier,
              size: 48,
              mode: earned ? AwardMode.idle : AwardMode.locked,
              next: next,
              warmth: next ? lockWarmth(d.days, tier.days) : 0,
            ),
            const SizedBox(height: S.x1),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                name,
                style: F.cap.copyWith(
                  color: earned
                      ? p.ink
                      : next
                      ? p.ink2
                      : p.ink3,
                  fontWeight: FontWeight.w600,
                ),
                maxLines: 1,
              ),
            ),
            if (caption != null)
              Text(
                caption,
                style: F.over.copyWith(
                  color: next ? p.ink2 : p.ink3,
                  fontWeight: FontWeight.w400,
                  letterSpacing: 0,
                ),
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
          ],
        ),
      ),
    );
  }
}

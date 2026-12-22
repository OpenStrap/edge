// streak_card.dart: the Instagram Story share card for the activity streak.
//
// Same construction as activity/poster.dart: authored 300 pt wide (kPosterW),
// ratio 16/9 (PosterFormat.story), text scaler off, every string in a
// FittedBox, dark whatever the app theme. Two differences from PosterCard:
// it is exported at pixelRatio 3.6 (3 gives 900 x 1600, 3.6 gives the 1080 x
// 1920 Stories want), and it has square corners and no shadow, because a
// rounded card with a shadow exports with transparent corners.
//
// Safe zones (Meta's Stories guidance, see the spec): 250 px top, 340 px
// bottom and 64 px at the sides of the 1080 x 1920 canvas stay empty. Every
// string and the heat map sit inside the rectangle that is left.
//
// Privacy: no heart rate, location, body metric, name, account id. The card
// shows which days the user trained, and exists only once they tap Share.

import 'dart:typed_data' show ByteData;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:share_plus/share_plus.dart';

import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart';
import '../../l10n/presentation_text.dart';
import '../activity/poster.dart' show PosterFormat, kPosterW;
import '../activity/share.dart' show shareOrigin;
import '../theme.dart';
import 'award_hero.dart';
import 'award_tier.dart';
import 'streak_heatmap.dart';
import 'streak_logic.dart';
import 'streak_strings.dart';

/// 300 pt x 3.6 = 1080 px: the factor that maps the authored card onto the
/// Story canvas (1080 x 1920).
const kStreakCardRatio = 3.6;

// The safe zones in pt, on the grid: each is at or above Meta's minimum
// (250 / 340 / 64 px), which is 69.4 / 94.4 / 17.8 pt.
const _topPt = S.x16 + S.x2; // 72 pt = 259 px
const _bottomPt = S.x16 + S.x8; // 96 pt = 346 px
const _sidePt = S.x5; // 20 pt = 72 px

class StreakCard extends StatelessWidget {
  final StreakData data;
  const StreakCard(this.data, {super.key});

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final tier = AwardTier.at(data.tier) ?? AwardTier.spark;
    final (from, to) = streakHeatSpan(data);
    final days = l == null ? 'days' : localizedText(l, 'days');
    return MediaQuery(
      data: MediaQuery.of(c).copyWith(textScaler: TextScaler.noScaling),
      child: Container(
        width: kPosterW,
        height: PosterFormat.story.height,
        color: C.n900,
        padding: const EdgeInsets.fromLTRB(_sidePt, _topPt, _sidePt, _bottomPt),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Hero(tier: tier, days: data.days, l: l),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          (l?.streakHeat ?? 'Last $kStreakWeeks weeks')
                              .toUpperCase(),
                          style: _over(C.orange).copyWith(letterSpacing: 1.1),
                          maxLines: 1,
                        ),
                      ),
                    ),
                    const SizedBox(width: S.x2),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          streakDateRange(c, from, to),
                          style: _over(_white(.72)).copyWith(
                            fontWeight: FontWeight.w400,
                            letterSpacing: 0,
                          ),
                          maxLines: 1,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: S.x2),
                StreakHeatMap(data, width: kHeatCardW, card: true),
              ],
            ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  flex: 4,
                  child: _Stat(
                    (l?.streakCardActive ?? 'Active days').toUpperCase(),
                    '${data.activeDays}',
                    consistencyOf(l, data.windowDays, 'days'),
                  ),
                ),
                const SizedBox(width: S.x3),
                Expanded(
                  flex: 3,
                  child: _Stat(
                    (l?.streakBest ?? 'Best streak').toUpperCase(),
                    '${data.best}',
                    days,
                  ),
                ),
                const SizedBox(width: S.x3),
                Expanded(
                  flex: 3,
                  child: _Stat(
                    (l?.streakCardWorkouts ?? 'Workouts').toUpperCase(),
                    '${data.workouts}',
                    '',
                  ),
                ),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'OpenStrap',
                  style: _over(
                    _white(.72),
                  ).copyWith(fontWeight: FontWeight.w700, letterSpacing: 0),
                ),
                Text(
                  'openstrap.org',
                  style: _over(
                    _white(.72),
                  ).copyWith(fontWeight: FontWeight.w400, letterSpacing: 0),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Color _white(double a) => C.white.withValues(alpha: a);
TextStyle _over(Color c) => F.over.copyWith(color: c);

/// Award frame at the left, tier name, number and unit at the right.
class _Hero extends StatelessWidget {
  final AwardTier tier;
  final int days;
  final AppLocalizations? l;
  const _Hero({required this.tier, required this.days, required this.l});

  @override
  Widget build(BuildContext c) {
    return SizedBox(
      height: 108,
      child: Row(
        children: [
          AwardHero(
            tier: tier,
            size: 71,
            mode: AwardMode.frozen,
            forceDark: true,
          ),
          const SizedBox(width: S.x4),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  height: 20,
                  width: double.infinity,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      awardTierName(l, tier).toUpperCase(),
                      style: F.n17.copyWith(color: C.orange, letterSpacing: .6),
                      maxLines: 1,
                    ),
                  ),
                ),
                SizedBox(
                  height: 64,
                  width: double.infinity,
                  child: FittedBox(
                    fit: BoxFit.contain,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '$days',
                      style: streakNumStyle(F.n48).copyWith(color: C.white),
                      maxLines: 1,
                    ),
                  ),
                ),
                SizedBox(
                  width: double.infinity,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      l?.streakUnit ?? 'day streak',
                      style: F.cap.copyWith(color: _white(.7)),
                      maxLines: 1,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// One stat: a two-line label in a 32 pt box, then the value with its unit.
/// The label shrinks to 80 % before it ellipsises; the value never truncates.
class _Stat extends StatelessWidget {
  final String label, value, unit;
  const _Stat(this.label, this.value, this.unit);

  @override
  Widget build(BuildContext c) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: 32,
          width: double.infinity,
          child: _FitLabel(label, _over(C.orange).copyWith(letterSpacing: 1.1)),
        ),
        const SizedBox(height: S.x1),
        SizedBox(
          width: double.infinity,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  value,
                  style: streakNumStyle(F.n24).copyWith(color: C.white),
                ),
                if (unit.isNotEmpty) ...[
                  const SizedBox(width: S.x1),
                  Text(unit, style: F.cap.copyWith(color: _white(.6))),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Two lines at most. When the longest word is wider than the box the label
/// scales down to 80 % first, so a long German word is not cut in the middle.
class _FitLabel extends StatelessWidget {
  final String text;
  final TextStyle style;
  const _FitLabel(this.text, this.style);

  @override
  Widget build(BuildContext c) {
    return LayoutBuilder(
      builder: (c, box) {
        var widest = 0.0;
        for (final word in text.split(' ')) {
          final tp = TextPainter(
            text: TextSpan(text: word, style: style),
            textDirection: Directionality.of(c),
            maxLines: 1,
          )..layout();
          if (tp.width > widest) widest = tp.width;
          tp.dispose();
        }
        final k = widest <= box.maxWidth || widest == 0
            ? 1.0
            : (box.maxWidth / widest).clamp(.8, 1.0);
        return Text(
          text,
          style: style,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textScaler: TextScaler.linear(k),
        );
      },
    );
  }
}

/// The off-screen overlay the card is drawn in for capture.
///
/// The overlay has no Material above it, and a Text without one is drawn with
/// the framework's yellow double underline, which the capture would keep. So
/// the card brings its own (transparent) Material.
OverlayEntry streakCardOverlayEntry(GlobalKey key, StreakData data) =>
    OverlayEntry(
      builder: (_) => Positioned(
        left: -10000,
        top: 0,
        child: RepaintBoundary(
          key: key,
          child: Material(
            type: MaterialType.transparency,
            child: StreakCard(data),
          ),
        ),
      ),
    );

/// The streak card straight to the system share sheet, modelled on
/// [shareCardDirect]: drawn once in the overlay, off screen, read back as a
/// 1080 x 1920 PNG, then removed. No preview step; the card has no options.
Future<void> shareStreakCard(BuildContext c, StreakData data) async {
  // A tier is held before there is anything worth sharing.
  if (data.tier < 0) return;
  // Everything the context is needed for is read before the first await.
  final origin = shareOrigin(c);
  final messenger = ScaffoldMessenger.of(c);
  final failed =
      AppLocalizations.of(c)?.activityShareOpenFailed ??
      'Could not open the share sheet.';
  final name = 'openstrap-streak-${data.days}.png';
  final key = GlobalKey();
  final entry = streakCardOverlayEntry(key, data);
  Overlay.of(c).insert(entry);
  try {
    final ByteData? png;
    try {
      await WidgetsBinding.instance.endOfFrame;
      final boundary =
          key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) return;
      final image = await boundary.toImage(pixelRatio: kStreakCardRatio);
      png = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
    } finally {
      entry.remove();
    }
    if (png == null) return;
    await Share.shareXFiles([
      XFile.fromData(
        png.buffer.asUint8List(),
        mimeType: 'image/png',
        name: name,
      ),
    ], sharePositionOrigin: origin);
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(failed)));
    debugPrint('streak share failed: $e');
  }
}

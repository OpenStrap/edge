// streak_card.dart: the Instagram Story share card for the activity streak.
//
// Same construction as activity/poster.dart: authored 300 pt wide (kPosterW),
// ratio 16/9 (PosterFormat.story), text scaler off, every string in a
// FittedBox, dark whatever the app theme. Two differences from PosterCard:
// it is exported at pixelRatio 3.6 (3 gives 900 x 1600, 3.6 gives the 1080 x
// 1920 Stories want), and it has square corners and no shadow, because a
// rounded card with a shadow exports with transparent corners.
//
// Look: a frosted-glass panel over a blurred motion backdrop, the streak first
// (shield, tier, number), then the next tier, then three stats.
//
// Safe zones (Meta's Stories guidance, see the spec): 250 px top, 340 px
// bottom and 64 px at the sides of the 1080 x 1920 canvas stay empty. The
// panel is exactly the rectangle that is left (72 / 259 / 346 px).
//
// Privacy: no heart rate, location, body metric, name, account id. Private
// workouts are not in the numbers. It exists only once they tap Share.

import 'dart:math' as math;
import 'dart:typed_data' show ByteData;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:share_plus/share_plus.dart';

import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart';
import '../activity/poster.dart' show PosterFormat, kPosterW;
import '../activity/share.dart' show shareOrigin;
import '../theme.dart';
import 'award_hero.dart';
import 'award_tier.dart';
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
    return MediaQuery(
      data: MediaQuery.of(c).copyWith(textScaler: TextScaler.noScaling),
      child: SizedBox(
        width: kPosterW,
        height: PosterFormat.story.height,
        child: ColoredBox(
          color: C.n900,
          child: Stack(
            fit: StackFit.expand,
            children: [
              _Backdrop(tier),
              // A light scrim top and bottom, where the Story chrome sits.
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      C.n900.withValues(alpha: .28),
                      C.n900.withValues(alpha: 0),
                      C.n900.withValues(alpha: 0),
                      C.n900.withValues(alpha: .34),
                    ],
                    stops: const [0, .3, .7, 1],
                  ),
                ),
              ),
              Positioned(
                left: _sidePt,
                right: _sidePt,
                top: _topPt,
                bottom: _bottomPt,
                child: _Panel(data: data, tier: tier, l: l),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Color _white(double a) => C.white.withValues(alpha: a);

// The Story card is authored at 1080 px; every size below is its px / 3.6.
const double _px = 1 / kStreakCardRatio;

/// A line of text at [px] on the 1080 px canvas. The type comes from the F
/// tokens (a caption or a number step) and is scaled to size, because the card
/// is a poster with its own proportions and F has no step this large.
Widget _txt(
  String text,
  double px,
  FontWeight weight, {
  Color? color,
  double? height,
  bool number = false,
}) {
  final base = number ? F.n48 : F.cap;
  final pt = px * _px;
  return Text(
    text,
    maxLines: 1,
    textScaler: TextScaler.linear(pt / base.fontSize!),
    style: base.copyWith(
      fontWeight: weight,
      color: color ?? C.white,
      height: height ?? (number ? 1 : null),
      letterSpacing: number ? -0.02 * pt : 0,
    ),
  );
}

Widget _num(String text, double px) =>
    _txt(text, px, FontWeight.w800, number: true);

Widget _sub(String text, double px, {double? height}) =>
    _txt(text, px, FontWeight.w500, color: _white(.78), height: height);

/// The backdrop is one blurred motion texture (orange and violet), turned to
/// each tier's colour. [AwardTier] picks the hue turn and how much colour stays.
class _Backdrop extends StatelessWidget {
  final AwardTier tier;
  const _Backdrop(this.tier);

  static const asset = 'assets/streak/streak_backdrop.jpg';

  (double, double) get _turn => switch (tier) {
    AwardTier.spark => (20, 1),
    AwardTier.fire => (0, 1),
    AwardTier.thunder => (190, 1),
    AwardTier.comet => (165, .6),
    AwardTier.phoenix => (295, 1),
  };

  @override
  Widget build(BuildContext c) {
    final (deg, sat) = _turn;
    return ColorFiltered(
      colorFilter: ColorFilter.matrix(_hueRotate(deg)),
      child: ColorFiltered(
        colorFilter: ColorFilter.matrix(_saturate(sat)),
        child: Image.asset(
          asset,
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          gaplessPlayback: true,
        ),
      ),
    );
  }
}

List<double> _hueRotate(double deg) {
  final a = deg * math.pi / 180, cs = math.cos(a), sn = math.sin(a);
  return [
    .213 + cs * .787 - sn * .213, .715 - cs * .715 - sn * .715, .072 - cs * .072 + sn * .928, 0, 0,
    .213 - cs * .213 + sn * .143, .715 + cs * .285 + sn * .140, .072 - cs * .072 - sn * .283, 0, 0,
    .213 - cs * .213 - sn * .787, .715 - cs * .715 + sn * .715, .072 + cs * .928 + sn * .072, 0, 0,
    0, 0, 0, 1, 0,
  ];
}

List<double> _saturate(double s) => [
  .213 + .787 * s, .715 - .715 * s, .072 - .072 * s, 0, 0,
  .213 - .213 * s, .715 + .285 * s, .072 - .072 * s, 0, 0,
  .213 - .213 * s, .715 - .715 * s, .072 + .928 * s, 0, 0,
  0, 0, 0, 1, 0,
];

/// Glass: the backdrop again, blurred, inside the panel, under a dark tint and
/// a hairline. Drawn as a blurred copy of the image, not a BackdropFilter, so
/// the off-screen capture does not depend on how the platform composites one.
class _Panel extends StatelessWidget {
  final StreakData data;
  final AwardTier tier;
  final AppLocalizations? l;
  const _Panel({required this.data, required this.tier, required this.l});

  @override
  Widget build(BuildContext c) {
    const radius = R.rLg;
    return Stack(
      fit: StackFit.expand,
      children: [
        ClipRRect(
          borderRadius: radius,
          child: ImageFiltered(
            imageFilter: ui.ImageFilter.blur(
              sigmaX: 48 * _px,
              sigmaY: 48 * _px,
              tileMode: TileMode.clamp,
            ),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: -_sidePt,
                  top: -_topPt,
                  width: kPosterW,
                  height: PosterFormat.story.height,
                  child: _Backdrop(tier),
                ),
              ],
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: C.n900.withValues(alpha: .42),
            borderRadius: radius,
            border: Border.all(color: _white(.24), width: 1.5 * _px),
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(64 * _px, 56 * _px, 64 * _px, 52 * _px),
          child: _Content(data: data, tier: tier, l: l),
        ),
      ],
    );
  }
}

class _Content extends StatelessWidget {
  final StreakData data;
  final AwardTier tier;
  final AppLocalizations? l;
  const _Content({required this.data, required this.tier, required this.l});

  @override
  Widget build(BuildContext c) {
    final next = data.next;
    final big = '${data.days}'.length > 2;
    final days = l == null ? 'days' : localizedText(l!, 'days');
    final left = next == null
        ? (l?.streakTopTier ?? 'Top tier')
        : streakNextInText(l, AwardTier.values[next.tier], next.left);
    final right = next == null
        ? (l?.streakTiersOf(data.bestTier + 1, kStreakTierDays.length) ??
            '${data.bestTier + 1} of ${kStreakTierDays.length}')
        : streakNextOfText(l, data.days, next.need);
    final rule = ColoredBox(
      color: _white(.18),
      child: SizedBox(height: 1.5 * _px, width: double.infinity),
    );
    Widget col(String label, String value, String unit, {bool first = false}) =>
        Expanded(
          child: Container(
            padding: EdgeInsetsDirectional.only(start: first ? 0 : 28 * _px),
            decoration: BoxDecoration(
              border: first
                  ? null
                  : BorderDirectional(
                      start: BorderSide(color: _white(.18), width: 1.5 * _px),
                    ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _fit(_sub(label, 32, height: 40 / 32)),
                SizedBox(height: 10 * _px),
                _fit(_num(value, 88)),
                SizedBox(height: 8 * _px),
                SizedBox(
                  height: 40 * _px,
                  child: unit.isEmpty ? null : _fit(_sub(unit, 30)),
                ),
              ],
            ),
          ),
        );
    return Column(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The hero takes what the rest leaves and shrinks to fit before it
        // could overflow.
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AwardHero(
                  tier: tier,
                  size: 300 * _px,
                  mode: AwardMode.frozen,
                  forceDark: true,
                ),
                SizedBox(height: 22 * _px),
                _txt(awardTierName(l, tier), 46, FontWeight.w700,
                    height: 56 / 46),
                SizedBox(height: 8 * _px),
                _num('${data.days}', big ? 250 : 290),
                SizedBox(height: 6 * _px),
                _sub(l?.streakUnit ?? 'day streak', 46, height: 56 / 46),
              ],
            ),
          ),
        ),
        SizedBox(height: 16 * _px),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Expanded(
                  child: _fit(_txt(left, 38, FontWeight.w600),
                      align: Alignment.centerLeft),
                ),
                SizedBox(width: 12 * _px),
                _fit(_sub(right, 34), align: Alignment.centerRight),
              ],
            ),
            SizedBox(height: 16 * _px),
            _Bar(next?.fraction ?? 1),
          ],
        ),
        SizedBox(height: 16 * _px),
        rule,
        SizedBox(height: 16 * _px),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            col(l?.streakBest ?? 'Best streak', '${data.best}', days,
                first: true),
            col(l?.streakCardWorkouts ?? 'Workouts', '${data.streakWorkouts}',
                ''),
          ],
        ),
        SizedBox(height: 16 * _px),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            _txt('OpenStrap', 34, FontWeight.w700),
            _sub('openstrap.org', 32),
          ],
        ),
      ],
    );
  }
}

/// One line that scales down rather than wrap or cut.
Widget _fit(Widget text, {Alignment align = Alignment.centerLeft}) =>
    FittedBox(fit: BoxFit.scaleDown, alignment: align, child: text);

/// The next-tier bar: an orange fill on a pale track, drawn here because the
/// card is dark whatever the app theme and the app's bar follows the theme.
class _Bar extends StatelessWidget {
  final double fraction;
  const _Bar(this.fraction);

  @override
  Widget build(BuildContext c) {
    final h = 16 * _px;
    return ClipRRect(
      borderRadius: R.rPill,
      child: SizedBox(
        height: h,
        child: Stack(
          children: [
            Positioned.fill(child: ColoredBox(color: _white(.16))),
            FractionallySizedBox(
              widthFactor: fraction.clamp(0.0, 1.0),
              child: const ColoredBox(color: C.orange, child: SizedBox.expand()),
            ),
          ],
        ),
      ),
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
  final overlay = Overlay.of(c);
  final failed =
      AppLocalizations.of(c)?.activityShareOpenFailed ??
      'Could not open the share sheet.';
  final name = 'openstrap-streak-${data.days}.png';
  // The backdrop image must be decoded before the capture, or the card is
  // exported with a flat background.
  try {
    await precacheImage(const AssetImage(_Backdrop.asset), c);
  } catch (_) {/* a missing image draws the flat dark card */}
  final key = GlobalKey();
  final entry = streakCardOverlayEntry(key, data);
  overlay.insert(entry);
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

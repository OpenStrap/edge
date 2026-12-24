// The athlete type share card, and the screen that sends it. Built from the
// design hand-off's spec: authored 300 pt wide like the workout and streak
// cards, dark whatever the app theme, square corners in the exported image.
//
// Privacy: no heart rate, VO2max, age, name or date on the card. The type and
// its three sides are all it says.
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../compute/athlete_type.dart';
import '../../l10n/app_localizations.dart';
import '../activity/poster.dart';
import '../activity/share.dart' show shareBoundary, shareOrigin;
import '../grammar.dart';
import '../streak/streak_card.dart' show kStreakCardRatio;
import '../theme.dart';
import 'athlete_emblem.dart';
import 'emblem_painter.dart';

const _side = S.x5; // 20 pt, the story safe zone at the sides
const _textWidth = kPosterW - 2 * _side;

/// Where the emblem's window, the halo and the large faint figure sit, in
/// points on the card.
({Rect emblem, Offset halo, double haloRadius, Rect ghost}) _layout(
    PosterFormat f) {
  Rect window(double x, double y, double w) => Rect.fromLTWH(
      x, y, w, w * emblemWindow.height / emblemWindow.width);
  return switch (f) {
    PosterFormat.post => (
        emblem: window(94, -4, 206),
        halo: const Offset(197, 101),
        haloRadius: 160,
        ghost: window(-60, -120, 560),
      ),
    PosterFormat.story => (
        emblem: window(24, 36, 252),
        halo: const Offset(150, 180),
        haloRadius: 210,
        ghost: window(-190, -40, 620),
      ),
  };
}

/// The finished emblem for each format, at export resolution.
Future<Map<PosterFormat, EmblemArt>> loadAthleteCardArt(AthleteType t) async {
  final out = <PosterFormat, EmblemArt>{};
  try {
    for (final f in PosterFormat.values) {
      out[f] = await AthleteEmblems.art(t, (sp) => sp.large,
          width: _layout(f).emblem.width * kStreakCardRatio,
          light: false,
          turns: false);
    }
    return out;
  } catch (_) {
    for (final a in out.values) {
      a.dispose();
    }
    rethrow;
  }
}

String _axis(AppLocalizations? l, AthleteAxis a) => switch (a) {
      AthleteAxis.engine => l?.atypeEngine ?? 'Engine',
      AthleteAxis.rebound => l?.atypeRebound ?? 'Rebound',
      AthleteAxis.durability => l?.atypeDurability ?? 'Durability',
    };

/// One line that shrinks rather than wraps or is cut. [base] is an F token
/// scaled to [size]: the card is a poster with its own proportions.
Widget _line(
  String text,
  TextStyle base, {
  required double size,
  required double height,
  required FontWeight weight,
  double alpha = 1,
  double spacing = 0,
  Alignment align = Alignment.centerLeft,
}) =>
    SizedBox(
      height: height,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: align,
        child: Text(
          text,
          maxLines: 1,
          textScaler: TextScaler.linear(size / base.fontSize!),
          style: base.copyWith(
            fontWeight: weight,
            height: height / size,
            letterSpacing: spacing,
            color: C.white.withValues(alpha: alpha),
          ),
        ),
      ),
    );

/// The card itself, at its authored size. Without [art] it is the same card
/// with no emblem on it.
class AthleteCard extends StatelessWidget {
  final AthleteType type;
  final PosterFormat format;
  final Color core;
  final EmblemArt? art;
  const AthleteCard(this.type,
      {super.key, required this.format, required this.core, this.art});

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final story = format == PosterFormat.story;
    final align = story ? Alignment.center : Alignment.centerLeft;
    final high = l?.atypeHigh ?? 'High', low = l?.atypeLow ?? 'Low';
    final sides = {
      AthleteAxis.engine: type.engine,
      AthleteAxis.rebound: type.rebound,
      AthleteAxis.durability: type.durability,
    };
    Widget reading(AthleteAxis a) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment:
              story ? CrossAxisAlignment.center : CrossAxisAlignment.start,
          children: [
            _line(_axis(l, a), F.cap,
                size: 10,
                height: 13,
                weight: FontWeight.w500,
                alpha: .66,
                align: align),
            _line(sides[a]! ? high : low, F.n17,
                size: story ? 17 : 20,
                height: story ? 20 : 24,
                weight: FontWeight.w700,
                alpha: sides[a]! ? 1 : .56,
                align: align),
          ],
        );
    final said = [
      for (final e in sides.entries)
        '${_axis(l, e.key)} ${e.value ? high : low}',
    ].join(', ');
    return Semantics(
      image: true,
      label: '${type.label}. $said.',
      excludeSemantics: true,
      child: MediaQuery(
        data: MediaQuery.of(c).copyWith(textScaler: TextScaler.noScaling),
        child: SizedBox(
          width: kPosterW,
          height: format.height,
          child: CustomPaint(
            painter: _CardPainter(format, core, art),
            child: Stack(
              children: [
                Positioned(
                  left: _side,
                  width: _textWidth,
                  top: story ? 295 : 206,
                  child: _line(type.label, F.n48,
                      size: story ? 46 : 42,
                      height: story ? 46 : 42,
                      weight: FontWeight.w800,
                      spacing: -.02 * (story ? 46 : 42),
                      align: align),
                ),
                Positioned(
                  left: _side,
                  width: _textWidth,
                  top: story ? 348 : 255,
                  child: _line(
                      l?.atypeShareSub ?? 'Athlete type, from 90 days of data',
                      F.cap,
                      size: story ? 12 : 10.5,
                      height: story ? 16 : 14,
                      weight: FontWeight.w500,
                      alpha: .74,
                      align: align),
                ),
                if (story)
                  Positioned(
                    left: _side,
                    right: _side,
                    top: 376,
                    child: Row(
                      children: [
                        for (final a in AthleteAxis.values)
                          Expanded(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                border: a == AthleteAxis.engine
                                    ? null
                                    : Border(
                                        left: BorderSide(
                                            width: .5,
                                            color: C.white
                                                .withValues(alpha: .20))),
                              ),
                              child: reading(a),
                            ),
                          ),
                      ],
                    ),
                  )
                else
                  Positioned(
                    left: _side,
                    top: 28,
                    // Up to the plate's left edge.
                    width: 86,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final a in AthleteAxis.values) ...[
                          if (a != AthleteAxis.engine)
                            const SizedBox(height: 14),
                          reading(a),
                        ],
                      ],
                    ),
                  ),
                Positioned(
                  left: _side,
                  right: _side,
                  bottom: story ? 97 : 11,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      _line('OpenStrap', F.cap,
                          size: 10, height: 14, weight: FontWeight.w700),
                      _line('openstrap.org', F.cap,
                          size: 9,
                          height: 14,
                          weight: FontWeight.w500,
                          alpha: .74),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Ground, light, the faint large figure and the emblem.
class _CardPainter extends CustomPainter {
  final PosterFormat format;
  final Color core;
  final EmblemArt? art;
  const _CardPainter(this.format, this.core, this.art);

  @override
  void paint(Canvas canvas, Size size) {
    final all = Offset.zero & size;
    final at = _layout(format);
    canvas.save();
    canvas.clipRect(all);
    void fill(Gradient g, Rect r) =>
        canvas.drawRect(r, Paint()..shader = g.createShader(r));
    fill(
        LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            emblemColor('#15101d'),
            emblemColor('#0c0911'),
            emblemColor('#0c0911'),
          ],
          stops: const [0, .62, 1],
        ),
        all);
    fill(
        LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            core.withValues(alpha: 0),
            core.withValues(alpha: .13),
            core.withValues(alpha: .34),
          ],
          stops: const [.45, .82, 1],
        ),
        all);
    fill(
        RadialGradient(colors: [
          core.withValues(alpha: .24),
          core.withValues(alpha: 0),
        ]),
        Rect.fromCircle(center: at.halo, radius: at.haloRadius));
    if (art case final a?) {
      canvas.save();
      canvas.translate(at.ghost.left, at.ghost.top);
      canvas.scale(at.ghost.width / emblemWindow.width);
      canvas.translate(-emblemWindow.left, -emblemWindow.top);
      canvas.drawPath(a.restDots, Paint()..color = core.withValues(alpha: .09));
      canvas.restore();
      a.paint(canvas, at.emblem, 0, 0);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CardPainter old) =>
      old.format != format || old.core != core || !identical(old.art, art);
}

/// The share screen: the card, its two formats, one button. What is on screen
/// is what is sent, so the emblem does not turn here.
class AthleteShareScreen extends StatefulWidget {
  final AthleteType type;
  const AthleteShareScreen(this.type, {super.key});

  @override
  State<AthleteShareScreen> createState() => _AthleteShareScreenState();
}

class _AthleteShareScreenState extends State<AthleteShareScreen> {
  final _card = GlobalKey();
  PosterFormat _format = PosterFormat.post;
  Map<PosterFormat, EmblemArt> _art = const {};

  /// False until the emblem is ready to be captured, or is known not to come.
  bool _ready = false;
  bool _sharing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    var art = const <PosterFormat, EmblemArt>{};
    try {
      art = await loadAthleteCardArt(widget.type);
    } catch (e) {
      debugPrint('athlete card without an emblem: $e');
    }
    if (!mounted) {
      for (final a in art.values) {
        a.dispose();
      }
      return;
    }
    setState(() {
      _art = art;
      _ready = true;
    });
  }

  @override
  void dispose() {
    for (final a in _art.values) {
      a.dispose();
    }
    super.dispose();
  }

  Future<void> _share() async {
    if (_sharing) return;
    _sharing = true;
    // Both read the tree, so both are read before the first await.
    final origin = shareOrigin(context);
    final messenger = ScaffoldMessenger.of(context);
    final failed = AppLocalizations.of(context)?.activityShareOpenFailed ??
        'Could not open the share sheet.';
    try {
      await shareBoundary(_card,
          pixelRatio: kStreakCardRatio,
          name: 'openstrap-athlete-type-${widget.type.name}.png',
          origin: origin);
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(failed)));
      debugPrint('athlete share failed: $e');
    } finally {
      _sharing = false;
    }
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final hex = AthleteEmblems.specNow?.types[widget.type.name]?.color['core'];
    final core = hex == null ? C.orange : emblemColor(hex);
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: NavBar(l?.activityShareTitle ?? 'Share'),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x8),
                children: [
                  // scaleDown, so a narrow phone shrinks the card whole and
                  // the export stays the same. The rounded corners and shadow
                  // are outside the boundary: the image has square ones.
                  Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                            borderRadius: R.rXl, boxShadow: p.el(3)),
                        child: ClipRRect(
                          borderRadius: R.rXl,
                          child: RepaintBoundary(
                            key: _card,
                            child: Material(
                              type: MaterialType.transparency,
                              child: AthleteCard(widget.type,
                                  format: _format,
                                  core: core,
                                  art: _art[_format]),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: S.x6),
                  SubTabs(
                    [for (final f in PosterFormat.values) posterFormatLabel(c, f)],
                    PosterFormat.values.indexOf(_format),
                    (i) => setState(() => _format = PosterFormat.values[i]),
                    color: core,
                  ),
                  const SizedBox(height: S.x6),
                  BigButton(
                    l?.activityShareTitle ?? 'Share',
                    icon: LucideIcons.share2,
                    color: core,
                    onTap: _ready ? _share : null,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

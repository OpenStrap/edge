// year_story.dart: plays the year wrap. Tap to move on, tap the left side to go
// back, hold to stop. With reduced motion or a screen reader each card is shown
// settled and waits for the user.

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:share_plus/share_plus.dart';

import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../state/units_controller.dart';
import '../activity/share.dart' show shareOrigin;
import '../activity/summary.dart' show grouped;
import '../screens/home_screen.dart' show unitsOf;
import '../skeleton/guide_plot.dart' show GuidePlot;
import '../ui2.dart';
import 'year_cards.dart';
import 'year_data.dart';

const _opening = ['walk', 'swim', 'ride', 'play'];

/// The pictures and the glass. A picture that cannot be read is left null and
/// its card draws a flat ground.
class YearArt {
  final Map<String, ui.Image?> images;
  final ui.FragmentShader? glass;
  const YearArt([this.images = const {}, this.glass]);

  ui.Image? operator [](String name) => images[name];

  static Future<YearArt> load() async {
    Future<MapEntry<String, ui.Image?>> read(String name, int width) async {
      try {
        final data = await rootBundle.load('assets/yearwrap/$name.webp');
        final codec = await ui.instantiateImageCodec(data.buffer.asUint8List(),
            targetWidth: width);
        final image = (await codec.getNextFrame()).image;
        codec.dispose();
        return MapEntry(name, image);
      } catch (_) {
        return MapEntry(name, null);
      }
    }

    ui.FragmentShader? glass;
    try {
      glass = (await ui.FragmentProgram.fromAsset('shaders/ribbed_glass.frag'))
          .fragmentShader();
    } catch (_) {/* no glass */}
    return YearArt(
        Map.fromEntries(await Future.wait([
          // On screen for under half a second each, so smaller.
          for (final n in _opening) ...[
            read('open_$n', 720),
            read('open_${n}_cutout', 720),
          ],
          for (final n in ['steps', 'steel', 'sleep', 'final']) read(n, 1080),
        ])),
        glass);
  }

  void dispose() {
    for (final i in images.values) {
      i?.dispose();
    }
    glass?.dispose();
  }
}

String _day(String code, DateTime d) => localizedDate(d, code, pattern: 'MMMMd');

String _range(String code, YearWrap w) {
  String joined(DateTime d) => _day(code, d).replaceAll(' ', '\u00a0');
  return '${joined(w.first)} \u2013 ${joined(w.last)}';
}

YearFinal _final(YearWrap w, YearArt art, String code) => YearFinal(
    w, art['final'],
    label: _range(code, w),
    spoken: '${w.window.year}. ${_day(code, w.first)} \u2013 '
        '${_day(code, w.last)}');

/// The cards [w] has the figures for, in order.
List<YearCard> yearCardsOf(YearWrap w, YearArt art, AppLocalizations l,
    String code, UnitsController? units) {
  final opening = w.partial
      ? l.yearWrapFrom(_day(code, w.first))
      : w.daysToGo > 0
          ? l.yearWrapToGo(w.daysToGo)
          : l.yearWrapTitle('${w.window.year}');
  final cards = <YearCard>[
    YearOpening(
        w.window.year,
        [for (final n in _opening) art['open_$n']],
        [for (final n in _opening) art['open_${n}_cutout']],
        label: opening,
        spoken: '${w.window.year}. $opening'),
  ];
  if (w.steps case final steps?) {
    final best =
        l.yearWrapBest(grouped(w.bestSteps!), _day(code, w.bestDay!));
    cards.add(YearSteps(grouped(steps), art['steps'],
        label: l.yearWrapSteps,
        best: best,
        spoken: '${l.yearWrapStepsSpoken(steps, grouped(steps))}. $best'));
  }
  if (w.liftedKg case final kg?) {
    final n = grouped(units?.weightValue(kg) ?? kg);
    final label = l.yearWrapLifted(units?.weightUnit ?? 'kg');
    final fact = l.yearWrapLiftDays(w.liftDays);
    cards.add(YearLifted(n, art['steel'],
        label: label, fact: fact, spoken: '$n $label. $fact'));
  } else if (w.run >= kYearRunMin) {
    final fact = l.yearWrapRunFact(grouped(kYearRunSteps));
    cards.add(YearRun(w.run,
        label: l.yearWrapRun,
        fact: fact,
        spoken: '${l.yearWrapRunSpoken(w.run)}. $fact'));
  }
  if (w.sleepHours case final hours?) {
    final fact = w.sleepDays < 1 ? '' : l.yearWrapSleepDays(w.sleepDays);
    cards.add(YearSleep(grouped(hours), art['sleep'], art.glass,
        label: l.yearWrapSleep,
        fact: fact,
        spoken: '${l.yearWrapSleepSpoken(hours, grouped(hours))}. $fact'));
  }
  return cards..add(_final(w, art, code));
}

Future<void> openYearStory(BuildContext c, YearWrap wrap) =>
    // Its colours are its own, so no themed route.
    Navigator.of(c).push(MaterialPageRoute(builder: (_) => YearStory(wrap)));

class YearStory extends StatefulWidget {
  final YearWrap wrap;

  /// For tests; the pictures are read otherwise.
  final YearArt? art;
  const YearStory(this.wrap, {super.key, this.art});

  @override
  State<YearStory> createState() => _YearStoryState();
}

class _YearStoryState extends State<YearStory>
    with SingleTickerProviderStateMixin {
  late final AnimationController _clock;
  YearArt? _art;
  var _cards = <YearCard>[];
  var _at = 0;
  (Size, EdgeInsets, TextScaler)? _laid;
  UnitsController? _units;
  bool _still = false, _sharing = false, _held = false;

  @override
  void initState() {
    super.initState();
    // Made here, not on first use: closing before the pictures are in would
    // otherwise make it in dispose.
    _clock = AnimationController(vsync: this)
      ..addStatusListener((s) {
        if (s == AnimationStatus.completed && _at < _cards.length - 1) _go(1);
      });
    if (widget.art case final art?) {
      _art = art;
    } else {
      unawaited(YearArt.load().then((art) {
        if (!mounted) return art.dispose();
        setState(() => _art = art);
        _build();
      }));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Only these two: any other change there would start the card again.
    _still = MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.accessibleNavigationOf(context);
    // Read here: the pictures land outside a build, where it can't be watched.
    _units = unitsOf(context);
    _build();
  }

  void _build() {
    final art = _art;
    final l = AppLocalizations.of(context);
    if (art == null || l == null) return;
    _drop();
    _cards = yearCardsOf(widget.wrap, art, l,
        Localizations.localeOf(context).languageCode, _units);
    _laid = null;
    _at = math.min(_at, _cards.length - 1);
    _play();
  }

  void _drop() {
    for (final c in _cards) {
      c.dispose();
    }
  }

  @override
  void dispose() {
    _clock.dispose();
    _drop();
    if (widget.art == null) _art?.dispose();
    super.dispose();
  }

  /// The last card has no end; its clock stops once it has settled.
  double get _length =>
      _cards[_at].length.isFinite ? _cards[_at].length : _cards[_at].rest;

  double get _time => _still ? _cards[_at].rest : _clock.value * _length;

  void _play() {
    _clock.duration = Duration(milliseconds: (_length * 1000).round());
    if (_still) {
      _clock.value = 0;
    } else {
      _clock.forward(from: 0);
      if (_held) _clock.stop();
    }
  }

  void _go(int by) {
    // The last card stays: a tap beside its button must not lose it.
    if (_cards.isEmpty || _at + by >= _cards.length) return;
    setState(() => _at = math.max(0, _at + by));
    _play();
  }

  void _hold(bool on) {
    _held = on;
    if (_still || _cards.isEmpty) return;
    on ? _clock.stop() : _clock.forward();
  }

  Future<void> _share(BuildContext c) async {
    if (_sharing) return;
    setState(() => _sharing = true);
    _hold(true);
    final origin = shareOrigin(c);
    final messenger = ScaffoldMessenger.maybeOf(c);
    final failed = AppLocalizations.of(c)!.activityShareOpenFailed;
    try {
      final png = await yearShareImage(
          widget.wrap, _art!, Localizations.localeOf(c).languageCode);
      await Share.shareXFiles([
        XFile.fromData(png,
            mimeType: 'image/png',
            name: 'openstrap-${widget.wrap.window.year}.png'),
      ], sharePositionOrigin: origin);
    } catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text(failed)));
      debugPrint('year share failed: $e');
    } finally {
      if (mounted) {
        setState(() => _sharing = false);
        _hold(false);
      }
    }
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    if (_cards.isEmpty || l == null) {
      return const Scaffold(backgroundColor: Color(0xFF0E0B14));
    }
    final card = _cards[_at], last = _at == _cards.length - 1;
    final dark = ThemeData.estimateBrightnessForColor(card.text) ==
        Brightness.light;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: Scaffold(
        backgroundColor: const Color(0xFF0E0B14),
        // The cards are portrait: on a wide screen they keep that shape in the
        // middle.
        body: LayoutBuilder(builder: (_, page) => Center(child: SizedBox(
          width: math.min(page.maxWidth, page.maxHeight * .62),
          height: page.maxHeight,
          child: LayoutBuilder(builder: (c, box) {
          final size = box.biggest;
          final safe = MediaQuery.paddingOf(c);
          final s = size.width / 390;
          final scale =
              MediaQuery.textScalerOf(c).clamp(maxScaleFactor: 1.3);
          if (_laid != (size, safe, scale)) {
            _laid = (size, safe, scale);
            for (final k in _cards) {
              final button = k is YearFinal ? 64.0 : 0.0;
              k.layout(
                  size.height / s,
                  (safe.top + 50) / s,
                  yearTextHeight(k, scale) +
                      24 +
                      (38 * s + safe.bottom + button) / s);
            }
          }
          return Stack(fit: StackFit.expand, children: [
            Semantics(
              liveRegion: true,
              label: card.spoken,
              child: GestureDetector(
                excludeFromSemantics: true,
                behavior: HitTestBehavior.opaque,
                onTapUp: (d) =>
                    _go(d.localPosition.dx < size.width * .3 ? -1 : 1),
                onLongPressStart: (_) => _hold(true),
                onLongPressEnd: (_) => _hold(false),
                onLongPressCancel: () => _hold(false),
                child: AnimatedBuilder(
                  animation: _clock,
                  builder: (_, _) => CustomPaint(
                    painter: _CardPainter(card, _time),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(24 * s, 0, 24 * s,
                          38 * s + safe.bottom + (last ? 64 : 0)),
                      child: ExcludeSemantics(
                          child: _CardText(card, _time, s, scale)),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              left: 24 * s,
              right: 12 * s,
              top: safe.top,
              height: 44,
              child: Row(children: [
                Expanded(
                  child: ExcludeSemantics(
                    child: AnimatedBuilder(
                      animation: _clock,
                      builder: (_, _) => _Progress(_cards.length, _at,
                          _still ? 1 : _clock.value, card.barColor(_time)),
                    ),
                  ),
                ),
                Pressable(
                  semanticLabel: l.yearWrapClose,
                  onTap: () => Navigator.maybePop(c),
                  child: SizedBox(
                    width: 44,
                    height: 44,
                    child: AnimatedBuilder(
                      animation: _clock,
                      builder: (_, _) => Icon(LucideIcons.x,
                          size: 22, color: card.barColor(_time)),
                    ),
                  ),
                ),
              ]),
            ),
            if (last)
              Positioned(
                left: 24 * s,
                bottom: 24 * s + safe.bottom,
                child: Builder(
                  builder: (c) => Pressable(
                    semanticLabel: l.activityShareTitle,
                    onTap: _sharing ? null : () => _share(c),
                    child: Container(
                      height: 52,
                      padding: const EdgeInsets.symmetric(horizontal: 28),
                      alignment: Alignment.center,
                      decoration: const BoxDecoration(
                          color: Colors.white, borderRadius: R.rPill),
                      child: Text(l.activityShareTitle,
                          style: F.head
                              .copyWith(color: const Color(0xFF0E0B14))),
                    ),
                  ),
                ),
              ),
            // A screen reader cannot use the tap zones, so it gets buttons.
            for (final (by, label) in [(-1, l.yearWrapBack), (1, l.yearWrapNext)])
              if (_still && !(by < 0 && _at == 0) && !(by > 0 && last))
                Positioned(
                  left: by < 0 ? 0 : null,
                  right: by < 0 ? null : 0,
                  top: size.height / 2,
                  width: 48,
                  height: 48,
                  child: Semantics(
                      button: true, label: label, onTap: () => _go(by)),
                ),
          ]);
          }),
        ))),
      ),
    );
  }
}

class _CardPainter extends CustomPainter implements GuidePlot {
  final YearCard card;
  final double t;
  const _CardPainter(this.card, this.t);

  @override
  Color get guideLineColor => card.text;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 390;
    canvas
      ..clipRect(Offset.zero & size)
      ..scale(s);
    card.paint(canvas, Size(390, size.height / s), t);
  }

  @override
  bool shouldRepaint(_CardPainter old) => old.t != t || old.card != card;
}

TextStyle _big(double s) => F.display.copyWith(
    fontSize: 36 * s,
    height: 1.08,
    fontWeight: FontWeight.w800,
    letterSpacing: -.36 * s);
TextStyle _small(double s) => F.head
    .copyWith(fontSize: 20 * s, height: 1.3, fontWeight: FontWeight.w700);

/// The label block's height in 390 wide units.
@visibleForTesting
double yearTextHeight(YearCard card, TextScaler scale) {
  double of(String text, TextStyle style) {
    if (text.isEmpty) return 0;
    final p = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: scale)
      ..layout(maxWidth: 342);
    final h = p.height;
    p.dispose();
    return h;
  }

  final fact = of(card.fact, _small(1));
  return of(card.label, _big(1)) + (fact == 0 ? 0 : fact + 4);
}

class _CardText extends StatelessWidget {
  final YearCard card;
  final double t, s;
  final TextScaler scale;
  const _CardText(this.card, this.t, this.s, this.scale);

  Widget _in(double at, Widget child) {
    final out = card.length.isFinite
        ? ((card.length - card.textOut - t) / .15).clamp(0.0, 1.0)
        : 1.0;
    final slides = card is! YearSleep;
    final p = ((t - at) / (slides ? .3 : .9)).clamp(0.0, 1.0);
    final seen = slides ? ((t - at) / .1).clamp(0.0, 1.0) : p;
    return Opacity(
      opacity: math.min(seen, out),
      child: Transform.translate(
          offset: Offset(
              slides ? -60 * s * (1 - Curves.easeOutQuart.transform(p)) : 0, 0),
          child: child),
    );
  }

  @override
  Widget build(BuildContext c) => Column(
        mainAxisAlignment: MainAxisAlignment.end,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _in(
              card.textAt,
              Text(card.label,
                  textScaler: scale,
                  style: _big(s).copyWith(color: card.text))),
          if (card.fact.isNotEmpty) ...[
            SizedBox(height: 4 * s),
            _in(
                card.textAt + (card is YearSleep ? .6 : .3),
                Text(card.fact,
                    textScaler: scale,
                    style: _small(s).copyWith(color: card.text))),
          ],
        ],
      );
}

class _Progress extends StatelessWidget {
  final int count, at;
  final double value;
  final Color color;
  const _Progress(this.count, this.at, this.value, this.color);

  @override
  Widget build(BuildContext c) => Row(children: [
        for (var i = 0; i < count; i++) ...[
          if (i > 0) const SizedBox(width: 4),
          Expanded(
            child: ClipRRect(
              borderRadius: R.rPill,
              child: Container(
                height: 3,
                color: color.withValues(alpha: .3),
                alignment: AlignmentDirectional.centerStart,
                child: FractionallySizedBox(
                  widthFactor: i < at ? 1 : (i > at ? 0 : value),
                  child: Container(color: color),
                ),
              ),
            ),
          ),
        ],
      ]);
}

/// The last card, settled, as a 1080 x 1920 PNG.
Future<Uint8List> yearShareImage(
    YearWrap wrap, YearArt art, String code) async {
  const w = 1080, h = 1920, s = w / 390;
  final card = _final(wrap, art, code);
  final text = yearTextHeight(card, TextScaler.noScaling);
  card.layout(h / s, 62, text + 38 + 24);
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec)..scale(s);
  card.paint(canvas, const Size(390, h / s), card.rest);
  final label = TextPainter(
      text: TextSpan(
          text: card.label, style: _big(1).copyWith(color: card.text)),
      textDirection: TextDirection.ltr)
    ..layout(maxWidth: 342);
  label.paint(canvas, Offset(24, h / s - 38 - label.height));
  label.dispose();
  final picture = rec.endRecording();
  final image = await picture.toImage(w, h);
  picture.dispose();
  card.dispose();
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return png!.buffer.asUint8List();
}

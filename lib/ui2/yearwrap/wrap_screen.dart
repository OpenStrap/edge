// wrap_screen.dart: the story, one screen at a time. Nothing runs on a timer:
// tap the right side to go on, the left to go back, hold to stop the drawing.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../data/local_repository.dart';
import '../../gps/route_models.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/prefs.dart';
import '../activity/share.dart' show shareOrigin;
import '../activity/tiles.dart' show unrollLng;
import '../screens/home_screen.dart' show unitsOf;
import '../skeleton/guide_plot.dart' show GuideDecoration;
import '../ui2.dart';
import 'wrap_card.dart';
import 'wrap_pen.dart';
import 'wrap_story.dart';
import 'wrap_year.dart';

/// The year's facts and the way of its longest route; null when there is no
/// story in them, or when they cannot be read.
typedef WrapSource = ({WrapYear year, Map<String, List<Offset>> routes});

Future<WrapSource?> loadWrap(LocalRepository? repo, YearWindow window,
    {DateTime? now}) async {
  if (repo == null) return null;
  try {
    final year = WrapYear(await repo.yearWrapRows(window.year),
        window: window, now: now ?? DateTime.now());
    final kind = storyKindOf(year);
    if (kind == null) return null;
    // Only a year that can be told is offered; the language makes no difference.
    if (WrapWriter(year, lookupAppLocalizations(const Locale('en')),
            units: null, time: (m) => '$m').write() ==
        null) {
      return null;
    }
    final routes = <String, List<Offset>>{};
    if (kind == StoryKind.distance) {
      if (year.longestOf(year.topKind!) case final w?) {
        final points = routeShape((await repo.getWorkoutRoute(w.id))?.points ?? const []);
        if (points.length > 2) routes[w.id] = points;
      }
    }
    return (year: year, routes: routes);
  } catch (e) {
    debugPrint('year wrap unreadable: $e');
    return null;
  }
}

/// The corners of a route, y down, in degrees of latitude: enough to know the
/// shape by, few enough to draw twelve lines along.
List<Offset> routeShape(List<RoutePoint> route) {
  if (route.length < 3) return const [];
  final squeeze = math.cos(rad(route.first.lat));
  final unroll = unrollLng(route.map((r) => r.lng));
  final all = [for (final r in route) Offset(unroll(r.lng) * squeeze, -r.lat)];
  var box = all.first & Size.zero;
  for (final p in all) {
    box = box.expandToInclude(p & Size.zero);
  }
  final slack = math.max(box.width, box.height) * .06;
  if (slack == 0) return const [];
  final keep = <int>{0, all.length - 1};
  final open = [(0, all.length - 1)];
  double dot(Offset a, Offset b) => a.dx * b.dx + a.dy * b.dy;
  while (open.isNotEmpty) {
    final (a, b) = open.removeLast();
    var far = 0.0, at = -1;
    final d = all[b] - all[a];
    for (var i = a + 1; i < b; i++) {
      final q = all[i] - all[a];
      // From the piece between the two, not the line through them: a way back
      // along the same road goes past its end.
      final off = d == Offset.zero
          ? q.distance
          : (q - d * clamp(dot(q, d) / d.distanceSquared, 0, 1)).distance;
      if (off > far) (far, at) = (off, i);
    }
    if (far > slack) {
      keep.add(at);
      open
        ..add((a, at))
        ..add((at, b));
    }
  }
  return [for (final i in keep.toList()..sort()) all[i]];
}

WrapStory? writeWrap(BuildContext c, WrapSource source, {String? name}) {
  final l = AppLocalizations.of(c);
  if (l == null) return null;
  final clock = MaterialLocalizations.of(c);
  final always24 = MediaQuery.alwaysUse24HourFormatOf(c);
  final writer = WrapWriter(source.year, l,
      units: unitsOf(c),
      name: name,
      time: (m) => clock.formatTimeOfDay(TimeOfDay(hour: m ~/ 60, minute: m % 60),
          alwaysUse24HourFormat: always24));
  source.routes.forEach(writer.addRoute);
  return writer.write();
}

/// Counts the times a story was opened, so Home can drop its card.
final yearWrapOpened = ValueNotifier(0);

Future<void> openWrap(BuildContext c, WrapSource source) async {
  final story = writeWrap(c, source, name: c.read<AppState?>()?.user?['name'] as String?);
  if (story == null) return;
  if (!source.year.window.open) Prefs.setInt(Prefs.yearWrapWatched, source.year.year);
  yearWrapOpened.value++;
  await Navigator.of(c, rootNavigator: true).push(MaterialPageRoute<void>(
      fullscreenDialog: true, builder: (_) => WrapPlayer(story)));
}

class WrapPlayer extends StatefulWidget {
  final WrapStory story;

  /// For tests.
  final int start;
  const WrapPlayer(this.story, {super.key, this.start = 0});

  @override
  State<WrapPlayer> createState() => _WrapPlayerState();
}

class _WrapPlayerState extends State<WrapPlayer> with SingleTickerProviderStateMixin {
  late final AnimationController _clock = AnimationController(vsync: this);
  late int _at = widget.start;

  /// What the wipe clears away.
  Color? _from;
  bool _still = false, _sharing = false;

  List<WrapScene> get _scenes => widget.story.scenes;
  WrapScene get _scene => _scenes[_at];
  bool get _last => _at == _scenes.length - 1;
  double get _length => _scene.seconds + .3;

  /// Seconds into the screen; far past the end when nothing should move.
  double get _t => _still ? 99 : _clock.value * _length;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final still = MediaQuery.disableAnimationsOf(context);
    if (still != _still || _clock.duration == null) {
      _still = still;
      _play();
    }
  }

  @override
  void dispose() {
    _clock.dispose();
    super.dispose();
  }

  void _play() {
    _clock.duration = Duration(milliseconds: (_length * 1000).round());
    _still ? _clock.value = 1 : _clock.forward(from: 0);
  }

  void _hold(bool on) {
    if (_still) return;
    on ? _clock.stop() : _clock.forward();
  }

  void _show(int i) {
    if (i < 0 || i >= _scenes.length) return;
    setState(() {
      _from = _still ? null : _scene.ground;
      _at = i;
    });
    _play();
  }

  Future<void> _share(BuildContext c) async {
    if (_sharing) return;
    setState(() => _sharing = true);
    final origin = shareOrigin(c);
    final messenger = ScaffoldMessenger.maybeOf(c);
    final failed = AppLocalizations.of(c)!.activityShareOpenFailed;
    try {
      final image = await wrapCardImage(widget.story);
      final ByteData? png;
      try {
        png = await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
      if (png == null) throw StateError('no image');
      await Share.shareXFiles([
        XFile.fromData(png.buffer.asUint8List(),
            mimeType: 'image/png', name: 'openstrap-${widget.story.year}.png'),
      ], sharePositionOrigin: origin);
    } catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text(failed)));
      debugPrint('wrap share failed: $e');
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c)!, m = MaterialLocalizations.of(c);
    final s = _scene, ink = s.ink;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: ink == W.white ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: Scaffold(
        backgroundColor: s.ground,
        // Portrait shapes: a wide screen keeps them in the middle.
        body: LayoutBuilder(builder: (c, page) {
          final size = Size(math.min(page.maxWidth, page.maxHeight * .62), page.maxHeight);
          final text = MediaQuery.textScalerOf(c).scale(18) / 18;
          final lay = _Layout(s, size, MediaQuery.paddingOf(c), clamp(text, .85, 2),
              _last, Localizations.localeOf(c));
          return Center(
            child: SizedBox.fromSize(
              size: size,
              child: Stack(fit: StackFit.expand, children: [
                AnimatedBuilder(
                  animation: _clock,
                  builder: (_, _) => CustomPaint(
                      painter: _ScenePainter(s, lay, _t, _still ? null : _from,
                          Localizations.localeOf(c))),
                ),
                Positioned(
                  left: lay.side,
                  right: lay.side,
                  top: s.under ? null : lay.top,
                  bottom: s.under ? lay.bottom : null,
                  child: IgnorePointer(
                    ignoring: !_last,
                    child: _last ? _ending(c, l, lay) : _words(lay),
                  ),
                ),
                // Two halves to tap; a screen reader gets them as buttons.
                Positioned.fill(
                  top: lay.top,
                  bottom: _last ? lay.words + lay.bottom : 0,
                  child: Row(children: [
                    Expanded(
                        flex: 3,
                        child: _Zone(m.previousPageTooltip,
                            _at == 0 ? null : () => _show(_at - 1), _hold)),
                    Expanded(
                        flex: 7,
                        child: _Zone(m.nextPageTooltip,
                            _last ? null : () => _show(_at + 1), _hold)),
                  ]),
                ),
                Positioned(
                  left: lay.side,
                  right: 8,
                  top: lay.safe.top,
                  height: 44,
                  child: Row(children: [
                    Expanded(child: ExcludeSemantics(child: _bars(ink))),
                    const SizedBox(width: S.x2),
                    Pressable(
                      semanticLabel: m.closeButtonTooltip,
                      onTap: () => Navigator.maybePop(c),
                      child: SizedBox(
                          width: 44,
                          height: 44,
                          child: Icon(LucideIcons.x, size: 24, color: ink)),
                    ),
                  ]),
                ),
              ]),
            ),
          );
        }),
      ),
    );
  }

  Widget _bars(Color ink) => Row(children: [
        for (var i = 0; i < _scenes.length; i++)
          Expanded(
            child: Container(
              height: 4,
              margin: EdgeInsets.only(right: i == _scenes.length - 1 ? 0 : 4),
              decoration: BoxDecoration(
                  color: ink.withValues(alpha: i <= _at ? 1 : .25), borderRadius: R.rPill),
            ),
          ),
      ]);

  Widget _words(_Layout lay) {
    final s = _scene;
    return Semantics(
      liveRegion: true,
      container: true,
      label: [
        if (s.spoken.isNotEmpty) s.spoken else lay.lines.map((q) => q.text).join(' '),
        if (_last) ...s.lines else if (s.body.isNotEmpty) s.body,
      ].join('. '),
      child: ExcludeSemantics(
        child: AnimatedBuilder(
          animation: _clock,
          builder: (_, _) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (i, line) in lay.lines.indexed)
                ClipRect(
                  // Room for tails and accents, which stand outside the line.
                  clipper: const _LineClip(),
                  child: FractionalTranslation(
                    translation: Offset(0, 1.1 * (1 - easeOut(seg(_t, .16 + i * .07, .58 + i * .07)))),
                    child: Text(_counted(line.text), style: line.style, textScaler: TextScaler.noScaling,
                        maxLines: line.wraps ? 3 : 1, softWrap: line.wraps, overflow: TextOverflow.visible),
                  ),
                ),
              if (s.body.isNotEmpty) ...[
                const SizedBox(height: 10),
                Opacity(
                  opacity: seg(_t, .7, 1),
                  child: Text(s.body, style: lay.body, textScaler: TextScaler.noScaling),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// The line with its number on the way up.
  String _counted(String line) {
    final n = _scene.count;
    if (n == null || _t > 1.7) return line;
    final full = n.write(n.value);
    return line.replaceFirst(full, n.write(n.value * easeOut(seg(_t, .2, 1.7))));
  }

  Widget _ending(BuildContext c, AppLocalizations l, _Layout lay) {
    final s = _scene, story = widget.story;
    final button = lay.body.copyWith(fontSize: math.min(18, 16 * lay.text), height: 1.2);
    Widget act(String label, VoidCallback? onTap, {bool solid = false}) => Pressable(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 50),
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            decoration: BoxDecoration(
              color: solid ? s.ink : null,
              border: solid ? null : Border.all(color: s.ink, width: 2),
              borderRadius: R.rMd,
            ),
            child: Text(label, style: button.copyWith(color: solid ? s.ground : s.ink),
                textScaler: TextScaler.noScaling),
          ),
        );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _words(lay),
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              ExcludeSemantics(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const SizedBox(height: 14),
                  for (final q in s.lines.take(lay.text > 1.3 ? 1 : 3))
                    Text(q, style: lay.body, textScaler: TextScaler.noScaling,
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                ]),
              ),
              const SizedBox(height: 14),
              Builder(builder: (c) => act(l.wrapShare, _sharing ? null : () => _share(c), solid: true)),
              const SizedBox(height: 8),
              act(l.wrapAgain, () => _show(0)),
            ]),
          ),
          const SizedBox(width: S.x4),
          Semantics(
            image: true,
            label: l.wrapPreview,
            child: AnimatedBuilder(
              animation: _clock,
              builder: (_, child) {
                final k = easeOut(seg(_t, 2.1, 2.65));
                return Transform.translate(
                  offset: Offset(170 * (1 - k), 0),
                  child: Transform.rotate(angle: rad(lerp(14, 4, k)), child: child),
                );
              },
              child: Container(
                width: _Layout.preview,
                height: _Layout.preview * 16 / 9,
                margin: const EdgeInsets.only(right: 6, top: 8, bottom: 6),
                foregroundDecoration: BoxDecoration(
                    border: Border.all(color: s.ink, width: 3), borderRadius: R.rMd),
                clipBehavior: Clip.antiAlias,
                decoration: const BoxDecoration(borderRadius: R.rMd),
                child: RepaintBoundary(child: CustomPaint(painter: WrapCardPainter(story))),
              ),
            ),
          ),
        ]),
      ],
    );
  }
}

class _Zone extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;
  final ValueChanged<bool> onHold;
  const _Zone(this.label, this.onTap, this.onHold);
  @override
  Widget build(BuildContext c) => Semantics(
        button: onTap != null,
        label: onTap == null ? null : label,
        onTap: onTap,
        child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: onTap,
            onLongPressStart: (_) => onHold(true),
            onLongPressEnd: (_) => onHold(false),
            child: const SizedBox.expand()),
      );
}

class _LineClip extends CustomClipper<Rect> {
  const _LineClip();
  @override
  Rect getClip(Size s) => Rect.fromLTRB(-30, -s.height * .15, s.width + 60, s.height * 1.14);
  @override
  bool shouldReclip(_LineClip old) => false;
}

typedef _Line = ({String text, TextStyle style, bool wraps});

/// Every headline line fills the width, up to a limit; the picture gets the
/// room that is left.
class _Layout {
  static const preview = 110.0;
  final EdgeInsets safe;
  final double text, side, top, bottom;
  final List<_Line> lines;
  final TextStyle body;

  /// How high the words stand.
  final double words;

  /// Where the picture goes.
  final Rect art;

  /// The page is drawn 390 wide.
  final double scale;
  const _Layout._(this.safe, this.text, this.side, this.top, this.bottom,
      this.lines, this.body, this.words, this.art, this.scale);

  factory _Layout(WrapScene s, Size size, EdgeInsets safe, double text, bool last, Locale locale) {
    final k = size.width / 390, side = 20 * k, room = size.width - side * 2;
    final top = safe.top + 48, bottom = safe.bottom + 24;
    Size measure(String t, TextStyle style, [double max = double.infinity]) {
      final p = TextPainter(
          text: TextSpan(text: t, style: style),
          textDirection: TextDirection.ltr,
          locale: locale)
        ..layout(maxWidth: max);
      final out = p.size;
      p.dispose();
      return out;
    }

    final least = 38 * text;
    _Line fit(String t) {
      final style = W.headlineFor(t).copyWith(color: s.ink);
      final wide = measure(t, style.copyWith(fontSize: 100)).width;
      final f = math.min(132 * k, room / math.max(1, wide) * 98.5);
      return (text: t, style: style.copyWith(fontSize: math.max(f, least)), wraps: f < least);
    }

    var texts = s.headline.split('\n');
    if (s.name case final name?) {
      // The name stays in while it still looks like a headline.
      final wide = name.isEmpty
          ? double.infinity
          : measure(name, W.headlineFor(name).copyWith(fontSize: 100)).width;
      texts = room / wide * 100 >= (text > 1 ? 60 : 44) * k ? [...texts, name] : s.alone.split('\n');
    }
    var lines = [for (final t in texts) if (t.trim().isNotEmpty) fit(t)];
    double height() => lines.fold(0, (a, q) => a + measure(q.text, q.style, q.wraps ? room : double.infinity).height);
    final cap = size.height * (last ? (text > 1.3 ? .15 : .25) : text > 1.3 ? .31 : .44);
    final tall = height();
    if (tall > cap) {
      lines = [
        for (final q in lines)
          (
            text: q.text,
            style: q.style.copyWith(fontSize: math.max(26, q.style.fontSize! * cap / tall)),
            wraps: q.wraps,
          ),
      ];
    }
    final body = W.body.copyWith(fontSize: 18 * text, height: 1.38, color: s.ink);
    var words = height() + (s.body.isEmpty ? 0 : 10 + measure(s.body, body, room).height);
    if (last) {
      final left = room - preview - 6 - S.x4;
      final some = s.lines.take(text > 1.3 ? 1 : 3);
      final below = 14 +
          some.fold(0.0, (a, q) => a + math.min(2 * body.fontSize! * 1.38, measure(q, body, left).height)) +
          14 + 8 + 2 * math.max(50, 24 + math.min(18, 16 * text) * 1.2 + 4);
      words += math.max(below, preview * 16 / 9 + 14);
    }
    const gap = 20.0;
    final art = s.under
        ? Rect.fromLTRB(0, s.bleed ? 0 : top, size.width, size.height - bottom - words - gap)
        : Rect.fromLTRB(0, top + words + gap, size.width, size.height);
    return _Layout._(safe, text, side, top, bottom, lines, body, words, art, k);
  }
}

class _ScenePainter extends CustomPainter implements GuideDecoration {
  final WrapScene scene;
  final _Layout lay;
  final double t;
  final Color? from;
  final Locale locale;
  const _ScenePainter(this.scene, this.lay, this.t, this.from, this.locale);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    final pen = Pen(canvas, locale: locale), k = lay.scale;
    pen.box(0, 0, size.width, size.height, 0, scene.ground);
    // Too low for a picture on a short screen with large text.
    if (lay.art.height > 90) {
      canvas.save();
      canvas.clipRect(Rect.fromLTRB(0, lay.art.top - (scene.under ? 78 : 14),
          size.width, scene.under ? lay.art.bottom + 8 : size.height));
      canvas.translate(0, lay.art.top);
      canvas.scale(k);
      scene.picture(pen, Stage(lay.art.height / k, t, scene.ground, scene.ink, lay.text));
      canvas.restore();
    }
    // The last screen's ground leaves in twelve strips.
    final old = from, u = t / .46;
    if (old == null || u >= 1.4) return;
    final w = size.width, h = size.height;
    for (var i = 0; i < 12; i++) {
      final s = easeInOut(u * 1.25 - i / 12 * .5);
      if (s >= 1) continue;
      final (x, y, bw, bh) = switch (scene.wipe) {
        Wipe.across => (w * s, i * h / 12 - .5, w, h / 12 + 1),
        Wipe.down => (i * w / 12 - .5, h * s, w / 12 + 1, h),
        Wipe.up => (i * w / 12 - .5, -h * s, w / 12 + 1, h),
      };
      pen.box(x, y, bw, bh, 0, old);
    }
  }

  @override
  bool shouldRepaint(_ScenePainter old) =>
      old.t != t || old.scene != scene || old.lay.art != lay.art || old.from != from;
}

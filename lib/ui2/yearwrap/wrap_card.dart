// wrap_card.dart: the share card for Stories, 1080 x 1920. It sums up the whole
// wrap: the number on top, its lines running on down the page past a few of the
// moments. Drawn on a page 390 x 693; words stay between [_top] and [_bottom],
// clear of what a Stories app draws over the edges.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../skeleton/guide_plot.dart' show GuideDecoration;
import 'wrap_pen.dart';
import 'wrap_pictures.dart';
import 'wrap_story.dart';
import 'wrap_things.dart';

const kWrapCardHeight = 390 * 16 / 9;
const _bottom = kWrapCardHeight - 340 / 1080 * 390;

const _markPath =
    'M 296.013 407.277 C 290.78 407.287 285.767 409.365 282.07 413.051 C '
    '270.633 424.514 281.838 438.54 290.955 446.921 C 300.415 455.619 310.742 '
    '464.269 324.401 464 C 329.577 463.7 334.692 461.956 338.706 458.644 C '
    '342.346 455.638 344.985 451.262 345.377 446.523 C 345.775 441.705 '
    '343.929 437.043 340.811 433.406 C 336.027 427.825 314.174 413.025 '
    '307.332 409.925 C 304.035 408.433 300.937 407.614 297.333 407.316 C '
    '296.895 407.292 296.453 407.28 296.013 407.277 Z M 235.749 409.7 C '
    '231.152 409.315 227.609 409.782 223.769 412.615 C 220.654 414.865 '
    '218.587 418.272 218.034 422.06 C 216.977 429.293 221.859 437.555 226.074 '
    '443.062 C 232.364 451.275 240.672 459.426 251.379 460.903 C 255.667 '
    '461.233 259.602 460.775 263.223 458.235 C 266.298 456.107 268.371 '
    '452.825 268.965 449.146 C 270.034 442.216 266.204 435.199 262.159 '
    '429.874 C 255.543 421.161 247.06 411.509 235.749 409.7 Z M 183.992 '
    '389.819 C 173.955 388.785 168.709 397.033 170.375 405.976 C 172.282 '
    '416.207 181.131 428.852 191.665 431.605 C 194.494 432.07 197.838 431.819 '
    '200.217 430.242 C 209.774 423.912 205.281 410.848 200.346 403.29 C '
    '196.014 396.657 191.572 391.636 183.992 389.819 Z M 354.975 366.037 C '
    '348.033 365.911 341.327 368.548 336.352 373.364 C 326.574 382.903 '
    '327.047 396.76 336.578 406.281 C 338.778 408.463 341.32 410.274 344.104 '
    '411.645 C 349.386 414.279 357.799 416.902 363.589 418.665 C 372.44 '
    '421.358 383.933 425.927 393.033 425.91 C 399.798 425.808 406.332 423.443 '
    '411.579 419.195 C 416.809 414.982 420.68 408.799 421.373 402.072 C '
    '421.96 395.779 419.968 389.519 415.849 384.707 C 406.955 374.123 385.973 '
    '373.238 373.152 369.33 C 369.194 368.124 361.097 366.536 356.979 366.151 '
    'C 356.312 366.093 355.644 366.054 354.975 366.037 Z M 150.774 353.522 C '
    '131.596 351.76 137.455 384.654 153.312 389.018 C 172.068 390.909 167.464 '
    '358.249 150.774 353.522 Z M 438.62 279.933 C 435.176 279.509 429.476 '
    '280.085 426.239 281.401 C 412.883 286.834 399.923 293.899 386.822 '
    '299.924 C 377.931 304.014 370.244 308.811 365.568 317.635 C 356.289 '
    '335.15 367.992 355.004 387.727 356.264 C 396.553 356.879 408.326 351.183 '
    '416.632 347.953 C 425.28 344.59 435.224 341.48 443.503 337.569 C 446.15 '
    '336.334 448.646 334.804 450.942 333.005 C 457.764 327.661 462.808 319.41 '
    '463.813 310.774 C 464.677 303.396 462.527 295.982 457.847 290.194 C '
    '453.015 284.186 446.233 280.81 438.62 279.933 Z M 135.298 314.031 C '
    '130.092 313.816 126.682 318.197 125.401 322.767 C 124.062 327.675 '
    '124.713 332.913 127.216 337.352 C 128.925 340.359 130.936 342.165 '
    '134.299 343.09 C 148.945 343.463 148.995 316.821 135.298 314.031 Z M '
    '135.787 270.923 C 123.171 269.546 119.217 293.824 131.202 298.343 C '
    '143.341 299.619 147.638 275.621 135.787 270.923 Z M 422.104 200.264 C '
    '405.991 199.159 396.599 208.941 384.482 217.631 C 373.885 225.232 361.83 '
    '233.67 360.906 247.762 C 360.539 254.282 362.798 260.679 367.185 265.539 '
    'C 372.3 271.297 378.583 273.944 386.196 274.416 C 397.951 274.885 '
    '406.883 266.926 416.489 261.285 C 422.375 257.829 429.528 253.909 '
    '434.955 249.882 C 456.26 234.071 449.431 203.514 422.104 200.264 Z M '
    '146.917 228.056 C 134.569 227.105 128.048 251.945 140.552 255.928 C '
    '152.773 257.107 160.129 232.719 146.917 228.056 Z M 169.006 187.151 C '
    '155.696 186.417 147.234 214.243 161.997 217.094 C 175.609 217.431 '
    '183.645 191.145 169.006 187.151 Z M 376.979 148.44 C 369.453 147.269 '
    '359.512 151.108 353.647 155.595 C 348.577 159.321 344.507 163.587 '
    '340.123 168.064 C 331.404 176.97 322.976 189.334 331.724 201.25 C '
    '335.568 206.486 340.752 208.494 347.129 209.352 C 361.289 209.5 368.009 '
    '201.414 378.194 193.104 C 385.75 186.939 395.36 180.317 396.488 169.807 '
    'C 397.812 157.469 388.538 149.859 376.979 148.44 Z M 206.661 150.812 C '
    '189.334 149.927 178.158 183.343 195.689 186.536 C 212.795 187.455 '
    '224.252 154.915 206.661 150.812 Z M 317.849 124 C 300.783 124.533 '
    '291.956 137.519 284.673 151.184 C 278.218 163.29 282.301 175.33 297.162 '
    '175.879 C 310.246 175.091 316.187 165.086 323.924 156.074 C 328.147 '
    '151.156 333.368 145.426 333.797 138.736 C 334.441 128.678 326.4 124.548 '
    '317.849 124 Z M 258.555 128.326 C 253.592 127.974 251.203 128.693 '
    '246.825 131.078 C 235.892 137.034 222.66 166.166 241.986 169.831 C '
    '245.551 170.099 249.294 169.302 252.496 167.314 C 261.593 161.668 '
    '272.766 143.965 266.805 133.339 C 265.178 130.439 261.706 129.017 '
    '258.555 128.326 Z ';

/// The mark, 352 across, its corner at 118, 118. Only M, C and Z in it.
final Path _mark = () {
  final out = Path();
  final t = _markPath.trim().split(RegExp(r'\s+'));
  var i = 0, at = '';
  double n() => double.parse(t[i++]);
  while (i < t.length) {
    if ('MCZ'.contains(t[i])) at = t[i++];
    switch (at) {
      case 'M':
        out.moveTo(n(), n());
      case 'C':
        out.cubicTo(n(), n(), n(), n(), n(), n());
      default:
        out.close();
    }
  }
  return out;
}();

/// The whole card as pixels.
Future<ui.Image> wrapCardImage(WrapStory story, {double width = 1080}) {
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec)..scale(width / 390);
  drawWrapCard(Pen(canvas), story);
  final picture = rec.endRecording();
  return picture
      .toImage(width.round(), (width * 16 / 9).round())
      .whenComplete(picture.dispose);
}

/// The card on the last screen, small.
class WrapCardPainter extends CustomPainter implements GuideDecoration {
  final WrapStory story;
  const WrapCardPainter(this.story);
  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    canvas.scale(size.width / 390);
    drawWrapCard(Pen(canvas), story);
  }

  @override
  bool shouldRepaint(WrapCardPainter old) => old.story != story;
}

void drawWrapCard(Pen p, WrapStory story) {
  final e = story.ending;
  p.box(0, 0, 390, kWrapCardHeight + 1, 0, e.ground);
  final card = _Card(p, story, e);
  switch (story.kind) {
    case StoryKind.lifter:
      card.lift();
    case StoryKind.walker when e.finish == Finish.lead:
      card.lead();
    case StoryKind.sleeper:
      card.sleep();
    case StoryKind.sports:
      card.sports();
    case StoryKind.onOff when e.number == '3':
      card.three();
    case StoryKind.fresh || StoryKind.onOff when e.number.length < 3:
      card.loop();
    case _:
      card.road();
  }
}

class _Card {
  final Pen p;
  final WrapStory story;
  final Ending e;
  final List<Moment> moments;
  _Card(this.p, this.story, this.e) : moments = story.moments;

  Color get ink => W.on(e.ground);
  Moment? at(int i) => moments.elementAtOrNull(i);

  // ── parts ──────────────────────────────────────────────────────────────────

  void brand(double x, double y, Color color, [double u = 42]) {
    p.at(x, y, () {
      p.c.translate(-118, -118);
      p.fillPath(_mark, color);
    }, sx: u / 352);
    p.word('OpenStrap', x + u * 1.2, y + u * .47, u * .62, color);
    p.word('openstrap.org', x + u * 1.2, y + u * .95, u * .4, color, body: true);
  }

  /// Lines of small words no wider than [w].
  List<String> _wrap(String s, double w, double size) {
    final out = <String>[];
    for (final part in s.split('\n')) {
      var line = '';
      for (final word in part.split(' ')) {
        final longer = line.isEmpty ? word : '$line $word';
        if (line.isNotEmpty && p.wide(longer, body: true) * size > w) {
          out.add(line);
          line = word;
        } else {
          line = longer;
        }
      }
      if (line.isNotEmpty) out.add(line);
    }
    return out;
  }

  /// A moment: words read at a glance, then a few plain ones. [y] is the top;
  /// all of it stays above [until]. Returns where it ends.
  double words(Moment m, double x, double y, double w, double size, Color color,
      {int align = -1, double until = double.infinity}) {
    const small = 15.5, step = small * 1.22;
    final lines = _wrap(m.small, w, small).take(3).toList();
    final z = math.max(
        22.0,
        [size, w / math.max(.01, p.wide(m.big)), (until - y - lines.length * step) / .72]
            .reduce(math.min));
    p.word(m.big, x, y + z * .72, z, color, align: align);
    var base = y + z * .72;
    for (final line in lines) {
      base += step;
      p.word(line, x, base, math.min(small, w / p.wide(line, body: true)), color,
          align: align, body: true);
    }
    return base + 8;
  }

  /// A scene's drawing, finished, filling [r].
  void picture(Moment m, Rect r, Color ground, {List<Color>? ramp}) {
    if (r.width < 40 || r.height < 40) return;
    final k = math.min(r.width / 390, r.height / 232);
    p.c.save();
    p.c.clipRect(r);
    p.at(r.left + (r.width - 390 * k) / 2, r.top, () {
      m.picture(ramp ?? rampOn(ground))(
          p, Stage(r.height / k, 99, ground, W.on(ground)));
    }, sx: k);
    p.c.restore();
  }

  /// A panel with a moment: words on the left and the drawing on the right, or
  /// under them when it is [tall]. Without a moment the lines run through it.
  void panel(Rect r, Color ground, Moment? m,
      {bool tall = false, double size = 44, double pad = 16, double wordsEnd = double.infinity}) {
    p.box(r.left, r.top, r.width, r.height + .5, 0, ground);
    if (m == null) {
      p.c.save();
      p.c.clipRect(r);
      p.ribbon(
          roundedTrack([Offset(r.left - 5, r.bottom - 53), Offset(r.right + 5, r.bottom - 53)], 1),
          cols: rampOn(ground), pitch: 6, ws: e.ws);
      p.c.restore();
      return;
    }
    final color = W.on(ground);
    if (tall) {
      final end = words(m, r.left + pad, r.top + pad, r.width - pad * 2, size, color);
      picture(m, Rect.fromLTRB(r.left + 6, math.max(end, r.top + 76), r.right - 6, r.bottom), ground);
      return;
    }
    final w = r.width * .5 - pad;
    words(m, r.left + pad, r.top + pad, w, size, color);
    picture(m, Rect.fromLTRB(r.left + pad + w + 8, r.top + 8, r.right - 8, math.min(r.bottom - 6, wordsEnd)), ground);
  }

  /// "kilometres run in 2026" in a box [w] by [h], on one line, or on two when
  /// that makes it larger.
  double head(double x, double y, double w, double h, Color color) {
    final s = story.cardLabel;
    double fit(List<String> l) => l
        .map((q) => w / math.max(.01, p.wide(q)))
        .fold(h / (l.length * .92 + .06), math.min);
    var lines = [s];
    if (s.contains(' ')) {
      final mid = s.length ~/ 2;
      final cut = [for (final m in ' '.allMatches(s)) m.start]
          .reduce((a, b) => (a - mid).abs() <= (b - mid).abs() ? a : b);
      final two = [s.substring(0, cut), s.substring(cut + 1)];
      if (fit(two) > fit(lines)) lines = two;
    }
    final z = fit(lines);
    for (final (i, q) in lines.indexed) {
      p.word(q, x, y + z * (.74 + i * .92), z, color);
    }
    return y + z * (lines.length * .92 + .03);
  }

  double numeral(double x, double y, double w, double h,
          {double stroke = .44,
          void Function(int, Strokes, DigitGrid)? ext,
          void Function(int, double)? place}) =>
      p.numeral(e.number, x, y, w, h,
          cols: e.cols, ws: e.ws, halo: e.ground, stroke: stroke, ext: ext, place: place);

  // ── layouts ────────────────────────────────────────────────────────────────

  static const _full = kWrapCardHeight + 5;

  /// The first digit runs down the page as a road and turns along the bottom.
  void road() {
    const slant = .17, foot = 646.0;
    double at(double x, double y) => x - slant * (y - 130);
    final g = digitGrids(e.number, 12, 38, 356, 172, stroke: .44), s = g.first.s;
    // Only a digit that ends at its bottom right can go on as the road.
    final own = '1479'.contains(e.number[0]);
    final lane = own ? g.first.r : 34 + s / 2;
    final edge = lane + s / 2 + 4;
    final a = moments.length > 1 ? 424.0 : 262.0;
    final colors = e.ground == W.yellow ? (W.sky, W.green) : (W.sky, W.blue);
    if (moments.length > 1) {
      p.poly(colors.$1, [Offset(at(edge, 262), 262), const Offset(400, 262), Offset(400, a), Offset(at(edge, a), a)]);
    }
    p.poly(colors.$2, [Offset(at(edge, a), a), Offset(400, a), const Offset(400, foot - 12), Offset(at(edge, foot - 12), foot - 12)]);
    void inside(Moment m, double y, double end, Color ground, double pictureTop,
        [double until = double.infinity]) {
      final x = math.max(at(edge, y), at(edge, end)) + 14;
      final w = (384 - x) * .52;
      words(m, x, y + 18, w, 44, W.on(ground), until: until);
      picture(m, Rect.fromLTRB(x + w + 6, pictureTop, 386, end), ground);
    }

    if (moments.length > 1) inside(moments[0], 262, 418, colors.$1, 272);
    if (moments.isNotEmpty) {
      inside(moments[moments.length > 1 ? 1 : 0], a, a + 204 - s * .5, colors.$2, a + 16, 518);
    }
    p.c.save();
    p.c.transform((Matrix4.identity()
          ..setEntry(0, 1, -slant)
          ..setEntry(0, 3, slant * 130))
        .storage);
    if (!own) {
      p.ribbon(roundedTrack([const Offset(-200, 236), Offset(lane, 236), Offset(lane, foot), const Offset(900, foot)], s * .62),
          cols: e.cols, pitch: math.min(s / 12, 2.6), ws: e.ws);
    }
    numeral(12, 38, 356, 172, ext: (i, strokes, g) {
      if (i == 0 && own) {
        final tail = strokes.last;
        if (e.number[0] == '9') {
          tail[tail.length - 2] = Offset(tail[tail.length - 2].dx, foot);
          tail.last = const Offset(900, foot);
        } else {
          tail.last = Offset(tail.last.dx, foot);
          tail.add(const Offset(900, foot));
        }
      }
      if (i > 0) runOff(e.number, i, strokes);
    });
    p.c.restore();
    head(math.max(116, at(edge, 222) + 10), 222, 374 - math.max(116, at(edge, 222) + 10), 38, ink);
    brand(at(edge, 526) + 14, 526, W.on(colors.$2), 40);
  }

  /// Everything rests on something: the number on the bar, the rest under it.
  void lift() {
    double f(double x, double sag, double base) =>
        base + sag * (1 - math.pow((x - 195) / 195, 2));
    void sagging(double sag, double base, Color c, double w) => p.ribbon(
        curveTrack((q) {
          final x = lerp(-20, 410, q);
          return Offset(x, f(x, sag, base));
        }),
        cols: [c], pitch: w, w: 1);
    void under(Color c, double sag, double base) => p.poly(c, [
          for (var x = -20.0; x <= 410; x += 10) Offset(x, f(x, sag, base)),
          const Offset(410, _full),
          const Offset(-20, _full),
        ]);
    numeral(14, 48, 362, 150, stroke: .46,
        place: (_, x) => p.c.translate(0, f(x, 22, 196) - 200),
        ext: (i, strokes, g) {
          for (final s in strokes) {
            for (var j = 0; j < s.length; j++) {
              if (s[j].dy > g.b + 1) s[j] = s[j].translate(0, 30);
            }
          }
        });
    under(e.ground, 22, 196);
    sagging(22, 196, ink, 13);
    head(24, 234, 342, 46, ink);
    panel(const Rect.fromLTRB(0, 284, 390, 432), W.blue, at(0));
    under(W.orange, 20, 404);
    final heat = ramp(const [W.yellow, W.white]);
    for (var i = 0; i < 12; i++) {
      sagging(20 - i * 1.4, 410 + i * 4.6, heat[i], 1 + 3.4 * e.ws[i]);
    }
    if (at(1) case final m?) {
      final z = math.min(34.0, 180 / p.wide(m.big));
      p.word(m.big, 24, 504, z, W.ink);
      final lines = _wrap(m.small, 160, 16).take(2).toList();
      for (final (i, q) in lines.indexed) {
        p.word(q, 366, 502 - (lines.length - 1 - i * 2) * 9, 16, W.ink, align: 1, body: true);
      }
    }
    p.box(0, 516, 390, _full - 516, 0, W.paper);
    brand(24, 524, W.ink);
    if (at(2) case final m?) {
      words(m, 238, 526, 136, 30, W.ink);
      picture(m, const Rect.fromLTRB(4, 580, 386, 700), W.paper);
    } else {
      p.ribbon(roundedTrack(const [Offset(-10, 636), Offset(400, 636)], 1),
          cols: Ramps.all, pitch: 7, ws: e.ws);
    }
  }

  /// The lead goes all the way through the walk.
  void lead() {
    p.box(60, 352, 340, 122, 0, W.green);
    p.box(60, 474, 340, _full - 474, 0, W.paper);
    final last = e.number.length - 1, own = hangsRight(e.number[last]);
    final g = digitGrids(e.number, 8, 40, 344, 158, stroke: .38), s = g.first.s;
    if (!own) {
      p.ribbon(roundedTrack([const Offset(420, 340), const Offset(46, 340), const Offset(46, 566)], s * .62),
          cols: e.cols, pitch: s / 12, ws: e.ws);
    }
    numeral(8, 40, 344, 158, stroke: .38, ext: (i, strokes, g) {
      if (i == last && own) {
        final tail = strokes.last;
        tail.last = Offset(tail.last.dx, 340);
        tail.addAll(const [Offset(46, 340), Offset(46, 566)]);
      }
    });
    drawClasp(p, 46, 566, s, ink);
    p.disc(46, 566 + s * 1.35 + 38, 42, ink);
    drawPaw(p, 46, 566 + s * 1.35 + 36, 28, e.ground, -12);
    final right = own ? g.last.r - s / 2 - 34 : 342.0;
    final y = head(24, 212, right, 44, ink);
    if (at(0) case final m?) words(m, 24, y + 8, right, 40, ink);
    const wide = Rect.fromLTRB(68, 356, 390, 470);
    if (at(1) case final m?) {
      words(m, 84, 374, 150, 44, W.ink);
      picture(m, Rect.fromLTRB(238, wide.top, 390, wide.bottom + 4), W.green);
    }
    if (at(2) case final m?) {
      words(m, 84, 488, 280, 36, W.ink);
      picture(m, const Rect.fromLTRB(232, 510, 390, 680), W.paper);
    }
    brand(84, 532, W.ink, 36);
  }

  /// Under the sheet, then a drawing in a circle for each moment.
  void sleep() {
    numeral(8, 34, 374, 176);
    Path wave(double y, int i) {
      final path = Path()..moveTo(-10, y + math.sin(-10 / 58 + i * .35) * 8);
      for (var x = -5.0; x <= 400; x += 5) {
        path.lineTo(x, y + math.sin(x / 58 + i * .35) * 8);
      }
      return path;
    }

    p.fillPath(
        wave(172, 0)
          ..lineTo(400, _full)
          ..lineTo(-10, _full)
          ..close(),
        ink);
    for (var i = 0; i < 4; i++) {
      p.strokePath(wave(181 + i * 9, i + 1), e.ground, 3 + 2 * e.ws[i]);
    }
    head(24, 222, 342, 46, W.ink);
    void round(Moment m, double x, double y, double r, Color ground) {
      p.disc(x, y, r, ground);
      p.c.save();
      p.c.clipPath(Path()..addOval(Rect.fromCircle(center: Offset(x, y), radius: r)));
      picture(m, Rect.fromCenter(center: Offset(x, y), width: r * 1.84, height: r * 1.72), ground);
      p.c.restore();
    }

    for (var i = 0; i < 8; i++) {
      p.strokePath(wave(594 + i * 14, i + 5), e.ground, 4 + 5 * e.ws[i + 4]);
    }
    if (at(0) case final m?) {
      round(m, 66, 384, 106, W.yellow);
      words(m, 200, 292, 176, 60, W.ink);
    }
    if (at(1) case final m?) {
      round(m, 384, 452, 86, W.pink);
      words(m, 184, 410, 108, 42, W.ink);
    }
    if (at(2) case final m?) {
      round(m, 322, 694, 122, W.green);
      words(m, 206, 514, 172, 36, W.ink, until: 572);
    }
    brand(24, 523, W.ink, 41);
  }

  /// The number's last stroke turns into a lane.
  void sports() {
    p.box(0, 452, 390, _full - 452, 0, W.yellow);
    final last = e.number.length - 1, own = '147'.contains(e.number[last]);
    e.marks.firstOrNull?.draw(p, 384, 170, 102, .5);
    numeral(-4, 34, 262, 176, stroke: .46, ext: (i, strokes, g) {
      if (i == last && last > 0 && own) {
        final tail = strokes.last;
        tail.last = Offset(tail.last.dx, 462);
        tail.add(const Offset(-60, 462));
      }
    });
    if (!own || last == 0) {
      p.ribbon(roundedTrack(const [Offset(-60, 452), Offset(450, 452)], 1), cols: e.cols, pitch: 3, ws: e.ws);
    }
    head(24, 220, 182, 38, ink);
    // The one-time sport on the left; the usual one next to its disc.
    final often = at(0), rare = at(1) ?? at(0);
    if (rare != null) {
      final y = words(rare, 24, 262, 182, 46, ink);
      picture(rare, Rect.fromLTRB(4, y, 208, 440), e.ground, ramp: Ramps.hotSky);
    }
    if (often != null && often != rare) words(often, 274, 296, 106, 32, ink);
    if (at(2) case final m?) words(m, 24, 500, 164, 40, W.ink);
    brand(204, 512, W.ink);
    for (final (i, m) in e.marks.skip(e.marks.length > 3 ? 1 : 0).take(3).indexed) {
      m.draw(p, 62 + i * 133, 636, 62);
    }
  }

  /// New people: the number's lines leave the page, come back in and lead past
  /// what they have done so far.
  void loop() {
    p.box(-99, 226, 455, 216, 62, W.yellow);
    p.ribbon(roundedTrack(const [Offset(-60, 226), Offset(356, 226), Offset(356, 442), Offset(-60, 442)], 62),
        cols: e.cols, pitch: 3.2, ws: e.ws);
    final one = e.number.length < 2;
    numeral(one ? 0 : 10, 30, one ? 170 : 216, 176, ext: (i, s, _) => bleedDigit(e.number, i, s));
    final x = one ? 186.0 : 238.0, w = 374 - x;
    // Its own two lines, unless three make it a good deal larger.
    double fit(List<String> l) => l.map((q) => w / p.wide(q)).fold(38.0, math.min);
    final own = e.label.split('\n'), three = _balance(own.join(' '), w, 38);
    final label = fit(own) >= fit(three) * .8 ? own : three;
    final z = label.map((q) => w / p.wide(q)).fold(one ? 38.0 : 34.0, math.min);
    final since = [..._wrap(story.since, w, 15.5), '${story.year}'];
    // All of it stands clear of the lines that come back in at 200.
    var y = math.min(120.0, 190 - since.length * 18 - (label.length - 1) * z);
    for (final q in label) {
      p.word(q, x, y, z, ink);
      y += z;
    }
    y += 4 - z;
    for (final q in since) {
      p.word(q, x, y += 18, 15.5, ink, body: true);
    }
    if (at(0) case final m?) {
      words(m, 24, 262, 160, 60, W.ink);
      picture(m, const Rect.fromLTRB(190, 300, 332, 422), W.yellow);
    }
    brand(24, 356, W.ink, 40);
    const room = Rect.fromLTRB(0, 464, 390, _full);
    if (moments.length > 2) {
      panel(Rect.fromLTRB(0, 464, 195, room.bottom), W.green, at(1), tall: true, size: 42);
      panel(Rect.fromLTRB(195, 464, 390, room.bottom), W.blue, at(2), tall: true, size: 42);
    } else {
      panel(room, W.blue, at(1), size: 58);
    }
  }

  /// One or two lines of about the same length.
  List<String> _balance(String s, double w, double max) {
    if (p.wide(s) * max <= w || !s.contains(' ')) return [s];
    final words = s.split(' ');
    var best = [s], least = double.infinity;
    for (var i = 1; i < words.length; i++) {
      for (var j = i; j <= words.length; j++) {
        final l = [words.sublist(0, i).join(' '), words.sublist(i, j).join(' '), words.sublist(j).join(' ')]
            .where((q) => q.isNotEmpty).toList();
        final widest = l.map(p.wide).reduce(math.max) + l.length * .35;
        if (widest < least) (best, least) = (l, widest);
      }
    }
    return best;
  }

  /// The last arm of the 3 turns back and carries on.
  void three() {
    p.box(46, 274, 344, 130, 0, W.sky);
    p.box(0, 404, 212, _full - 404, 0, W.blue);
    p.box(212, 404, 178, _full - 404, 0, W.yellow);
    numeral(30, 30, 190, 196, ext: (i, s, _) {
      s[0][0] = Offset(-300, s[0][0].dy);
      s[1][0] = Offset(-300, s[1][0].dy);
      s[1][3] = Offset(40, s[1][3].dy);
      s[1].addAll(const [Offset(40, 404), Offset(460, 404)]);
    });
    brand(226, 100, ink, 37);
    head(84, 230, 290, 42, ink);
    if (at(0) case final m?) {
      words(m, 84, 294, 140, 36, W.ink);
      picture(m, const Rect.fromLTRB(230, 278, 388, 384), W.sky);
    }
    panel(const Rect.fromLTRB(0, 426, 212, _full), W.blue, at(1), tall: true, size: 40);
    panel(const Rect.fromLTRB(212, 426, 390, _full), W.yellow, at(2), tall: true, size: 40, pad: 14);
  }
}

/// For the test that no word is hidden by what Stories draws on top.
const kWrapSafeBottom = _bottom;

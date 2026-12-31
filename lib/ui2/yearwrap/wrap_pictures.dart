// wrap_pictures.dart: the pictures of the year wrap. Each one counts something
// or reacts to a number, moves for two or three seconds and comes to rest.

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'wrap_pen.dart';
import 'wrap_things.dart';

/// A sport as a disc: its own drawing, or the app's icon on a plain disc.
class SportMark {
  final Token? token;
  final IconData icon;
  final Color color;
  const SportMark(this.token, this.icon, this.color);

  void draw(Pen p, double x, double y, double r, [double turn = 0]) {
    if (r <= 0) return;
    if (token case final t?) return drawToken(p, t, x, y, r, turn);
    p.disc(x, y, r, color);
    p.ring(x, y, r * .86, W.on(color), r * .05);
    final glyph = TextPainter(
      text: TextSpan(
          text: String.fromCharCode(icon.codePoint),
          style: TextStyle(
              fontFamily: icon.fontFamily,
              package: icon.fontPackage,
              fontSize: r * .95,
              height: 1,
              color: W.on(color))),
      textDirection: TextDirection.ltr,
    )..layout();
    p.at(x, y, () {
      glyph.paint(p.c, Offset(-glyph.width / 2, -glyph.height / 2));
    }, deg: turn * 180 / math.pi);
    glyph.dispose();
  }
}

double _max(Iterable<num> v) => v.fold<double>(0, (a, b) => math.max(a, b.toDouble()));

/// The size at which [s] is at most [w] wide, and never over [max].
double _fit(Pen p, String s, double w, double max, {bool body = false}) =>
    math.min(max, w / math.max(.01, p.wide(s, body: body)));

// ── the year as lanes ────────────────────────────────────────────────────────

/// Twelve lanes come round the bend, the longest month in front. [done] puts
/// the finish line across them.
Picture runIn({required List<Color> cols, required List<double> ws, bool done = false}) =>
    (p, o) {
      final pitch = math.min(20.0, o.h / 21);
      final r = math.max(12 * pitch * .9, 150.0), xe = 386 - 6 * pitch;
      final y = o.h - 6 * pitch + 8;
      final m = _max(ws);
      p.ribbon(roundedTrack([Offset(-60, y), Offset(xe, y), Offset(xe, -60)], r),
          cols: cols,
          pitch: pitch,
          ws: [for (final x in ws) x * .96],
          cap: StrokeCap.round,
          b: (i) =>
              easeOut(seg(o.t, .05 + (i % 4) * .05, 1.7)) *
              (done ? 1 : .56 + .36 * ws[i] / m - (11 - i) * .004));
      if (done) {
        final f = easeOut(seg(o.t, .9, 1.4));
        p.line(390 - 250 * f, o.h * .34, 390, o.h * .34, o.ink, 12);
      }
    };

/// How a lane in [race] is filled.
enum Lane { line, steps, coins }

/// One lane for each of [v]; the longest wins and shows [winner]. [label] is
/// the room for the names.
Picture race(
        {required List<num> v,
        required List<Color> cols,
        required List<String> labels,
        required String winner,
        Lane look = Lane.line,
        double label = 44}) =>
    (p, o) {
      final sc = math.min(o.text, look == Lane.line ? 2.0 : 1.35);
      final n = v.length, rh = (o.h - 24) / n, m = _max(v);
      if (m == 0) return;
      final best = v.indexWhere((x) => x == m);
      final fs = math.min(17.0, rh * .52) * sc;
      final x0 = 24 + label * sc, start = x0 + rh * .33;
      for (var i = 0; i < n; i++) {
        final y = rh * (i + .5), full = v[i] / m * (346 - x0);
        final k = easeOut(seg(o.t, .05 + (i == best ? 0 : .02 * i), i == best ? 2.1 : 1.5));
        final win = i == best && o.t > 1.9;
        p.word(labels[i], 20, y + fs * .36,
            _fit(p, labels[i], label * sc, fs, body: true), o.ink, body: true);
        if (v[i] == 0) {
          p.line(x0, y, 370, y, o.ink, 1.4);
          continue;
        }
        final c = win ? o.ink : cols[i];
        if (look != Lane.line) {
          final coins = look == Lane.coins;
          // A coin is one time, unless there are more times than fit.
          final top = coins ? math.min(60.0, m) : 22.0;
          // Times first: 7 / 25 * 25 is a hair over 7, one coin too many.
          final q = v[i] * top / m * k;
          final cw = ((coins ? 338 - rh * .6 : 372) - x0 - 8) / top;
          for (var j = 0; j < q; j++) {
            final x = x0 + 8 + j * cw;
            if (coins) {
              p.disc(x + rh * .28, y, rh * .31, o.ground);
              p.disc(x + rh * .28, y, rh * .28, c);
            } else {
              p.box(x, y + (j.isOdd ? 1 : -1) * rh * .2 - rh * .15, cw * 1.45,
                  rh * .3, rh * .15, c);
            }
          }
          if (win && coins) {
            p.word(winner, 370, y + fs * .36, fs, o.ink, align: 1, body: true);
          }
          continue;
        }
        final x = start + math.max(0, full - rh * .66) * k;
        p.line(x0, y, x, y, cols[i], rh * .66);
        p.disc(x, y, rh * .33, c);
        if (win) {
          p.word(winner, x0 + 12, y + fs * .36, fs, W.on(cols[i]), body: true);
        }
      }
    };

/// Laps, counted in the middle of the track.
Picture track(
        {required List<Color> cols,
        required List<double> ws,
        required int laps,
        required String Function(int) number}) =>
    (p, o) {
      final wide = o.h < 330, pitch = math.min(9.0, o.h / 46);
      final r = wide
          ? o.h / 2 - pitch * 6 - 4
          : math.min(191 - pitch * 6, (o.h - 60) / 2 - pitch * 6);
      final straight = wide ? 374 - 2 * r - 12 * pitch : o.h - 8 - 2 * r - 12 * pitch;
      final c = math.pi * r, total = 2 * straight + 2 * c, half = straight / 2;
      final line = curveTrack((s) {
        var q = (s * 1.003 * total) % total;
        if (q < straight) return Offset(half - q, -r);
        q -= straight;
        if (q < c) {
          final a = -math.pi / 2 - q / r;
          return Offset(-half + math.cos(a) * r, math.sin(a) * r);
        }
        q -= c;
        if (q < straight) return Offset(-half + q, r);
        q -= straight;
        final a = math.pi / 2 - q / r;
        return Offset(half + math.cos(a) * r, math.sin(a) * r);
      }, 240);
      p.at(
          195,
          o.h / 2,
          () => p.ribbon(line,
              cols: cols,
              pitch: pitch,
              ws: ws,
              b: (i) => easeOut(seg(o.t, .1, 2.1 - i * .05))),
          deg: wide ? 0 : -90);
      final room = 2 * r - 12 * pitch;
      final z = math.min(room * .8,
          (room + (wide ? straight * .7 : 0) - 22) / p.wide(number(laps)));
      p.word(number((laps * easeOut(seg(o.t, .2, 2))).round()), 195,
          o.h / 2 + z * .35, z, o.ink, align: 0);
    };

/// The shape of one real route: a few points, y down, in any unit.
Picture routeLine({required List<Offset> points, required List<Color> cols}) => (p, o) {
      final box = points.skip(1).fold(points.first & Size.zero,
          (Rect r, q) => r.expandToInclude(q & Size.zero));
      final pitch = math.min(4.6, o.h / 75), edge = pitch * 6 + 14;
      final scale = math.min((390 - edge * 2) / math.max(1e-9, box.width),
          (o.h - edge * 2) / math.max(1e-9, box.height));
      final t = roundedTrack([
        for (final q in points)
          Offset(195, o.h / 2) + (q - box.center) * scale,
      ], math.min(60, o.h * .16));
      final k = easeInOut(seg(o.t, .2, 2.2));
      p.ribbon(t,
          cols: cols,
          pitch: pitch,
          w: .74,
          b: (i) => clamp(k * 1.1 - i * .008));
      final a = t.p.first, z = t.p.last;
      p.disc(a.x, a.y, 17 * easeBack(seg(o.t, .1, .4)), o.ink);
      if (k > .98) {
        p.disc(z.x, z.y, 30 * easeBack(seg(o.t, 2, 2.4)), o.ink);
        p.disc(z.x, z.y, 13, o.ground);
      }
    };

/// Ten seconds of heartbeats for each month that has them.
Picture pulse(
        {required List<int?> rhr,
        required List<String> labels,
        required List<Color> cols}) =>
    (p, o) {
      final sc = math.min(o.text, 1.4);
      var some = [
        for (var i = 0; i < 12; i++)
          if (rhr[i] != null) i,
      ];
      final keep = ((o.h - 34) / (26 * sc * .9)).floor();
      if (some.length > keep) {
        final last = some.length - 1, n = math.max(2, math.min(keep, 4));
        some = {for (var j = 0; j < n; j++) some[(j * last / (n - 1)).round()]}.toList();
      }
      final rh = math.min(70.0, (o.h - 34) / some.length);
      for (final (r, i) in some.indexed) {
        final beats = rhr[i]!, n = beats / 6, y = rh * (r + .78);
        final k = easeOut(seg(o.t, .1 + i * .05, 1.5 + i * .05));
        final x0 = 20 + 42 * sc, wide = 370 - 34 * sc - x0;
        final fs = math.min(15 * sc, rh * .6);
        p.word(labels[i], 20, y, _fit(p, labels[i], 40 * sc, fs, body: true), o.ink,
            body: true);
        final beat = Path()..moveTo(x0, y);
        for (var j = 0; j <= 300 * k; j++) {
          final f = (j / 300 * n) % 1;
          var v = 0.0;
          if (f > .36 && f < .64) {
            final z = (f - .36) / .28;
            v = z < .2
                ? -z / .2 * .18
                : z < .45
                    ? lerp(-.18, 1, (z - .2) / .25)
                    : z < .7
                        ? lerp(1, -.3, (z - .45) / .25)
                        : lerp(-.3, 0, (z - .7) / .3);
          }
          beat.lineTo(x0 + j / 300 * wide, y - v * rh * .72);
        }
        p.strokePath(beat, cols[i], math.min(5, rh * .13));
        if (k > .97) {
          p.word('$beats', 370, y, math.min(17 * sc, rh * .62), o.ink,
              align: 1, body: true);
        }
      }
    };

// ── lifting ──────────────────────────────────────────────────────────────────

/// A bar loaded with twelve months. It whips when it leaves the floor; [down]
/// sets it back.
Picture loadedBar({required List<Color> cols, required List<num> v, bool down = false}) =>
    (p, o) {
      final m = math.max(1e-9, _max(v)), floor = o.h - 14, big = math.min(o.h * .62, 330.0);
      final r = big / 2;
      final q = down
          ? 1 - math.pow(seg(o.t, .25, .6), 2).toDouble()
          : easeOut(seg(o.t, .35, 1.3));
      final whip = down
          ? q * 22
          : math.sin(seg(o.t, .3, .75) * math.pi) * 30 + 22 * q;
      final hit = down ? math.sin(seg(o.t, .6, .95) * math.pi) * 8 : 0;
      final y = floor - 4 - r - o.h * .3 * q - hit;
      double f(double x) => y + whip * (math.pow((x - 195) / 195, 2) - .55);
      p.line(0, floor, 390, floor, o.ink, 8);
      p.ribbon(curveTrack((s) {
        final x = lerp(-10, 400, s);
        return Offset(x, f(x));
      }), cols: [o.ink], pitch: 13, w: 1);
      const th = 21.0;
      for (var i = 0; i < 6; i++) {
        for (final s in const [-1, 1]) {
          final j = s < 0 ? 5 - i : 6 + i, h = big * v[j] / m;
          final x = 195 + s * (58 + i * (th + 2) + th / 2);
          p.box(x - th / 2, f(x) - h / 2, th, h, 7, cols[j]);
        }
      }
      for (final s in const [-1, 1]) {
        final x = 195.0 + s * 50;
        p.box(x - 6, f(x) - 17, 12, 34, 3, o.ink);
      }
    };

/// One bar in [plates]: when, how much, and what hangs on each side, heaviest
/// first.
typedef BarRow = ({String when, String load, List<double> side});

/// Two bars with their real plates: the first good one and the best one.
Picture plates({required List<BarRow> rows}) => (p, o) {
      final heavy = rows.expand((r) => r.side).fold(1.0, math.max);
      for (final (r, row) in rows.indexed) {
        final big = r == rows.length - 1;
        final y0 = (big ? .66 : .2) * o.h;
        final full = big ? math.min(o.h * .5, 240.0) : math.min(o.h * .26, 125.0);
        final k = easeOut(seg(o.t, .1 + r * .5, .7 + r * .5));
        final sag = big ? 16.0 : 4.0, y = lerp(r == 0 ? -160 : o.h + 160, y0, k);
        double f(double x) => y + sag * (math.pow((x - 195) / 195, 2) - .4);
        p.ribbon(curveTrack((s) {
          final x = lerp(big ? -10 : 52, big ? 400 : 338, s);
          return Offset(x, f(x));
        }), cols: [o.ink], pitch: big ? 11 : 8, w: 1);
        var a = big ? 62.0 : 52.0;
        for (final (i, plate) in row.side.indexed) {
          final part = plate / heavy;
          final t = lerp(10, 27, math.sqrt(part)) * (big ? 1.12 : .8);
          final h = full * lerp(.3, 1, math.pow(part, .8).toDouble());
          final kk = easeOut(seg(o.t, .5 + r * .5 + i * .12, .8 + r * .5 + i * .12));
          final c = [W.orange, W.yellow, W.sky, W.green, W.pink][
              math.min(4, ((1 - part) * 5).floor())];
          for (final s in const [-1, 1]) {
            final x = 195 + s * (a + t / 2 + (1 - kk) * 220);
            p.box(x - t / 2, f(x) - h / 2, t, h, 5, c);
            if (part > .3) {
              final label = plate == plate.roundToDouble() ? '${plate.round()}' : '$plate';
              p.at(x, f(x), () => p.word(label, 0, t * .22, t * .62, W.on(c), align: 0, body: true),
                  deg: -90);
            }
          }
          a += t + 3;
        }
        final sc = math.min(o.text, 1.3);
        p.word(row.when, 195, y - (big ? 22 : 15), (big ? 17 : 15) * sc, o.ink,
            align: 0, body: true);
        p.word(row.load, 195, y + (big ? 46 : 32), big ? 34 : 22, o.ink, align: 0);
      }
    };

/// An empty bar on its hooks.
Picture emptyBar() => (p, o) {
      final y = o.h * .42, k = easeOut(seg(o.t, .2, .8));
      final d = math.sin(seg(o.t, .7, 1.1) * math.pi) * 7, at = lerp(-60, y, k);
      for (final x in const [78.0, 312.0]) {
        p.box(x - 10, y - 70, 20, o.h - y + 80, 3, o.ink);
        p.box(x - 24, y + 7, 34, 11, 3, o.ink);
        p.box(x - 24, y - 16, 10, 30, 3, o.ink);
      }
      p.box(-10, o.h - 16, 410, 8, 0, o.ink);
      p.ribbon(
          curveTrack((s) => Offset(lerp(-10, 400, s), at + d * math.sin(s * math.pi))),
          cols: const [W.white],
          pitch: 14,
          w: 1);
      for (var i = 0; i < 26; i++) {
        final x = 130.0 + i * 5;
        p.line(x, at - 7 + d, x + 4, at + 7 + d, o.ground, 1.2);
      }
    };

/// A weight comes down on twelve lines. With [gap] it stops short of the last.
Picture press({required List<Color> cols, required List<double> ws, bool gap = false}) =>
    (p, o) {
      final top = o.h * .42, pitch = (o.h - top - 26) / 12, r = math.min(118.0, o.h * .24);
      final q = math.pow(seg(o.t, .25, .75), 2).toDouble();
      final d = o.t < .75 ? 0.0 : easeOut(seg(o.t, .75, 1.25));
      double sag(int i) =>
          math.min(r * .95, pitch * 7) * d * math.pow(1 - i / 13, 1.15);
      for (var i = 0; i < 12; i++) {
        final y = top + pitch * (i + .5);
        final t = curveTrack((s) => Offset(lerp(-10, 400, s),
            y + sag(i) * math.exp(-math.pow((s - .5) / .27, 2).toDouble())));
        if (gap && i == 0) {
          for (var j = 0; j + 1 < t.p.length; j += 3) {
            p.line(t.p[j].x, t.p[j].y, t.p[j + 1].x, t.p[j + 1].y, o.ink, 3);
          }
        } else {
          p.ribbon(t, cols: [cols[i]], pitch: pitch, w: .36 + .6 * ws[11 - i]);
        }
      }
      final y = lerp(-r * 2, top + sag(0) - r - (gap ? 2 : 0), q);
      p.disc(195, y, r, o.ink);
      p.ring(195, y, r * .8, o.ground, 3);
      p.disc(195, y, r * .13, o.ground);
    };

/// One plate for each workout, stacked by weekday.
Picture weekStacks(
        {required List<int> v, required List<Color> cols, required List<String> labels}) =>
    (p, o) {
      final sc = math.min(o.text, 1.5), m = _max(v);
      const cw = 350 / 7;
      final b = o.h - 26 - 14 * sc, ph = (b - 34 * sc) / math.max(1, m);
      final n = m * easeOut(seg(o.t, .1, 1.9));
      for (final (i, x) in v.indexed) {
        final cx = 20 + cw * (i + .5), g = math.min(x.toDouble(), n);
        for (var j = 0; j < g; j++) {
          p.box(cx - 20 + ((j * 7 + i * 3) % 5) - 2,
              b - ph * (j + 1) + lerp(-60, 0, clamp(g - j)), 40, ph * .78,
              math.min(3, ph * .35), x == m ? o.ink : cols[(j * 5) % 12]);
        }
        p.word(labels[i], cx, b + 16 + 7 * sc,
            _fit(p, labels[i], cw - 6, 15 * math.min(sc, 1.4), body: true), o.ink,
            align: 0, body: true);
        if (n >= x) {
          p.word('$x', cx, b - ph * x - 8, 18 * sc, o.ink, align: 0, body: true);
        }
      }
    };

/// A plate, and how much of the turn was rest: [part], 0 to 1.
Picture restRing(
        {required List<Color> cols, required double part, required List<double> ws}) =>
    (p, o) {
      final big = math.min(172.0, o.h / 2 - 6), y = o.h / 2, step = big * .058;
      final k = easeInOut(seg(o.t, .3, 2));
      for (var i = 0; i < 12; i++) {
        final r = big - step * (i + .5);
        p.ring(195, y, r, o.ink, 1.3);
        p.arc(195, y, r, -math.pi / 2, -math.pi / 2 + math.pi * 2 * part * k,
            cols[i], step * (.45 + .5 * ws[i]));
      }
      p.disc(195, y, big * .2, o.ink);
    };

// ── sleep ────────────────────────────────────────────────────────────────────

/// A year goes to bed under twelve blankets. [say] lies in it; [up] sits up
/// again. [empty] nights float over a made bed instead.
Picture bed(
        {required List<Color> cols,
        required List<double> ws,
        String say = '',
        bool up = false,
        int empty = 0}) =>
    (p, o) {
      final hh = math.min(o.h * .62, 300.0), b = o.h - hh * .24 - 8;
      final frame = hh * .12, pillow = hh * .2;
      final k = empty > 0 ? 1.0 : easeOut(seg(o.t, .5, 1.7));
      var cap = 0.0;
      if (empty > 0) {
        final r = math.min(math.min(52.0, (b - hh * .4) / 2.6), 160 / empty);
        for (var i = 0; i < empty; i++) {
          p.disc(195 + (i - (empty - 1) / 2) * r * 2.35, (b - hh * .38) / 2,
              r * easeOut(seg(o.t, .2 + i * .3, .6 + i * .3)),
              i.isOdd ? W.yellow : W.white);
        }
        p.box(24, b - pillow, 96, pillow, pillow * .42, cols[11]);
      } else {
        final z = math.min(o.h * .72, 344 / p.wide(say));
        cap = z * .7;
        final r = up ? easeOut(seg(o.t, 1.1, 1.7)) : 0.0;
        p.c.save();
        p.c.clipRect(Rect.fromLTRB(0, -60, 390, b));
        p.word(say, 195,
            b - (up ? lerp(-cap * .75, cap * .42, r) : lerp(cap * .3, -2, k)), z,
            o.ink, align: 0);
        p.c.restore();
      }
      final top = empty > 0 ? hh * .26 : (up ? cap * .62 : cap * .38);
      final x0 = empty > 0 ? 104.0 : 18.0, x1 = lerp(x0, 372, k), ph = top / 12;
      final amp = empty > 0 ? 0.0 : hh * .022;
      for (var i = 0; i < 12; i++) {
        final y = b - top + ph * (i + .5);
        final q = [
          for (var x = x0; x <= x1 + .1; x += 6)
            Offset(x, y + math.sin(x / 34 + i * .35) * amp * (1 - i / 12)),
        ];
        if (q.length < 2) continue;
        if (i == 0) {
          p.poly(o.ground, [
            Offset(x0, b),
            for (final a in q) a.translate(0, -ph * .5),
            Offset(q.last.dx, b),
          ]);
        }
        p.strokePath(Path()..addPolygon(q, false), cols[11 - i], ph * (.42 + .5 * ws[i]));
      }
      p.box(8, b, 374, frame, 4, o.ink);
      p.box(18, b + frame - 2, 14, hh * .12 + 4, 0, o.ink);
      p.box(358, b + frame - 2, 14, hh * .12 + 4, 0, o.ink);
    };

/// Twelve clock hands, one a month, that all point at nearly the same minute.
/// [at] is minutes past twelve; a month without nights is null.
Picture clockHands({required List<int?> at, required List<Color> cols}) => (p, o) {
      final r = math.min(172.0, o.h / 2 - 14), y = o.h / 2;
      final k = easeOut(seg(o.t, .2, 1.9));
      _dial(p, o, r, .88);
      for (final (i, m) in at.indexed) {
        if (m == null) continue;
        final a = rad(lerp(i * 30 - 90, m / 720 * 360 - 90, k));
        p.line(195, y, 195 + math.cos(a) * r * .8, y + math.sin(a) * r * .8, cols[i], 9);
      }
      p.disc(195, y, 22, o.ink);
    };

void _dial(Pen p, Stage o, double r, double inner) {
  final y = o.h / 2;
  for (var i = 0; i < 12; i++) {
    final c = math.cos(rad(i * 30)), s = math.sin(rad(i * 30));
    p.line(195 + c * r * inner, y + s * r * inner, 195 + c * r, y + s * r, o.ink,
        i % 3 == 0 ? 11 : 5);
  }
}

/// One night on a clock, from falling asleep to waking, in minutes past twelve.
Picture nightClock({required int from, required int to, required List<Color> cols}) =>
    (p, o) {
      final r = math.min(178.0, o.h / 2 - 12), y = o.h / 2, step = r * .05;
      double a(num m) => rad(m / 720 * 360 - 90);
      final end = a(lerp(from.toDouble(), to.toDouble(), easeInOut(seg(o.t, .2, 2))));
      _dial(p, o, r, .93);
      for (var i = 0; i < 12; i++) {
        p.arc(195, y, r * .86 - i * step, a(from), end, cols[i], step * .78);
      }
      p.line(195, y, 195 + math.cos(end) * r * .86, y + math.sin(end) * r * .86,
          o.ink, 11, cap: StrokeCap.round);
      p.disc(195, y, 20, o.ink);
    };

/// A slab for each month's sleep; the pile gives a little when one lands.
Picture sleepPile({required List<num> v, required List<Color> cols}) => (p, o) {
      final m = math.max(1e-9, _max(v)), n = v.length;
      final ph = math.min(44.0, (o.h - 14) / n), b = o.h - 6;
      for (final (i, x) in v.indexed) {
        if (x == 0) continue;
        final s = .1 + i * .11, q = math.pow(seg(o.t, s, s + .3), 2).toDouble();
        if (q == 0) continue;
        var later = 0.0;
        for (var j = i + 1; j < math.min(n, i + 3); j++) {
          later += math.sin(seg(o.t, .4 + j * .11, .58 + j * .11) * math.pi);
        }
        final sq = ph * (1 - .12 * later), w = 318 * (x / m), y = b - ph * (i + 1);
        final dx = ((i * 29) % 22) - 11.0;
        p.box(195 - w / 2 + dx - later * 3, lerp(y - 200, y + (ph - sq), q) + 1.5,
            w + later * 6, sq - 3, ph * .45, cols[i]);
      }
    };

/// The best morning: a sun of twelve rings with its score, [say], in it.
Picture sunrise({required List<Color> cols, required List<double> ws, String say = ''}) =>
    (p, o) {
      final big = math.min(215.0, o.h * .5);
      final y = lerp(o.h + big, o.h * .54, easeOut(seg(o.t, .1, 1.5)));
      for (var i = 0; i < 12; i++) {
        final r = big * (1 - i * .05);
        p.disc(195, y, r, o.ground);
        p.ring(195, y, r - big * .025, cols[i], big * .05 * (.3 + .65 * ws[i]));
      }
      p.disc(195, y, big * .4, cols[11]);
      p.word(say, 195, y + big * .17, big * .5, o.ink, align: 0);
    };

/// One breath in, one breath out.
Picture breath({required List<Color> cols, required List<double> ws}) => (p, o) {
      final y = o.h * .5, big = math.min(250.0, o.h * .52);
      final b = o.t >= 4
          ? .8
          : o.t < 2
              ? easeInOut(o.t / 2)
              : lerp(1, .8, easeInOut((o.t - 2) / 2));
      for (var i = 0; i < 12; i++) {
        p.ring(195, y, 34 + (big - 34) * ((i + 1) / 12) * (.3 + .7 * b), cols[i],
            big / 22 * (.4 + .6 * ws[i]) * (.6 + .4 * b));
      }
      p.disc(195, y, 20 + 24 * b, o.ink);
    };

/// A moon for each day asleep, waxing to full.
Picture moons({required int n, required List<Color> cols}) => (p, o) {
      if (n < 1) return;
      final c = n < 7 ? math.min(n, 2 + (n > 4 ? 1 : 0)) : math.max(4, math.sqrt(n * 350 / o.h).ceil());
      final rows = (n / c).ceil(), cw = 350 / c, rh = o.h / rows;
      final r = math.min(cw, rh) * .43;
      for (var i = 0; i < n; i++) {
        final x = 20 + cw * (i % c + .5), y = rh * (i ~/ c + .5);
        final s = .1 + math.min(i * .09, 1.8 * i / n);
        final k = easeOut(seg(o.t, s, s + .5)), f = (i + 1) / n * k;
        if (k == 0) continue;
        p.disc(x, y, r, mix(o.ground, W.white, .16));
        final edge = (1 - 2 * f).abs() * r;
        final lit = Path()
          ..addArc(Rect.fromCircle(center: Offset(x, y), radius: r), -math.pi / 2, math.pi)
          ..arcTo(Rect.fromCenter(center: Offset(x, y), width: edge * 2, height: r * 2),
              math.pi / 2, f <= .5 ? -math.pi : math.pi, false)
          ..close();
        p.fillPath(lit, cols[((i + 1) / n * 11).round()]);
      }
    };

// ── walking ──────────────────────────────────────────────────────────────────

/// Left, right. Treads as deep as the month. [done] steps over the line.
Picture soles({required List<Color> cols, required List<double> ws, bool done = false}) =>
    (p, o) {
      final len = o.h * (done ? .42 : .76);
      if (done) {
        p.line(0, o.h * .555, 390 * easeOut(seg(o.t, .4, .8)), o.h * .555, o.ink, 12);
      }
      for (final (x, y, deg, flip, t) in [
        (done ? 118.0 : 112.0, done ? o.h * .79 : o.h * .61, -9.0, -1.0, .15),
        (done ? 256.0 : 284.0, done ? o.h * .32 : o.h * .51, 7.0, 1.0, .75),
      ]) {
        final q = seg(o.t, t, t + .22);
        if (q == 0) continue;
        p.at(
            x,
            y,
            () => drawSole(p, 0, 0, len, deg, flip,
                cols: cols, ws: [for (final w in ws) w * .98], base: W.ink),
            sx: lerp(1.22, 1, easeOut(q)));
      }
    };

/// One shoe print for each of [n].
Picture prints({required List<Color> cols, required int n}) => (p, o) {
      if (n < 1) return;
      final t = roundedTrack([
        Offset(36, o.h + 10),
        Offset(36, o.h * .62),
        Offset(345, o.h * .62),
        Offset(345, o.h * .2),
        Offset(110, o.h * .2),
        const Offset(110, -90),
      ], math.min(110, o.h * .2));
      final len = math.min(t.length / n * 1.75, 78.0), k = seg(o.t, .1, 2.3);
      const treads = [1.1, 1.1, .25, 1.1, 1.1, .25, 1.1, 0.0, 0.0, 1.1, 1.1, 1.1];
      for (var i = 0; i < n * k; i++) {
        final s = t.at((i + .5) / n * t.length), d = i.isOdd ? 1.0 : -1.0;
        drawSole(p, s.x + s.nx * len * .36 * d, s.y + s.ny * len * .36 * d,
            len * 1.12, math.atan2(s.ny, s.nx) * 180 / math.pi, d,
            cols: List.filled(12, cols[(i / n * 12).floor()]), ws: treads);
      }
    };

/// A staircase and a flag.
Picture stairs({required List<Color> cols, required List<double> ws}) => (p, o) {
      const n = 6, sw = 62.0;
      final sh = (o.h - 140) / n, y0 = o.h + 4, rise = sh / 2.4;
      for (var i = 0; i < n; i++) {
        final h = (i + 1) * sh * easeOut(seg(o.t, .1 + i * .16, .5 + i * .16));
        final x = i * sw - (i == 0 ? 10 : 0);
        final w = i == n - 1 ? 100.0 : sw - 3 + (i == 0 ? 10 : 0);
        for (var j = 0; j < 40; j++) {
          final y = y0 - h + rise * (j + .5);
          if (y > y0) break;
          p.line(x, y, x + w, y, cols[math.min(11, j)], rise * (.4 + .5 * ws[j % 12]));
        }
      }
      final f = easeOut(seg(o.t, 1.3, 1.6)), g = easeOut(seg(o.t, 1.55, 2));
      const x = 352.0;
      final y = y0 - n * sh;
      p.box(x - 4, y - 112 * f, 8, 112 * f, 2, o.ink);
      if (g > 0) {
        p.poly(W.red, [Offset(x, y - 112), Offset(x - 78 * g, y - 86), Offset(x, y - 60)]);
      }
    };

/// One paw for each dog walk.
Picture paws({required int n, required List<Color> cols}) => (p, o) {
      if (n < 1) return;
      var c = 9;
      while (c < 24 && o.h / (n / c).ceil() < 350 / c * .98) {
        c++;
      }
      final rows = (n / c).ceil(), cw = 350 / c, rh = o.h / rows;
      final k = n * seg(o.t, .1, 2.1);
      for (var i = 0; i < k; i++) {
        drawPaw(p, 20 + cw * (i % c + .5), rh * (i ~/ c + .5), math.min(cw, rh) * .46,
            i == n - 1 ? o.ink : cols[(i / n * 12).floor()], ((i * 37) % 5 - 2) * 9);
      }
    };

/// The lead, on its hook.
Picture leadOnHook({required List<Color> cols, required List<double> ws}) => (p, o) {
      final pitch = math.min(6.0, o.h / 75), s = pitch * 12;
      final xa = 195 - s * .95, xb = 195 + s * .95, k = easeOut(seg(o.t, .2, 1.6));
      const y = 46.0;
      p.ribbon(
          roundedTrack([
            Offset(xa, o.h * .68),
            Offset(xa, y),
            Offset(xb, y),
            Offset(xb, o.h * .5),
          ], s * .95),
          cols: cols,
          pitch: pitch,
          ws: ws,
          b: (_) => k);
      if (k > .98) {
        drawClasp(p, xa, o.h * .68, s, o.ink);
        final h = o.h * .5;
        p.frame(xb - s * .62, h + s * .2, s * 1.24, o.h * .34, s * .62, cols[8], s * .34);
        p.box(xb - s * .62, h - 4, s * 1.24, s * .42, s * .1, o.ink);
      }
      p.disc(195, y + s * .62, s * .42, o.ink);
    };

/// A chair that has already given in.
Picture chair({required List<Color> cols}) => (p, o) {
      final u = math.min(o.h / 3.3, 128.0), floor = o.h - 18, sy = floor - u * .86;
      const x = 204.0;
      final n = easeOut(seg(o.t, 1, 1.6)), a = rad(lerp(84, 58, n));
      final back = u * 2.05, s = u * .078, bx = x - u * .62;
      p.line(0, floor, 390, floor, o.ink, 8);
      p.line(x - u * .35, sy + u * .3, x - u * .6, floor, o.ink, 12);
      p.line(x + u * .85, sy + u * .3, x + u * 1.05, floor, o.ink, 12);
      p.ribbon(
          roundedTrack([
            Offset(bx - math.cos(a) * back, sy - math.sin(a) * back),
            Offset(bx, sy),
            Offset(x + u * 1.3, lerp(sy, sy - u * .12, n)),
          ], u * .62),
          cols: cols.reversed.toList(),
          pitch: s,
          w: .86,
          b: (_) => easeOut(seg(o.t, .05, .9)));
      final k = easeOut(seg(o.t, .7, 1));
      if (k > 0) {
        p.at(
            bx - math.cos(a) * back * .74,
            sy - math.sin(a) * back * .74,
            () => p.box(-u * .36, -u * .79 - (1 - k) * 90, u * .72, u * .32, u * .15, o.ink),
            deg: a * 180 / math.pi);
      }
    };

/// The first one and the latest one, drawn to the same scale.
Picture grown(
        {required double part,
        required String first,
        required String latest,
        required List<Color> cols}) =>
    (p, o) {
      final sc = math.min(o.text, 1.6), pitch = math.min(6.0, o.h / 70);
      final t = roundedTrack([
        Offset(20, o.h * .22),
        Offset(330, o.h * .22),
        Offset(330, o.h * .46),
        Offset(60, o.h * .46),
        Offset(60, o.h * .7),
        Offset(340, o.h * .7),
      ], pitch * 8);
      final k = easeOut(seg(o.t, .9, 2.6)), ka = easeOut(seg(o.t, .1, .8));
      p.ribbon(t,
          cols: List.filled(12, W.ink.withValues(alpha: .14)), pitch: pitch, w: .3);
      p.ribbon(t, cols: cols, pitch: pitch, w: .86, b: (_) => math.max(ka * part, k));
      final m = t.at(part * t.length);
      p.disc(m.x, m.y, pitch * 6.6, o.ink);
      p.disc(m.x, m.y, pitch * 2.6, o.ground);
      p.word(first, 20, o.h * .22 - pitch * 9, 17 * sc, o.ink, body: true);
      if (k > .98) {
        p.disc(334, o.h * .7, pitch * 6.6, o.ink);
        p.disc(334, o.h * .7, pitch * 2.6, o.ground);
        p.word(latest, 370, o.h * .7 + pitch * 9 + 17 * sc, 17 * sc, o.ink,
            align: 1, body: true);
      }
    };

// ── every sport ──────────────────────────────────────────────────────────────

/// Big cuts between sports; the last one stays and turns once.
Picture shuffle({required List<SportMark> marks}) => (p, o) {
      final list = [for (var i = 0; i < 9; i++) marks[(i + 1) % marks.length], marks.first];
      final i = math.min(9, (o.t / .19).floor());
      final z = 1 + .05 * (1 - easeOut(seg(o.t, i * .19, i * .19 + .2)));
      list[i].draw(p, 195, o.h / 2, math.min(182.0, o.h / 2 - 4) * z,
          i == 9 ? easeInOut(seg(o.t, 1.75, 2.9)) * math.pi * 2 : i * .4);
    };

/// A disc for each sport. [next] leaves an empty place with that number.
Picture tokens({required List<SportMark> marks, String? next}) => (p, o) {
      final n = marks.length + (next == null ? 0 : 1);
      // Rows of four and three in turn, unless there is a place to leave open.
      var c = math.min(4, math.max(2, n));
      while (o.h / (n / (c - (next == null ? .5 : 0))).ceil() < 350 / c * .8) {
        c++;
      }
      final spots = <(double, double)>[];
      if (next == null) {
        for (var row = 0; spots.length < n; row++) {
          for (var i = 0; i < c - row % 2 && spots.length < n; i++) {
            spots.add((i + (row % 2) / 2, row.toDouble()));
          }
        }
      } else {
        for (var i = 0; i < n; i++) {
          spots.add(((i % c).toDouble(), (i ~/ c).toDouble()));
        }
      }
      final cw = 350 / c, rh = o.h / (spots.last.$2 + 1), r = math.min(cw, rh) * .44;
      final gap = math.min(.09, 1.3 / n);
      for (final (i, m) in marks.indexed) {
        final k = easeOut(seg(o.t, .1 + i * gap, .35 + i * gap));
        if (k > 0) {
          m.draw(p, 20 + cw * (spots[i].$1 + .5), rh * (spots[i].$2 + .5),
              r * lerp(.8, 1, k), (1 - k) * -1.2);
        }
      }
      if (next != null) {
        final k = easeOut(seg(o.t, 1.6, 2));
        final x = 20 + cw * (spots.last.$1 + .5), y = rh * (spots.last.$2 + .5);
        if (k > 0) {
          for (var i = 0; i < 24; i += 2) {
            p.arc(x, y, r - 1.5, rad(i * 15), rad(i * 15 + 15),
                o.ink.withValues(alpha: k), 3);
          }
          p.word(next, x, y + r * .34, _fit(p, next, r * 1.4, r * .95), o.ink,
              align: 0, alpha: k);
        }
      }
    };

/// The sports of one day roll in.
Picture relay({required List<(SportMark, String)> items}) => (p, o) {
      final sc = math.min(o.text, 1.4), rh = o.h / items.length;
      for (final (i, (mark, name)) in items.indexed) {
        final k = easeOut(seg(o.t, .15 + i * .35, 1.1 + i * .35));
        final y = rh * (i + 1) - 6, r = math.min((rh - 16) / 2, 70.0), x = 372 - r;
        p.line(0, y, 390 * k, y, o.ink, 5);
        if (k > 0) {
          mark.draw(p, lerp(-r * 2, x, k), y - 2.5 - r, r, (k - 1) * (x + 2 * r) / r);
        }
        if (k > .85) p.word(name, 20, y - 15, _fit(p, name, 330 - 2 * r, 40 * sc), o.ink);
      }
    };

/// One ball, one lane, one time.
Picture bowlingOnce({required List<Color> cols}) => (p, o) {
      final y = o.h * .6, r = math.min(84.0, o.h * .2);
      final x = lerp(-90, 176, easeOut(seg(o.t, .2, 2)));
      p.ribbon(roundedTrack([Offset(-10, y + r + 46), Offset(400, y + r + 46)], 1),
          cols: cols, pitch: 7.4, w: .8);
      p.disc(x, y, r, o.ink);
      for (final q in const [-.35, 0.0, .35]) {
        final a = x / r + q * 1.4;
        p.disc(x + math.cos(a) * r * .55, y + math.sin(a) * r * .55, 6, o.ground);
      }
      p.at(292, y + r - 2, () {
        for (var i = 0; i < 30; i++) {
          final s = i / 29;
          final w = s < .45
              ? lerp(13, 25, math.sin(s / .45 * math.pi * .6))
              : s < .75
                  ? lerp(23, 10, (s - .45) / .3)
                  : lerp(10, 15, (s - .75) / .25);
          p.line(-w, -s * 140, w, -s * 140, cols[(s * 11.9).floor()], 4.2);
        }
      }, deg: easeOut(seg(o.t, 1, 1.5)) * 14, sx: r / 62);
    };

/// One big disc rolls in along the lines and stops.
Picture rollIn({required SportMark mark, required List<Color> cols}) => (p, o) {
      final r = math.min(150.0, o.h * .34), y = o.h - 100 - r;
      final x = lerp(-r * 1.2, 195, easeOut(seg(o.t, .1, 1.9)));
      p.ribbon(roundedTrack([Offset(-10, o.h - 48), Offset(400, o.h - 48)], 1),
          cols: cols, pitch: 8, w: .8);
      mark.draw(p, x, y, r, (x - 195) / r);
    };

// ── on and off ───────────────────────────────────────────────────────────────

/// A year with its own way round.
Picture winding({required List<Color> cols, required List<double> ws, bool done = false}) =>
    (p, o) {
      final h = o.h, k = easeInOut(seg(o.t, .1, 2.3));
      p.ribbon(
          roundedTrack([
            Offset(-30, h * .1),
            Offset(250, h * .1),
            Offset(330, h * .3),
            Offset(70, h * .42),
            Offset(60, h * .62),
            Offset(260, h * .7),
            Offset(260, h * .93),
            Offset(done ? 420 : 330, h * .93),
          ], 64),
          cols: cols,
          pitch: 6.4,
          ws: ws,
          b: (i) => clamp(k * 1.08 - i * .006));
    };

/// A bar for each time someone came back, as long as it lasted.
Picture comebacks({required List<Color> cols, required List<(int, String)> runs}) =>
    (p, o) {
      final sc = math.min(o.text, 1.4), rh = o.h / runs.length;
      final m = math.max(1.0, _max(runs.map((r) => r.$1)));
      final b = math.min(rh * .56, 84.0), pitch = b / 12;
      for (final (i, (days, name)) in runs.indexed) {
        final s = .1 + i * math.min(.6, 1.8 / runs.length);
        final k = easeOut(seg(o.t, s, s + 1.1));
        if (k == 0) continue;
        final y = rh * i + rh - b / 2 - 4, e = lerp(b * .6, 384 - b * .1, days / m);
        for (var j = 0; j < 12; j++) {
          final q = (j - 5.5) / 6;
          p.line(-5, y + (j - 5.5) * pitch,
              math.max(-5, lerp(-b, e - b / 2 + math.sqrt(1 - q * q) * b / 2, k)),
              y + (j - 5.5) * pitch, cols[j], pitch * .8);
        }
        p.word(name, 20, y - b / 2 - 8, math.min(17 * sc, rh * .3), o.ink, body: true);
      }
    };

/// Every workout stacked on the hour it began.
Picture hourStacks({required List<int> hours, required List<Color> cols, required bool Function(int) lit}) =>
    (p, o) {
      final sc = math.min(o.text, 1.5), count = <int, int>{};
      for (final h in hours) {
        count[h] = (count[h] ?? 0) + 1;
      }
      const cw = 350 / 24;
      final b = o.h - 20 - 20 * sc, bh = math.min(74.0, (b - 10) / _max(count.values));
      p.line(20, b + 4, 370, b + 4, o.ink, 5);
      for (final h in const [0, 6, 12, 18]) {
        p.word('$h', 20 + cw * (h + .5), b + 12 + 18 * sc, 17 * sc, o.ink,
            align: 0, body: true);
      }
      final n = <int, int>{};
      for (final (i, h) in hours.indexed) {
        final at = n[h] = (n[h] ?? 0) + 1;
        final s = .1 + i * math.min(.055, 1.6 / hours.length);
        final k = easeOut(seg(o.t, s, s + .35));
        if (k == 0) continue;
        p.box(20 + cw * h + 1, lerp(-80, b - bh * at, k) + 2, cw - 2,
            math.max(1, bh - math.min(3, bh * .3)), math.min(4, bh * .3),
            lit(h) ? cols[math.min(11, at * 2 - 1)] : o.ink);
      }
    };

Picture bike({required List<Color> cols}) => (p, o) {
      final k = easeOut(seg(o.t, .1, 1.9)), dx = lerp(-420, 0, k);
      final r = math.min(92.0, o.h * .24), floor = o.h - 16, y = floor - r - 4;
      final a = Offset(94 + dx, y), b = Offset(298 + dx, y), spin = (k - 1) * 420 / r;
      p.line(0, floor, 390, floor, o.ink, 8);
      for (final q in [a, b]) {
        for (var i = 0; i < 12; i++) {
          final t = rad(i * 30) + spin;
          p.line(q.dx, q.dy, q.dx + math.cos(t) * r, q.dy + math.sin(t) * r, cols[i],
              2 + r * .043);
        }
        p.ring(q.dx, q.dy, r - 5, o.ink, 10);
        p.disc(q.dx, q.dy, 9, o.ink);
      }
      final crank = Offset(182 + dx, y + 6), seat = Offset(150 + dx, y - r * 1.1);
      final head = Offset(262 + dx, y - r * 1.16);
      void tube(Offset m, Offset n, [double w = 11]) =>
          p.line(m.dx, m.dy, n.dx, n.dy, o.ink, w, cap: StrokeCap.round);
      tube(a, crank);
      tube(a, seat);
      tube(crank, seat);
      tube(crank, head);
      tube(seat, head);
      tube(head, b);
      tube(seat, seat.translate(-9, -30));
      tube(head, head.translate(-8, -34));
      p.box(seat.dx - 36, seat.dy - 42, 54, 13, 6, o.ink);
      tube(head.translate(-8, -34), head.translate(22, -34), 10);
      p.arc(head.dx + 22, head.dy - 19, 15, -math.pi / 2, math.pi / 2, o.ink, 10);
      p.disc(crank.dx, crank.dy, 21, o.ink);
      p.disc(crank.dx, crank.dy, 12, cols[1]);
    };

/// Slack, on purpose.
Picture hammock({required List<Color> cols, required List<double> ws}) => (p, o) {
      final k = easeInOut(seg(o.t, .1, 1.5)), y = o.h * .16, pitch = math.min(11.0, o.h / 44);
      for (final x in const [26.0, 364.0]) {
        p.box(x - 7, y - 36, 14, o.h - y + 60, 3, o.ink);
      }
      for (var i = 0; i < 12; i++) {
        final s = (o.h * .2 + i * pitch * 1.55) * k;
        p.ribbon(
            curveTrack((q) => Offset(lerp(30, 360, q),
                y + i * 2.2 + s * (1 - math.pow(2 * q - 1, 2)))),
            cols: [cols[i]],
            pitch: pitch * 1.7,
            w: math.max(.12, ws[i]));
      }
      p.box(-5, o.h - 8, 400, 8, 0, o.ink);
    };

// ── any story ────────────────────────────────────────────────────────────────

/// Twelve arches go up, one after the other.
Picture arches({required List<Color> cols, required List<double> ws}) => (p, o) {
      final y = o.h + 30, step = (math.max(230.0, o.h * .98) - 50) / 12;
      for (var i = 0; i < 12; i++) {
        final s = .1 + (11 - i) * .07, k = easeOut(seg(o.t, s, s + .8));
        p.arc(195, y, 50 + step * (11 - i + .5), math.pi, math.pi * (1 + k), cols[i],
            step * (.5 + .45 * ws[i]));
      }
    };

/// Two months side by side, as tall as their minutes.
Picture duel(
        {required num a,
        required num b,
        required String la,
        required String lb,
        required List<Color> cols}) =>
    (p, o) {
      final m = math.max(1e-9, _max([a, b])), room = o.h - 34;
      const w = 13.6;
      for (final (i, (v, x, q, label)) in [
        (a, 104.0, easeOut(seg(o.t, .1, 1.2)), la),
        (b, 286.0, easeOut(seg(o.t, .5, 2)), lb),
      ].indexed) {
        final top = o.h - room * v / m * q;
        for (var j = 0; j < 12; j++) {
          final lx = x + (j - 5.5) * w;
          p.line(lx, o.h, lx, top, cols[j], w * .8);
        }
        p.box(x - 6 * w + 1.4, top - 7, 12 * w - 2.8, 8, 2, o.ink);
        if (q > .9) p.word(label, x, top - 14, 30, o.ink, align: 0);
        if (i > 1) return;
      }
    };

/// One word, as often as it was logged: [v] times in each month.
Picture wordWall({required String name, required List<int> v, required List<Color> cols}) =>
    (p, o) {
      final n = v.fold(0, (a, b) => a + b), h = o.h - 16;
      if (n == 0) return;
      final wide = p.wide('$name '), one = p.wide(name);
      var z = math.min(80.0, 350 / one);
      int per(double z) => math.max(1, ((350 + (wide - one) * z) / (wide * z)).floor());
      while (z > 5 && (n / per(z)).ceil() * z * .92 > h) {
        z -= .5;
      }
      final c = per(z);
      final gap = c < 2 ? 0.0 : (350 - c * wide * z + (wide - one) * z) / (c - 1);
      final k = (easeOut(seg(o.t, .1, 2.2)) * n + .0001).floor();
      // Written once and stamped, so hundreds of words stay cheap to draw.
      var j = 0;
      for (final (i, count) in v.indexed) {
        if (count == 0) continue;
        final t = TextPainter(
          text: TextSpan(
              text: name,
              style: W.headlineFor(name).copyWith(fontSize: z, height: 1, color: cols[i])),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
        final up = t.computeDistanceToActualBaseline(TextBaseline.alphabetic);
        for (var q = 0; q < count && j < k; q++, j++) {
          t.paint(p.c, Offset(20 + (j % c) * (wide * z + gap), z * .8 + (j ~/ c) * z * .92 - up));
        }
        t.dispose();
      }
    };

/// Eleven lines are home, the twelfth still has [part] of the way behind it.
Picture almost({required List<Color> cols, double part = .72}) => (p, o) {
      const lw = 350 / 12;
      final fy = o.h * .16, k = easeOut(seg(o.t, .1, 1.4));
      final y = lerp(o.h, o.h - (o.h - fy) * part, easeOut(seg(o.t, .8, 2)));
      for (var i = 0; i < 12; i++) {
        final x = 20 + lw * (i + .5);
        p.line(x, o.h + 4, x, i < 11 ? lerp(o.h, fy, clamp(k * 1.2 - i * .02)) : y,
            i == 11 ? o.ink : cols[i], lw * .74);
      }
      for (var i = 0; i < 24; i++) {
        p.box(20 + i * lw / 2, fy - 16 - (i.isOdd ? 0 : 13), lw / 2, 13, 0, o.ink);
      }
      p.disc(20 + lw * 11.5, y, lw * .62, o.ink);
    };

/// What the thirteenth line does.
enum Next { go, start, lead, number }

/// Twelve lines stop, a thirteenth goes on. [say] is written on the disc of
/// [Next.number].
Picture thirteenth(
        {required List<Color> cols,
        required List<double> ws,
        Next kind = Next.go,
        String say = ''}) =>
    (p, o) {
      final pitch = math.min(19.0, o.h / 23), y = o.h - pitch * 12.6;
      final k = easeOut(seg(o.t, .1, 1)), f = easeInOut(seg(o.t, .9, 2.1));
      final t = pitch * 3, at = y - t * 1.1, stop = kind == Next.start ? 250.0 : 290.0;
      for (var i = 0; i < 12; i++) {
        p.line(0, y + pitch * (i + .8), stop * k, y + pitch * (i + .8), cols[i],
            pitch * ws[i]);
      }
      if (k > .9) p.box(stop, y, 11, pitch * 12.6 + 90, 0, o.ink);
      switch (kind) {
        case Next.lead:
          p.line(-5, at, lerp(0, 304, f), at, o.ink, t);
          if (f > .98) drawClasp(p, 304, at, t, o.ink, -90);
        case Next.number:
          final r = math.min(78.0, at * .4), up = at - t * .5 - r * 1.2;
          p.ribbon(
              roundedTrack([
                Offset(-10, at),
                Offset(262, at),
                Offset(262, at - t * .5 - r * .6),
              ], 70),
              cols: [o.ink],
              pitch: t,
              w: 1,
              b: (_) => f);
          if (f > .98) {
            p.disc(262, up, r, o.ink);
            p.word(say, 262, up + r * .37, _fit(p, say, r * 1.5, r * 1.05), o.ground,
                align: 0);
          }
        case Next.start:
          for (final (i, (a, b)) in const [(-5.0, 60.0), (92.0, 150.0), (182.0, 420.0)].indexed) {
            final q = easeOut(seg(o.t, .9 + i * .4, 1.3 + i * .4));
            if (q > 0) p.line(a, at, lerp(a, b, q), at, o.ink, t);
          }
        case Next.go:
          p.ribbon(
              roundedTrack([
                Offset(-10, at),
                Offset(214, at),
                Offset(214, at * .3),
                Offset(420, at * .3),
              ], math.min(70, at * .34)),
              cols: [o.ink],
              pitch: t,
              w: 1,
              b: (_) => f);
      }
    };

// ── the last screen ──────────────────────────────────────────────────────────

/// How the last number is staged.
enum Finish { run, lift, lead, sleep, sports, plain }

/// Runs the outer strokes of a digit off the side, where that does not turn it
/// into another digit.
void bleedDigit(String num, int i, Strokes s) {
  void x(int stroke, int point, double to) =>
      s[stroke][point] = Offset(to, s[stroke][point].dy);
  final d = num[i];
  if (i == 0) {
    if (d == '2' || d == '3') x(0, 0, -400);
    if (d == '3') {
      x(1, 0, -400);
      x(1, 3, -400);
    }
    if (d == '9' && num.length > 1) x(0, 5, -400);
  }
  if (i == num.length - 1 && d == '2') x(0, 5, 800);
}

/// The ending: one number that is only theirs, written by their twelve months.
Picture finish(
        {required Finish kind,
        required String num,
        required List<Color> cols,
        required List<double> ws,
        List<SportMark> marks = const []}) =>
    (p, o) {
      final k = easeInOut(seg(o.t, .1, 2.1)), h = o.h, last = num.length - 1;
      double draw(double x, double y, double w, double hh,
              {double stroke = .42,
              void Function(int, Strokes, DigitGrid)? ext,
              void Function(int, double)? place}) =>
          p.numeral(num, x, y, w, hh,
              cols: cols,
              ws: ws,
              k: k,
              halo: o.ground,
              stroke: stroke,
              ext: ext,
              place: place);
      switch (kind) {
        case Finish.run:
          final hh = math.min(h - 24, 330.0);
          p.c.save();
          p.c.transform((Matrix4.identity()
                ..setEntry(0, 1, -.14)
                ..setEntry(0, 3, .14 * h / 2))
              .storage);
          draw(24, (h - hh) / 2, 342, hh, ext: (i, s, _) => runOff(num, i, s));
          p.c.restore();
        case Finish.lift:
          final by = h - 64, sag = 34 * easeOut(seg(o.t, 1.5, 1.9));
          double f(double x) => by + sag * (1 - math.pow((x - 195) / 185, 2));
          p.ribbon(curveTrack((s) {
            final x = lerp(6, 384, s);
            return Offset(x, f(x));
          }), cols: [o.ink], pitch: 14, w: 1);
          for (final x in const [14.0, 376.0]) {
            p.box(x - 8, by - 7, 16, 70, 3, o.ink);
          }
          draw(42, 8, 306, by - 16, place: (_, x) => p.c.translate(0, f(x) - by));
        case Finish.lead:
          var end = Offset.zero;
          final s = draw(34, 6, 322, h * .6, stroke: .35, ext: (i, s, g) {
            if (i == 0 && '2379'.contains(num[0])) bleedDigit(num, i, s);
            if (i == last) end = Offset(hangsRight(num[i]) ? g.r : g.c, g.b + g.h);
          });
          if (k > .97) {
            final r = math.min(h * .115, 44.0), y = end.dy + s * 1.3 + r * .55;
            drawClasp(p, end.dx, end.dy, s, o.ink);
            p.disc(end.dx, y, r, o.ink);
            drawPaw(p, end.dx, y - r * .05, r * .62, o.ground);
          }
        case Finish.sleep:
          final q = easeOut(seg(o.t, 1.2, 2.2)), top = h * .3, ph = top / 6, b = h + 4;
          draw(24, lerp(4, h * .1, q), 342, h * .84, stroke: .36);
          if (q == 0) return;
          for (var i = 0; i < 9; i++) {
            final y = b - top * q + ph * (i + .5);
            final t = curveTrack((s) {
              final x = lerp(-10, 400, s);
              return Offset(x, y + math.sin(x / 62 + i * .3) * h * .028);
            });
            if (i == 0) {
              p.poly(o.ground, [
                for (final a in t.p) Offset(a.x, a.y - ph * .5),
                Offset(400, h + 90),
                Offset(-10, h + 90),
              ]);
            }
            if (y < h + ph) p.ribbon(t, cols: [o.ink], pitch: ph, w: .5);
          }
        case Finish.sports:
          final c = marks.length > 14 ? (marks.length / 2).ceil() : 7;
          final cw = 350 / c, r = math.min(21.0, cw * .42);
          draw(60, 4, 270, h - 108);
          for (final (i, m) in marks.indexed) {
            final q = easeOut(seg(o.t, 1.1 + i * .05, 1.7 + i * .05));
            if (q > 0) {
              m.draw(p, lerp(-40, 20 + cw * (i % c + .5), q),
                  h - 72 + (i ~/ c) * 46, r, (q - 1) * 8);
            }
          }
        case Finish.plain:
          final hh = math.min(h - 16, 300.0);
          draw(16, 8 + (h - 16 - hh) / 2, 358, hh,
              stroke: .44, ext: (i, s, _) => bleedDigit(num, i, s));
      }
    };

/// Whether a digit ends at its bottom right, where a strap can go on.
bool hangsRight(String digit) => '147'.contains(digit);

/// A running number comes in from one side and leaves by the other.
void runOff(String num, int i, Strokes s) {
  final last = num.length - 1;
  // A first 1 stays put: run off the left it would read as a 7. A stroke that
  // leaves from 0, 4 or 8 would no longer be that digit either.
  if (i == 0 && '2379'.contains(num[0])) bleedDigit(num, i, s);
  if (i == last && i > 0) {
    if (num[i] == '2') s[0][5] = Offset(800, s[0][5].dy);
    if ('56'.contains(num[i])) s[0][0] = Offset(800, s[0][0].dy);
  }
}

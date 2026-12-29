// wrap_things.dart: the things the twelve lines turn into. Only circles,
// straight lines and round corners.

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'wrap_pen.dart';

/// A closed soft shape: the points are pulled at, not passed through.
Path _soft(List<Offset> q) {
  Offset mid(Offset a, Offset b) => (a + b) / 2;
  final start = mid(q.last, q.first);
  final p = Path()..moveTo(start.dx, start.dy);
  for (var i = 0; i < q.length; i++) {
    final m = mid(q[i], q[(i + 1) % q.length]);
    p.quadraticBezierTo(q[i].dx, q[i].dy, m.dx, m.dy);
  }
  return p..close();
}

/// Down a right shoe from toe to heel: how far along, inner edge, outer edge.
const _sole = [
  (0.0, .02, .13),
  (.05, -.085, .195),
  (.14, -.15, .235),
  (.26, -.175, .235),
  (.38, -.155, .2),
  (.5, -.105, .15),
  (.62, -.085, .125),
  (.74, -.1, .135),
  (.86, -.112, .142),
  (.95, -.085, .115),
  (1.0, 0.0, .03),
];

/// The sole of a shoe [len] long with its middle at [x], [y]; [flip] -1 makes
/// it the left one. Twelve treads, [ws] thick.
void drawSole(Pen p, double x, double y, double len, double deg, double flip,
    {required List<Color> cols, required List<double> ws, Color? base}) {
  p.at(x, y, () {
    final shape = _soft([
      for (final (s, _, b) in _sole) Offset(b * len, (s - .5) * len),
      for (final (s, a, _) in _sole.reversed) Offset(a * len, (s - .5) * len),
    ]);
    if (base != null) p.fillPath(shape, base);
    p.c.clipPath(shape);
    for (var i = 0; i < 12; i++) {
      final ty = (i + .5 - 6) / 12 * len;
      final bend = i == 7 ? 0.0 : .035 * len;
      p.strokePath(
          Path()
            ..moveTo(-.3 * len, ty + bend)
            ..quadraticBezierTo(.03 * len, ty - bend * 1.4, .3 * len, ty + bend),
          cols[i],
          len / 12 * ws[i]);
    }
  }, deg: deg, sx: flip, sy: 1);
}

void drawPaw(Pen p, double x, double y, double r, Color color,
    [double deg = 0]) {
  p.at(x, y, () {
    for (final (a, b, s, t) in const [
      (-.66, -.12, .2, -22.0),
      (-.25, -.6, .23, -8.0),
      (.25, -.6, .23, 8.0),
      (.66, -.12, .2, 22.0),
    ]) {
      p.ellipse(a * r, b * r, s * r, s * 1.36 * r, color, deg: t);
    }
    p.fillPath(
        _soft([
          for (final (a, b) in const [
            (-.16, -.06),
            (.16, -.06),
            (.44, .3),
            (.56, .66),
            (.3, .84),
            (0.0, .7),
            (-.3, .84),
            (-.56, .66),
            (-.44, .3),
          ])
            Offset(a * r, b * r),
        ]),
        color);
  }, deg: deg);
}

/// The clasp and ring at the end of a dog lead; the strap stops at [x], [y].
void drawClasp(Pen p, double x, double y, double s, Color ink,
    [double deg = 0]) {
  p.at(x, y, () {
    p.box(-s * .62, -4, s * 1.24, s * .42, s * .1, ink);
    p.box(-s * .13, s * .3, s * .26, s * .3, 0, ink);
    p.ring(0, s * .95, s * .4, ink, s * .17);
  }, deg: deg);
}

/// Sports as discs.
enum Token {
  football,
  record,
  tennis,
  wheel,
  swim,
  plate,
  basket,
  mat,
  target,
  bowl,
  track,
  boxing,
  hike,
  golf,
}

/// One disc of radius [r], turned [turn] radians.
void drawToken(Pen p, Token token, double x, double y, double r,
    [double turn = 0]) {
  if (r <= 0) return;
  p.at(x, y, () {
    p.c.clipPath(Path()
      ..addOval(Rect.fromCircle(center: Offset.zero, radius: 1)));
    p.c.rotate(turn);
    void face(Color c) => p.disc(0, 0, 1.02, c);
    void ring(double q, Color c, double w) => p.ring(0, 0, q, c, w);
    void line(double a, double b, double c, double d, Color k, double w) =>
        p.line(a, b, c, d, k, w);
    void pent(double a, double b, double q, double t) => p.poly(W.ink, [
          for (var i = 0; i < 5; i++)
            Offset(a + math.cos(t + rad(i * 72)) * q,
                b + math.sin(t + rad(i * 72)) * q),
        ]);
    switch (token) {
      case Token.football:
        face(W.white);
        pent(0, 0, .36, -math.pi / 2);
        for (var i = 0; i < 5; i++) {
          final a = -math.pi / 2 + rad(i * 72);
          final x = math.cos(a), y = math.sin(a);
          line(x * .3, y * .3, x * .75, y * .75, W.ink, .08);
          pent(x, y, .36, a + math.pi);
        }
        ring(.96, W.ink, .08);
      case Token.record:
        face(W.ink);
        for (var i = 0; i < 5; i++) {
          ring(.5 + i * .095, mix(W.ink, W.white, .42), .022);
        }
        p.disc(0, 0, .36, W.orange);
        p.fillPath(
            Path()
              ..addArc(Rect.fromCircle(center: Offset.zero, radius: .36), 0,
                  math.pi)
              ..close(),
            W.yellow);
        p.disc(0, 0, .06, W.ink);
      case Token.tennis:
        face(W.yellow);
        p.ring(-1.12, 0, .82, W.white, .13);
        p.ring(1.12, 0, .82, W.white, .13);
      case Token.wheel:
        face(W.white);
        for (var i = 0; i < 12; i++) {
          line(0, 0, math.cos(rad(i * 30)), math.sin(rad(i * 30)), W.ink, .045);
        }
        ring(.9, W.ink, .2);
        p.disc(0, 0, .16, W.ink);
      case Token.swim:
        face(W.sea);
        for (var j = -3; j < 4; j++) {
          p.strokePath(
              _wave(-1.1, 1.1, .05,
                  (q) => j * .32 + math.sin(q * 7 + j * 1.6) * .075),
              W.white,
              .1);
        }
      case Token.plate:
        face(W.ink);
        ring(.78, W.yellow, .09);
        ring(.3, W.yellow, .06);
        p.disc(0, 0, .13, W.white);
      case Token.basket:
        face(W.orange);
        line(-1, 0, 1, 0, W.ink, .07);
        line(0, -1, 0, 1, W.ink, .07);
        p.ring(-1.25, 0, .86, W.ink, .07);
        p.ring(1.25, 0, .86, W.ink, .07);
        ring(.97, W.ink, .06);
      case Token.mat:
        face(W.pink);
        final spiral = Path();
        for (var a = 0.0; a < math.pi * 7; a += .1) {
          final q = .06 + a * .0415;
          final o = Offset(math.cos(a) * q, math.sin(a) * q);
          a == 0 ? spiral.moveTo(o.dx, o.dy) : spiral.lineTo(o.dx, o.dy);
        }
        p.strokePath(spiral, W.berry, .1);
        ring(.95, W.berry, .1);
      case Token.target:
        for (final (i, c)
            in const [W.white, W.ink, W.sea, W.red, W.yellow].indexed) {
          p.disc(0, 0, 1.02 - i * .2, c);
        }
        ring(.97, W.ink, .06);
      case Token.bowl:
        face(W.navy);
        for (final (a, b) in const [(-.22, -.45), (.18, -.5), (.02, -.16)]) {
          p.disc(a, b, .11, W.white);
        }
      case Token.track:
        face(W.red);
        for (var i = 0; i < 4; i++) {
          final q = .2 + i * .17;
          p.frame(-q - .22, -q, 2 * q + .44, 2 * q, q, W.white, .045);
        }
      case Token.boxing:
        face(W.ink);
        p.box(-.62, -.62, 1.24, 1.24, .04, W.white);
        for (final (a, b, c) in const [
          (-1.0, -1.0, W.red),
          (1.0, 1.0, W.sea),
          (1.0, -1.0, W.yellow),
          (-1.0, 1.0, W.yellow),
        ]) {
          p.box(a * .5 - .17, b * .5 - .17, .34, .34, .05, c);
        }
        for (final q in const [.38, .27]) {
          p.frame(-q - .1, -q - .1, 2 * q + .2, 2 * q + .2, 0, W.ink, .045);
        }
      case Token.hike:
        face(W.sky);
        p.disc(.36, -.42, .2, W.yellow);
        p.poly(W.ink, const [Offset(-1.1, .9), Offset(-.22, -.35), Offset(.7, .9)]);
        p.poly(W.sea, const [Offset(0, .9), Offset(.5, .1), Offset(1.2, .9)]);
        p.box(-1, .62, 2, .5, 0, W.ink);
      case Token.golf:
        face(W.white);
        for (var a = -4; a < 5; a++) {
          for (var b = -4; b < 5; b++) {
            p.disc(a * .27 + (b.isOdd ? .135 : 0), b * .235, .055, W.grey);
          }
        }
        ring(.96, W.ink, .08);
    }
  }, sx: r);
}

Path _wave(double from, double to, double step, double Function(double x) y) {
  final p = Path()..moveTo(from, y(from));
  for (var x = from + step; x <= to; x += step) {
    p.lineTo(x, y(x));
  }
  return p;
}

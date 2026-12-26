// Draws a posed clip into an RGBA buffer, in plain Dart, with a depth buffer.
//
// No GPU API is used: the same code runs on every phone the app supports and
// in an isolate, so a slow phone drops frames of the clip and never of the app.

import 'dart:math' as math;
import 'dart:typed_data';

import 'clip_model.dart';

/// Muscle colour of the marked parts, sRGB.
const kClipAccent = 0xff5a4e;

final Float32List _linear = Float32List.fromList([
  for (var i = 0; i < 256; i++)
    i / 255 <= .04045 ? i / 255 / 12.92 : math.pow((i / 255 + .055) / 1.055, 2.4).toDouble(),
]);
final Uint8List _srgb = Uint8List.fromList([
  for (var i = 0; i < 4096; i++)
    (255 * (i / 4095 <= .0031308 ? 12.92 * i / 4095 : 1.055 * math.pow(i / 4095, 1 / 2.4) - .055)).round(),
]);

class ClipRaster {
  ClipRaster(this.model, this.skin, this.skinSize, this.width, this.height)
      : _rgba = Uint8List(4 * width * height),
        _depth = Float32List(width * height),
        _light = Float32List(model.points.length ~/ 3),
        _screen = Float32List(model.points.length) {
    _shadow = _shadows();
    final camera = model.clip.header['camera'] as Map;
    final c = _vec(camera['center']);
    _cx = c[0];
    _cy = c[1];
    _cz = c[2];
    // The clip frames the body. Machines reach further, and the figure turns,
    // so the circle each point draws around the middle has to fit as well.
    final v = _vec(camera['from']);
    final flat = math.sqrt(v[0] * v[0] + v[2] * v[2]) / math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    final tilt = math.sqrt(math.max(0, 1 - flat * flat));
    final tall = (camera['height'] as num) / 2;
    var wide = (camera['width'] as num) / 2, top = _cy * flat + tall, bottom = _cy * flat - tall;
    for (var i = 0; i < 4; i++) {
      model.pose(model.seconds * i / 4);
      for (final m in model.meshes) {
        if (!m.visible) continue;
        for (var k = 0; k < m.points.length; k += 3) {
          final x = m.points[k] - _cx, y = m.points[k + 1] * flat, z = m.points[k + 2] - _cz;
          final r = 1.02 * math.sqrt(x * x + z * z);
          wide = math.max(wide, r);
          top = math.max(top, y + r * tilt);
          bottom = math.min(bottom, y - r * tilt);
        }
      }
    }
    _cy = (top + bottom) / 2 / flat;
    _k = math.min(height / (top - bottom), width / (2 * wide));
  }

  final ClipModel model;

  /// The picture of the body, RGBA, [skinSize] square.
  final Uint8List skin;
  final int skinSize, width, height;

  final Uint8List _rgba;
  final Float32List _depth;
  final Float32List _light;
  Float32List _screen;
  late final Float32List? _shadow;

  // The view of a clip is so narrow that parallel lines look the same.
  // Camera axes (right, up, towards the viewer), pixels per metre, middle.
  double _rx = 1, _rz = 0, _ux = 0, _uy = 1, _uz = 0, _fx = 0, _fy = 0, _fz = 1, _k = 1;
  double _cx = 0, _cy = 0, _cz = 0;
  // The three lamps, turned with the camera so no side is dark: direction x strength.
  final _lamps = Float64List(9);

  static List<double> _vec(Object? v) => [for (final x in v as List) (x as num).toDouble()];

  /// The figure as it stands now, seen [yaw] radians around from the front view
  /// of the clip. The buffer is reused by the next call.
  Uint8List draw(double yaw) {
    final camera = model.clip.header['camera'] as Map;
    final v = _vec(camera['from']);
    final cos = math.cos(yaw), sin = math.sin(yaw);
    final l = math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    _fx = (v[0] * cos + v[2] * sin) / l;
    _fy = v[1] / l;
    _fz = (v[2] * cos - v[0] * sin) / l;
    final flat = math.max(1e-6, math.sqrt(_fx * _fx + _fz * _fz));
    _rx = _fz / flat;
    _rz = -_fx / flat;
    _ux = _fy * _rz;
    _uy = _fz * _rx - _fx * _rz;
    _uz = -_fy * _rx;
    var at = 0;
    for (final (s, x, y, z) in const [(2.1, -2.5, 5.0, 3.5), (.9, 2.0, 2.0, -3.0), (.5, 1.0, 0.0, 2.0)]) {
      final m = s / math.sqrt(x * x + y * y + z * z);
      _lamps[at++] = (x * cos + z * sin) * m;
      _lamps[at++] = y * m;
      _lamps[at++] = (z * cos - x * sin) * m;
    }

    _depth.fillRange(0, _depth.length, -1e9);
    _rgba.fillRange(0, _rgba.length, 0);
    _body();
    for (final m in model.meshes) {
      if (m.visible) _mesh(m);
    }
    _floor();
    return _rgba;
  }

  /// Light on a surface that looks along n.
  double _lit(double x, double y, double z) {
    final a = _lamps;
    // White from above, a grey floor from below.
    var s = 1.5 * (.55 + .45 * (.5 + .5 * y));
    final p = x * a[0] + y * a[1] + z * a[2];
    final q = x * a[3] + y * a[4] + z * a[5];
    final r = x * a[6] + y * a[7] + z * a[8];
    if (p > 0) s += p;
    if (q > 0) s += q;
    if (r > 0) s += r;
    return s / math.pi;
  }

  Float32List _project(Float32List p, Float32List out) {
    final hw = width / 2, hh = height / 2;
    for (var i = 0; i < p.length; i += 3) {
      final x = p[i] - _cx, y = p[i + 1] - _cy, z = p[i + 2] - _cz;
      out[i] = hw + _k * (x * _rx + z * _rz);
      out[i + 1] = hh - _k * (x * _ux + y * _uy + z * _uz);
      out[i + 2] = x * _fx + y * _fy + z * _fz;
    }
    return out;
  }

  void _body() {
    final s = _project(model.points, _screen), n = model.normals;
    for (var i = 0; i < _light.length; i++) {
      _light[i] = _lit(n[3 * i], n[3 * i + 1], n[3 * i + 2]);
    }
    final corners = model.indices, below = model.triangles, uv = model.uv, paint = model.paint;
    final scale = skinSize / 65536;
    final light = _light, depth = _depth, rgba = _rgba, skin = this.skin;
    final w = width, h = height, size = skinSize;
    // The picture is slightly cooled down, as the bodies were made for.
    final tr = _linear[0xca], tg = _linear[0xd5], tb = _linear[0xe1];
    final ar = _linear[kClipAccent >> 16], ag = _linear[kClipAccent >> 8 & 255], ab = _linear[kClipAccent & 255];
    for (var i = 0; i < corners.length; i += 3) {
      final a = below[i], b = below[i + 1], c = below[i + 2];
      final ax = s[3 * a], ay = s[3 * a + 1], bx = s[3 * b], by = s[3 * b + 1], cx = s[3 * c], cy = s[3 * c + 1];
      final area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
      // The body is closed, so its far side is never seen.
      if (area >= 0) continue;
      final x0 = math.max(0, (math.min(ax, math.min(bx, cx)) - .5).ceil());
      final x1 = math.min(w - 1, (math.max(ax, math.max(bx, cx)) - .5).floor());
      final y0 = math.max(0, (math.min(ay, math.min(by, cy)) - .5).ceil());
      final y1 = math.min(h - 1, (math.max(ay, math.max(by, cy)) - .5).floor());
      if (x0 > x1 || y0 > y1) continue;
      final inv = 1 / area;
      final az = s[3 * a + 2], bz = s[3 * b + 2], cz = s[3 * c + 2];
      final al = light[a], bl = light[b], cl = light[c];
      final ap = paint[a], bp = paint[b], cp = paint[c];
      final marked = ap + bp + cp > .001;
      final ua = 2 * corners[i], ub = 2 * corners[i + 1], uc = 2 * corners[i + 2];
      final au = uv[ua] * scale, av = uv[ua + 1] * scale;
      final bu = uv[ub] * scale, bv = uv[ub + 1] * scale;
      final cu = uv[uc] * scale, cv = uv[uc + 1] * scale;
      for (var y = y0; y <= y1; y++) {
        final py = y + .5;
        for (var x = x0; x <= x1; x++) {
          final px = x + .5;
          final wa = ((bx - px) * (cy - py) - (by - py) * (cx - px)) * inv;
          final wb = ((cx - px) * (ay - py) - (cy - py) * (ax - px)) * inv;
          final wc = 1 - wa - wb;
          if (wa < 0 || wb < 0 || wc < 0) continue;
          final o = y * w + x;
          final z = wa * az + wb * bz + wc * cz;
          if (z <= depth[o]) continue;
          depth[o] = z;
          final tx = (wa * au + wb * bu + wc * cu).toInt(), ty = (wa * av + wb * bv + wc * cv).toInt();
          final t = 4 * (ty * size + tx);
          var r = _linear[skin[t]] * tr, g = _linear[skin[t + 1]] * tg, bb = _linear[skin[t + 2]] * tb;
          if (marked) {
            var m = wa * ap + wb * bp + wc * cp;
            if (m > 1) m = 1;
            m = .8 * m * m * (3 - 2 * m);
            r += m * (ar - r);
            g += m * (ag - g);
            bb += m * (ab - bb);
          }
          final lit = 4095 * (wa * al + wb * bl + wc * cl);
          _put(rgba, 4 * o, r * lit, g * lit, bb * lit);
        }
      }
    }
  }

  @pragma('vm:prefer-inline')
  static void _put(Uint8List rgba, int o, double r, double g, double b) {
    rgba[o] = _srgb[r > 4095 ? 4095 : r.toInt()];
    rgba[o + 1] = _srgb[g > 4095 ? 4095 : g.toInt()];
    rgba[o + 2] = _srgb[b > 4095 ? 4095 : b.toInt()];
    rgba[o + 3] = 255;
  }

  void _mesh(ClipMesh m) {
    if (_screen.length < m.points.length) _screen = Float32List(m.points.length);
    final s = _project(m.points, _screen), n = m.normals, t = m.indices;
    final w = width, h = height, depth = _depth, rgba = _rgba;
    var start = 0;
    for (var g = 0; g < m.counts.length; g++) {
      final color = m.colors[g];
      final cr = _linear[color >> 16 & 255] * 4095;
      final cg = _linear[color >> 8 & 255] * 4095;
      final cb = _linear[color & 255] * 4095;
      final end = math.min(start + m.counts[g], t.length);
      for (var i = start; i + 2 < end; i += 3) {
        final a = 3 * t[i], b = 3 * t[i + 1], c = 3 * t[i + 2];
        final ax = s[a], ay = s[a + 1], bx = s[b], by = s[b + 1], cx = s[c], cy = s[c + 1];
        final area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
        if (area == 0) continue;
        final x0 = math.max(0, (math.min(ax, math.min(bx, cx)) - .5).ceil());
        final x1 = math.min(w - 1, (math.max(ax, math.max(bx, cx)) - .5).floor());
        final y0 = math.max(0, (math.min(ay, math.min(by, cy)) - .5).ceil());
        final y1 = math.min(h - 1, (math.max(ay, math.max(by, cy)) - .5).floor());
        if (x0 > x1 || y0 > y1) continue;
        final inv = 1 / area;
        final az = s[a + 2], bz = s[b + 2], cz = s[c + 2];
        // Plates and pads are thin: both of their sides can be seen.
        final f = n[a] * _fx + n[a + 1] * _fy + n[a + 2] * _fz +
                    n[b] * _fx + n[b + 1] * _fy + n[b + 2] * _fz +
                    n[c] * _fx + n[c + 1] * _fy + n[c + 2] * _fz <
                0
            ? -1.0
            : 1.0;
        final al = _lit(f * n[a], f * n[a + 1], f * n[a + 2]);
        final bl = _lit(f * n[b], f * n[b + 1], f * n[b + 2]);
        final cl = _lit(f * n[c], f * n[c + 1], f * n[c + 2]);
        for (var y = y0; y <= y1; y++) {
          final py = y + .5;
          for (var x = x0; x <= x1; x++) {
            final px = x + .5;
            final wa = ((bx - px) * (cy - py) - (by - py) * (cx - px)) * inv;
            final wb = ((cx - px) * (ay - py) - (cy - py) * (ax - px)) * inv;
            final wc = 1 - wa - wb;
            if (wa < 0 || wb < 0 || wc < 0) continue;
            final o = y * w + x;
            final z = wa * az + wb * bz + wc * cz;
            if (z <= depth[o]) continue;
            depth[o] = z;
            final lit = wa * al + wb * bl + wc * cl;
            _put(rgba, 4 * o, cr * lit, cg * lit, cb * lit);
          }
        }
      }
      start = end;
    }
  }

  static const _tiles = 128;
  static const _reach = 1.25;

  /// Soft spots on the floor, from above, 2.5 m square.
  Float32List? _shadows() {
    final spots = model.clip.header['shadows'] as List?;
    if (spots == null) return null;
    final out = Float32List(_tiles * _tiles);
    for (final raw in spots) {
      final [x, z, radius, opacity] = _vec(raw);
      for (var i = 0; i < out.length; i++) {
        final dx = (i % _tiles + .5) / _tiles * 2 * _reach - _reach - x;
        final dz = (i ~/ _tiles + .5) / _tiles * 2 * _reach - _reach - z;
        final a = opacity * (1 - math.sqrt(dx * dx + dz * dz) / radius);
        if (a > 0) out[i] += (1 - out[i]) * a;
      }
    }
    return out;
  }

  void _floor() {
    final spots = _shadow;
    if (spots == null || _fy < .02) return;
    // A step of one pixel right or down moves the floor point by a fixed amount.
    final flat = math.sqrt(_fx * _fx + _fz * _fz);
    final bx = _fx / flat, bz = _fz / flat; // floor direction towards the viewer
    for (var y = 0; y < height; y++) {
      // Up-screen distance from the middle, down to where the ray meets y = 0.
      final up = (height / 2 - y - .5) / _k;
      final along = (-_cy * flat - up) / _fy;
      for (var x = 0; x < width; x++) {
        final o = y * width + x;
        if (_rgba[4 * o + 3] != 0) continue;
        final side = (x + .5 - width / 2) / _k;
        final fx = (_cx + side * _rx + along * bx + _reach) * _tiles / (2 * _reach) - .5;
        final fz = (_cz + side * _rz + along * bz + _reach) * _tiles / (2 * _reach) - .5;
        if (fx < 0 || fz < 0 || fx >= _tiles - 1 || fz >= _tiles - 1) continue;
        final i = fx.toInt(), j = fz.toInt();
        final u = fx - i, v = fz - j, k = j * _tiles + i;
        final a = (1 - v) * ((1 - u) * spots[k] + u * spots[k + 1]) +
            v * ((1 - u) * spots[k + _tiles] + u * spots[k + _tiles + 1]);
        _rgba[4 * o + 3] = (255 * a).toInt();
      }
    }
  }
}

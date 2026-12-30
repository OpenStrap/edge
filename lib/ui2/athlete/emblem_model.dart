// The athlete type emblems, as data. An emblem ships as a small tone map and
// depth map (`assets/athlete/<type>.osat`), not as a picture and not as a list
// of dots: the dots are worked out from the maps, at rest and turned alike.
//
// A port of the design hand-off's reference renderer; the numbers and the step
// order are the design's. Pure Dart, no Flutter, so it runs in an isolate and
// in a plain test. The drawing half is emblem_painter.dart.
import 'dart:convert';
import 'dart:io' show ZLibDecoder;
import 'dart:math' as math;
import 'dart:typed_data';

List<double> _doubles(Object? v) =>
    [for (final n in v as List) (n as num).toDouble()];

double _d(Object? v) => (v as num).toDouble();

List<double> _unit(List<double> v) {
  final l = math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
  return [v[0] / l, v[1] / l, v[2] / l];
}

/// One row of `sizes`. [pitch] is null for the two solid sizes, which have no
/// dots.
class EmblemSize {
  final double minPt, rimLo, rimHi;
  final double? pitch;
  final int sub;
  final double gain, cut;
  EmblemSize._(Map<String, dynamic> j)
      : minPt = _d(j['minPt']),
        rimLo = _d((j['rim'] as List)[0]),
        rimHi = _d((j['rim'] as List)[1]),
        pitch = (j['pitch'] as num?)?.toDouble(),
        sub = (j['sub'] as num?)?.toInt() ?? 1,
        gain = (j['gain'] as num?)?.toDouble() ?? 1,
        cut = (j['cut'] as num?)?.toDouble() ?? 0;
}

/// Colours (as `#rrggbb`) and solid shapes of one type.
class EmblemType {
  final Map<String, String> color;

  /// Closed polygons as flat x, y lists in view units, filled even-odd.
  final List<List<double>> small, tiny;
  EmblemType._(Map<String, dynamic> j)
      : color = (j['color'] as Map).cast<String, String>(),
        small = [for (final p in j['small'] as List) _doubles(p)],
        tiny = [for (final p in j['tiny'] as List) _doubles(p)];
}

/// How it turns under a finger. Constants of the design, in radians and seconds.
class EmblemMotion {
  final double range, softRad, pitchRad, dragRadPerWidth, inertiaDecay;
  final double holdSec, spring, damping, maxRadPerSec;
  EmblemMotion._(Map<String, dynamic> j)
      : range = _d(j['rangeDeg']) * math.pi / 180,
        softRad = _d(j['softRad']),
        pitchRad = _d(j['pitchRad']),
        dragRadPerWidth = _d(j['dragRadPerWidth']),
        inertiaDecay = _d(j['inertiaDecay']),
        holdSec = _d(j['holdSec']),
        spring = _d(j['spring']),
        damping = _d(j['damping']),
        maxRadPerSec = _d(j['maxRadPerSec']);

  /// Free inside the range, then it resists.
  double limit(double a) => a.abs() < range
      ? a
      : a.sign *
          (range + softRad * (1 - math.exp(-(a.abs() - range) / softRad)));
}

/// `athlete_emblems.json`: everything the eight emblems share, and their
/// colours and small shapes.
class EmblemSpec {
  final double s, texel, z0, zStep;
  final List<double> origin, pivot;
  final int half, toneMax;
  final List<double> outline, inward;
  final double front, back, bevel, rimAngle, rimPower;
  final List<double> key, rim;
  final double ambient, keyK, rimK, lightLo, lightHi;
  final EmblemSize large, medium, small, tiny;
  final EmblemMotion motion;

  /// By id, which is `AthleteType.name`.
  final Map<String, EmblemType> types;

  EmblemSpec._(Map<String, dynamic> j, Map<String, dynamic> map,
      Map<String, dynamic> plate, Map<String, dynamic> light,
      Map<String, dynamic> sizes)
      : s = _d(j['S']),
        origin = _doubles(j['origin']),
        pivot = _doubles(j['pivot']),
        half = (map['half'] as num).toInt(),
        texel = _d(map['texel']),
        z0 = _d(map['z0']),
        zStep = _d(map['zStep']),
        toneMax = (map['toneMax'] as num).toInt(),
        outline = _doubles(plate['points']),
        inward = _doubles(plate['inward']),
        front = _d(plate['front']),
        back = _d(plate['back']),
        bevel = _d(plate['bevel']),
        rimAngle = _d(plate['rimAngleDeg']) * math.pi / 180,
        rimPower = _d(plate['rimPower']),
        key = _unit(_doubles(light['key'])),
        rim = _unit(_doubles(light['rim'])),
        ambient = _d(light['ambient']),
        keyK = _d(light['keyK']),
        rimK = _d(light['rimK']),
        lightLo = _d(light['lo']),
        lightHi = _d(light['hi']),
        large = EmblemSize._(sizes['large'] as Map<String, dynamic>),
        medium = EmblemSize._(sizes['medium'] as Map<String, dynamic>),
        small = EmblemSize._(sizes['small'] as Map<String, dynamic>),
        tiny = EmblemSize._(sizes['tiny'] as Map<String, dynamic>),
        motion = EmblemMotion._(j['motion'] as Map<String, dynamic>),
        types = {
          for (final t in j['types'] as List)
            (t as Map)['id'] as String:
                EmblemType._(t.cast<String, dynamic>()),
        };

  factory EmblemSpec.parse(String source) {
    final j = jsonDecode(source) as Map<String, dynamic>;
    if (j['version'] != 1) throw const FormatException('not an emblem spec v1');
    Map<String, dynamic> m(String k) => j[k] as Map<String, dynamic>;
    return EmblemSpec._(j, m('map'), m('plate'), m('light'), m('sizes'));
  }

  /// The size row for an emblem [pt] wide.
  EmblemSize sizeFor(double pt) =>
      [large, medium, small, tiny].firstWhere((s) => pt >= s.minPt);

  /// Light on a surface facing (x, y, z).
  double light(double x, double y, double z) =>
      ambient +
      keyK * math.max(0, x * key[0] + y * key[1] + z * key[2]) +
      rimK * math.max(0, x * rim[0] + y * rim[1] + z * rim[2]);
}

/// The dots of one frame: x, y and radius in view units, three per dot.
class EmblemDots {
  final Float32List xyr;
  final Uint8List cutsRim;
  final int length;
  const EmblemDots(this.xyr, this.cutsRim, this.length);
}

/// One unpacked emblem: a point per filled texel.
class EmblemModel {
  final EmblemSpec spec;

  /// Per point: position and normal (three each), tone, resting light, and
  /// whether it belongs to a blade that breaks the plate's rim.
  final Float32List pos, normal, tone, rest;
  final Uint8List blade;
  EmblemModel._(
      this.spec, this.pos, this.normal, this.tone, this.rest, this.blade);

  int get length => tone.length;

  /// Step 1: unpack an `.osat` file, smooth its depth, find the normals. Tens
  /// of thousands of points: call it off the UI isolate.
  factory EmblemModel.decode(Uint8List bytes, EmblemSpec spec) {
    final raw = Uint8List.fromList(ZLibDecoder().convert(bytes));
    if (raw.length < 6 ||
        String.fromCharCodes(raw, 0, 4) != 'OSAT' ||
        raw[4] != 1) {
      throw const FormatException('not an OSAT v1 file');
    }
    final head = ByteData.sublistView(raw);
    final layers = raw[5], texel = spec.texel;
    final pos = <double>[], normal = <double>[], tone = <double>[];
    final blade = <int>[];
    var at = 6 + layers * 9;
    for (var l = 0; l < layers; l++) {
      final h = 6 + l * 9;
      final x0 = head.getUint16(h, Endian.little);
      final y0 = head.getUint16(h + 2, Endian.little);
      final w = head.getUint16(h + 4, Endian.little);
      final hh = head.getUint16(h + 6, Endian.little);
      // Stored as the difference from the texel above; a byte list wraps.
      Uint8List plane() {
        final a = Uint8List.fromList(Uint8List.sublistView(raw, at, at + w * hh));
        at += w * hh;
        for (var i = w; i < a.length; i++) {
          a[i] += a[i - w];
        }
        return a;
      }

      final t = plane(), zq = plane();
      var z = Float32List(w * hh), b = Float32List(w * hh);
      for (var i = 0; i < z.length; i++) {
        z[i] = spec.z0 + zq[i] * spec.zStep;
      }
      // Two 3x3 means inside the figure take out the 8-bit steps.
      for (var k = 0; k < 2; k++) {
        for (var y = 0; y < hh; y++) {
          for (var x = 0; x < w; x++) {
            final i = y * w + x;
            if (t[i] == 0) continue;
            var sum = 0.0;
            var n = 0;
            for (var yy = math.max(0, y - 1); yy <= y + 1 && yy < hh; yy++) {
              for (var xx = math.max(0, x - 1); xx <= x + 1 && xx < w; xx++) {
                final j = yy * w + xx;
                if (t[j] == 0) continue;
                sum += z[j];
                n++;
              }
            }
            b[i] = sum / n;
          }
        }
        (z, b) = (b, z);
      }
      double zAt(int x, int y, double missing) =>
          x >= 0 && y >= 0 && x < w && y < hh && t[y * w + x] != 0
              ? z[y * w + x]
              : missing;
      for (var y = 0; y < hh; y++) {
        for (var x = 0; x < w; x++) {
          final i = y * w + x;
          if (t[i] == 0) continue;
          final c = z[i], out = c - texel;
          final gx = (zAt(x + 1, y, out) - zAt(x - 1, y, out)) / (2 * texel);
          final gy = (zAt(x, y + 1, out) - zAt(x, y - 1, out)) / (2 * texel);
          final q = math.sqrt(gx * gx + gy * gy + 1);
          // y up, z toward the viewer.
          pos
            ..add((x + x0 - spec.half) * texel)
            ..add(-(y + y0 - spec.half) * texel)
            ..add(c);
          normal
            ..add(-gx / q)
            ..add(gy / q)
            ..add(1 / q);
          tone.add((t[i] - 1) / spec.toneMax);
          blade.add(raw[h + 8]);
        }
      }
    }
    final nn = Float32List.fromList(normal);
    final rest = Float32List(tone.length);
    for (var i = 0; i < rest.length; i++) {
      rest[i] = spec.light(nn[i * 3], nn[i * 3 + 1], nn[i * 3 + 2]);
    }
    return EmblemModel._(spec, Float32List.fromList(pos), nn,
        Float32List.fromList(tone), rest, Uint8List.fromList(blade));
  }
}

/// Works out the dots of one emblem at one dotted size, for any angle. Keeps
/// its buffers, so a turning emblem allocates nothing per frame; the list it
/// returns is overwritten by the next call.
class EmblemSampler {
  final EmblemModel model;
  final EmblemSize size;

  final double _pitch;
  final int _reach, _cells, _w;
  final Float32List _depth;
  final Int32List _index;
  final Float32List _acc, _xyr;
  final Uint8List _cut;

  EmblemSampler(EmblemModel model, EmblemSize size)
      : this._(model, size, size.pitch!, (560 / size.pitch!).ceil());

  EmblemSampler._(this.model, this.size, this._pitch, this._reach)
      : _cells = 2 * _reach + 1,
        _w = (2 * _reach + 1) * size.sub,
        _depth = Float32List(
            (2 * _reach + 1) * size.sub * (2 * _reach + 1) * size.sub),
        _index = Int32List(
            (2 * _reach + 1) * size.sub * (2 * _reach + 1) * size.sub),
        _acc = Float32List((2 * _reach + 1) * (2 * _reach + 1) * 5),
        _xyr = Float32List((2 * _reach + 1) * (2 * _reach + 1) * 3),
        _cut = Uint8List((2 * _reach + 1) * (2 * _reach + 1));

  /// Steps 3 to 6: rotate, project, light, one dot per cell. The grid is fixed
  /// to the screen; dots change size and never travel with the figure.
  EmblemDots dots(double yaw, double pitch) {
    final m = model, sp = m.spec;
    final pos = m.pos, nor = m.normal;
    final px = sp.pivot[0], py = sp.pivot[1], pz = sp.pivot[2];
    final c = math.cos(yaw), s = math.sin(yaw);
    final cb = math.cos(pitch), sb = math.sin(pitch);
    final turned = s.abs() + sb.abs() > .002;
    final k = size.sub, n = _cells, w = _w;
    final q = k * sp.s / _pitch, mid = (w - 1) / 2;
    _depth.fillRange(0, _depth.length, -99);
    _index.fillRange(0, _index.length, -1);
    for (var i = 0, a = 0; i < m.length; i++, a += 3) {
      if (-nor[a] * s * cb + nor[a + 1] * sb + nor[a + 2] * c * cb < -.08) {
        continue; // faces away
      }
      final x = pos[a] - px, y = pos[a + 1] - py, z = pos[a + 2] - pz;
      final z1 = z * c - x * s;
      final ix = ((x * c + z * s + px) * q + mid + .5).floor();
      final iy = (mid - (y * cb - z1 * sb + py) * q + .5).floor();
      if (ix < 0 || iy < 0 || ix > w - 2 || iy > w - 2) continue;
      final depth = y * sb + z1 * cb, j = iy * w + ix;
      if (depth > _depth[j]) {
        _depth[j] = depth;
        _index[j] = i;
      }
      // The neighbour closes the gaps turning opens.
      if (turned && depth - .02 > _depth[j + 1]) {
        _depth[j + 1] = depth - .02;
        _index[j + 1] = i;
      }
    }

    _acc.fillRange(0, _acc.length, 0);
    final centre = (k - 1) / 2;
    for (var y = 0, j = 0; y < w; y++) {
      for (var x = 0; x < w; x++, j++) {
        final i = _index[j];
        if (i < 0) continue;
        var v = m.tone[i];
        if (turned) {
          final a = i * 3, nx = nor[a], ny = nor[a + 1], nz = nor[a + 2];
          final z1 = nz * c - nx * s;
          v *= (sp.light(nx * c + nz * s, ny * cb - z1 * sb,
                      ny * sb + z1 * cb) /
                  m.rest[i])
              .clamp(sp.lightLo, sp.lightHi);
        }
        final e = ((y ~/ k) * n + x ~/ k) * 5;
        _acc[e]++;
        _acc[e + 1] += v;
        _acc[e + 2] += x % k - centre;
        _acc[e + 3] += y % k - centre;
        _acc[e + 4] += m.blade[i];
      }
    }

    var out = 0;
    for (var j = 0, e = 0; j < n; j++) {
      for (var i = 0; i < n; i++, e += 5) {
        final f = _acc[e], cov = f / (k * k);
        if (cov <= .16) continue;
        final r = .54 *
            math.sqrt(math.min(1, cov * 1.1) *
                (_acc[e + 1] / f * size.gain).clamp(0.0, 1.0));
        if (r <= size.cut) continue;
        _xyr[out * 3] =
            sp.origin[0] + (i - _reach + _acc[e + 2] / f / k * .8) * _pitch;
        _xyr[out * 3 + 1] =
            sp.origin[1] + (j - _reach + _acc[e + 3] / f / k * .8) * _pitch;
        _xyr[out * 3 + 2] = r * _pitch;
        _cut[out] = _acc[e + 4] > f / 2 ? 1 : 0;
        out++;
      }
    }
    return EmblemDots(_xyr, _cut, out);
  }
}

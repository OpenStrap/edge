// One exercise clip in memory: a body, its equipment and how both move.
//
// The files and the maths follow the open clip format (MIT, see NOTICE.md):
// a clip holds joint matrices along the path of the movement, a rig holds the
// skin that hangs on those joints, and equipment is plain meshes. No Flutter
// here, so it runs in an isolate and in tests.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// A JSON header and the arrays it names.
class ClipAsset {
  ClipAsset(this.header, Uint8List bytes, [this._start = 0])
      // Typed views need the buffer to start at 0.
      : _bytes = bytes.offsetInBytes == 0 ? bytes : Uint8List.fromList(bytes);

  factory ClipAsset.clip(Uint8List bytes) {
    if (bytes.length < 16 || ascii.decode(bytes.sublist(0, 4), allowInvalid: true) != 'TTF1') {
      throw const FormatException('not a clip');
    }
    final start = ByteData.sublistView(bytes).getUint32(4, Endian.little);
    if (start < 16 || start % 16 != 0 || start > bytes.length) {
      throw const FormatException('damaged clip');
    }
    final header = jsonDecode(utf8.decode(Uint8List.sublistView(bytes, 8, start)));
    return ClipAsset(header as Map<String, dynamic>, bytes, start);
  }

  final Map<String, dynamic> header;
  final Uint8List _bytes;
  final int _start;

  (int, int) _span(String key, int unit) {
    final span = (header['layout'] as Map<String, dynamic>)[key] as List?;
    if (span == null) throw FormatException('no section $key');
    final from = _start + (span[0] as int), size = span[1] as int;
    if (from < _start || size < 0 || from + size > _bytes.length || size % unit != 0 || from % unit != 0) {
      throw FormatException('damaged section $key');
    }
    return (from, size ~/ unit);
  }

  Float32List floats(String key) {
    final (from, n) = _span(key, 4);
    return _bytes.buffer.asFloat32List(from, n);
  }

  Uint16List shorts(String key) {
    final (from, n) = _span(key, 2);
    return _bytes.buffer.asUint16List(from, n);
  }

  Uint8List octets(String key) {
    final (from, n) = _span(key, 1);
    return _bytes.buffer.asUint8List(from, n);
  }

  List<int> ints(String key) => [for (final v in header[key] as List? ?? const []) (v as num).toInt()];
}

/// A solid mesh, already where it stands in the scene.
class ClipMesh {
  ClipMesh(this.rest, this.restNormals, this.indices, this.counts, this.colors)
      : points = Float32List.fromList(rest),
        normals = Float32List.fromList(restNormals);

  factory ClipMesh.asset(ClipAsset a) => ClipMesh(
      a.floats('positions'), a.floats('normals'), a.shorts('indices'), a.ints('counts'), a.ints('colors'));

  /// 0 cylinder, 1 box, 2 ball, one metre in every direction.
  factory ClipMesh.shape(int shape, int color) {
    final v = <double>[], n = <double>[], t = <int>[];
    void add(double x, double y, double z, double nx, double ny, double nz) {
      v.addAll([x, y, z]);
      n.addAll([nx, ny, nz]);
    }

    void grid(int from, int rows, int cols) {
      for (var r = 0; r < rows; r++) {
        for (var c = 0; c < cols; c++) {
          final a = from + r * (cols + 1) + c, b = a + cols + 1;
          t.addAll([a, a + 1, b, a + 1, b + 1, b]);
        }
      }
    }

    if (shape == 1) {
      for (var axis = 0; axis < 3; axis++) {
        for (final s in const [-1.0, 1.0]) {
          final from = v.length ~/ 3;
          for (final (a, b) in const [(-.5, -.5), (.5, -.5), (-.5, .5), (.5, .5)]) {
            final p = [0.0, 0.0, 0.0], m = [0.0, 0.0, 0.0];
            p[axis] = s / 2;
            p[(axis + 1) % 3] = a;
            p[(axis + 2) % 3] = b;
            m[axis] = s;
            add(p[0], p[1], p[2], m[0], m[1], m[2]);
          }
          grid(from, 1, 1);
        }
      }
    } else if (shape == 0) {
      const cols = 24;
      for (var r = 0; r < 2; r++) {
        for (var c = 0; c <= cols; c++) {
          final a = 2 * math.pi * c / cols;
          add(math.cos(a) / 2, r - .5, math.sin(a) / 2, math.cos(a), 0, math.sin(a));
        }
      }
      grid(0, 1, cols);
      for (final s in const [-1.0, 1.0]) {
        final from = v.length ~/ 3;
        add(0, s / 2, 0, 0, s, 0);
        for (var c = 0; c <= cols; c++) {
          final a = 2 * math.pi * c / cols;
          add(math.cos(a) / 2, s / 2, math.sin(a) / 2, 0, s, 0);
          if (c > 0) t.addAll([from, from + c, from + c + 1]);
        }
      }
    } else {
      const rows = 12, cols = 20;
      for (var r = 0; r <= rows; r++) {
        for (var c = 0; c <= cols; c++) {
          final a = 2 * math.pi * c / cols, b = math.pi * r / rows;
          final x = math.sin(b) * math.cos(a), y = math.cos(b), z = math.sin(b) * math.sin(a);
          add(x / 2, y / 2, z / 2, x, y, z);
        }
      }
      grid(0, rows, cols);
    }
    return ClipMesh(Float32List.fromList(v), Float32List.fromList(n), Uint16List.fromList(t), [t.length], [color]);
  }

  final Float32List rest, restNormals, points, normals;
  final Uint16List indices;
  final List<int> counts, colors;
  bool visible = true;

  /// Scales, turns by the quaternion q and moves to p.
  void place(double px, double py, double pz, double qx, double qy, double qz, double qw,
      [double sx = 1, double sy = 1, double sz = 1]) {
    final l = math.sqrt(qx * qx + qy * qy + qz * qz + qw * qw);
    if (l == 0) {
      qw = 1;
    } else {
      qx /= l;
      qy /= l;
      qz /= l;
      qw /= l;
    }
    final a = 1 - 2 * (qy * qy + qz * qz), b = 2 * (qx * qy - qz * qw), c = 2 * (qx * qz + qy * qw);
    final d = 2 * (qx * qy + qz * qw), e = 1 - 2 * (qx * qx + qz * qz), f = 2 * (qy * qz - qx * qw);
    final g = 2 * (qx * qz - qy * qw), h = 2 * (qy * qz + qx * qw), i = 1 - 2 * (qx * qx + qy * qy);
    final scaled = sx != 1 || sy != 1 || sz != 1;
    for (var k = 0; k < rest.length; k += 3) {
      final x = rest[k] * sx, y = rest[k + 1] * sy, z = rest[k + 2] * sz;
      points[k] = a * x + b * y + c * z + px;
      points[k + 1] = d * x + e * y + f * z + py;
      points[k + 2] = g * x + h * y + i * z + pz;
      var nx = restNormals[k] / sx, ny = restNormals[k + 1] / sy, nz = restNormals[k + 2] / sz;
      if (scaled) {
        final m = math.sqrt(nx * nx + ny * ny + nz * nz);
        nx /= m;
        ny /= m;
        nz /= m;
      }
      normals[k] = a * nx + b * ny + c * nz;
      normals[k + 1] = d * nx + e * ny + f * nz;
      normals[k + 2] = g * nx + h * ny + i * nz;
    }
  }

  /// Stands a [width] x [depth] shape between the two ends at [v][at].
  void stretch(List<double> v, int at, double width, double depth) {
    final dx = v[at + 3] - v[at], dy = v[at + 4] - v[at + 1], dz = v[at + 5] - v[at + 2];
    final l = math.sqrt(dx * dx + dy * dy + dz * dz);
    visible = l > .0001;
    if (!visible) return;
    // From straight up to the line between the ends.
    final w = 1 + dy / l;
    final flip = w < 1e-6;
    place((v[at] + v[at + 3]) / 2, (v[at + 1] + v[at + 4]) / 2, (v[at + 2] + v[at + 5]) / 2,
        flip ? 1 : dz / l, 0, flip ? 0 : -dx / l, flip ? 0 : w, width, l, depth);
  }
}

/// Quaternion of the rotation in the 3x4 matrix at [m][k].
void _turn(List<double> m, int k, Float64List q, int o) {
  final a = m[k], b = m[k + 1], c = m[k + 2];
  final d = m[k + 4], e = m[k + 5], f = m[k + 6];
  final g = m[k + 8], h = m[k + 9], i = m[k + 10];
  final t = a + e + i;
  double x, y, z, w;
  if (t > 0) {
    final s = .5 / math.sqrt(t + 1);
    (x, y, z, w) = ((h - f) * s, (c - g) * s, (d - b) * s, .25 / s);
  } else if (a > e && a > i) {
    final s = 2 * math.sqrt(1 + a - e - i);
    (x, y, z, w) = (.25 * s, (b + d) / s, (c + g) / s, (h - f) / s);
  } else if (e > i) {
    final s = 2 * math.sqrt(1 + e - a - i);
    (x, y, z, w) = ((b + d) / s, .25 * s, (f + h) / s, (c - g) / s);
  } else {
    final s = 2 * math.sqrt(1 + i - a - e);
    (x, y, z, w) = ((c + g) / s, (f + h) / s, .25 * s, (d - b) / s);
  }
  final l = math.sqrt(x * x + y * y + z * z + w * w);
  q[o] = x / l;
  q[o + 1] = y / l;
  q[o + 2] = z / l;
  q[o + 3] = w / l;
}

/// a x b into out.
void _mul(Float64List a, int i, Float64List b, int j, Float64List out, int o) {
  final ax = a[i], ay = a[i + 1], az = a[i + 2], aw = a[i + 3];
  final bx = b[j], by = b[j + 1], bz = b[j + 2], bw = b[j + 3];
  out[o] = ax * bw + aw * bx + ay * bz - az * by;
  out[o + 1] = ay * bw + aw * by + az * bx - ax * bz;
  out[o + 2] = az * bw + aw * bz + ax * by - ay * bx;
  out[o + 3] = aw * bw - ax * bx - ay * by - az * bz;
}

/// The vector turned by the quaternion at [q][k].
(double, double, double) _rotate(Float64List q, int k, double x, double y, double z) {
  final qx = q[k], qy = q[k + 1], qz = q[k + 2], qw = q[k + 3];
  final tx = 2 * (qy * z - qz * y), ty = 2 * (qz * x - qx * z), tz = 2 * (qx * y - qy * x);
  return (
    x + qw * tx + qy * tz - qz * ty,
    y + qw * ty + qz * tx - qx * tz,
    z + qw * tz + qx * ty - qy * tx,
  );
}

class _Joint {
  /// Turning point for blends. Null for joints that blend as plain matrices.
  List<double>? pivot;
  final rest = Float64List(4)..[3] = 1;
  List<double> origin = [0, 0, 0];
}

/// The figure and its equipment. [pose] moves everything to a moment.
class ClipModel {
  ClipModel(this.clip, ClipAsset rig, ClipAsset Function(String name) equipment, List<double> shares) {
    final h = clip.header;
    final names = [for (final n in rig.header['joints'] as List) n as String];
    final rigName = h['rig'] as String;
    _joints = [for (final n in names) _joint(n, rigName, names.contains('spine'))];
    _holds = [
      for (final n in h['propJoints'] as List? ?? const [])
        names.contains(n) ? names.indexOf(n as String) : throw FormatException('no joint $n'),
    ];
    for (final i in _holds) {
      _joints[i].pivot ??= [0, 0, 0];
    }
    final n = names.length;
    _now = Float64List(12 * n);
    _real = Float64List(4 * n);
    _dual = Float64List(4 * n);

    final good = (h['paths'] as Map)['good'] as String;
    _depth = clip.floats('depth');
    _path = clip.floats(good);
    _keys = _path.length ~/ (12 * n);
    if (_keys < 2 || _path.length != 12 * n * _keys || _depth.isEmpty) {
      throw const FormatException('damaged path');
    }

    spans = rig.octets('spans');
    _bones = rig.octets('bones');
    _bind = rig.floats('bind');
    weld = rig.shorts('weld');
    uv = rig.shorts('uv');
    indices = rig.shorts('indices');
    points = Float32List(3 * spans.length);
    normals = Float32List(3 * spans.length);
    triangles = Uint16List(indices.length);
    for (var i = 0; i < indices.length; i++) {
      triangles[i] = weld[indices[i]];
    }
    _rest = Float32List(3 * spans.length);
    _arm = Uint8List(spans.length);
    for (var i = 0, c = 0; i < spans.length; i++) {
      for (var j = 0; j < spans[i]; j++, c++) {
        final b = _bones[c], w = _bind[4 * c + 3];
        final joint = _joints[b];
        final (x, y, z) = _rotate(joint.rest, 0, _bind[4 * c], _bind[4 * c + 1], _bind[4 * c + 2]);
        _rest[3 * i] += x + w * joint.origin[0];
        _rest[3 * i + 1] += y + w * joint.origin[1];
        _rest[3 * i + 2] += z + w * joint.origin[2];
        if (spans[i] > 1 && w > 0 && (names[b].startsWith('upper') || names[b].startsWith('fore'))) _arm[i] = 1;
      }
    }
    paint = _paint(shares);

    ClipMesh mesh(Object? name) => ClipMesh.asset(equipment(name as String));
    if (h['stationary'] case final name?) meshes.add(mesh(name));
    for (final p in h['pieces'] as List? ?? const []) {
      final v = [for (final x in (p as List).skip(1)) (x as num).toDouble()];
      meshes.add(mesh(p[0])..place(v[0], v[1], v[2], v[3], v[4], v[5], v[6]));
    }
    if (h['prop'] case final name?) {
      for (var i = 0; i < math.max(1, _holds.length); i++) {
        _props.add(mesh(name));
      }
      if (_holds.isEmpty) _bar = clip.floats('${good}Bar');
    }
    for (final raw in h['parts'] as List? ?? const []) {
      final p = [for (final x in raw as List) (x as num).toDouble()];
      final m = ClipMesh.shape(p[0].toInt(), p[3].toInt());
      if (p.length == 4) {
        _parts.add((m, p[1], p[2]));
      } else {
        meshes.add(m..stretch(p, 4, p[1], p[2]));
      }
    }
    if (_parts.isNotEmpty) _ends = clip.floats('${good}Parts');
    for (final name in h['rigid'] as List? ?? const []) {
      _rigid.add(mesh(name));
    }
    if (_rigid.isNotEmpty) _places = clip.floats('${good}Rigid');
    meshes.addAll([..._props, for (final (m, _, _) in _parts) m, ..._rigid]);
  }

  /// Reads a clip and what it needs from the folder of the clip store.
  factory ClipModel.load(String dir, String name, List<double> shares) {
    Uint8List read(String path) => Uint8List.fromList(gzip.decode(File('$dir/$path').readAsBytesSync()));
    ClipAsset pair(String path) => ClipAsset(
        jsonDecode(utf8.decode(read('$path.json.gz'))) as Map<String, dynamic>, read('$path.bin.gz'));
    final clip = ClipAsset.clip(read('clips/$name.bin.gz'));
    return ClipModel(clip, pair('rigs/${clip.header['rig']}'), (n) => pair('equipment/$n'), shares);
  }

  final ClipAsset clip;
  final List<ClipMesh> meshes = [];

  /// The seamless skin: three numbers per vertex.
  late final Float32List points, normals;
  late final Uint8List spans;

  /// Drawn corners, their place in the picture, and the skin vertex below each.
  late final Uint16List indices, triangles, weld, uv;

  /// How strongly each skin vertex takes the muscle colour, 0 to 1.
  late final Float32List paint;

  late final List<_Joint> _joints;
  late final List<int> _holds;
  late final Float64List _now, _real, _dual;
  late final Float32List _depth, _path, _bind, _rest;
  late final int _keys;
  late final Uint8List _bones, _arm;
  final List<ClipMesh> _props = [], _rigid = [];
  final List<(ClipMesh, double, double)> _parts = [];
  late final Float32List _bar, _ends, _places;

  double get seconds => _depth.length / (clip.header['fps'] as num);

  static _Joint _joint(String name, String rig, bool torso) {
    // Joint places on the two bodies. The files leave them to the player.
    final female = rig.endsWith('-female'), open = rig.contains('-palm-');
    final height = female ? 1.71 : 1.82;
    final s = name.endsWith('L') ? -1.0 : 1.0;
    List<double> at(double x, double y, double z) => [s * x * height, y * height, z * height];
    final j = _Joint();
    if (name.startsWith('upper')) j.pivot = female ? at(.081, .795, -.039) : at(.106, .782, -.029);
    if (name.startsWith('fore')) j.pivot = female ? at(.132, .646, -.035) : at(.162, .641, -.032);
    if (name.startsWith('grip')) {
      // Hands are made in their own axes, so they turn about their own origin.
      var ax = s * (open ? .38 : (female ? .43 : .35)), ay = -1.0, az = open ? .12 : .1;
      final l = math.sqrt(ax * ax + ay * ay + az * az);
      ax /= l;
      ay /= l;
      az /= l;
      final f = open ? -1.0 : 1.0;
      var sx = ay * f, sy = -ax * f;
      final m = math.sqrt(sx * sx + sy * sy);
      sx /= m;
      sy /= m;
      // Columns: side, along, side x along.
      _turn([
        sx, ax, sy * az, 0, //
        sy, ay, -sx * az, 0,
        0, az, sx * ay - sy * ax, 0,
      ], 0, j.rest, 0);
      final (x, y, z) = _rotate(j.rest, 0, 0, .09, open ? 0 : .015);
      final o = female ? at(.184, .541, 0) : at(.212, .52, -.004);
      j.origin = [o[0] + x, o[1] + y, o[2] + z];
      j.pivot = [0, 0, 0];
    }
    if (torso && (name == 'spine' || name == 'pelvis')) j.origin[1] = .6 * height;
    return j;
  }

  Float32List _paint(List<double> shares) {
    final n = spans.length;
    final weights = Float32List(n), share = Float32List(n);
    final faces = clip.shorts('faces');
    final counts = clip.ints('counts');
    final level = Float32List(indices.length ~/ 3);
    var at = 0;
    for (var g = 1; g < counts.length; g++) {
      final t = (g <= shares.length ? shares[g - 1] : 0.0).clamp(0.0, 1.0);
      // The picture fades with smoothstep. This is its inverse.
      final l = t == 0 ? 0.0 : .5 - math.sin(math.asin(1 - 2 * t) / 3);
      for (var i = 0; i < counts[g] ~/ 3; i++) {
        level[faces[at++]] = l;
      }
    }
    for (var i = 0; i < triangles.length; i++) {
      weights[triangles[i]] += level[i ~/ 3];
      share[triangles[i]]++;
    }
    for (var i = 0; i < n; i++) {
      share[i] = 1 / math.max(1, share[i]);
      weights[i] *= share[i];
    }
    // Spread along the skin only, so a hand on the chest does not take its colour.
    final next = Float32List(n);
    for (var pass = 0; pass < 6; pass++) {
      for (var i = 0; i < triangles.length; i += 3) {
        final a = triangles[i], b = triangles[i + 1], c = triangles[i + 2];
        final mean = (weights[a] + weights[b] + weights[c]) / 3;
        next[a] += mean;
        next[b] += mean;
        next[c] += mean;
      }
      for (var i = 0; i < n; i++) {
        weights[i] = next[i] * share[i];
        next[i] = 0;
      }
    }
    return weights;
  }

  /// Moves the body and the equipment to [time] seconds into the loop.
  void pose(double time) {
    final f = (time / seconds % 1) * _depth.length;
    final i = f.floor() % _depth.length;
    final from = _depth[i];
    var to = _depth[(i + 1) % _depth.length];
    // A path that ends in the pose it began with goes on to its end. Back to 0
    // from there would play the whole movement backwards in one frame.
    if (i == _depth.length - 1 && from - to > .5) to = 1;
    final x = (from + (f - f.floor()) * (to - from)).clamp(0.0, 1.0) * (_keys - 1);
    final key = math.min(x.floor(), _keys - 2);
    final t = x - key;
    final n = _joints.length;
    for (var j = 0; j < n; j++) {
      _blend(12 * (n * key + j), 12 * (n * (key + 1) + j), t, _joints[j].pivot, 12 * j);
    }
    double lerp(Float32List v, int size, int c) =>
        v[size * key + c] + t * (v[size * (key + 1) + c] - v[size * key + c]);
    final q = Float64List(4);
    for (final (i, m) in _props.indexed) {
      if (_holds.isEmpty) {
        m.place(lerp(_bar, 3, 0), lerp(_bar, 3, 1), lerp(_bar, 3, 2), 0, 0, 0, 1);
      } else {
        final k = 12 * _holds[i];
        _turn(_now, k, q, 0);
        m.place(_now[k + 3], _now[k + 7], _now[k + 11], q[0], q[1], q[2], q[3]);
      }
    }
    for (final (i, (m, width, depth)) in _parts.indexed) {
      m.stretch([for (var c = 0; c < 6; c++) lerp(_ends, 6 * _parts.length, 6 * i + c)], 0, width, depth);
    }
    for (final (i, m) in _rigid.indexed) {
      final v = [for (var c = 0; c < 7; c++) lerp(_places, 7 * _rigid.length, 7 * i + c)];
      m.place(v[0], v[1], v[2], v[3], v[4], v[5], v[6]);
    }
    _bend();
    _shade();
  }

  final _qa = Float64List(4), _qb = Float64List(4), _qc = Float64List(4);

  /// Blends around the joint. A plain mix of two rotations would thin the limb.
  void _blend(int a, int b, double t, List<double>? pivot, int k) {
    if (pivot == null || t <= 0 || t >= 1) {
      for (var c = 0; c < 12; c++) {
        _now[k + c] = _path[a + c] + t * (_path[b + c] - _path[a + c]);
      }
      return;
    }
    _turn(_path, a, _qa, 0);
    _turn(_path, b, _qb, 0);
    var dot = _qa[0] * _qb[0] + _qa[1] * _qb[1] + _qa[2] * _qb[2] + _qa[3] * _qb[3];
    final sign = dot < 0 ? -1.0 : 1.0;
    dot *= sign;
    var u = 1 - t, v = t;
    if (dot < .9995) {
      final angle = math.acos(dot), s = math.sin(angle);
      u = math.sin(u * angle) / s;
      v = math.sin(v * angle) / s;
    }
    var l = 0.0;
    for (var c = 0; c < 4; c++) {
      _qa[c] = u * _qa[c] + v * sign * _qb[c];
      l += _qa[c] * _qa[c];
    }
    l = math.sqrt(l);
    final x = _qa[0] / l, y = _qa[1] / l, z = _qa[2] / l, w = _qa[3] / l;
    _now[k] = 1 - 2 * (y * y + z * z);
    _now[k + 1] = 2 * (x * y - z * w);
    _now[k + 2] = 2 * (x * z + y * w);
    _now[k + 4] = 2 * (x * y + z * w);
    _now[k + 5] = 1 - 2 * (x * x + z * z);
    _now[k + 6] = 2 * (y * z - x * w);
    _now[k + 8] = 2 * (x * z - y * w);
    _now[k + 9] = 2 * (y * z + x * w);
    _now[k + 10] = 1 - 2 * (x * x + y * y);
    for (var r = 0; r < 12; r += 4) {
      double at(int m) =>
          _path[m + r] * pivot[0] + _path[m + r + 1] * pivot[1] + _path[m + r + 2] * pivot[2] + _path[m + r + 3];
      final p = at(a);
      _now[k + r + 3] = p +
          t * (at(b) - p) -
          (_now[k + r] * pivot[0] + _now[k + r + 1] * pivot[1] + _now[k + r + 2] * pivot[2]);
    }
  }

  void _bend() {
    for (var i = 0; i < _joints.length; i++) {
      final k = 12 * i, j = _joints[i];
      _turn(_now, k, _qa, 0);
      for (var c = 0; c < 4; c++) {
        _qb[c] = c < 3 ? -j.rest[c] : j.rest[c];
      }
      _mul(_qa, 0, _qb, 0, _real, 4 * i);
      final (x, y, z) = _rotate(_real, 4 * i, j.origin[0], j.origin[1], j.origin[2]);
      _qc[0] = (_now[k + 3] - x) / 2;
      _qc[1] = (_now[k + 7] - y) / 2;
      _qc[2] = (_now[k + 11] - z) / 2;
      _qc[3] = 0;
      _mul(_qc, 0, _real, 4 * i, _dual, 4 * i);
    }
    final now = _now, bind = _bind, bones = _bones, real = _real, dual = _dual;
    for (var i = 0, c = 0; i < spans.length; i++) {
      final end = c + spans[i];
      var x = 0.0, y = 0.0, z = 0.0;
      if (_arm[i] == 1) {
        // Dual quaternions keep the shoulder and the elbow round.
        var rx = 0.0, ry = 0.0, rz = 0.0, rw = 0.0, dx = 0.0, dy = 0.0, dz = 0.0, dw = 0.0;
        for (; c < end; c++) {
          final b = 4 * bones[c];
          var w = bind[4 * c + 3];
          if (rx * real[b] + ry * real[b + 1] + rz * real[b + 2] + rw * real[b + 3] < 0) w = -w;
          rx += w * real[b];
          ry += w * real[b + 1];
          rz += w * real[b + 2];
          rw += w * real[b + 3];
          dx += w * dual[b];
          dy += w * dual[b + 1];
          dz += w * dual[b + 2];
          dw += w * dual[b + 3];
        }
        final l = math.sqrt(rx * rx + ry * ry + rz * rz + rw * rw);
        final s = l == 0 ? 1.0 : 1 / l;
        rx *= s;
        ry *= s;
        rz *= s;
        rw *= s;
        dx *= s;
        dy *= s;
        dz *= s;
        dw *= s;
        final px = _rest[3 * i], py = _rest[3 * i + 1], pz = _rest[3 * i + 2];
        final tx = 2 * (ry * pz - rz * py), ty = 2 * (rz * px - rx * pz), tz = 2 * (rx * py - ry * px);
        // Turn, then the shift 2 x dual x conjugate(real).
        x = px + rw * tx + ry * tz - rz * ty + 2 * (-dw * rx + dx * rw - dy * rz + dz * ry);
        y = py + rw * ty + rz * tx - rx * tz + 2 * (-dw * ry + dy * rw - dz * rx + dx * rz);
        z = pz + rw * tz + rx * ty - ry * tx + 2 * (-dw * rz + dz * rw - dx * ry + dy * rx);
      } else {
        for (; c < end; c++) {
          final k = 12 * bones[c];
          final bx = bind[4 * c], by = bind[4 * c + 1], bz = bind[4 * c + 2], w = bind[4 * c + 3];
          x += now[k] * bx + now[k + 1] * by + now[k + 2] * bz + now[k + 3] * w;
          y += now[k + 4] * bx + now[k + 5] * by + now[k + 6] * bz + now[k + 7] * w;
          z += now[k + 8] * bx + now[k + 9] * by + now[k + 10] * bz + now[k + 11] * w;
        }
      }
      points[3 * i] = x;
      points[3 * i + 1] = y;
      points[3 * i + 2] = z;
    }
  }

  void _shade() {
    final p = points, n = normals, t = triangles;
    n.fillRange(0, n.length, 0);
    for (var i = 0; i < t.length; i += 3) {
      final a = 3 * t[i], b = 3 * t[i + 1], c = 3 * t[i + 2];
      final px = p[a], py = p[a + 1], pz = p[a + 2];
      final ux = p[b] - px, uy = p[b + 1] - py, uz = p[b + 2] - pz;
      final vx = p[c] - px, vy = p[c + 1] - py, vz = p[c + 2] - pz;
      final x = uy * vz - uz * vy, y = uz * vx - ux * vz, z = ux * vy - uy * vx;
      n[a] += x;
      n[a + 1] += y;
      n[a + 2] += z;
      n[b] += x;
      n[b + 1] += y;
      n[b + 2] += z;
      n[c] += x;
      n[c + 1] += y;
      n[c + 2] += z;
    }
    for (var i = 0; i < n.length; i += 3) {
      final x = n[i], y = n[i + 1], z = n[i + 2];
      final l = math.sqrt(x * x + y * y + z * z);
      final s = l == 0 ? 0.0 : 1 / l;
      n[i] = x * s;
      n[i + 1] = y * s;
      n[i + 2] = z * s;
    }
  }
}

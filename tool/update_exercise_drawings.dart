// Refresh assets/exercise_drawings/ from Workout Guide.
//
// Maintainer tool, not app code. Run from the repo root:
//
//   dart run tool/update_exercise_drawings.dart
//
// Source:  https://github.com/bryllim/workout-guide at [_commit]
// Artwork: Workout Guide by Bryl Lim, from Everkinetic
//          (https://github.com/everkinetic/data)
// License: CC BY-SA 4.0, https://creativecommons.org/licenses/by-sa/4.0/
//          The files written here stay under it, apart from the AGPL code.
// Changes: only the drawings named in lib/ui2/activity/exercise_drawings.dart,
//          two of the three frames; coordinates rounded to 0.1 of a 512-unit
//          canvas; canvas cropped to what the two frames cover. The app
//          recolours them when it draws them.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:openstrap_edge/ui2/activity/exercise_drawings.dart';

const _commit = 'aac599224bb9780305239607ef98540b7e0ce389';
const _source = 'https://raw.githubusercontent.com/bryllim/workout-guide/'
    '$_commit/packages/workout-guide/assets';

/// Room around the crop, in canvas units.
const _margin = 6;

/// Every upstream frame is exactly this. Anything else needs a look first.
final _frame = RegExp(
  r'^<svg xmlns="http://www\.w3\.org/2000/svg" width="512" height="512" '
  r'viewBox="0 0 512 512"><path fill="#fff" fill-rule="evenodd" '
  r'd="([^"]+)"/></svg>\s*$',
);

Future<void> main() async {
  final client = HttpClient()..userAgent = 'OpenStrap exercise drawing updater';
  try {
    final out = <String, String>{};
    // Everything is fetched and checked before a file is touched.
    for (final slug in exerciseDrawings.values.toSet()) {
      final paths = await Future.wait([
        for (final f in exerciseDrawingFrames(slug))
          _fetch(client, Uri.parse('$_source/$slug/frame-$f.svg')),
      ]);
      final box = _square([for (final p in paths) p.bounds]);
      for (final (i, f) in exerciseDrawingFrames(slug).indexed) {
        out[exerciseDrawingAsset(slug, f)] =
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="$box">'
            '<path fill="#fff" fill-rule="evenodd" d="${paths[i].d}"/></svg>\n';
      }
    }

    final dir = Directory(exerciseDrawingDir);
    if (dir.existsSync()) {
      for (final f in dir.listSync().whereType<File>()) {
        if (f.path.endsWith('.svg')) f.deleteSync();
      }
    }
    dir.createSync(recursive: true);
    for (final e in out.entries) {
      File(e.key).writeAsStringSync(e.value);
    }
    final bytes = out.values.fold(0, (n, s) => n + s.length);
    stdout.writeln('Wrote ${out.length} frames, ${bytes ~/ 1024} KB.');
  } finally {
    client.close(force: true);
  }
}

Future<SlimPath> _fetch(HttpClient client, Uri url) async {
  final response = await (await client.getUrl(url)).close();
  if (response.statusCode != HttpStatus.ok) {
    throw HttpException('HTTP ${response.statusCode}', uri: url);
  }
  final svg = await utf8.decoder.bind(response).join();
  final d = _frame.firstMatch(svg)?.group(1);
  if (d == null) throw FormatException('Review the changed SVG: $url');
  return slimPath(d);
}

/// One square for all the frames of a drawing, so it does not jump or change
/// size between them.
String _square(List<Rectangle<double>> frames) {
  final b = frames.reduce((a, b) => a.boundingBox(b));
  final side = max(b.width, b.height).ceil() + 2 * _margin;
  final x = (b.left + b.width / 2 - side / 2).round();
  final y = (b.top + b.height / 2 - side / 2).round();
  return '$x $y $side $side';
}

/// [bounds] covers the control points, so never less than the ink (bar an
/// arc's bulge, which [_margin] is for).
typedef SlimPath = ({String d, Rectangle<double> bounds});

/// For each argument of a command: 0 moves with x, 1 with y, null is neither
/// (an arc's radii, angle and flags).
const _axes = <String, List<int?>>{
  'm': [0, 1],
  'l': [0, 1],
  't': [0, 1],
  'h': [0],
  'v': [1],
  's': [0, 1, 0, 1],
  'q': [0, 1, 0, 1],
  'c': [0, 1, 0, 1, 0, 1],
  'a': [null, null, null, null, null, 0, 1],
  'z': [],
};

final _command = RegExp(r'[\s,]*([A-Za-z])');
final _number = RegExp(r'[\s,]*([-+]?(?:\d*\.\d+|\d+\.?)(?:[eE][-+]?\d+)?)');
// An arc's flags may be written with nothing between them and the next number.
final _flag = RegExp(r'[\s,]*([01])');

/// The same path in relative commands with coordinates in tenths. Each point is
/// rounded where it lies on the canvas, not as an offset, so the error never
/// adds up along the line.
SlimPath slimPath(String d) {
  final out = StringBuffer();
  final end = d.trimRight().length;
  var i = 0;
  String? command; // as written, or as implied by a run of numbers
  String? last; // the command the next numbers would continue in the output
  // [x, y]: the exact position, and the same in rounded tenths.
  var at = [0.0, 0.0], start = [0.0, 0.0];
  var pen = [0, 0], penStart = [0, 0];
  var left = double.infinity, top = double.infinity;
  var right = double.negativeInfinity, bottom = double.negativeInfinity;

  while (i < end) {
    final c = _command.matchAsPrefix(d, i);
    if (c != null) {
      command = c.group(1)!;
      i = c.end;
    }
    final k = command?.toLowerCase();
    final axes = _axes[k];
    if (axes == null || (c == null && k == 'z')) {
      throw FormatException('Unreadable path', d, i);
    }
    if (k == 'z') {
      out.write('z');
      at = [...start];
      pen = [...penStart];
      last = null;
      continue;
    }
    final relative = command == k;
    final next = [...at];
    final nextPen = [...pen];
    final args = StringBuffer();
    for (final (j, axis) in axes.indexed) {
      final m = (k == 'a' && (j == 3 || j == 4) ? _flag : _number)
          .matchAsPrefix(d, i);
      if (m == null) throw FormatException('Unreadable path', d, i);
      i = m.end;
      var v = double.parse(m.group(1)!);
      var tenths = (v * 10).round();
      if (axis != null) {
        if (relative) v += at[axis];
        final rounded = (v * 10).round();
        tenths = rounded - pen[axis];
        next[axis] = v;
        nextPen[axis] = rounded;
        if (axis == 0) {
          left = min(left, v);
          right = max(right, v);
        } else {
          top = min(top, v);
          bottom = max(bottom, v);
        }
      }
      final s = _tenths(tenths);
      if (args.isNotEmpty && !s.startsWith('-')) args.write(' ');
      args.write(s);
    }
    final text = args.toString();
    out
      ..write(k != last ? k : (text.startsWith('-') ? '' : ' '))
      ..write(text);
    at = next;
    pen = nextPen;
    if (k == 'm') {
      start = [...at];
      penStart = [...pen];
      command = relative ? 'l' : 'L';
    }
    // More pairs after a move are lines.
    last = k == 'm' ? 'l' : k;
  }
  return (
    d: out.toString(),
    bounds: Rectangle(left, top, right - left, bottom - top),
  );
}

String _tenths(int n) {
  final whole = n.abs() ~/ 10, rest = n.abs() % 10;
  return '${n < 0 ? '-' : ''}'
      '${whole == 0 && rest != 0 ? '' : whole}'
      '${rest == 0 ? '' : '.$rest'}';
}

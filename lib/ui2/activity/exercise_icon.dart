// A small line pictogram per movement, so a list of lifts can be told apart at
// a glance. Drawn on Lucide's 24-unit grid with round caps to sit beside its
// icons, which have a dumbbell and nothing more specific. One per movement, not
// per exercise: an incline press and a flat press share theirs.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../skeleton/guide_plot.dart' show GuideDecoration;
import 'catalogue.dart' show exerciseByKey;

/// [circles] are centres (the head first, then a plate seen end-on); [lines]
/// are polylines as x, y, x, y…
enum Movement {
  /// Lying press.
  bench([(4.5, 13)], [
    [8, 14.5, 15.5, 14.5, 19, 17, 19, 21],
    [3, 18, 15, 18],
    [5, 18, 5, 21],
    [13, 18, 13, 21],
    [9.5, 14.5, 9.5, 7.5],
    [5.5, 5, 13.5, 5],
    [5.5, 2.5, 5.5, 7.5],
    [13.5, 2.5, 13.5, 7.5],
  ]),
  /// Arms closing from the sides.
  fly([(12, 8)], [
    [12, 11.5, 12, 17],
    [12, 17, 9, 21],
    [12, 17, 15, 21],
    [12, 12.5, 7, 12, 3.5, 7],
    [12, 12.5, 17, 12, 20.5, 7],
    [2, 5, 5, 5],
    [19, 5, 22, 5],
  ]),
  pushUp([(19, 8)], [
    [16.5, 11, 3, 18],
    [15.5, 11.5, 15.5, 19],
    [2, 21, 22, 21],
  ]),
  /// Bar over the head: presses, cleans, snatches.
  overhead([(12, 8.5)], [
    [12, 12, 12, 17],
    [12, 17, 9, 21.5],
    [12, 17, 15, 21.5],
    [12, 12.5, 7.5, 10.5, 7.5, 4],
    [12, 12.5, 16.5, 10.5, 16.5, 4],
    [3, 4, 21, 4],
    [3, 2, 3, 6],
    [21, 2, 21, 6],
  ]),
  /// Arms out to the side.
  lateralRaise([(12, 4.5)], [
    [12, 8, 12, 15],
    [12, 15, 9, 21],
    [12, 15, 15, 21],
    [12, 9.5, 4, 9.5],
    [12, 9.5, 20, 9.5],
    [3, 7.5, 3, 11.5],
    [21, 7.5, 21, 11.5],
  ]),
  row([(17, 6)], [
    [14.5, 8, 6, 11, 9, 16, 6.5, 21],
    [13, 8.5, 11, 13, 14, 16],
    [10, 18, 18, 18],
    [10, 16, 10, 20],
    [18, 16, 18, 20],
  ]),
  pulldown([(12, 9)], [
    [12, 12.5, 12, 18],
    [8, 18, 16, 18],
    [9.5, 18, 9.5, 21.5],
    [14.5, 18, 14.5, 21.5],
    [12, 13, 7, 10, 5.5, 5],
    [12, 13, 17, 10, 18.5, 5],
    [4, 5, 20, 5],
    [12, 5, 12, 2],
  ]),
  pullUp([(12, 7.5)], [
    [2, 3, 22, 3],
    [12, 11, 12, 16],
    [12, 11.5, 8, 9, 7, 3],
    [12, 11.5, 16, 9, 17, 3],
    [12, 16, 10, 19, 11, 22],
    [12, 16, 14, 19, 13, 22],
  ]),
  /// Between two bars, elbows bent.
  dip([(12, 4.5)], [
    [12, 8, 12, 15],
    [12, 15, 10.5, 18, 12, 21.5],
    [12, 15, 14.5, 18, 16, 21.5],
    [12, 8.5, 7, 8, 6, 13],
    [12, 8.5, 17, 8, 18, 13],
    [3, 13, 8.5, 13],
    [15.5, 13, 21, 13],
  ]),
  curl([(9, 4.5)], [
    [9, 8, 9, 15],
    [9, 15, 7, 21],
    [9, 15, 11, 21],
    [9, 9, 10, 13.5, 15.5, 10.5],
    [14, 7.5, 18.5, 12.5],
    [12.8, 8.8, 15.2, 6.2],
    [17.3, 13.7, 19.7, 11.3],
  ]),
  /// Cable pushdown.
  triceps([(9, 4.5)], [
    [9, 8, 9, 15],
    [9, 15, 7, 21],
    [9, 15, 11, 21],
    [9, 9, 11, 12.5, 16, 14.5],
    [13.5, 16, 18, 13],
    [18, 2, 18, 13],
  ]),
  squat([(13, 5.5)], [
    [11, 9, 7.5, 15, 14.5, 15.5, 13, 21],
    [13, 21, 16.5, 21],
    [10.5, 10, 17, 10.5],
  ]),
  lunge([(11, 4.5)], [
    [11, 8, 11, 14],
    [11, 14, 17, 15, 17, 21],
    [11, 14, 8, 19, 3, 20],
    [11, 9, 11, 13],
    [17, 21, 19.5, 21],
  ]),
  /// Deadlifts and swings.
  hinge([(18, 5), (17, 18.5)], [
    [15.5, 7, 8, 9.5, 10.5, 15, 9.5, 21],
    [9.5, 21, 12, 21],
    [15.2, 7.5, 16.5, 15.5],
  ]),
  hipThrust([(4.5, 10)], [
    [7.5, 11.5, 14.5, 11.5, 18.5, 15, 18.5, 21],
    [18.5, 21, 21, 21],
    [4, 14.5, 7.5, 14.5],
    [4, 14.5, 4, 21],
    [7.5, 14.5, 7.5, 21],
    [13, 6, 13, 11.5],
  ]),
  /// Seated leg machines.
  legMachine([(5, 8)], [
    [6, 11.5, 9, 17, 14.5, 11.5, 18, 9],
    [15.5, 5, 20.5, 13],
    [3, 12, 6.5, 20, 12, 20],
  ]),
  calfRaise([(12, 4.5)], [
    [12, 8, 12, 14],
    [12, 14, 10.5, 19],
    [12, 14, 13.5, 19],
    [12, 9.5, 8.5, 13],
    [12, 9.5, 15.5, 13],
    [7, 21.5, 17, 21.5],
    [19.5, 17, 19.5, 10],
    [17.5, 12, 19.5, 10, 21.5, 12],
  ]),
  /// Bar held at the thighs: shrugs, upright rows.
  shrug([(12, 6)], [
    [12, 10, 12, 16],
    [12, 16, 9.5, 21.5],
    [12, 16, 14.5, 21.5],
    [12, 10.5, 7.5, 11, 7, 16],
    [12, 10.5, 16.5, 11, 17, 16],
    [3, 16, 21, 16],
    [3, 14, 3, 18],
    [21, 14, 21, 18],
  ]),
  core([(7, 9)], [
    [8.5, 12, 11, 18, 16, 12.5, 18.5, 18.5],
    [2.5, 21, 21.5, 21],
    [9.5, 13.5, 14, 11.5],
  ]),
  plank([(19.5, 10.5)], [
    [17, 12.5, 3, 17.5],
    [16, 13, 16, 18, 20, 18],
    [2, 21, 22, 21],
  ]),
  legRaise([(11.8, 8)], [
    [3, 3, 14, 3],
    [8, 11.5, 8, 17, 18, 15.5],
    [8, 11.5, 8, 3],
  ]);

  const Movement(this.circles, this.lines);
  final List<(double, double)> circles;
  final List<List<double>> lines;
}

/// First match wins, so the specific names sit above the words they contain:
/// "leg curl" above "curl", "calf press" above "press".
final _byName = <(RegExp, Movement)>[
  for (final (pattern, movement) in const [
    (r'push-?ups?|burpee', Movement.pushUp),
    (r'(pull|chin|muscle)[- ]?ups?|dead hang', Movement.pullUp),
    (r'\bdips?\b', Movement.dip),
    (r'plank|mountain climber', Movement.plank),
    (r'hanging (leg|knee) raise|toes-to-bar', Movement.legRaise),
    (r'calf', Movement.calfRaise),
    (r'crunch|sit-up|twist|leg raise|woodchop|rotation|rotary|pallof|side bend|dragon flag|\bv-up|hollow hold|l-sit',
        Movement.core),
    (r'shrug|upright row', Movement.shrug),
    (r'hip thrust|glute bridge', Movement.hipThrust),
    (r'leg (press|extension|curl)|hamstring curl', Movement.legMachine),
    (r'lunge|split squat|bulgarian|step-up', Movement.lunge),
    (r'squat|wall sit', Movement.squat),
    (r'dead ?lift|rdl|pull through|swing', Movement.hinge),
    (r'tricep|overhead extension|skull ?crusher|pushdown|jm press|tate press', Movement.triceps),
    (r'curl', Movement.curl),
    (r'pull ?down|pullover', Movement.pulldown),
    (r'\brows?\b|face ?pull', Movement.row),
    (r'raise|reverse fly|rear delt|butterfly reverse', Movement.lateralRaise),
    (r'fly|cross-over', Movement.fly),
    (r'clean|snatch|jerk|(shoulder|overhead|landmine) press',
        Movement.overhead),
    (r'press|bench', Movement.bench),
  ])
    (RegExp(pattern, caseSensitive: false), movement),
];

/// The movement of a catalogue exercise, read off its English name. Null when
/// the name says none of them, or the exercise is not in the catalogue.
Movement? movementOf(String exerciseKey) {
  final name = exerciseByKey(exerciseKey)?.label;
  if (name == null) return null;
  for (final (pattern, movement) in _byName) {
    if (pattern.hasMatch(name)) return movement;
  }
  return null;
}

/// Decorative: the exercise's name is always beside it. A lift with no
/// pictogram keeps the dumbbell.
class ExerciseIcon extends StatelessWidget {
  const ExerciseIcon(this.exerciseKey,
      {super.key, required this.color, this.size = 26});

  final String exerciseKey;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    final m = movementOf(exerciseKey);
    return m == null
        ? Icon(LucideIcons.dumbbell, size: size, color: color)
        : CustomPaint(
            size: Size.square(size), painter: MovementPainter(m, color));
  }
}

class MovementPainter extends CustomPainter implements GuideDecoration {
  const MovementPainter(this.movement, this.color);
  final Movement movement;
  final Color color;

  @override
  void paint(Canvas cv, Size s) {
    final u = s.shortestSide / 24;
    final ink = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7 * u
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = color;
    // One path, so a translucent ink does not darken where strokes cross.
    final path = Path();
    for (final (x, y) in movement.circles) {
      path.addOval(Rect.fromCircle(center: Offset(x * u, y * u), radius: 2.3 * u));
    }
    for (final l in movement.lines) {
      path.moveTo(l[0] * u, l[1] * u);
      for (var i = 2; i < l.length; i += 2) {
        path.lineTo(l[i] * u, l[i + 1] * u);
      }
    }
    cv.drawPath(path, ink);
  }

  @override
  bool shouldRepaint(MovementPainter o) =>
      o.movement != movement || o.color != color;
}

// The two ends of an exercise, one after the other in a loop: what the lift
// looks like, where ExerciseIcon only says which kind it is. Artwork is Workout
// Guide by Bryl Lim, from Everkinetic, CC BY-SA 4.0 (see NOTICE.md).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../theme.dart' show Motion;
import 'exercise_drawings.dart';
import 'exercise_icon.dart';

/// How long each pose stays up.
const kExerciseDrawingPose = Duration(milliseconds: 700);

/// Decorative: the exercise's name is always beside it. Falls back to the
/// pictogram for an exercise with no drawing, or a drawing that does not load.
class ExerciseDrawing extends StatefulWidget {
  const ExerciseDrawing(this.exerciseKey,
      {super.key, required this.color, required this.size});

  final String exerciseKey;
  final Color color;
  final double size;

  @override
  State<ExerciseDrawing> createState() => _ExerciseDrawingState();
}

class _ExerciseDrawingState extends State<ExerciseDrawing> {
  Timer? _next;
  int _pose = 0;
  bool _moving = false;

  /// A pose did not load: stay on the one showing.
  bool _broken = false;

  List<String> get _assets {
    final slug = exerciseDrawings[widget.exerciseKey];
    return [
      if (slug != null)
        for (final f in exerciseDrawingFrames(slug))
          exerciseDrawingAsset(slug, f),
    ];
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _restart();
  }

  @override
  void didUpdateWidget(ExerciseDrawing old) {
    super.didUpdateWidget(old);
    if (old.exerciseKey != widget.exerciseKey) _restart();
  }

  @override
  void dispose() {
    _next?.cancel();
    super.dispose();
  }

  void _restart() {
    _next?.cancel();
    _pose = 0;
    _broken = false;
    // Not under a covering page, and not with reduced motion.
    _moving = _assets.length > 1 &&
        Motion.enabled(context) &&
        TickerMode.valuesOf(context).enabled;
    if (_moving) _next = Timer(kExerciseDrawingPose, _flip);
  }

  // Each pose is timed from the frame that drew the last one. With the app in
  // the background no frame comes, so nothing keeps waking the phone.
  void _flip() {
    if (_broken) return;
    setState(() => _pose = 1 - _pose);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_moving) return;
      _next?.cancel();
      _next = Timer(kExerciseDrawingPose, _flip);
    });
  }

  Widget _icon() => Center(
        child: ExerciseIcon(widget.exerciseKey,
            color: widget.color, size: widget.size * .65),
      );

  // Keyed, or a list row reused for another exercise keeps the old drawing until
  // the new one has loaded.
  Widget _drawing(String asset, Widget Function() fallback) => SvgPicture.asset(
        asset,
        key: ValueKey(asset),
        width: widget.size,
        height: widget.size,
        colorFilter: ColorFilter.mode(widget.color, BlendMode.srcIn),
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) {
          _broken = true;
          return fallback();
        },
      );

  @override
  Widget build(BuildContext context) {
    final assets = _assets;
    Widget first() => _drawing(assets.first, _icon);
    return SizedBox.square(
      dimension: widget.size,
      child: assets.isEmpty
          ? _icon()
          : !_moving
              ? first()
              // Both stay loaded, so a pose never blinks in.
              : RepaintBoundary(
                  child: IndexedStack(
                    index: _pose,
                    children: [first(), _drawing(assets.last, first)],
                  ),
                ),
    );
  }
}

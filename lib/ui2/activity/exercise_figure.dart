// The big picture of an exercise: the 3D figure when its files are on the
// phone, the drawing when they are not. The files come and go on their own
// (see ClipStore), so nothing here says so.

import 'package:flutter/material.dart';

import '../../exercise3d/clip_player.dart';
import '../../exercise3d/clip_store.dart';
import '../../exercise3d/exercise_clips.dart';
import 'exercise_drawing.dart';

class ExerciseFigure extends StatelessWidget {
  const ExerciseFigure(this.exerciseKey, {super.key, required this.color, this.height = 260});

  final String exerciseKey;
  final Color color;

  /// Of the 3D figure, as wide as there is room.
  final double height;

  @override
  Widget build(BuildContext context) {
    final store = ClipStore.instance;
    final drawing = ExerciseDrawing(exerciseKey, color: color, size: 200);
    final clip = exerciseClips[exerciseKey];
    if (clip == null) return Center(child: drawing);
    final (name, shares) = clip;
    return ListenableBuilder(
      listenable: store,
      builder: (_, _) {
        for (final body in ['$name-male', '$name-female']) {
          if (!store.isReady(body)) continue;
          return ClipPlayer(
            dir: store.dir!.path,
            clip: body,
            shares: [for (final s in shares) s / 100],
            height: height,
            fallback: drawing,
          );
        }
        return Center(child: drawing);
      },
    );
  }
}

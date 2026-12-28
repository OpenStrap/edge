# Notice

Edge is an independent, open-source project (AGPL-3.0, see `LICENSE`; versions up to
commit 1140dac1 were MIT, see `NOTICE`). It
is not affiliated with, sponsored by, or endorsed by WHOOP, Inc. or any of its
trademarks.

No WHOOP source code, binaries, firmware, or copyrighted assets are included
in this repository.

## wger exercise data

`lib/ui2/activity/wger_exercises.g.dart` contains selected fields (names,
aliases, muscles, equipment, categories) from the [wger](https://wger.de)
exercise database, limited to the movements listed in
`tool/wger_weightlifting_selection.dart`. Each entry is available under
CC BY-SA 3.0, CC BY-SA 4.0 or CC0, and each row keeps its source UUID and the
author/license credits of its base data and translations. This data stays under
those licenses, separate from the AGPL-licensed code. Refresh with
`dart run tool/update_wger_exercises.dart`.

## Exercise drawings

Workout Guide by Bryl Lim, from Everkinetic, CC BY-SA 4.0.

`assets/exercise_drawings/` contains drawings from
[Workout Guide](https://github.com/bryllim/workout-guide) by
[Bryl Lim](https://bryllim.com), based on
[Everkinetic](https://github.com/everkinetic/data), at commit
`aac599224bb9780305239607ef98540b7e0ce389`. They are licensed under
[CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).

Changes made: only the drawings that match an exercise in the app are included
(`lib/ui2/activity/exercise_drawings.dart`), with two of the three frames of
each; coordinates are rounded and the canvas is cropped; the app recolours them
to its theme.

These files, with those changes, stay under CC BY-SA 4.0, separate from the
AGPL-licensed code. Refresh with `dart run tool/update_exercise_drawings.dart`.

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

## Year wrap figures

`lib/ui2/yearwrap/year_glyphs.dart` holds the outlines of the digits, comma and
period of [Anybody](https://github.com/Etcetera-Type-Co/Anybody), Copyright 2020
The Anybody Project Authors, under the SIL Open Font License 1.1
(`assets/fonts/Anybody/OFL.txt`).

## 3D exercise figures

The figures, motion clips and equipment that the app downloads for the exercises
a person logs come from
[talktofit-3d-exercises](https://github.com/cihataykas/talktofit-3d-exercises)
at commit `f28f0b3`, and `lib/exercise3d/clip_model.dart` and
`lib/exercise3d/clip_raster.dart` are ported from its player. The files are
unchanged apart from gzip.

MIT License, Copyright (c) 2026 Mustafa Cihat Aykaş. The gym machines
(`equipment/gym-*`): MIT License, Copyright (c) 2026 devteamdrew.

> Permission is hereby granted, free of charge, to any person obtaining a copy
> of this software and associated documentation files (the "Software"), to deal
> in the Software without restriction, including without limitation the rights
> to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
> copies of the Software, and to permit persons to whom the Software is
> furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all
> copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
> IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
> FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
> AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
> LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
> OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
> SOFTWARE.

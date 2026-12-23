// bestStreakOf is one forward pass; it must agree with the definition it
// replaced: the best streakOf over every prefix of the history.
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';

int _oracle(List<StreakDay> cells, StreakRestMode rest) {
  var best = 0;
  for (var e = 0; e < cells.length; e++) {
    final r = streakOf(cells.sublist(0, e + 1), rest: rest).days;
    if (r > best) best = r;
  }
  return best;
}

void main() {
  test('agrees with the best over every prefix, on random histories', () {
    final rng = Random(7);
    for (final rest in StreakRestMode.values) {
      for (var t = 0; t < 4000; t++) {
        final n = 1 + rng.nextInt(70);
        // Worked days are common, so long runs and bridges both occur.
        final p = [0.5, 0.75, 0.9][rng.nextInt(3)];
        final cells = <StreakDay>[
          for (var i = 0; i < n; i++)
            rng.nextDouble() < p
                ? StreakDay.active
                : (rng.nextDouble() < .15 ? StreakDay.rest : StreakDay.missed),
        ];
        // Only today, the last cell, can still be open.
        if (rng.nextBool() && cells.last != StreakDay.active) {
          cells[n - 1] = StreakDay.open;
        }
        expect(bestStreakOf(cells, rest: rest), _oracle(cells, rest),
            reason: '${rest.name}: ${cells.map((c) => c.name[0]).join()}');
      }
    }
  });

  test('a ten year history is one cheap pass', () {
    final cells = <StreakDay>[
      for (var i = 0; i < 3650; i++)
        i % 9 == 8 ? StreakDay.missed : StreakDay.active,
    ];
    final sw = Stopwatch()..start();
    final best = bestStreakOf(cells);
    sw.stop();
    expect(best, greaterThan(100));
    expect(sw.elapsedMilliseconds, lessThan(200));
  });
}

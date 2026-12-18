// _deriveAndPrune keeps a sample iff its local day label equals the date.
// The prune now compares against the day's epoch bounds instead of formatting
// a label per sample; this pins that the two agree (run under several TZ).

import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/substrate.dart';
import 'package:openstrap_edge/import/noop_ingest.dart';

void main() {
  test('epoch-bound test equals the label test, incl. DST days', () {
    final rnd = Random(7);
    final base = DateTime(2024, 1, 1).millisecondsSinceEpoch ~/ 1000;
    final ts = <int>[
      for (var i = 0; i < 600; i++) base + rnd.nextInt(366 * 86400),
      // every local midnight +-1s for a year, so DST edges are hit
      for (var d = 0; d < 366; d++)
        for (final o in [-1, 0, 1])
          DateTime(2024, 1, 1 + d).millisecondsSinceEpoch ~/ 1000 + o,
    ];
    for (var d = 0; d < 366; d++) {
      final day = DateTime(2024, 1, 1 + d);
      final date = localDateLabel(day.millisecondsSinceEpoch ~/ 1000 + 3600);
      final keep = NoopIngest.dayKeeper(date);
      for (final t in ts) {
        expect(keep(t), localDateLabel(t) == date, reason: '$date $t');
      }
    }
  });

  test('repeated-date transition keeps label semantics', () {
    // dense around every transition of a year, any TZ (St_Johns 2009 case)
    final b = DateTime(2009, 10, 25).millisecondsSinceEpoch ~/ 1000;
    for (var d = 0; d < 20; d++) {
      final date = localDateLabel(b + d * 86400);
      final keep = NoopIngest.dayKeeper(date);
      for (var t = b - 86400; t < b + 22 * 86400; t += 600) {
        expect(keep(t), localDateLabel(t) == date, reason: '$date $t');
      }
    }
  });
}

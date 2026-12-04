import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/activity/routines.dart';

void main() {
  test('round trip, newest first, dedupe, cap', () {
    var r = <List<String>>[];
    r = withRoutine(r, ['bench', 'row']);
    r = withRoutine(r, ['squat']);
    r = withRoutine(r, ['bench', 'row']);
    expect(r, [['bench', 'row'], ['squat']]);
    expect(hasRoutine(r, ['squat']), isTrue);
    expect(hasRoutine(r, ['row', 'bench']), isFalse);
    expect(decodeRoutines(encodeRoutines(r)), r);
    for (var i = 0; i < 15; i++) {
      r = withRoutine(r, ['k$i']);
    }
    expect(r.length, kMaxRoutines);
    expect(r.first, ['k14']);
  });

  test('empty and junk', () {
    expect(withRoutine([], []), isEmpty);
    for (final s in ['', 'x', '{}', '[[]]', '[[1]]', '[["a"],[""]]']) {
      expect(decodeRoutines(s).length, s == '[["a"],[""]]' ? 1 : 0, reason: s);
    }
  });
}

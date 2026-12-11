import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/custom_chart_math.dart';

void main() {
  test('denseByDay keeps missing days as gaps', () {
    expect(denseByDay({'2026-01-01': 1, '2026-01-03': 3},
        ['2026-01-01', '2026-01-02', '2026-01-03']), [1, null, 3]);
  });

  test('medianOf ignores gaps and handles even counts', () {
    expect(medianOf([null, 4, 1, 3, null]), 3);
    expect(medianOf([1, 2, 3, 4]), 2.5);
    expect(medianOf([null, null]), isNull);
  });

  test('percentOfMedian scales to the series own median, gaps stay null', () {
    expect(percentOfMedian([50, null, 100, 150]), [50, null, 100, 150]);
    expect(percentOfMedian([10, 20, null, 30]), [50, 100, null, 150]);
  });

  test('percentOfMedian gives nothing with under 3 points or median <= 0', () {
    expect(percentOfMedian([1, null, 2]), [null, null, null]);
    expect(percentOfMedian([0, 0, 0, 5]), [null, null, null, null]);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/compare_days.dart';

void main() {
  test('difference is b minus a when both days have the figure', () {
    final r = compareRows({'strain': 10.0, 'rhr': 55}, {'strain': 12.5, 'rhr': 52});
    expect(r.firstWhere((x) => x.key == 'strain').diff, 2.5);
    expect(r.firstWhere((x) => x.key == 'rhr').diff, -3);
  });

  test('a missing figure on either side gives no difference, never a zero default', () {
    final r = compareRows({'hrv': 40, 'sleep': 0}, {'recovery': 70});
    expect(r.firstWhere((x) => x.key == 'hrv').diff, isNull);
    expect(r.firstWhere((x) => x.key == 'recovery').diff, isNull);
    expect(r.firstWhere((x) => x.key == 'strain').diff, isNull);
    // a real zero is a value, a missing one is not
    expect(r.firstWhere((x) => x.key == 'sleep').diff, isNull);
    expect(r.map((x) => x.key), compareKeys);
  });
}

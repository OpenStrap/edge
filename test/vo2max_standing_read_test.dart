import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/vo2max_standing_read.dart';

const _now = 1800000000;

Map<String, dynamic> _s(int daysAgo, Object? v) =>
    {'start_ts': _now - daysAgo * 86400, 'vo2max_estimate': v};

void main() {
  test('null until three runs carry an estimate', () {
    expect(
        readVo2maxStanding([_s(1, 42.0), _s(2, 44.0), _s(3, null)], {},
            nowSec: _now),
        isNull);
  });

  test('median plus a fitness age that stays near the real age', () {
    final v = readVo2maxStanding(
        [_s(1, 46.0), _s(2, 46.0), _s(3, 46.0)], {'sex': 'm', 'age': 18},
        nowSec: _now)!;
    expect(v.vo2max, 46.0);
    expect(v.fitnessAge, inInclusiveRange(18, 24));
  });

  test('no age or sex means no fitness age, not a default one', () {
    final rows = [_s(1, 40), _s(2, 40), _s(3, 40)];
    expect(readVo2maxStanding(rows, {'sex': 'm'}, nowSec: _now)!.fitnessAge,
        isNull);
    expect(readVo2maxStanding(rows, {'age': 30}, nowSec: _now)!.fitnessAge,
        isNull);
  });

  test('a private run does not count towards the standing figure', () {
    final rows = [
      _s(1, 40.0),
      _s(2, 41.0),
      {..._s(3, 42.0), 'private': 1},
    ];
    expect(readVo2maxStanding(rows, {}, nowSec: _now), isNull);
    expect(readVo2maxStanding([...rows, _s(4, 43.0)], {}, nowSec: _now),
        isNotNull);
  });
}

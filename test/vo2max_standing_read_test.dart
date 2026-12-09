import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/vo2max_standing_read.dart';

const _now = 1800000000;

Map<String, dynamic> _s(int daysAgo, Object? v) =>
    {'start_ts': _now - daysAgo * 86400, 'vo2max_estimate': v};

void main() {
  test('null until three runs carry an estimate', () {
    expect(
        readVo2maxStanding([_s(1, 42.0), _s(2, 44.0), _s(3, null)], {'sex': 'm'},
            nowSec: _now),
        isNull);
  });

  test('median plus the fitness age for the profile sex', () {
    final v = readVo2maxStanding(
        [_s(1, 47.2), _s(2, 47.2), _s(3, 47.2)], {'sex': 'm'},
        nowSec: _now)!;
    expect(v.vo2max, 47.2);
    expect(v.fitnessAge, closeTo(44.5, 1e-9));
  });

  test('a private run does not count towards the standing figure', () {
    final rows = [
      _s(1, 40.0),
      _s(2, 41.0),
      {..._s(3, 42.0), 'private': 1},
    ];
    expect(readVo2maxStanding(rows, {'sex': 'm'}, nowSec: _now), isNull);
    expect(
        readVo2maxStanding([...rows, _s(4, 43.0)], {'sex': 'm'}, nowSec: _now),
        isNotNull);
  });

  test('no sex means no fitness age, not a default one', () {
    final v = readVo2maxStanding(
        [_s(1, 40), _s(2, 40), _s(3, 40)], {}, nowSec: _now)!;
    expect(v.vo2max, 40);
    expect(v.fitnessAge, isNull);
  });

  test('beyond the reference table gives no fitness age', () {
    final v = readVo2maxStanding(
        [_s(1, 70), _s(2, 70), _s(3, 70)], {'sex': 'm'}, nowSec: _now)!;
    expect(v.fitnessAge, isNull);
  });
}

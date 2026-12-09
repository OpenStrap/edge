import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/vo2max_standing_read.dart';

const _now = 1800000000;

Map<String, dynamic> _s(int daysAgo, Object? v) =>
    {'start_ts': _now - daysAgo * 86400, 'vo2max_estimate': v};

void main() {
  test('null until three runs carry an estimate', () {
    expect(readVo2maxStanding([_s(1, 42.0), _s(2, 44.0), _s(3, null)],
        nowSec: _now), isNull);
  });

  test('the median of the recent estimates', () {
    expect(
        readVo2maxStanding([_s(1, 40.0), _s(2, 44.0), _s(3, 42.0)],
            nowSec: _now),
        42.0);
  });

  test('a private run does not count towards the standing figure', () {
    final rows = [
      _s(1, 40.0),
      _s(2, 41.0),
      {..._s(3, 42.0), 'private': 1},
    ];
    expect(readVo2maxStanding(rows, nowSec: _now), isNull);
    expect(readVo2maxStanding([...rows, _s(4, 43.0)], nowSec: _now),
        isNotNull);
  });
}
